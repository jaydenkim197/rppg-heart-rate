function report = compare_recovery_signal_candidates(output_dir)
%COMPARE_RECOVERY_SIGNAL_CANDIDATES Compare signal candidates on fixed ROI traces.
% Sources, predeclared settings and command are in the local protocol.md.
% Only the registered UBFC development split and deterministic controls are used.

root = fileparts(fileparts(mfilename('fullpath')));
if nargin == 0
    output_dir = fullfile(root,'results','recovery-signal-development');
end
if ~isfolder(output_dir)
    mkdir(output_dir);
end
addpath(fullfile(root,'matlab'));

settings = config();
freeze = jsondecode(fileread(fullfile(root,'configs','frozen-evaluation-v1.json')));
candidate = freeze.candidates(strcmp({freeze.candidates.name},'frozen_D_roi_pos'));
overrides = fieldnames(candidate.overrides);
for index = 1:numel(overrides)
    settings.(overrides{index}) = candidate.overrides.(overrides{index});
end
assert(settings.fft_chunk_s == 0 && settings.pos_min_sqi == 0.15);

names = ["D30","D20","D15","D10","D15_spectral","D15_two_ROI"];
widths = [30 20 15 10 15 15];
reference_width = 10;
hop = 5;
rows = table();
public = load_public_traces(root);
controls = synthetic_traces();
for index = 1:numel(public)
    trace = public(index);
    ends = (30:hop:60)';
    reference = NaN(size(ends));
    for endpoint = 1:numel(ends)
        result = estimate_ubfc_reference(trace.reference, ...
            [ends(endpoint)-reference_width, ends(endpoint)], settings);
        reference(endpoint) = result.bpm;
    end
    rows = [rows; measure_trace(trace.rgb, trace.id, "ubfc_development", ends, reference, ...
        names, widths, settings)]; %#ok<AGROW>
end
for index = 1:numel(controls)
    trace = controls(index);
    ends = (30:hop:85)';
    reference = NaN(size(ends));
    for endpoint = 1:numel(ends)
        keep = trace.rgb.time_s >= ends(endpoint)-reference_width ...
            & trace.rgb.time_s < ends(endpoint);
        reference(endpoint) = mean(trace.true_bpm(keep));
    end
    rows = [rows; measure_trace(trace.rgb, trace.id, trace.id, ends, reference, ...
        names, widths, settings)]; %#ok<AGROW>
end
metrics = summarize(rows, names);
assert(all(metrics.planned > 0) && any(rows.group == "ubfc_development" & isfinite(rows.reference_bpm)));
writetable(rows, fullfile(output_dir,'predictions.csv'));
writetable(metrics, fullfile(output_dir,'metrics.csv'));
disp(metrics(:,[1:2,4,6:9,11:13,15,17]));
report = struct('predictions',rows,'metrics',metrics);
end

function trials = load_public_traces(root)
manifest = readtable(fullfile(root,'results','public-intake','ubfc-splits.csv'), ...
    'TextType','string');
development = manifest.subjects(manifest.split == "development");
source = fullfile(root,'results','selection-v2','supplement-observations');
paths = dir(fullfile(source,'*.mat'));
assert(numel(paths) == numel(development) && numel(development) == 28, ...
    'Expected the complete registered UBFC development cache.');
trials = repmat(struct('id',"",'rgb',[],'reference',table()),numel(paths),1);
for index = 1:numel(paths)
    saved = load(fullfile(source,paths(index).name),'video_id','rgb','settings');
    assert(ismember(saved.video_id,development) ...
        && strcmp(saved.settings.roi_tracker,'klt_ncc_reacquire') ...
        && strcmp(saved.settings.saturation_mode,'raw'), ...
        'Unexpected split or extraction path for the cached input.');
    ppg_path = fullfile(root,'data','public','ubfc-dataset2',saved.video_id,'ground_truth.txt');
    trials(index).id = saved.video_id;
    trials(index).rgb = saved.rgb;
    trials(index).reference = read_ubfc_reference(ppg_path);
end
assert(numel(unique([trials.id])) == numel(development), 'Duplicate development trial.');
end

function rows = measure_trace(rgb, id, group, ends, reference, names, widths, settings)
n = numel(ends);
values = NaN(n,numel(names));
reasons = repmat("window_not_captured",size(values));
for endpoint = 1:n
    stop = ends(endpoint);
    if isempty(rgb) || stop > rgb.interval_s(2) + 1e-8
        continue
    end
    for index = 1:4
        first = stop-widths(index);
        keep = rgb.time_s >= first & rgb.time_s < stop;
        if first < rgb.interval_s(1) || nnz(keep) < 2
            continue
        end
        cropped = struct('time_s',rgb.time_s(keep),'raw_rgb',rgb.raw_rgb(keep,:,:), ...
            'measurement_rgb',rgb.measurement_rgb(keep,:,:),'pixel_counts',rgb.pixel_counts(keep,:), ...
            'valid',rgb.valid(keep),'roi_valid',rgb.roi_valid(keep,:));
        pos = apply_method(cropped,'D',settings);
        result = estimate_hr(pos, settings);
        values(endpoint,index) = result.predicted_bpm;
        reasons(endpoint,index) = string(result.failure_reason);
        if widths(index) == 15
            spectral_settings = settings;
            spectral_settings.pos_fusion = 'spectral';
            spectral = estimate_hr(pos,spectral_settings);
            values(endpoint,5) = spectral.predicted_bpm;
            reasons(endpoint,5) = string(spectral.failure_reason);
            supporting = agreeing_rois(result.region_bpm,result.region_quality,settings);
            reasons(endpoint,6) = "less_than_two_agreeing_rois";
            if numel(supporting) >= 2
                pos.values = pos.values(:,supporting);
                pos.labels = pos.labels(supporting);
                supported = estimate_hr(pos,spectral_settings);
                values(endpoint,6) = supported.predicted_bpm;
                reasons(endpoint,6) = string(supported.failure_reason);
            end
        end
    end
end
rows = table(repmat(group,n*numel(names),1),repmat(id,n*numel(names),1), ...
    repmat(ends,numel(names),1),repelem(names(:),n),repelem(widths(:),n), ...
    repmat(reference,numel(names),1),values(:),reasons(:), ...
    'VariableNames',{'group','clip','endpoint_s','candidate','window_s','reference_bpm', ...
    'predicted_bpm','failure_reason'});
end

function supported = agreeing_rois(bpm, quality, settings)
qualified = find(isfinite(bpm) & isfinite(quality) & quality >= settings.pos_min_sqi & quality > 0);
supported = qualified;
if numel(qualified) < 2 || max(bpm(qualified))-min(bpm(qualified)) <= settings.consensus_tolerance_bpm
    return
end
pairs = nchoosek(qualified,2);
pairs = pairs(abs(bpm(pairs(:,1))-bpm(pairs(:,2))) <= settings.consensus_tolerance_bpm,:);
supported = [];
if ~isempty(pairs)
    [~,best] = max(quality(pairs(:,1)) + quality(pairs(:,2)));
    supported = pairs(best,:);
end
end

function metrics = summarize(rows,names)
metrics = table();
groups = unique(rows.group,'stable');
for group = groups'
    baseline = rows(rows.group == group & rows.candidate == names(1),:);
    same_clip = baseline.clip(1:end-1) == baseline.clip(2:end);
    delta_reference = diff(baseline.reference_bpm);
    base_delta = diff(baseline.predicted_bpm);
    for name = names
        trial = rows(rows.group == group & rows.candidate == name,:);
        assert(isequal(trial.clip,baseline.clip) && isequal(trial.endpoint_s,baseline.endpoint_s));
        error_bpm = abs(trial.predicted_bpm-trial.reference_bpm);
        base_error = abs(baseline.predicted_bpm-baseline.reference_bpm);
        both = isfinite(error_bpm) & isfinite(base_error);
        delta_error = abs(diff(trial.predicted_bpm)-delta_reference);
        delta_error(~same_clip) = NaN;
        base_delta_error = abs(base_delta-delta_reference);
        delta_both = isfinite(delta_error) & isfinite(base_delta_error);
        valid = nnz(isfinite(trial.predicted_bpm));
        paired = nnz(isfinite(error_bpm));
        pair_delta = nnz(isfinite(delta_error));
        base_paired = nnz(isfinite(base_error));
        base_pair_delta = nnz(isfinite(base_delta_error) & same_clip);
        paired_gain = mean(base_error(both),'omitnan') - mean(error_bpm(both),'omitnan');
        delta_gain = mean(base_delta_error(delta_both),'omitnan') ...
            - mean(delta_error(delta_both),'omitnan');
        passes = paired >= base_paired-0.05*height(trial) ...
            && pair_delta >= base_pair_delta-0.05*nnz(same_clip) ...
            && nnz(both) >= 0.75*base_paired && nnz(delta_both) >= 0.75*base_pair_delta ...
            && paired_gain >= 1 && delta_gain >= 1;
        row = table(group,name,height(trial),valid,nnz(isfinite(trial.reference_bpm)),paired, ...
            mean(error_bpm,'omitnan'),nnz(both),mean(error_bpm(both),'omitnan'), ...
            mean(base_error(both),'omitnan'),nnz(same_clip),pair_delta,mean(delta_error,'omitnan'), ...
            nnz(delta_both),mean(delta_error(delta_both),'omitnan'), ...
            mean(base_delta_error(delta_both),'omitnan'),passes, ...
            'VariableNames',{'group','candidate','planned','valid','reference_valid','paired', ...
            'mae_bpm','common_n','common_mae_bpm','baseline_common_mae_bpm','delta_planned', ...
            'delta_paired','delta_mae_bpm','delta_common_n','delta_common_mae_bpm', ...
            'baseline_delta_common_mae_bpm','passes'});
        metrics = [metrics; row]; %#ok<AGROW>
    end
end
end

function traces = synthetic_traces()
previous = rng;
restore = onCleanup(@() rng(previous)); %#ok<NASGU>
rng(4907,'twister');
fs = 60;
t = (0:fs*90-1)'/fs;
moving = t >= 30;
rest = 76*ones(size(t));
recovery = rest;
recovery(moving) = 76+69*exp(-(t(moving)-30)/21);
ids = ["synthetic_steady","synthetic_recovery","synthetic_regional_interference", ...
    "synthetic_common_interference","synthetic_two_roi_dropout"];
for case_index = 1:numel(ids)
    hr = recovery;
    if case_index == 1
        hr = rest;
    end
    phase = (2*pi/(60*fs))*cumsum(hr);
    color = [0.23,0.64,-0.31];
    artifact_color = [-0.20,0.71,-0.37];
    pulse = sin(phase)+0.25*sin(2*phase);
    artifact = moving .* (sin(2*pi*1.1*t) + 0.25*sin(2*pi*2.2*t));
    measurement = zeros(numel(t),3,3);
    counts = repmat([350 250 270],numel(t),1);
    for region = 1:3
        rgb = (1 + 0.006*pulse*color + 0.005*sin(2*pi*0.24*t)) ...
            .* [143 102 82] + 0.06*randn(numel(t),3);
        if case_index == 3 && region == 2 || case_index == 4
            rgb = rgb + 0.024*artifact*artifact_color.*[143 102 82];
        end
        if case_index == 5 && region >= 2
            absent = t >= 35 & t < 60;
            rgb(absent,:) = NaN;
            counts(absent,region) = 0;
        end
        measurement(:,:,region) = rgb;
    end
    data = struct('time_s',t,'interval_s',[0 90],'raw_rgb',measurement, ...
        'measurement_rgb',measurement,'pixel_counts',counts, ...
        'roi_valid',counts > 0,'valid',any(counts > 0,2));
    traces(case_index) = struct('id',ids(case_index),'rgb',data,'true_bpm',hr); %#ok<AGROW>
end
end

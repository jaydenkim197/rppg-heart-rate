function report = compare_recovery_color_candidates(stage)
%COMPARE_RECOVERY_COLOR_CANDIDATES Ablate CHROM and PBV on fixed public RGB.
% 'selftest' uses synthetic RGB. 'predict' writes blinded estimates from the
% registered public development cache. 'score' joins the frozen D baselines.
% Add '-interaction' to predict or score to use the registered landmark ROI comparison.

root = fileparts(fileparts(mfilename('fullpath')));
addpath(fullfile(root,'matlab'));
design = read_config('configs/recovery-color-development-v1.json');
plan = read_config(design.base_plan);
development = read_config(design.development_plan);
freeze = read_config(plan.method_d_config);
settings = config();
frozen = freeze.candidates(strcmp({freeze.candidates.name},'frozen_D_roi_pos'));
fields = fieldnames(frozen.overrides);
for index = 1:numel(fields)
    settings.(fields{index}) = frozen.overrides.(fields{index});
end
subjects = string(development.subjects(:));
ends = plan.recovery_video_ends_s(:);
widths = design.analysis_window_s(:);
assert(isequal(widths,[plan.candidate_window_s;plan.baseline_window_s]) && ...
    design.minimum_valid_reference_delta_pct_no_loss && development.minimum_valid_reference_delta_pct_no_loss && ...
    ~plan.validation.allow_decreased_valid_coverage && ...
    ~any(ismember(subjects,string(plan.holdout.subjects))) && ...
    all(str2double(subjects) > 1099 & str2double(subjects) < 1180), ...
    'Only registered public development IDs and frozen comparison windows are supported.');
names = ["CHROM"+string(widths);"PBV"+string(widths)];
kinds = repelem(["CHROM";"PBV"], numel(widths));
widths = repmat(widths,2,1);
source = fullfile(root,'results','recovery-spectral-development');
out = fullfile(root,'results','recovery-color-development');
stage = string(stage);
interaction = endsWith(stage,"-interaction");
if interaction
    geometry = read_config('configs/recovery-roi-color-interaction-v1.json');
    assert(strcmp(geometry.cohort,design.development_plan) ...
        && strcmp(geometry.color,'configs/recovery-color-development-v1.json') ...
        && isequal(geometry.durations_s,design.analysis_window_s));
    frontends = string(geometry.frontends(:));
    colors = string(geometry.projections(:));
    matrix_widths = repmat(design.analysis_window_s(:),numel(colors),1);
    projections = repelem(colors,numel(design.analysis_window_s));
    names = repelem(frontends,numel(matrix_widths)) + "_" ...
        + repmat(projections+string(matrix_widths),numel(frontends),1);
    kinds = repmat(projections,numel(frontends),1);
    widths = repmat(matrix_widths,numel(frontends),1);
    stage = erase(stage,"-interaction");
    out = fullfile(root,'results','recovery-roi-color-interaction');
end

switch string(stage)
    case "selftest"
        report = selftest_color(settings, design, kinds, widths, names);
    case "predict"
        rows = table();
        replay = table();
        manifest = readtable(fullfile(root,'data','public','mcd-rppg-spectral-development','manifest.csv'), ...
            'TextType','string');
        assert(height(manifest) == 2*numel(subjects) && ...
            all(manifest.revision == string(development.dataset_revision)));
        if interaction
            landmark_root = fullfile(source,'landmark-rgb');
            attempts = readtable(fullfile(landmark_root,'attempts.csv'),'TextType','string');
            attempts.video_id = string(attempts.video_id);
            observed = sort(attempts.video_id+"/"+attempts.candidate);
            registered = sort(repelem(subjects,numel(frontends))+"/"+repmat(frontends,numel(subjects),1));
            assert(isequal(observed,registered), ...
                'rppg:RecoveryLandmarkIndex','Expected both ROI shapes once per registered subject.');
        end
        for subject = subjects'
            path = fullfile(source,'rgb-cache',subject+".mat");
            assert(isfile(path),'rppg:MissingColorRgbCache','Missing development RGB cache for %s.',subject);
            cached = load(path,'raw','subject','full_pts','video_sha256','observed_settings','video_status','plan');
            suffix = subject+"_"+string(development.camera_file_tag)+"_"+string(development.condition)+".avi";
            file = manifest(manifest.path == "video/"+suffix,:);
            assert(height(file) == 1 && string(cached.video_sha256) == file.sha256, ...
                'RGB cache and registered input manifest disagree for %s.',subject);
            assert(string(cached.subject) == subject && strcmp(cached.plan.revision,plan.revision) && ...
                strcmp(cached.plan.spectral_development.revision,development.revision));
            assert(strcmp(cached.observed_settings.roi_tracker,settings.roi_tracker) && ...
                strcmp(cached.observed_settings.saturation_mode,settings.saturation_mode), ...
                'RGB cache does not use frozen tracking and saturation settings.');
            if ~isempty(cached.raw)
                pts = cached.full_pts(:);
                assert(isequal(cached.raw.time_s(:),pts(pts >= 0 & pts < max(ends))), ...
                    'Cached RGB and source PTS differ for %s.',subject);
            end
            if interaction
                block = table();
                for index = 1:numel(frontends)
                    files = attempts(attempts.video_id == subject & attempts.candidate == frontends(index),:);
                    [rgb,status] = landmark_rgb(landmark_root,files.csv_path,cached.full_pts, ...
                        settings.roi_names,max(ends),geometry.pts_tolerance_s);
                    methods = (index-1)*numel(matrix_widths) + (1:numel(matrix_widths));
                    measured = measure(rgb,subject,ends,names(methods),kinds(methods),widths(methods),settings,design);
                    measured.source_status = repmat(status,height(measured),1);
                    block = [block;measured]; %#ok<AGROW>
                end
            else
                block = measure(cached.raw,subject,ends,names,kinds,widths,settings,design);
                block.source_status = repmat(string(cached.video_status),height(block),1);
            end
            rows = [rows; block]; %#ok<AGROW>
            pos = measure(cached.raw,subject,ends,["D10";"D30"],repmat("POS",2,1), ...
                [plan.candidate_window_s;plan.baseline_window_s],settings,design);
            replay = [replay;pos]; %#ok<AGROW>
        end
        if ~isfolder(out)
            mkdir(out);
        end
        writetable(rows,fullfile(out,'blind_predictions.csv'));
        writetable(replay,fullfile(out,'blind_pos_replay.csv'));
        report = struct('predictions',rows);
    case "score"
        trial = readtable(fullfile(out,'blind_predictions.csv'),'TextType','string');
        base = readtable(fullfile(source,'predictions.csv'),'TextType','string');
        base = base(ismember(base.method,["D30","D10"]),:);
        trial.subject = string(trial.subject);
        base.subject = string(base.subject);
        id_end = @(rows) rows.subject+"/"+string(rows.end_s);
        [subject_grid,end_grid] = ndgrid(subjects,ends);
        expected_keys = subject_grid(:)+"/"+string(end_grid(:));
        assert(height(trial) == numel(names)*numel(expected_keys) && ...
            height(base) == 2*numel(expected_keys));
        for name = [names; "D30"; "D10"]'
            block = [id_end(trial(trial.method == name,:)); id_end(base(base.method == name,:))];
            assert(isequal(sort(block),sort(expected_keys)), ...
                'Expected all registered development endpoints once for %s.',name);
        end
        reference = base(base.method == "D30",:);
        [found,index] = ismember(id_end(trial),id_end(reference));
        assert(all(found));
        trial.reference_bpm = reference.reference_bpm(index);
        same = base(base.method == "D10",:);
        [~,index] = ismember(id_end(reference),id_end(same));
        assert(isequaln(reference.reference_bpm,same.reference_bpm(index)), ...
            'Frozen D30 and D10 were scored against different reference values.');
        replay = readtable(fullfile(out,'blind_pos_replay.csv'),'TextType','string');
        replay.subject = string(replay.subject);
        keys = @(rows) id_end(rows)+"/"+rows.method;
        [found,index] = ismember(keys(replay),keys(base));
        assert(all(found) && numel(unique(index)) == height(base));
        replay.archived_bpm = base.predicted_bpm(index);
        replay.archived_failure_reason = base.failure_reason(index);
        replay.bpm_abs_difference = abs(replay.predicted_bpm-replay.archived_bpm);
        replay.matches = (isnan(replay.predicted_bpm) & isnan(replay.archived_bpm)) ...
            | replay.bpm_abs_difference <= 1e-7;
        common_fields = intersect(base.Properties.VariableNames,trial.Properties.VariableNames,'stable');
        rows = sortrows([base(:,common_fields);trial(:,common_fields)],{'subject','end_s'});
        report = validate_recovery_signal_holdout('summarize-development',rows,names);
        report.pos_replay = replay;
        assert(height(report.gates) == 11*2*numel(names));
        writetable(replay,fullfile(out,'pos_replay.csv'));
        fprintf('Archived POS cache replay: %d/%d windows match.\n',nnz(replay.matches),height(replay));
        writetable(trial,fullfile(out,'predictions.csv'));
        writetable(report.metrics,fullfile(out,'metrics.csv'));
        writetable(report.gates,fullfile(out,'gates.csv'));
        writetable(report.subject_metrics,fullfile(out,'subject_metrics.csv'));
        if interaction
            report.shape_comparison = compare_shapes(trial,frontends,projections+string(matrix_widths),plan.delta_step_s);
            writetable(report.shape_comparison,fullfile(out,'shape_comparison.csv'));
        end
        disp(report.metrics(:,{'method','comparison_baseline','comparison_candidate','valid_pct', ...
            'valid_reference_delta_pct','mae_bpm','delta_mae_bpm','common_mae_bpm','common_delta_mae_bpm'}));
    otherwise
        error('rppg:UnknownColorDevelopmentStage','Use selftest, predict, or score.');
end

    function value = read_config(path)
        value = jsondecode(fileread(fullfile(root,path)));
    end
end

function [rgb,status] = landmark_rgb(folder,relative_path,source_pts,regions,end_s,tolerance_s)
rgb = [];
status = "detector_observations_missing";
if ismissing(relative_path) || strlength(relative_path) == 0, return; end
path = fullfile(folder,relative_path);
assert(isfile(path),'rppg:RecoveryLandmarkObservations','Expected registered landmark observations.');
rgb = load_face_rgb_observations(path,regions);
expected = source_pts(source_pts >= 0 & source_pts < end_s);
assert(isequal(size(rgb.time_s),size(expected)) && all(abs(rgb.time_s-expected) <= tolerance_s), ...
    'rppg:RecoveryLandmarkFrameClock','Landmark observations must match every registered source PTS.');
rgb.time_s = expected;
rgb.measurement_rgb = rgb.raw_rgb;
rgb.interval_s = [0,end_s];
status = "ok";
end

function comparison = compare_shapes(rows,frontends,methods,step_s)
comparison = table();
for index = 1:numel(methods)
    left = sortrows(rows(rows.method == frontends(1)+"_"+methods(index),:),{'subject','end_s'});
    right = sortrows(rows(rows.method == frontends(2)+"_"+methods(index),:),{'subject','end_s'});
    absolute = abs([left.predicted_bpm,right.predicted_bpm]-left.reference_bpm);
    adjacent = left.subject(1:end-1) == left.subject(2:end) & diff(left.end_s) == step_s;
    change = abs(diff([left.predicted_bpm,right.predicted_bpm])-diff(left.reference_bpm));
    paired = all(isfinite(absolute),2);
    delta_paired = adjacent & all(isfinite(change),2);
    row = table(methods(index),nnz(paired),mean(absolute(paired,1)),mean(absolute(paired,2)), ...
        nnz(delta_paired),mean(change(delta_paired,1)),mean(change(delta_paired,2)), ...
        nnz(isfinite(left.predicted_bpm)),nnz(isfinite(right.predicted_bpm)), ...
        'VariableNames',{'projection_window','matched_bpm','rectangle_mae','polygon_mae', ...
        'matched_delta','rectangle_delta_mae','polygon_delta_mae','rectangle_valid','polygon_valid'});
    comparison = [comparison;row]; %#ok<AGROW>
end
end

function rows = measure(rgb,subject,ends,names,kinds,widths,settings,design)
end_count = numel(ends);
bpm = NaN(end_count,numel(names));
sqi = bpm;
used = zeros(size(bpm));
invalid_inner = zeros(size(bpm));
reasons = repmat("window_not_captured",size(bpm));
for method = 1:numel(names)
    for index = 1:end_count
        if isempty(rgb) || ends(index) > rgb.interval_s(2) ...
                || ends(index)-widths(method) < rgb.interval_s(1)
            continue
        end
        keep = rgb.time_s >= ends(index)-widths(method) & rgb.time_s < ends(index);
        if kinds(method) == "POS"
            crop = struct('time_s',rgb.time_s(keep),'raw_rgb',rgb.raw_rgb(keep,:,:), ...
                'measurement_rgb',rgb.measurement_rgb(keep,:,:),'pixel_counts',rgb.pixel_counts(keep,:), ...
                'valid',rgb.valid(keep),'roi_valid',rgb.roi_valid(keep,:));
            signal = apply_method(crop,'D',settings);
        else
        if kinds(method) == "POS"
            observed = struct('time_s',rgb.time_s(keep),'measurement_rgb',rgb.measurement_rgb(keep,:,:), ...
                'pixel_counts',rgb.pixel_counts(keep,:),'valid',rgb.valid(keep),'roi_valid',rgb.roi_valid(keep,:));
            signal = apply_method(observed,'D',settings);
        else
            [signal,invalid_inner(index,method)] = color_signal(rgb,keep,kinds(method),settings,design);
        end
        end
        result = estimate_hr(signal,settings);
        bpm(index,method) = result.predicted_bpm;
        sqi(index,method) = result.quality;
        used(index,method) = numel(result.usable_regions);
        reasons(index,method) = string(result.failure_reason);
    end
end
rows = table(repmat(subject,numel(bpm),1),repmat(ends,numel(names),1), ...
    repelem(widths,end_count),repelem(names,end_count),bpm(:),reasons(:),sqi(:),used(:),invalid_inner(:), ...
    'VariableNames',{'subject','end_s','width_s','method','predicted_bpm', ...
    'failure_reason','sqi','usable_regions','invalid_inner_windows'});
end

function [signal,invalid_inner] = color_signal(rgb,keep,kind,settings,design)
t = rgb.time_s(keep);
t = t(:);
values = double(rgb.measurement_rgb(keep,:,:));
counts = double(rgb.pixel_counts(keep,:));
valid = rgb.valid(keep);
observed = valid(:) & rgb.roi_valid(keep,:) & counts > 0 & isfinite(counts) ...
    & reshape(all(isfinite(values),2),size(counts));
for region = 1:size(values,3)
    values(~observed(:,region),:,region) = NaN;
end
signal = struct('time_s',t,'values',NaN(numel(t),size(values,3)), ...
    'labels',{settings.roi_names},'method','D');
invalid_inner = 0;
steps = diff(t);
if isempty(steps) || any(~isfinite(steps)) || any(steps <= 0)
    return
end
step = median(steps);
fs = 1/step;
if max(steps) > settings.max_step_ratio*step || fs <= 2*design.color_band_hz(2)
    return
end
if max(abs(steps-step)) > 100*eps(max(1,max(abs(t))))
    uniform_t = t(1)+(0:floor((t(end)-t(1))/step))'*step;
    uniform_t = uniform_t(uniform_t <= t(end));
    mapped = interp1(t,reshape(values,numel(t),[]),uniform_t,'linear');
    values = reshape(mapped,numel(uniform_t),3,[]);
    signal.time_s = uniform_t;
end
inner_s = design.chrom_window_s;
if kind == "PBV"
    inner_s = design.pbv_window_s;
end
frame_count = size(values,1);
window_size = max(4,round(fs*inner_s));
hop = max(1,round(window_size*(1-design.overlap_fraction)));
last_start = frame_count-window_size+1;
signal.values = NaN(frame_count,size(values,3));
if last_start < 1
    return
end
starts = unique([1:hop:last_start,last_start],'stable');
bins = (0:window_size-1)';
frequency = min(bins,window_size-bins)*fs/window_size;
in_band = frequency >= design.color_band_hz(1) & frequency <= design.color_band_hz(2);
% Half-sample Hann endpoints have positive observed weights.
taper = 0.5-0.5*cos(2*pi*(bins+0.5)/window_size);
for region = 1:size(values,3)
    accumulated = zeros(frame_count,1);
    weights = accumulated;
    for first = starts
        rows = first:first+window_size-1;
        segment = values(rows,:,region);
        pulse = project_color(segment,in_band,kind,design);
        if isempty(pulse)
            invalid_inner = invalid_inner+1;
            continue
        end
        accumulated(rows) = accumulated(rows)+taper.*pulse;
        weights(rows) = weights(rows)+taper;
    end
    measured = weights > 0 & all(isfinite(values(:,:,region)),2);
    signal.values(measured,region) = accumulated(measured)./weights(measured);
end
end

function pulse = project_color(segment,in_band,kind,design)
pulse = [];
center = mean(segment,1);
if any(~isfinite(center) | center <= 0)
    return
end
normalized = segment./center-1;
color = real(ifft(fft(normalized,[],1).*in_band,[],1));
if kind == "CHROM"
    chroma = color*[3,1.5;-2,1;0,-1.5];
    scale = std(chroma,0,1);
    if scale(2) <= eps
        return
    end
    pulse = chroma(:,1)-(scale(1)/scale(2))*chroma(:,2);
else
    covariance = color'*color;
    if rcond(covariance) < design.pbv_minimum_reciprocal_condition
        return
    end
    weights = covariance\design.pbv_signature_rgb(:);
    pulse = color*(weights/norm(weights));
end
end

function report = selftest_color(settings,design,kinds,widths,names)
fs = 30;
t = (0:30*fs-1)'/fs;
expected = 92.4;
pulse = 0.003*sin(2*pi*expected/60*t)*design.pbv_signature_rgb(:)';
motion = 0.035*sin(2*pi*1.05*t)*[1,1,1];
chromatic_motion = 0.0018*sin(2*pi*0.71*t+0.3)*[0.5,-0.3,-0.7];
samples = repmat((1+pulse+motion+chromatic_motion).*[139,98,78],1,1,3);
valid = true(size(t));
rgb = struct('time_s',t,'measurement_rgb',samples,'pixel_counts',300*ones(numel(t),3), ...
    'valid',valid,'roi_valid',true(numel(t),3),'interval_s',[0,30]);
observed = measure(rgb,"synthetic",30,names,kinds,widths,settings,design);
assert(all(abs(observed.predicted_bpm-expected) <= 3), ...
    'The known synthetic pulse must win over the stronger nonpulse RGB motion.');
rgb.measurement_rgb = repmat((1+motion).*[139,98,78],1,1,3);
negative = measure(rgb,"common_motion_only",30,names,kinds,widths,settings,design);
assert(all(isnan(negative.predicted_bpm)) && ...
    all(negative.invalid_inner_windows(startsWith(negative.method,"PBV")) > 0), ...
    'Common-only motion must not yield a pulse and PBV must reject rank deficiency.');
disp(observed);
disp(negative);
report = struct('synthetic',observed,'negative',negative);
end

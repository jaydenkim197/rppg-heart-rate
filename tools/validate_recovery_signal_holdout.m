function report = validate_recovery_signal_holdout(stage, selection, candidates)
%VALIDATE_RECOVERY_SIGNAL_HOLDOUT Run the frozen D10 MCD recovery comparison.
% Run stage 'extract' for every registered subject before stage 'score'.
% Optional selection is for bounded extraction batches and never for scoring.
% Use 'extract-development' and 'score-development' to run the disjoint comparison.
% 'cache-development' exports raw RGB observations without invoking any estimator or PPG.
% 'summarize-development' accepts prediction rows and candidate method names.
% Publisher PPG loader reads column 1; dataset loader pairs equal frame counts.
% Publisher code c68ee9257dd43b9b53ad6eaaba381f94018db9e3 in ksyegorov/mcd_rppg.
% See rppglib/data_utils.py:13 and rppglib/dataset.py:29 for the input contract.

root = fileparts(fileparts(mfilename('fullpath')));
addpath(fullfile(root,'matlab'));
plan = jsondecode(fileread(fullfile(root,'configs','recovery-evaluation-v2-d10.json')));
freeze = jsondecode(fileread(fullfile(root,plan.method_d_config)));
settings = config();
method = freeze.candidates(strcmp({freeze.candidates.name},'frozen_D_roi_pos'));
overrides = fieldnames(method.overrides);
for index = 1:numel(overrides)
    settings.(overrides{index}) = method.overrides.(overrides{index});
end

subjects = string(plan.holdout.subjects);
ends = plan.recovery_video_ends_s(:);
widths = [plan.baseline_window_s,plan.candidate_window_s];
input = fullfile(root,'data','public','mcd-rppg-independent');
out = fullfile(root,'results','recovery-signal-independent');
design = [];
stage = string(stage);
if endsWith(stage,"-development")
    design = jsondecode(fileread(fullfile(root,'configs','recovery-spectral-development-v1.json')));
    assert(strcmp(design.base_plan,'configs/recovery-evaluation-v2-d10.json') && ...
        strcmp(design.dataset,plan.holdout.dataset) && strcmp(design.dataset_revision,plan.holdout.dataset_revision) && ...
        strcmp(design.camera_file_tag,plan.holdout.camera_file_tag) && strcmp(design.condition,plan.holdout.condition) && ...
        ~any(ismember(subjects,string(design.subjects))));
    subjects = string(design.subjects);
    design.delta_step_s = plan.delta_step_s;
    plan.spectral_development = design;
    input = fullfile(root,'data','public','mcd-rppg-spectral-development');
    out = fullfile(root,'results','recovery-spectral-development');
    stage = erase(stage,"-development");
end
if stage == "summarize"
    assert(nargin == 3 && ~isempty(design),'A development prediction table and candidate names are required.');
    [metrics,gates,subject_metrics] = summarize_development(selection,plan,design,string(candidates));
    report = struct('metrics',metrics,'gates',gates,'subject_metrics',subject_metrics);
    return
end
cache_only = stage == "cache";
if cache_only
    assert(~isempty(design),'Raw cache export is restricted to the registered development cohort.');
    out = fullfile(out,'rgb-cache');
end
if ~isfolder(out)
    mkdir(out);
end
manifest = readtable(fullfile(input,'manifest.csv'),'Delimiter',',','TextType','string');
assert(height(manifest) == (2-cache_only)*numel(subjects) && ...
    all(manifest.revision == string(plan.holdout.dataset_revision)));
report = struct();
switch string(stage)
    case {"extract","cache"}
        if nargin < 2
            selection = subjects;
        end
        selection = string(selection);
        assert(all(ismember(selection,subjects)) && numel(unique(selection)) == numel(selection));
        ffmpeg = fullfile(root,'results','field-intake','media','ffmpeg.exe');
        assert(isfile(ffmpeg),'rppg:MissingFfmpeg','Existing FFmpeg is required for native packet timing.');
        original_ffmpeg = getenv('RPPG_FIELD_FFMPEG');
        restore_ffmpeg = onCleanup(@() setenv('RPPG_FIELD_FFMPEG',original_ffmpeg)); %#ok<NASGU>
        setenv('RPPG_FIELD_FFMPEG',ffmpeg);
        freeze.field_decoder.acceleration = 'none';
        decoder = frozen_field_decoder(freeze);
        detector = vision.CascadeObjectDetector;
        for subject = subjects'
            if ~ismember(subject,selection)
                continue
            end
            base = clip_name(subject,plan);
            video_entry = "video/"+base+".avi";
            video = checked_path(input,manifest,video_entry);
            [blind,raw,observed_settings] = extract_blind(video,ffmpeg,decoder,detector,settings, ...
                freeze.roi_seed.fractions,ends,widths,design,cache_only);
            temporary = string(tempname(out))+".mat";
            if cache_only
                full_pts = blind.full_pts;
                video_status = blind.video_status;
                video_sha256 = manifest.sha256(manifest.path == video_entry);
                matlab_release = version('-release');
                save(temporary,'raw','full_pts','subject','video_status','video_sha256','observed_settings','matlab_release','plan');
                movefile(temporary,fullfile(out,subject+".mat"),'f');
                fprintf('%s %s cache; %d packets, %d decoded\n',subject,video_status,numel(full_pts),blind.n_decoded);
                continue
            end
            save(temporary,'blind','subject','plan');
            movefile(temporary,fullfile(out,"blind-"+subject+".mat"),'f');
            fprintf('%s %s, %d packets, %d decoded, %d/%d finite\n', ...
                subject, blind.video_status, numel(blind.full_pts),blind.n_decoded, ...
                nnz(isfinite(blind.bpm)),numel(blind.bpm));
        end
    case "score"
        assert(nargin == 1,'All registered subjects must be scored together.');
        for subject = subjects'
            assert(isfile(fullfile(out,"blind-"+subject+".mat")), ...
                'rppg:MissingBlindOutput','All registered subjects require a blinded extraction output.');
        end
        rows = table();
        diagnostics = table();
        for subject = subjects'
            archived = load(fullfile(out,"blind-"+subject+".mat"),'blind','subject','plan');
            assert(isequal(archived.plan,plan) && archived.subject == subject);
            base = clip_name(subject,plan);
            ppg_file = checked_path(input,manifest,"ppg_sync/"+base+".txt");
            [reference,quality,ppg_count] = measure_reference(ppg_file,archived.blind.full_pts, ...
                ends,plan.reference_window_s,settings);
            b = archived.blind;
            measured_widths = widths;
            if ~isempty(design)
                measured_widths = [widths,widths(2),widths(2)];
            end
            n_methods = numel(measured_widths);
            number = numel(ends)*n_methods;
            block = table(repmat(subject,number,1),repmat(ends,n_methods,1),repelem(measured_widths(:),numel(ends)), ...
                repmat(reference,n_methods,1),repmat(quality.status,n_methods,1),repmat(quality.n_samples,n_methods,1), ...
                repmat(quality.gap_s,n_methods,1),repmat(quality.band_fraction,n_methods,1), ...
                repmat(quality.peak_fraction,n_methods,1),b.bpm(:),b.reason(:), ...
                'VariableNames',{'subject','end_s','width_s','reference_bpm','reference_status', ...
                'reference_samples','reference_gap_s','reference_band_fraction','reference_peak_fraction', ...
                'predicted_bpm','failure_reason'});
            if ~isempty(design)
                block.method = repelem(["D30";"D10";"S10_instant";"S10_causal"],numel(ends));
                block.spectral_margin = b.margin(:);
                block.spectral_roi_support = b.support(:);
            end
            rows = [rows; block]; %#ok<AGROW>
            diagnostic = table(subject,b.video_status,numel(b.full_pts),ppg_count,b.n_decoded, ...
                b.roi_seen,b.width,b.height,b.max_time_error_s, ...
                'VariableNames',{'subject','video_status','packet_count','ppg_rows', ...
                'decoded_frames','frames_with_roi','frame_width','frame_height','max_pts_error_s'});
            diagnostics = [diagnostics; diagnostic]; %#ok<AGROW>
        end
        if isempty(design)
            [metrics,gates,subject_metrics] = summarize(rows,widths,plan);
        else
            [metrics,gates,subject_metrics] = summarize_development(rows,plan,design,["S10_instant","S10_causal"]);
        end
        assert(height(rows)==numel(subjects)*numel(ends)*n_methods && height(diagnostics)==numel(subjects));
        writetable(rows,fullfile(out,'predictions.csv'));
        writetable(metrics,fullfile(out,'metrics.csv'));
        writetable(gates,fullfile(out,'gates.csv'));
        writetable(diagnostics,fullfile(out,'alignment.csv'));
        writetable(subject_metrics,fullfile(out,'subject_metrics.csv'));
        disp(metrics);
        disp(gates);
        report = struct('metrics',metrics,'gates',gates);
    otherwise
        error('rppg:InvalidMcdStage','Use extract, score, cache-development, or summarize-development.');
end
end

function name = clip_name(subject,plan)
name = subject+"_"+string(plan.holdout.camera_file_tag)+"_"+string(plan.holdout.condition);
end

function path = checked_path(root,manifest,name)
row = manifest(manifest.path == name,:);
assert(height(row) == 1,'Expected the published manifest entry for %s.',name);
path = fullfile(root,name);
listing = dir(path);
assert(isscalar(listing) && listing.bytes == row.bytes,'File size or path mismatch for %s.',name);
end

function [blind,raw,settings] = extract_blind(path,ffmpeg,decoder,detector,settings,fractions,ends,widths,design,cache_only)
bpm = NaN(numel(ends),numel(widths)+2*~isempty(design));
raw = [];
blind = struct('full_pts',[],'n_decoded',0,'roi_seen',0,'width',0,'height',0, ...
    'max_time_error_s',NaN,'video_status',"unread",'bpm',bpm, ...
    'reason',repmat("not_processed",size(bpm)));
if ~isempty(design)
    blind.margin = bpm;
    blind.support = bpm;
end
try
    command = sprintf('"%s" -hide_banner -v error -nostdin -copyts -i "%s" -map 0:v:0 -c:v copy -f framecrc -', ...
        ffmpeg,path);
    [status,packets] = system(command);
    assert(status == 0,'rppg:McdPacketRead','FFmpeg packet timing could not be read.');
    rate = regexp(packets,'(?m)^#tb 0: (\d+)/(\d+)','tokens','once');
    timestamps = regexp(packets,'(?m)^\s*0,\s*-?\d+,\s*(-?\d+),','tokens');
    dims = regexp(packets,'(?m)^#dimensions 0:\s*(\d+)x(\d+)','tokens','once');
    assert(numel(rate) == 2 && numel(dims) == 2 && ~isempty(timestamps), ...
        'rppg:McdPacketRead','Missing native packet timebase, dimensions or PTS.');
    timebase = str2double(rate);
    seconds = sort(str2double(string([timestamps{:}]))*timebase(1)/timebase(2));
    assert(all(diff(seconds) > 0) && seconds(1) == 0, ...
        'rppg:McdPacketRead','Packet PTS must be unique and start at zero.');
    blind.full_pts = seconds(:);

    dimensions = fliplr(str2double(dims));
    first = FieldPtsReader(path,decoder,0,dimensions);
    close_first = onCleanup(@() delete(first)); %#ok<NASGU>
    frame = readFrame(first);
    finish(first);
    [blind.height,blind.width,~] = size(frame);
    faces = step(detector,frame);
    assert(~isempty(faces),'rppg:NoInitialFace','Frozen Cascade missed the first frame.');
    faces = sortrows(faces,[2 1 3 4]);
    [~,largest] = max(faces(:,3).*faces(:,4));
    settings.roi_boxes_px = frozen_boxes(double(faces(largest,:)),fractions,blind.width,blind.height);
    boundary = find(blind.full_pts >= max(ends),1);
    assert(~isempty(boundary),'rppg:McdMissingEndBoundary','Required excluded boundary frame is missing.');
    settings.analysis_interval_s = [0,max(ends)];
    settings.field_video = struct('decoder',decoder,'pts_s',blind.full_pts(1:boundary), ...
        'display_size',dimensions);
    raw = extract_rgb(path,settings);
    blind.n_decoded = numel(raw.time_s);
    blind.roi_seen = nnz(raw.valid);
    assert(isequal(raw.time_s(:),blind.full_pts(1:boundary-1)),'rppg:McdPtsCount', ...
        'Verified decoded PTS differ from native packet timeline.');
    blind.max_time_error_s = raw.pts_verification_s;
    blind.video_status = "ok";
    if cache_only
        return
    end
    previous = struct('bpm',NaN,'time',-Inf);
    for endpoint = 1:numel(ends)
        for index = 1:numel(widths)
            stop = ends(endpoint);
            start = stop-widths(index);
            keep = raw.time_s >= start & raw.time_s < stop;
            if stop > raw.interval_s(2) || nnz(keep) < 2
                blind.reason(endpoint,index) = "window_not_captured";
                if ~isempty(design) && index == 2
                    blind.reason(endpoint,3:4) = "window_not_captured";
                end
                continue
            end
            crop = struct('time_s',raw.time_s(keep),'raw_rgb',raw.raw_rgb(keep,:,:), ...
                'measurement_rgb',raw.measurement_rgb(keep,:,:),'pixel_counts',raw.pixel_counts(keep,:), ...
                'valid',raw.valid(keep),'roi_valid',raw.roi_valid(keep,:));
            signal = apply_method(crop,'D',settings);
            result = estimate_hr(signal,settings);
            blind.bpm(endpoint,index) = result.predicted_bpm;
            blind.reason(endpoint,index) = string(result.failure_reason);
            if ~isempty(design) && index == 2
                [instant,causal,previous] = recovery_spectral_peak(signal,raw.roi_positions(keep,:,:), ...
                    crop.time_s,stop,previous,settings,design);
                blind.bpm(endpoint,3:4) = [instant.bpm,causal.bpm];
                blind.reason(endpoint,3:4) = [instant.reason,causal.reason];
                blind.margin(endpoint,3:4) = [instant.margin,causal.margin];
                blind.support(endpoint,3:4) = [instant.support,causal.support];
            end
        end
    end
catch issue
    blind.video_status = string(issue.identifier);
    blind.bpm(:) = NaN;
    blind.reason(:) = string(issue.identifier);
    raw = [];
end
end

function [metrics,gates,subject_metrics] = summarize_development(rows,plan,design,candidates)
rows.subject = string(rows.subject);
rows.method = string(rows.method);
assert(~isempty(candidates) && numel(unique(candidates)) == numel(candidates) && ...
    ~any(ismember(candidates,["D30","D10"])));
methods = ["D30","D10",reshape(candidates,1,[])];
subjects = string(design.subjects);
ends = plan.recovery_video_ends_s(:);
assert(height(rows) == numel(subjects)*numel(ends)*numel(methods) && ...
    all(ismember(rows.method,methods)),'Unexpected methods or row count in development comparison.');
baseline_reference = table();
for method = methods
    trial = sortrows(rows(rows.method == method,:),{'subject','end_s'});
    assert(isequal(trial.subject,repelem(sort(subjects),numel(ends))) && ...
        isequal(trial.end_s,repmat(ends,numel(subjects),1)), ...
        'Development scoring requires all registered subjects and analysis windows.');
    if method == "D30"
        baseline_reference = trial(:,{'subject','end_s','reference_bpm'});
    else
        assert(isequaln(trial(:,{'subject','end_s','reference_bpm'}),baseline_reference), ...
            'Development methods must share the exact same contact reference.');
    end
end
metrics = table();
gates = table();
subject_metrics = table();
for baseline = ["D30","D10"]
    for candidate = methods(3:end)
        base = sortrows(rows(rows.method == baseline,:),{'subject','end_s'});
        test = sortrows(rows(rows.method == candidate,:),{'subject','end_s'});
        widths = [base.width_s(1);test.width_s(1)];
        base.width_s(:) = 1;
        test.width_s(:) = 2;
        [pair,criteria,subjects] = summarize([base;test],[1,2],plan);
        pair.window_s = widths;
        pair.method = [baseline;candidate];
        pair.comparison_baseline = repmat(baseline,2,1);
        pair.comparison_candidate = repmat(candidate,2,1);
        delta_coverage = pair.valid_reference_delta_pct(2)-pair.valid_reference_delta_pct(1);
        coverage_rule = table("valid_reference_delta_pct_change",delta_coverage,0, ...
            delta_coverage >= 0 || ~design.minimum_valid_reference_delta_pct_no_loss, ...
            'VariableNames',criteria.Properties.VariableNames);
        criteria = [criteria;coverage_rule];
        criteria.baseline = repmat(baseline,height(criteria),1);
        criteria.candidate = repmat(candidate,height(criteria),1);
        subjects.baseline = repmat(baseline,height(subjects),1);
        subjects.candidate = repmat(candidate,height(subjects),1);
        metrics = [metrics;pair]; %#ok<AGROW>
        gates = [gates;criteria]; %#ok<AGROW>
        subject_metrics = [subject_metrics;subjects]; %#ok<AGROW>
    end
end
end

function rois = frozen_boxes(box,fractions,width,height)
dims = box(3:4);
rois = round([box(1:2) + fractions(:,1:2).*dims, fractions(:,3:4).*dims]);
assert(all(rois(:) > 0) && all(rois(:,1:2)+rois(:,3:4)-1 <= [width,height],'all'), ...
    'rppg:InitialRoiOutsideFrame','Frozen facial ROI does not fit the display frame.');
end

function [reference,quality,ppg_count] = measure_reference(path,full_pts,ends,width,settings)
file = fopen(path,'r');
assert(file > 0,'Unable to open the published PPG file.');
close_file = onCleanup(@() fclose(file)); %#ok<NASGU>
% The publisher consumes column 1 only. Skip remaining text without parsing it.
scanned = textscan(file,'%f%*[^\n]');
ppg = scanned{1};
ppg_count = numel(ppg);
reference = NaN(size(ends));
quality = table(repmat("unaligned_ppg_rows",numel(ends),1),zeros(size(ends)), ...
    NaN(size(ends)),NaN(size(ends)),NaN(size(ends)), ...
    'VariableNames',{'status','n_samples','gap_s','band_fraction','peak_fraction'});
if numel(ppg) ~= numel(full_pts) || ~all(isfinite(ppg) & ppg == round(ppg))
    return
end
aligned = table(full_pts(:),ppg(:),'VariableNames',{'time_s','ppg'});
for index = 1:numel(ends)
    result = estimate_ubfc_reference(aligned,[ends(index)-width,ends(index)],settings);
    reference(index) = result.bpm;
    quality.status(index) = result.status;
    quality.n_samples(index) = result.n_samples;
    quality.gap_s(index) = result.max_gap_s;
    quality.band_fraction(index) = result.band_fraction;
    quality.peak_fraction(index) = result.peak_fraction;
end
end

function [metrics,gates,subject_metrics] = summarize(rows,widths,plan)
base = rows(rows.width_s == widths(1),:);
test = rows(rows.width_s == widths(2),:);
assert(isequal(base.subject,test.subject) && isequal(base.end_s,test.end_s));
planned = height(base);
reference = base.reference_bpm;
absolute = [abs(base.predicted_bpm-reference), abs(test.predicted_bpm-reference)];
common = all(isfinite(absolute),2);
adjacent = (base.subject(1:end-1) == base.subject(2:end)) & diff(base.end_s) == plan.delta_step_s;
delta_reference = diff(reference);
difference = [abs(diff(base.predicted_bpm)-delta_reference), abs(diff(test.predicted_bpm)-delta_reference)];
difference(~adjacent,:) = NaN;
common_delta = all(isfinite(difference),2);
ref_delta = nnz(adjacent & isfinite(delta_reference));
n_valid = sum(isfinite([base.predicted_bpm,test.predicted_bpm]),1);
valid_pct = 100*n_valid/planned;
delta_valid = sum(isfinite(difference),1);
delta_pct = 100*delta_valid/max(1,ref_delta);
mae = mean(absolute,'omitnan');
delta_mae = mean(difference,'omitnan');
common_mae = mean(absolute(common,:),1);
common_delta_mae = mean(difference(common_delta,:),1);
metrics = table(widths',repmat(planned,2,1),n_valid',valid_pct',sum(isfinite(absolute),1)', ...
    mae',repmat(nnz(common),2,1),common_mae',repmat(ref_delta,2,1),delta_valid',delta_pct', ...
    delta_mae',repmat(nnz(common_delta),2,1),common_delta_mae', ...
    'VariableNames',{'window_s','planned','valid','valid_pct','paired','mae_bpm','common_paired', ...
    'common_mae_bpm','reference_delta_n','delta_paired','valid_reference_delta_pct','delta_mae_bpm', ...
    'common_delta_paired','common_delta_mae_bpm'});
rule = plan.validation;
observed = [numel(unique(base.subject(isfinite(reference)))), nnz(common), nnz(common_delta), ...
    valid_pct(2), delta_pct(2), mae(2), delta_mae(2), common_mae(1)-common_mae(2), ...
    common_delta_mae(1)-common_delta_mae(2), valid_pct(2)-valid_pct(1)]';
limit = [rule.minimum_subjects_with_reference,rule.minimum_common_absolute_pairs, ...
    rule.minimum_common_delta_pairs,rule.minimum_valid_pct,rule.minimum_valid_reference_delta_pct, ...
    rule.maximum_mae_bpm,rule.maximum_delta_mae_bpm,rule.minimum_common_mae_gain_bpm, ...
    rule.minimum_common_delta_mae_gain_bpm,0]';
labels = ["reference_subjects","common_absolute_pairs","common_delta_pairs","candidate_valid_pct", ...
    "candidate_reference_delta_pct","candidate_mae_bpm","candidate_delta_mae_bpm", ...
    "common_mae_gain_bpm","common_delta_mae_gain_bpm","valid_pct_change"]';
pass = observed >= limit;
pass(6:7) = observed(6:7) <= limit(6:7);
pass(10) = pass(10) || rule.allow_decreased_valid_coverage;
gates = table(labels,observed,limit,pass);
subject_metrics = table();
for subject = unique(base.subject)'
    selected = base.subject == subject;
    time_error = absolute(selected,:);
    joint = all(isfinite(time_error),2);
    row = table(subject,nnz(selected),nnz(joint),mean(time_error(joint,1)), ...
        mean(time_error(joint,2)),nnz(isfinite(reference(selected))), ...
        'VariableNames',{'subject','planned','common_paired','baseline_common_mae_bpm', ...
        'candidate_common_mae_bpm','reference_windows'});
    subject_metrics = [subject_metrics; row]; %#ok<AGROW>
end
end

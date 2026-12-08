function report = compare_detector_rgb(attempt_path, reference_path, output_dir)
%COMPARE_DETECTOR_RGB Apply frozen Method D to registered development RGB observations.
% attempts.csv has video_id,candidate,csv_path, including failures for every candidate/video.
% The per-frame CSV follows tools/compare_face_roi_frontends.py's RGB/observation layout.

arguments
    attempt_path (1,1) string
    reference_path (1,1) string
    output_dir (1,1) string
end
root = fileparts(fileparts(mfilename('fullpath')));
addpath(fullfile(root,'matlab'));
attempts = readtable(attempt_path, 'Delimiter',',', 'TextType','string');
reference = readtable(reference_path, 'Delimiter',',', 'TextType','string');
require_columns(attempts, {'video_id','candidate','csv_path'});
require_columns(reference, {'video_id','subject_id','split','start_s','end_s','gt_bpm'});
keys = {'video_id','start_s','end_s'};
if any(reference.split ~= "development")
    error('rppg:HoldoutSelection','Detector candidate scoring uses development data only.');
end
if height(reference) ~= height(unique(reference(:,keys)))
    error('rppg:DuplicateReference','Each reference window must have a unique video and interval.');
end
ids = unique(attempts.video_id, 'stable');
names = unique(attempts.candidate, 'stable');
if isempty(attempts) || any(ismissing(attempts.video_id) | ismissing(attempts.candidate)) ...
        || height(attempts) ~= numel(ids)*numel(names) ...
        || height(unique(attempts(:,{'video_id','candidate'}))) ~= height(attempts)
    error('rppg:IncompleteDetectorIndex','Register one attempt for every video and candidate, including failures.');
end

freeze = jsondecode(fileread(fullfile(root,'configs','frozen-evaluation-v1.json')));
chosen = freeze.candidates(strcmp({freeze.candidates.method},'D'));
settings = config();
options = fieldnames(chosen.overrides);
for k = 1:numel(options)
    settings.(options{k}) = chosen.overrides.(options{k});
end
plan = selection_plan();
predictions = table();
index_dir = fileparts(attempt_path);
for n = 1:numel(ids)
    id = ids(n);
    registered = reference(reference.video_id == id,:);
    windows = array2table(plan.windows_s, 'VariableNames', {'start_s','end_s'});
    [found, order] = ismember(windows, registered(:,{'start_s','end_s'}));
    if ~all(found) || numel(unique(registered.subject_id)) ~= 1
        error('rppg:UnregisteredDetectorVideo','Every video needs one subject and every registered development window.');
    end
    registered = registered(order,:);
    baseline_time = [];
    for c = 1:numel(names)
        entry = attempts(attempts.video_id == id & attempts.candidate == names(c),:);
        failure = "";
        clip = [];
        path = entry.csv_path;
        if ismissing(path) || strlength(path) == 0
            failure = "detector_observations_missing";
        else
            if ~isfile(path), path = fullfile(index_dir, path); end
            if ~isfile(path)
                failure = "detector_observations_missing";
            else
                try
                    clip = load_rgb(path, settings.roi_names);
                    if isempty(baseline_time)
                        baseline_time = clip.time_s;
                    elseif ~isequal(size(clip.time_s),size(baseline_time)) ...
                            || any(abs(clip.time_s - baseline_time) > 1e-6)
                        failure = "detector_frame_times_differ";
                    end
                catch issue
                    failure = error_name(issue);
                end
            end
        end
        for k = 1:height(registered)
            row = registered(k,:);
            coverage = NaN;
            status = "failed";
            predicted = NaN;
            quality = NaN;
            reason = failure;
            if strlength(reason) == 0
                chosen_frames = clip.time_s >= row.start_s & clip.time_s < row.end_s;
                next_step = 1.5*median(diff(clip.time_s)) + 1e-6;
                if clip.time_s(1)-row.start_s > next_step || row.end_s-clip.time_s(end) > next_step
                    reason = "detector_window_not_covered";
                elseif nnz(chosen_frames) < 2
                    reason = "too_few_detector_frames";
                else
                    rgb = struct('time_s',clip.time_s(chosen_frames), ...
                        'raw_rgb',clip.raw_rgb(chosen_frames,:,:), ...
                        'pixel_counts',clip.pixel_counts(chosen_frames,:), ...
                        'roi_valid',clip.roi_valid(chosen_frames,:), ...
                        'valid',clip.valid(chosen_frames));
                    coverage = 100*mean(rgb.valid);
                    try
                        signal = apply_method(rgb,'D',settings);
                        estimate = estimate_hr(signal,settings);
                        predicted = estimate.predicted_bpm;
                        quality = estimate.quality;
                        status = string(estimate.status);
                        reason = string(estimate.failure_reason);
                    catch issue
                        reason = error_name(issue);
                    end
                end
            end
            prediction = table(id, row.subject_id, row.split, row.start_s, row.end_s, row.gt_bpm, ...
                "D", names(c), predicted, status, reason, quality, coverage, ...
                'VariableNames',{'video_id','subject_id','split','start_s','end_s','gt_bpm', ...
                'method','candidate','predicted_bpm','status','failure_reason','quality','roi_coverage_pct'});
            predictions = [predictions; prediction]; %#ok<AGROW>
        end
    end
end
predictions.valid_estimate = predictions.status == "ok" & isfinite(predictions.predicted_bpm);
predictions.has_reference = isfinite(predictions.gt_bpm) & predictions.gt_bpm > 0;
report = score_selection_stage(struct('predictions',predictions), "tracking", plan);
if numel(ids) ~= 28 && report.ranking.state ~= "reference_gate_failed"
    report.ranking.state = "development_cohort_incomplete";
    report.ranking.selected = "";
end
if ~isfolder(output_dir), mkdir(output_dir); end
writetable(predictions, fullfile(output_dir,'predictions.csv'));
writetable(report.change_pairs, fullfile(output_dir,'change_pairs.csv'));
writetable(report.metrics, fullfile(output_dir,'metrics.csv'));
writetable(report.common_metrics, fullfile(output_dir,'common_metrics.csv'));
writetable(report.ranking.ranking, fullfile(output_dir,'ranking.csv'));
fprintf('Detector comparison: %d videos, %d candidates, %d attempts. Selection state: %s\n', ...
    numel(ids), numel(names), height(predictions), report.ranking.state);
end

function clip = load_rgb(path, regions)
observations = readtable(path,'Delimiter',',','TextType','string');
require_columns(observations,{'frame_index','time_s'});
count = height(observations);
time_s = observations.time_s;
index = observations.frame_index;
if count < 2 || ~isnumeric(time_s) || any(~isfinite(time_s)) || any(diff(time_s) <= 0) ...
        || ~isnumeric(index) || ~ismember(index(1),[0 1]) || any(diff(index) ~= 1)
    error('rppg:InvalidDetectorFrameOrder','Frame indices and native presentation times must be ordered.');
end
raw_rgb = NaN(count,3,3);
pixel_counts = zeros(count,3);
roi_valid = false(count,3);
for r = 1:numel(regions)
    prefix = string(regions{r}) + "_";
    columns = cellstr(prefix + ["r","g","b","pixels","valid"]);
    require_columns(observations, columns);
    raw_rgb(:,:,r) = numbers(observations,columns(1:3));
    pixel_counts(:,r) = numbers(observations,columns(4));
    valid = ismember(lower(string(observations.(columns{5}))), ["1","true"]);
    values = raw_rgb(:,:,r);
    invalid = ~isfinite(pixel_counts(:,r)) | pixel_counts(:,r) < 1 ...
        | pixel_counts(:,r) ~= fix(pixel_counts(:,r)) | any(~isfinite(values) | values < 0 | values > 255,2);
    if any(valid & invalid)
        error('rppg:InvalidDetectorRgb','A valid observation must contain finite raw RGB and positive pixel count.');
    end
    roi_valid(:,r) = valid;
    raw_rgb(~valid,:,r) = NaN;
    pixel_counts(~valid,r) = 0;
end
clip = struct('time_s',time_s, 'raw_rgb',raw_rgb, 'pixel_counts',pixel_counts, ...
    'roi_valid',roi_valid, 'valid',any(roi_valid,2));
end

function values = numbers(t, columns)
values = NaN(height(t),numel(columns));
for k = 1:numel(columns)
    value = t.(columns{k});
    if isnumeric(value)
        values(:,k) = double(value);
    else
        values(:,k) = str2double(string(value));
    end
end
end

function require_columns(t, columns)
if ~all(ismember(columns,t.Properties.VariableNames))
    error('rppg:InvalidDetectorColumns','The observations or manifest are missing required columns.');
end
end

function name = error_name(issue)
name = string(issue.identifier);
if strlength(name) == 0, name = "detector_processing_error"; end
end

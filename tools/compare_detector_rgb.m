function report = compare_detector_rgb(attempt_path, reference_path, output_dir, options)
%COMPARE_DETECTOR_RGB Apply frozen Method D to registered development RGB observations.
% attempts.csv has video_id,candidate,csv_path, including failures for every candidate/video.
% The per-frame CSV follows tools/compare_face_roi_frontends.py's RGB/observation layout.
% BaselinePath optionally pairs the detections with saved frozen D development predictions.
% The paired diagnostic includes their original tracker, ROI seeds, and decoder.

arguments
    attempt_path (1,1) string
    reference_path (1,1) string
    output_dir (1,1) string
    options.BaselinePath (1,1) string = ""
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
overrides = fieldnames(chosen.overrides);
for k = 1:numel(overrides)
    settings.(overrides{k}) = chosen.overrides.(overrides{k});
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
if strlength(options.BaselinePath) > 0
    report.baseline_comparison = pair_saved_baseline( ...
        options.BaselinePath,predictions,report.change_pairs,names,chosen.name,plan);
end
if ~isfolder(output_dir), mkdir(output_dir); end
writetable(predictions, fullfile(output_dir,'predictions.csv'));
writetable(report.change_pairs, fullfile(output_dir,'change_pairs.csv'));
writetable(report.metrics, fullfile(output_dir,'metrics.csv'));
writetable(report.common_metrics, fullfile(output_dir,'common_metrics.csv'));
writetable(report.ranking.ranking, fullfile(output_dir,'ranking.csv'));
if isfield(report,'baseline_comparison')
    writetable(report.baseline_comparison, fullfile(output_dir,'baseline_comparison.csv'));
end
fprintf('Detector comparison: %d videos, %d candidates, %d attempts. Selection state: %s\n', ...
    numel(ids), numel(names), height(predictions), report.ranking.state);
end

function comparison = pair_saved_baseline(path,predictions,changes,names,frozen_name,plan)
baseline = readtable(path,'Delimiter',',','TextType','string');
require_columns(baseline,predictions.Properties.VariableNames);
baseline = baseline(baseline.method == "D" & baseline.candidate == frozen_name ...
    & ismember(baseline.video_id,predictions.video_id),predictions.Properties.VariableNames);
keys = {'video_id','subject_id','split','start_s','end_s'};
registered = unique(predictions(:,keys));
if height(baseline) ~= height(registered) || height(unique(baseline(:,keys))) ~= height(registered) ...
        || ~isequal(sortrows(baseline(:,keys)),sortrows(registered))
    error('rppg:DetectorBaselineTrialMismatch','Frozen D needs the same registered development intervals.');
end
baseline.valid_estimate = baseline.status == "ok" & isfinite(baseline.predicted_bpm);
baseline.has_reference = isfinite(baseline.gt_bpm) & baseline.gt_bpm > 0;
baseline = sortrows(baseline,keys);
scored = score_selection_stage(struct('predictions',baseline),"tracking",plan,RankCandidates=false);
base_main = baseline(baseline.start_s == plan.windows_s(1,1) & baseline.end_s == plan.windows_s(1,2),:);
base_trend = sortrows(scored.change_pairs,{'video_id','subject_id'});
comparison = table();
for index = 1:numel(names)
    test = sortrows(predictions(predictions.candidate == names(index),:),keys);
    if ~isequaln(test.gt_bpm,baseline.gt_bpm)
        error('rppg:DetectorBaselineReferenceMismatch','Frozen D needs the same contact PPG values.');
    end
    main = test(test.start_s == plan.windows_s(1,1) & test.end_s == plan.windows_s(1,2),:);
    trend = sortrows(changes(changes.candidate == names(index),:),{'video_id','subject_id'});
    matched_main = main.has_reference & main.valid_estimate & base_main.valid_estimate;
    matched_trend = trend.valid_pair & base_trend.valid_pair;
    row = table(names(index), nnz(matched_main), ...
        mean(abs(base_main.predicted_bpm(matched_main) - main.gt_bpm(matched_main))), ...
        mean(abs(main.predicted_bpm(matched_main) - main.gt_bpm(matched_main))), ...
        nnz(matched_trend), mean(abs(base_trend.delta_error_bpm(matched_trend))), ...
        mean(abs(trend.delta_error_bpm(matched_trend))), ...
        100*mean(base_main.valid_estimate), 100*mean(main.valid_estimate), ...
        100*nnz(base_trend.valid_pair)/nnz(base_trend.has_reference), ...
        100*nnz(trend.valid_pair)/nnz(trend.has_reference), ...
        'VariableNames', {'candidate','matched_bpm_count','baseline_bpm_mae','candidate_bpm_mae', ...
        'matched_delta_count','baseline_delta_mae','candidate_delta_mae', ...
        'baseline_valid_pct','candidate_valid_pct','baseline_trend_pct','candidate_trend_pct'});
    comparison = [comparison; row]; %#ok<AGROW>
end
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

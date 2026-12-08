function report = compare_detector_rgb(attempt_path, reference_path, output_dir, options)
%COMPARE_DETECTOR_RGB Apply frozen Method D to registered development RGB observations.
% attempts.csv has video_id,candidate,csv_path, including failures for every candidate/video.
% The per-frame CSV follows tools/compare_face_roi_frontends.py's RGB/observation layout.
% BaselinePath optionally pairs the detections with saved frozen D predictions.
% The paired diagnostic includes their original tracker, ROI seeds, and decoder.
% Independent validates only the single registered frozen candidate without ranking.

arguments
    attempt_path (1,1) string
    reference_path (1,1) string
    output_dir (1,1) string
    options.BaselinePath (1,1) string = ""
    options.Independent (1,1) logical = false
end
root = fileparts(fileparts(mfilename('fullpath')));
addpath(fullfile(root,'matlab'));
attempts = readtable(attempt_path, 'Delimiter',',', 'TextType','string');
reference = readtable(reference_path, 'Delimiter',',', 'TextType','string');
require_columns(attempts, {'video_id','candidate','csv_path'});
require_columns(reference, {'video_id','subject_id','split','start_s','end_s','gt_bpm'});
keys = {'video_id','start_s','end_s'};
split = "development";
if options.Independent, split = "independent"; end
if any(reference.split ~= split)
    error('rppg:HoldoutSelection','Reference rows must match the requested evaluation split.');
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

method_file = fullfile(root,'configs','frozen-evaluation-v1.json');
freeze = jsondecode(fileread(method_file));
chosen = freeze.candidates(strcmp({freeze.candidates.method},'D'));
settings = config();
overrides = fieldnames(chosen.overrides);
for k = 1:numel(overrides)
    settings.(overrides{k}) = chosen.overrides.(overrides{k});
end
plan = selection_plan();
if options.Independent
    lock = jsondecode(fileread(fullfile(root,'configs','ubfc-landmark-polygon-holdout-v1.json')));
    assert(isequal(sort(ids),sort(string(lock.subjects))) && ...
        isequal(sort(unique(reference.video_id)),sort(ids)) && ...
        isequal(names,string(lock.candidate)) && strlength(options.BaselinePath) > 0 && ...
        strcmp(chosen.name,lock.baseline) && isequal(plan.windows_s,lock.windows_s) && ...
        strcmp(file_sha256(method_file),lock.frozen_method_config_sha256), ...
        'rppg:DetectorHoldoutRegistration','Expected the frozen single candidate and all 14 registered independent inputs.');
end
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
                    clip = load_face_rgb_observations(path, settings.roi_names);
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
report = score_selection_stage(struct('predictions',predictions),"tracking",plan,RankCandidates=~options.Independent);
if ~options.Independent && numel(ids) ~= 28 && report.ranking.state ~= "reference_gate_failed"
    report.ranking.state = "development_cohort_incomplete";
    report.ranking.selected = "";
end
if strlength(options.BaselinePath) > 0
    report.baseline_comparison = pair_saved_baseline( ...
        options.BaselinePath,predictions,report.change_pairs,names,chosen.name,plan);
end
if options.Independent
    report.verification = verify_frozen_candidate(report,freeze,plan,lock);
end
if ~isfolder(output_dir), mkdir(output_dir); end
writetable(predictions, fullfile(output_dir,'predictions.csv'));
writetable(report.change_pairs, fullfile(output_dir,'change_pairs.csv'));
writetable(report.metrics, fullfile(output_dir,'metrics.csv'));
writetable(report.common_metrics, fullfile(output_dir,'common_metrics.csv'));
if isfield(report,'baseline_comparison')
    writetable(report.baseline_comparison, fullfile(output_dir,'baseline_comparison.csv'));
end
if options.Independent
    writetable(report.verification,fullfile(output_dir,'verification.csv'));
    fprintf('Frozen detector verification: %d videos, %d attempts, %d/%d checks passed.\n', ...
        numel(ids),height(predictions),nnz(report.verification.pass),height(report.verification));
else
    writetable(report.ranking.ranking,fullfile(output_dir,'ranking.csv'));
    fprintf('Detector comparison: %d videos, %d candidates, %d attempts. Selection state: %s\n', ...
        numel(ids), numel(names), height(predictions), report.ranking.state);
end
end

function checks = verify_frozen_candidate(report,freeze,plan,lock)
m = report.metrics;
p = report.baseline_comparison;
names = ["reference_subjects","reference_trend_pairs","candidate_paired","mae_bpm","error_sd_bpm", ...
    "delta_mae_bpm","valid_pct","within_10_pct","trend_pair_pct","paired_mae_increase_bpm", ...
    "paired_delta_mae_increase_bpm","valid_pct_decrease","trend_pair_pct_decrease"]';
actual = [report.n_reference_subjects,report.n_reference_trend_pairs,m.n_paired,m.MAE, ...
    m.within_trial_error_sd_bpm,m.delta_mae_bpm,m.valid_rate_pct,m.within_10_pct,m.trend_pair_rate_pct, ...
    p.candidate_bpm_mae-p.baseline_bpm_mae,p.candidate_delta_mae-p.baseline_delta_mae, ...
    p.baseline_valid_pct-p.candidate_valid_pct,p.baseline_trend_pct-p.candidate_trend_pct]';
limit = [freeze.independent_min_reference_subjects,freeze.independent_min_reference_trend_pairs, ...
    freeze.independent_min_paired,reshape(plan.gate,1,[]),plan.min_paired_trend_rate_pct, ...
    lock.paired_max_mae_increase_bpm,lock.paired_max_delta_mae_increase_bpm, ...
    lock.maximum_valid_rate_decrease_pct,lock.maximum_trend_coverage_decrease_pct]';
maximum = [false(3,1);true(3,1);false(3,1);true(4,1)];
pass = actual >= limit;
pass(maximum) = actual(maximum) <= limit(maximum);
checks = table(names,actual,limit,maximum,pass,'VariableNames',{'check','observed','limit','is_maximum','pass'});
end

function hash = file_sha256(path)
id = fopen(path,'r');
assert(id > 0,'rppg:DetectorVerificationFile','Cannot open frozen method configuration.');
close_file = onCleanup(@() fclose(id));
digest = System.Security.Cryptography.SHA256.Create();
close_digest = onCleanup(@() digest.Dispose());
payload = fread(id,Inf,'*uint8')';
payload = uint8(strrep(char(payload),char([13,10]),newline));
hash = lower(reshape(dec2hex(uint8(digest.ComputeHash(NET.convertArray(payload,'System.Byte'))),2)',1,[]));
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

function require_columns(t, columns)
if ~all(ismember(columns,t.Properties.VariableNames))
    error('rppg:InvalidDetectorColumns','The observations or manifest are missing required columns.');
end
end

function name = error_name(issue)
name = string(issue.identifier);
if strlength(name) == 0, name = "detector_processing_error"; end
end

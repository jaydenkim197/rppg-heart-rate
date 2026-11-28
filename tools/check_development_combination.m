function result = check_development_combination(trials, settings_path, checkpoint_dir, output_dir)
%CHECK_DEVELOPMENT_COMBINATION Score the proposed A-D/POS settings on registered development RGB.
arguments
    trials table
    settings_path (1,1) string
    checkpoint_dir (1,1) string
    output_dir (1,1) string
end
plan = selection_plan();
assert(all(string(trials.split) == "development") && height(trials) == 84 ...
    && numel(unique(trials.subject_id)) == 28, 'Expected the registered development cohort.');
specification = jsondecode(fileread(settings_path));
encoded = specification.candidates;
if ~iscell(encoded)
    encoded = num2cell(encoded);
end
assert(numel(encoded) == 5, 'Expected exactly A, B, C, D and pooled POS.');
candidates = struct('name',{},'method',{},'overrides',{});
for k = 1:numel(encoded)
    item = encoded{k};
    candidates(k) = struct('name',string(item.name),'method',string(item.method),'overrides',item.overrides);
end
methods = string({candidates.method});
assert(isequal(methods,["A","B","C","D","POS"]), 'Unexpected final method order.');
videos = unique(trials.video_id,'stable');
assert(numel(videos) == 28, 'Expected one development video per subject.');
predictions = table();
for index = 1:numel(videos)
    video_trials = trials(trials.video_id == videos(index),:);
    assert(isequal(sortrows([video_trials.start_s video_trials.end_s]),sortrows(plan.windows_s)) ...
        && all(video_trials.tracking_start_s == 0 & video_trials.tracking_end_s == 30), ...
        'Unexpected development window.');
    prepared = repmat(struct('rgb',[],'failure',""),size(candidates));
    for k = 1:numel(candidates)
        settings = candidates(k).overrides;
        filter = "none";
        if isfield(settings,'spatial_filter'), filter = string(settings.spatial_filter); end
        path = fullfile(checkpoint_dir,sprintf('%02d',index),filter+".mat");
        observation = load(path,'rgb','failure','index','video_id','settings');
        assert(observation.index == index && observation.video_id == videos(index) ...
            && isequal(observation.settings.roi_boxes_px,video_trials.roi_boxes{1}) ...
            && isequal(observation.settings.analysis_interval_s,[0 30]) ...
            && strcmp(observation.settings.roi_tracker,settings.roi_tracker) ...
            && strcmp(observation.settings.saturation_mode,settings.saturation_mode) ...
            && strcmp(observation.settings.spatial_filter,filter), ...
            'Development checkpoint identity or extraction settings differ.');
        if filter == "median"
            assert(isequal(observation.settings.median_filter_size,reshape(settings.median_filter_size,1,[])), ...
                'Development checkpoint uses a different median kernel.');
        end
        prepared(k) = struct('rgb',observation.rgb,'failure',observation.failure);
    end
    report = run_benchmark(video_trials,"development",candidates,PreparedRgb=prepared);
    predictions = [predictions; report.predictions]; %#ok<AGROW>
end
assert(height(predictions) == 420 && height(unique(predictions(:, ...
    {'video_id','start_s','end_s','method'}))) == 420);
result = score_selection_stage(struct('predictions',predictions),"tracking",plan,RankCandidates=false);
metrics = result.metrics;
metrics.passed = result.n_reference_subjects >= plan.min_reference_subjects ...
    & result.n_reference_trend_pairs >= plan.min_reference_trend_pairs ...
    & metrics.n_paired >= plan.min_paired_subjects ...
    & metrics.MAE <= plan.gate(1) & metrics.within_trial_error_sd_bpm <= plan.gate(2) ...
    & metrics.delta_mae_bpm <= plan.gate(3) & metrics.valid_rate_pct >= plan.gate(4) ...
    & metrics.within_10_pct >= plan.gate(5) & metrics.trend_pair_rate_pct >= plan.min_paired_trend_rate_pct;
result.metrics = metrics;
if ~isfolder(output_dir), mkdir(output_dir); end
writetable(predictions,fullfile(output_dir,'predictions.csv'));
writetable(metrics,fullfile(output_dir,'gates.csv'));
writetable(result.change_pairs,fullfile(output_dir,'change_pairs.csv'));
disp(metrics(:,["method","candidate","n_paired","MAE","within_trial_error_sd_bpm", ...
    "delta_mae_bpm","valid_rate_pct","within_10_pct","trend_pair_rate_pct","passed"]));
fprintf('Development reference subjects %d and trend pairs %d.\n', ...
    result.n_reference_subjects,result.n_reference_trend_pairs);
end

function report = run_frozen_evaluation(trials, freeze_path, output_dir, options)
%RUN_FROZEN_EVALUATION Evaluate a pinned A-D pipeline and its separate pooled POS control.
% The caller must supply a prepared final or independent manifest and prior freeze.
% Workers use the same full manifest, with a distinct 1-based Worker index.
% Use AggregateOnly after all workers finish to require existing checkpoints.

arguments
    trials table
    freeze_path (1,1) string
    output_dir (1,1) string
    options.Worker (1,1) double {mustBeInteger,mustBePositive} = 1
    options.Workers (1,1) double {mustBeInteger,mustBePositive} = 1
    options.AggregateOnly (1,1) logical = false
    options.ExportBlindObservations (1,1) logical = false
    options.BlindObservationsPath (1,1) string = ""
end
if options.Worker > options.Workers || (options.AggregateOnly && options.Workers ~= 1)
    error('rppg:InvalidFrozenWorker','Use a worker index within the worker count; aggregate from one worker.');
end

freeze_json = fileread(freeze_path);
freeze = jsondecode(freeze_json);
required = {'revision','code_commit','candidates','field_gates',...
    'independent_min_reference_subjects','independent_min_reference_trend_pairs','independent_min_paired'};
if ~all(isfield(freeze, required)) || isempty(regexp(freeze.code_commit,'^[0-9a-f]{40}$','once'))
    error('rppg:InvalidFreeze', 'Use a preregistered freeze with a full implementation commit.');
end
base = config();
files = {'config','extract_rgb','apply_method','estimate_hr','run_benchmark', ...
    'score_selection_stage','selection_plan','evaluate_results','prepare_frozen_trials', ...
    'run_frozen_evaluation','write_final_report', ...
    'build_ubfc_reference_table','validate_ubfc_reference','estimate_ubfc_reference', ...
    'FieldPtsReader','frozen_field_decoder','read_native_pts'};
assert_frozen_sources(base.root_dir, freeze.code_commit, files);
candidates = load_candidates(freeze.candidates, base);
trials.split = string(trials.split);
split = unique(trials.split);
trials.video_id = string(trials.video_id);
trials.subject_id = string(trials.subject_id);
trials.video_file = string(trials.video_file);
keys = {'video_id','start_s','end_s'};
if ~isscalar(split) || ~ismember(split,["final","independent"]) ...
        || height(unique(trials(:, keys))) ~= height(trials)
    error('rppg:InvalidFrozenTrials','Use one complete final or independent split with unique interval keys.');
end
validate_cohort(trials, split, base);
from_blind = strlength(options.BlindObservationsPath) > 0;
if (from_blind || options.ExportBlindObservations) && (split ~= "final" || ~options.AggregateOnly ...
        || (from_blind && options.ExportBlindObservations))
    error('rppg:InvalidBlindAggregation','Use one blind transfer operation during final aggregation.');
end
if options.ExportBlindObservations && any(isfinite(trials.gt_bpm))
    error('rppg:ReferenceInBlindRun','Keep the Apple Watch references out of a blind video run.');
end
if ~isfolder(output_dir)
    mkdir(output_dir);
end
pin_path = fullfile(output_dir, 'freeze.json');
if ~isfile(pin_path)
    candidate_pin = string(tempname(output_dir))+".json";
    copyfile(freeze_path,candidate_pin);
    movefile(candidate_pin,pin_path);
    if isfile(candidate_pin)
        delete(candidate_pin);
    end
end
if ~isfile(pin_path) || ~strcmp(fileread(pin_path), freeze_json)
    error('rppg:FreezeChanged','Existing output is pinned to a different freeze.');
end
if from_blind
    data = load(options.BlindObservationsPath,'freeze_json','predictions','traces','video_hashes','frame_checks');
    media = sortrows(trials(:,{'video_id','sha256'}),'video_id');
    media.sha256 = lower(string(media.sha256));
    assert(strcmp(data.freeze_json,freeze_json) && isequal(media,data.video_hashes) ...
        && numel(data.traces) == height(trials) && all(isnan(data.predictions.gt_bpm)), ...
        'rppg:BlindObservationMismatch','The observation package must match the exact freeze and media hashes.');
    expected = trials(repelem((1:height(trials))',numel(candidates)),[keys,{'subject_id','distance_m'}]);
    expected.method = repmat(string({candidates.method})',height(trials),1);
    expected.candidate = repmat(string({candidates.name})',height(trials),1);
    fields = expected.Properties.VariableNames;
    assert(isequal(sortrows(expected),sortrows(data.predictions(:,fields))), ...
        'rppg:BlindPredictionMismatch','Require exactly one prediction for every registered video and frozen method.');
    predictions = data.predictions;
    [~,row] = ismember(predictions(:,keys),trials(:,keys));
    if ismember('reference_status',trials.Properties.VariableNames)
        predictions.reference_status = trials.reference_status(row);
    end
    if isfield(freeze,'field_decoder')
        verify_field_audit(data.frame_checks,trials);
    end
    evaluated = evaluate_results(predictions,trials(:,[keys,{'gt_bpm'}]),base);
    report = write_reports(trials,evaluated.predictions,data.traces,freeze,output_dir,split,keys,base);
    if isfield(freeze,'field_decoder')
        writetable(data.frame_checks,fullfile(output_dir,'field_decode_audit.csv'));
    end
    return
end
field_decoder = struct();
if split == "final" && ~options.AggregateOnly
    field_decoder = frozen_field_decoder(freeze);
end
checkpoint_dir = fullfile(output_dir,'checkpoints');
if ~isfolder(checkpoint_dir)
    mkdir(checkpoint_dir);
end
started = tic;
predictions = table();
frame_checks = table();
videos = unique(trials.video_id,'stable');
traces = cell(numel(videos),1);
roi_fail = ismember('roi_status',trials.Properties.VariableNames);
record = struct('freeze',freeze_json,'runtime',version,'share_spatial',true,'capture_all_field_traces',true);
needs_field_audit = split == "final" && isfield(freeze,'field_decoder');
assigned = options.Worker:options.Workers:numel(videos);
for index = assigned
    local_trials = trials(trials.video_id == videos(index),:);
    path = fullfile(checkpoint_dir,sprintf('%03d.mat',index));
    fingerprint = input_fingerprint(local_trials);
    cached = struct();
    if isfile(path)
        try
            cached = load(path);
        catch issue
            warning('rppg:DamagedCheckpoint','Could not read checkpoint %d (%s).',index,issue.identifier);
        end
    end
    if isfield(cached,'key') && isfield(cached,'part') ...
            && isequaln(cached.key,{record,local_trials,fingerprint}) ...
            && height(cached.part.predictions) == height(local_trials)*5 ...
            && (~needs_field_audit || isfield(cached.part,'frame_check'))
        part = cached.part;
        action = "checkpoint";
    elseif options.AggregateOnly
        error('rppg:MissingFrozenCheckpoint','Checkpoint %d is missing or does not match the freeze.',index);
    else
        if roi_fail && any(string(local_trials.roi_status) ~= "ok")
            part = failed_roi_predictions(local_trials, candidates, keys, base);
        else
            part = run_benchmark(local_trials,split,candidates, ...
                ShareSpatialExtraction=true,TraceFirstA=split == "final", ...
                ValidateNativePts=split == "final",FieldDecoder=field_decoder);
        end
        if needs_field_audit
            part.frame_check = verify_field_video(local_trials,field_decoder,part);
        end
        key = {record,local_trials,fingerprint};
        temporary = string(tempname(checkpoint_dir))+".mat";
        save(temporary,'key','part');
        movefile(temporary,path,'f');
        action = "evaluated";
    end
    if isfield(part,'trace') && ~isempty(part.trace)
        traces{index} = part.trace;
        traces{index}.video_id = videos(index);
    end
    if options.Workers == 1
        predictions = [predictions; part.predictions]; %#ok<AGROW>
        if needs_field_audit
            frame_checks = [frame_checks; part.frame_check]; %#ok<AGROW>
        end
    end
    fprintf('%s %d/%d %s, elapsed %.1f s\n',split,index,numel(videos),action,toc(started));
end
if options.Workers > 1
    report = struct('worker',options.Worker,'workers',options.Workers,'completed_indices',assigned);
    return
end
if options.ExportBlindObservations
    if needs_field_audit
        verify_field_audit(frame_checks,trials);
        writetable(frame_checks,fullfile(output_dir,'field_decode_audit.csv'));
    end
    video_hashes = sortrows(trials(:,{'video_id','sha256'}),'video_id');
    video_hashes.sha256 = lower(string(video_hashes.sha256));
    assert(all(strlength(video_hashes.sha256) == 64), 'rppg:MissingFieldHashes', ...
        'Record verified original file hashes before publishing observations.');
    temporary = string(tempname(output_dir))+".mat";
    path = fullfile(output_dir,'field_observations.mat');
    save(temporary,'freeze_json','predictions','traces','video_hashes','frame_checks');
    movefile(temporary,path,'f');
    report = struct('observation_file',path,'attempts',height(predictions));
    return
end
if needs_field_audit
    verify_field_audit(frame_checks,trials);
end
report = write_reports(trials,predictions,traces,freeze,output_dir,split,keys,base);
if needs_field_audit
    writetable(frame_checks,fullfile(output_dir,'field_decode_audit.csv'));
end
end

function result = verify_field_video(trial,decoder,part)
if any(ismember(string(part.predictions.failure_reason), ...
        ["rppg:DecodedPtsMismatch","rppg:UnusablePtsSidecar"]))
    error('rppg:InvalidFrozenFieldDecode','The video did not satisfy the field presentation contract.');
end
dimensions = [trial.display_height,trial.display_width];
[expected,boundary] = read_native_pts(trial.frame_pts_csv,[trial.start_s,trial.end_s]);
if isfield(part,'trace') && ~isempty(part.trace) && isfield(part.trace.rgb_data,'pts_verification_s')
    assert(isequal(part.trace.rgb_data.time_s,expected),'rppg:FieldTracePtsMismatch', ...
        'The field trace must contain the exact original analysis presentation times.');
    difference = part.trace.rgb_data.pts_verification_s;
    route = "analysis_decode";
else
    reader = FieldPtsReader(trial.video_file,decoder,[expected;boundary],dimensions);
    close_reader = onCleanup(@() delete(reader)); %#ok<NASGU>
    while hasFrame(reader), readFrame(reader); end
    difference = finish(reader);
    route = "decode_only_after_estimation_failure";
end
result = table(trial.video_id,numel(expected),boundary,dimensions(2),dimensions(1),difference,route, ...
    'VariableNames',{'video_id','n_frames','excluded_boundary_s','display_width','display_height', ...
    'max_presentation_delta_s','verification_route'});
end

function verify_field_audit(checks,trials)
[found,index] = ismember(checks.video_id,trials.video_id);
assert(isequal(sort(checks.video_id),sort(trials.video_id)) && all(found) && all(checks.n_frames > 0) ...
    && all(checks.excluded_boundary_s >= trials.end_s(1)) ...
    && all(checks.display_width == trials.display_width(index)) ...
    && all(checks.display_height == trials.display_height(index)) ...
    && all(checks.max_presentation_delta_s <= 1e-6),'rppg:IncompleteFieldDecodeAudit', ...
    'Every planned video needs a passing native presentation check.');
end

function report = write_reports(trials,predictions,traces,freeze,output_dir,split,keys,base)
trials_output = removevars(trials,intersect({'roi_boxes'},trials.Properties.VariableNames));
writetable(trials_output,fullfile(output_dir,'evaluated_manifest.csv'));
writetable(predictions(string(predictions.method) == "POS",:), ...
    fullfile(output_dir,'pooled_pos_predictions.csv'));
report = struct();
report.d_vs_pos = paired_pos(predictions);
writetable(report.d_vs_pos.pairs,fullfile(output_dir,'d_vs_pos_pairs.csv'));
writetable(report.d_vs_pos.metrics,fullfile(output_dir,'d_vs_pos_metrics.csv'));

if split == "final"
    example = traces{1};
    save(fullfile(output_dir,'signal_traces.mat'),'traces');
    writetable(report.d_vs_pos.subject_metrics,fullfile(output_dir,'d_vs_pos_by_subject_distance.csv'));
    primary.predictions = predictions(string(predictions.method) ~= "POS",:);
    [seen, which] = ismember(primary.predictions(:,keys),trials(:,keys));
    assert(all(seen),'rppg:UnexpectedPrediction','Each prediction must match its manifest interval.');
    primary.predictions.trial = trials.trial(which);
    if isempty(example)
        report.primary = write_final_report(primary,output_dir);
    else
        report.primary = write_final_report(primary,output_dir,example);
    end
    reference = trials(:,[keys, {'gt_bpm'}]);
    [report.repeats,report.within_subject_repeats] = repeat_metrics(primary.predictions,reference,base);
    writetable(report.repeats,fullfile(output_dir,'metrics_by_repeat.csv'));
    writetable(report.within_subject_repeats,fullfile(output_dir,'within_subject_repeats.csv'));
    [report.distance_gates,report.distance_range] = distance_metrics(report.primary.metrics,freeze.field_gates,base);
    writetable(report.distance_gates,fullfile(output_dir,'distance_gates.csv'));
    writetable(report.distance_range,fullfile(output_dir,'distance_range.csv'));
else
    plan = selection_plan();
    raw.predictions = predictions;
    score = score_selection_stage(raw,"tracking",plan,RankCandidates=false);
    report.independent = independent_checks(score,freeze,plan);
    writetable(predictions(string(predictions.method) ~= "POS",:),fullfile(output_dir,'predictions.csv'));
    writetable(report.independent,fullfile(output_dir,'independent_gates.csv'));
    writetable(score.change_pairs,fullfile(output_dir,'change_pairs.csv'));
end
end

function assert_frozen_sources(root, commit, files)
paths = join("matlab/"+string(files)+".m"," ");
[status,~] = system(sprintf('git -C "%s" diff --quiet %s -- %s',root,commit,paths));
if status ~= 0
    error('rppg:UnpinnedSources', 'Algorithm and evaluation sources must match the frozen commit.');
end
end

function items = load_candidates(encoded, base)
if ~iscell(encoded)
    encoded = num2cell(encoded);
end
items = struct('name',{},'method',{},'overrides',{});
for index = 1:numel(encoded)
    item = encoded{index};
    items(index) = struct('name',string(item.name),'method',string(item.method),'overrides',item.overrides);
end
expected = ["A","B","C","D","POS"];
[seen,positions] = ismember(expected,string({items.method}));
if numel(items) ~= numel(expected) || ~all(seen) || numel(unique(string({items.name}))) ~= numel(items)
    error('rppg:InvalidFrozenCandidates','Lock exactly one named candidate for A, B, C, D and pooled POS.');
end
items = items(positions);
settings = repmat(base,numel(items),1);
settings(2).spatial_filter = 'median';
for index = 1:numel(items)
    names = fieldnames(items(index).overrides);
    for field = 1:numel(names)
        settings(index).(names{field}) = items(index).overrides.(names{field});
    end
end
shared = ["roi_tracker","ncc_min_corr","camshift_min_score","klt_min_points","klt_max_points", ...
    "klt_max_error_px","saturation_mode","bandpass_variant","bandpass_order","fft_chunk_s", ...
    "fft_window","fft_padding_factor","peak_method"];
for field = shared
    if ~all(arrayfun(@(s) isequaln(s.(field),settings(1).(field)),settings))
        error('rppg:ChangedCommonSetting','All methods need identical ROI and temporal settings.');
    end
end
if settings(4).pos_window_s ~= settings(5).pos_window_s
    error('rppg:InconsistentPosControl','D and pooled POS must share their POS window.');
end
end

function validate_cohort(trials, split, base)
subjects = unique(trials.subject_id);
if split == "final"
    mapping = trials(:,{'subject_id','distance_m','trial'});
    n_distances = numel(base.distances_m);
    if ~ismember('frame_pts_csv',trials.Properties.VariableNames) ...
            || height(trials) ~= 54 || numel(subjects) ~= 3 ...
            || ~all(ismember(trials.distance_m,base.distances_m)) ...
            || ~all(ismember(trials.trial,1:3)) || height(unique(mapping)) ~= n_distances*9 ...
            || numel(unique(trials.video_id)) ~= 54 || numel(unique(trials.video_file)) ~= 54 ...
            || any(trials.start_s ~= 0 | trials.end_s ~= 60)
        error('rppg:IncompleteFieldCohort','Expected 54 original videos with all subject, repeat and distance combinations.');
    end
else
    plan = selection_plan();
    [~,~,group] = unique(trials.subject_id);
    counts = accumarray(group,1);
    if numel(subjects) ~= 14 || any(counts ~= size(plan.windows_s,1)) ...
            || height(unique(trials(:,{'subject_id','video_id','video_file'}))) ~= 14 ...
            || numel(unique(trials.video_id)) ~= 14 || numel(unique(trials.video_file)) ~= 14 ...
            || ~all(ismember([trials.start_s trials.end_s],plan.windows_s,'rows'))
        error('rppg:IncompleteIndependentCohort','Expected 14 held-out UBFC videos and all registered interval keys.');
    end
end
end

function signature = input_fingerprint(trials)
files = unique(trials.video_file);
if ismember('roi_motion_file',trials.Properties.VariableNames)
    files = [files; unique(string(trials.roi_motion_file))];
end
if ismember('frame_pts_csv',trials.Properties.VariableNames)
    files = [files; unique(string(trials.frame_pts_csv))];
end
files = files(~ismissing(files) & strlength(files) > 0);
signature = cell(numel(files),1);
for index = 1:numel(files)
    match = dir(files(index));
    signature{index} = {files(index),[match.bytes],[match.datenum]};
end
end

function report = failed_roi_predictions(trials,candidates,keys,base)
n = numel(candidates);
predictions = trials(repelem((1:height(trials))',n),:);
predictions.method = repmat(string({candidates.method})',height(trials),1);
predictions.candidate = repmat(string({candidates.name})',height(trials),1);
predictions.predicted_bpm = NaN(height(predictions),1);
predictions.status = repmat("failed",height(predictions),1);
predictions.failure_reason = string(predictions.roi_status);
predictions.quality = NaN(height(predictions),1);
predictions.roi_coverage_pct = NaN(height(predictions),1);
fields = {'video_id','subject_id','split','start_s','end_s','method','candidate', ...
    'predicted_bpm','status','failure_reason','quality','roi_coverage_pct'};
if ismember('reference_status',trials.Properties.VariableNames)
    fields = [fields,{'reference_status'}];
end
if ismember('distance_m',trials.Properties.VariableNames)
    fields = [fields,{'distance_m'}];
end
report = evaluate_results(predictions(:,fields),trials(:,[keys, {'gt_bpm'}]),base);
end

function result = paired_pos(predictions)
keys = {'video_id','subject_id','start_s','end_s'};
left = sortrows(predictions(predictions.method == "D",:),keys);
right = sortrows(predictions(predictions.method == "POS",:),keys);
assert(isequal(left(:,keys), right(:,keys)), 'rppg:UnpairedPosTrials', 'D and POS must use the same trials.');
pairs = left(:,keys);
if ismember('distance_m',left.Properties.VariableNames)
    pairs.distance_m = left.distance_m;
end
pairs.has_reference = left.has_reference;
pairs.d_valid = left.valid_estimate;
pairs.pos_valid = right.valid_estimate;
pairs.paired = pairs.has_reference & pairs.d_valid & pairs.pos_valid;
pairs.d_error_bpm = left.error_bpm;
pairs.pos_error_bpm = right.error_bpm;
pairs.d_abs_error_minus_pos_bpm = NaN(height(pairs),1);
common = pairs.paired;
pairs.d_abs_error_minus_pos_bpm(common) = abs(left.error_bpm(common)) - abs(right.error_bpm(common));
metrics = table();
subject_metrics = table();
distances = NaN;
if ismember('distance_m',pairs.Properties.VariableNames)
    distances = [NaN; unique(pairs.distance_m)];
end
windows = unique(pairs(:,{'start_s','end_s'}));
for window = 1:height(windows)
    for distance = distances'
        rows = pairs.start_s == windows.start_s(window) & pairs.end_s == windows.end_s(window);
        if isfinite(distance)
            rows = rows & pairs.distance_m == distance;
        end
        row = pos_metrics(pairs,rows,windows(window,:),distance);
        metrics = [metrics; row]; %#ok<AGROW>
        if ismember('distance_m',pairs.Properties.VariableNames)
            for subject = unique(pairs.subject_id(rows))'
                row = pos_metrics(pairs,rows & pairs.subject_id == subject,windows(window,:),distance);
                row = addvars(row,subject,'Before','distance_m','NewVariableNames','subject_id');
                subject_metrics = [subject_metrics; row]; %#ok<AGROW>
            end
        end
    end
end
result = struct('pairs',pairs,'metrics',metrics,'subject_metrics',subject_metrics);
end

function row = pos_metrics(pairs,rows,window,distance)
shared = rows & pairs.paired;
row = table(window.start_s,window.end_s,distance,nnz(rows), ...
    nnz(rows & pairs.has_reference),nnz(rows & pairs.has_reference & pairs.d_valid), ...
    nnz(rows & pairs.has_reference & pairs.pos_valid),nnz(shared), ...
    mean(abs(pairs.d_error_bpm(shared))),mean(abs(pairs.pos_error_bpm(shared))), ...
    mean(pairs.d_abs_error_minus_pos_bpm(shared)), ...
    nnz(rows & pairs.d_valid),nnz(rows & pairs.pos_valid), ...
    nnz(rows & pairs.d_valid & ~pairs.pos_valid),nnz(rows & ~pairs.d_valid & pairs.pos_valid), ...
    nnz(rows & ~pairs.d_valid & ~pairs.pos_valid), ...
    'VariableNames',{'start_s','end_s','distance_m','n_total','n_reference','n_d_usable', ...
    'n_pos_usable','n_paired','d_mae_bpm','pos_mae_bpm','paired_delta_mae_bpm', ...
    'n_d_valid','n_pos_valid','n_d_only','n_pos_only','n_neither_valid'});
end

function [repeat, within] = repeat_metrics(predictions, reference, base)
repeat = table();
for pass = unique(predictions.trial)'
    evaluated = evaluate_results(predictions(predictions.trial == pass,:),reference,base);
    rows = addvars(evaluated.metrics,repmat(pass,height(evaluated.metrics),1), ...
        'Before','method','NewVariableNames','trial');
    repeat = [repeat; rows]; %#ok<AGROW>
end
keys = {'subject_id','distance_m','method','candidate'};
[within,~,group] = unique(predictions(:,keys));
within.n_total = accumarray(group,1);
within.n_paired = accumarray(group,predictions.valid_estimate & predictions.has_reference);
within.estimated_bpm_sd = NaN(height(within),1);
within.reference_bpm_sd = NaN(height(within),1);
within.error_bpm_sd = NaN(height(within),1);
for index = 1:height(within)
    paired = group == index & predictions.valid_estimate & predictions.has_reference;
    if nnz(paired) >= 2
        within.estimated_bpm_sd(index) = std(predictions.predicted_bpm(paired));
        within.reference_bpm_sd(index) = std(predictions.gt_bpm(paired));
        within.error_bpm_sd(index) = std(predictions.error_bpm(paired));
    end
end
end

function [checks, range] = distance_metrics(metrics,gate,base)
checks = sortrows(metrics(isfinite(metrics.distance_m),:),{'method','distance_m'});
checks.complete_trials = checks.n_total == gate.expected_trials;
checks.valid_pass = checks.n_valid >= gate.min_valid;
checks.paired_pass = checks.n_paired >= gate.min_paired;
checks.mae_pass = checks.MAE <= gate.max_mae_bpm;
checks.within_10_pass = checks.within_10_pct >= gate.min_within_10_pct;
checks.detection_pass = checks.complete_trials & checks.valid_pass;
checks.absolute_pass = checks.detection_pass & checks.paired_pass & checks.mae_pass & checks.within_10_pass;
checks.trend_status = repmat("not_assessed_on_stable_field_trials",height(checks),1);
range = unique(checks(:,{'method','candidate'}));
range.max_contiguous_absolute_m = NaN(height(range),1);
range.max_contiguous_detection_m = NaN(height(range),1);
range.isolated_absolute_passes_m = strings(height(range),1);
range.isolated_detection_passes_m = strings(height(range),1);
for index = 1:height(range)
    chosen = checks(checks.method == range.method(index),:);
    assert(isequal(chosen.distance_m,base.distances_m(:)), 'rppg:MissingDistance', 'All configured distances must be represented.');
    [range.max_contiguous_absolute_m(index),range.isolated_absolute_passes_m(index)] = ...
        contiguous_range(chosen.distance_m,chosen.absolute_pass);
    [range.max_contiguous_detection_m(index),range.isolated_detection_passes_m(index)] = ...
        contiguous_range(chosen.distance_m,chosen.detection_pass);
end
range.trend_status = repmat("not_assessed_on_stable_field_trials",height(range),1);
end

function [max_contiguous, isolated] = contiguous_range(distances, passes)
adjacent = cumprod(passes) == 1;
max_contiguous = NaN;
if any(adjacent)
    max_contiguous = max(distances(adjacent));
end
isolated = "";
isolated_values = distances(passes & ~adjacent);
if ~isempty(isolated_values)
    isolated = join(string(isolated_values), ";");
end
end

function checks = independent_checks(scored, freeze, plan)
checks = scored.metrics;
checks.n_reference_subjects = repmat(scored.n_reference_subjects,height(checks),1);
checks.n_reference_trend_pairs = repmat(scored.n_reference_trend_pairs,height(checks),1);
checks.reference_cohort_pass = repmat(scored.n_reference_subjects >= freeze.independent_min_reference_subjects ...
    & scored.n_reference_trend_pairs >= freeze.independent_min_reference_trend_pairs,height(checks),1);
checks.paired_pass = checks.n_paired >= freeze.independent_min_paired;
checks.mae_pass = checks.MAE <= plan.gate(1);
checks.error_sd_pass = checks.within_trial_error_sd_bpm <= plan.gate(2);
checks.delta_mae_pass = checks.delta_mae_bpm <= plan.gate(3);
checks.valid_rate_pass = checks.valid_rate_pct >= plan.gate(4);
checks.within_10_pass = checks.within_10_pct >= plan.gate(5);
checks.trend_coverage_pass = checks.trend_pair_rate_pct >= plan.min_paired_trend_rate_pct;
checks.passed = checks.reference_cohort_pass & checks.paired_pass & checks.mae_pass ...
    & checks.error_sd_pass & checks.delta_mae_pass & checks.valid_rate_pass ...
    & checks.within_10_pass & checks.trend_coverage_pass;
end

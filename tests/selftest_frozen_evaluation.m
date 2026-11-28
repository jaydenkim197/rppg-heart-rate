function selftest_frozen_evaluation(output_root, ffmpeg_path)
%SELFTEST_FROZEN_EVALUATION Exercise freeze pinning and checkpoint coverage synthetically.
if nargin < 1
    settings = config();
    output_root = string(tempname(settings.result_dir));
end
mkdir(output_root);
settings = config();
[status, revision] = system(sprintf('git -C "%s" rev-parse HEAD',settings.root_dir));
assert(status == 0, 'A committed worktree is required for this freeze self-test.');
candidates = struct('name', {'a','b','c','d','pooled_pos'}, ...
    'method', {'A','B','C','D','POS'},'overrides', {struct()});
freeze = struct('revision',"synthetic-fixture",'code_commit',strtrim(revision), ...
    'candidates',candidates, ...
    'field_gates',struct('expected_trials',9,'min_valid',8,'min_paired',8, ...
    'max_mae_bpm',15,'min_within_10_pct',50), ...
    'independent_min_reference_subjects',9,'independent_min_reference_trend_pairs',7, ...
    'independent_min_paired',8, ...
    'roi_seed',struct('mode',"registered"));
freeze_path = fullfile(output_root,'synthetic_freeze.json');
writelines(jsonencode(freeze,PrettyPrint=true),freeze_path);
video = fullfile(output_root,'fixture.avi');
writer = VideoWriter(video,'Uncompressed AVI');
writer.FrameRate = 15;
open(writer);
[x,y] = meshgrid(1:48,1:40);
for index = 1:915
    stamp = (index-1)/writer.FrameRate;
    pulse = sin(2*pi*1.25*stamp);
    frame = uint8(cat(3,110+mod(x,5)+pulse,130+mod(y,4)+8*pulse, ...
        120+mod(x+y,6)+2*pulse));
    writeVideo(writer,frame);
end
close(writer);
boxes = [8 6 12 8; 8 21 10 8; 26 21 10 8];
number = (1:54)';
manifest = table("T"+number,"S"+repelem(repmat((1:3)',3,1),6), ...
    fullfile(output_root,"missing_"+number+".avi"), ...
    repmat(settings.distances_m(:),9,1),repelem((1:3)',18),zeros(54,1), ...
    repmat(60,54,1),NaN(54,1), ...
    'VariableNames',{'video_id','subject_id','video_file','distance_m','trial','start_s','end_s','gt_bpm'});
manifest.video_file(1) = "fixture.avi";
manifest.gt_bpm(1) = 75;
manifest.frame_pts_csv = repmat("synthetic_frame_pts.csv",54,1);
frame_index = (1:915)';
pts_s = (frame_index-1)/writer.FrameRate;
writetable(table(frame_index,pts_s),fullfile(output_root,'synthetic_frame_pts.csv'));
writetable(manifest,fullfile(output_root,'synthetic_manifest.csv'));
manual = table("T1",string(jsonencode(boxes)),'VariableNames',{'video_id','roi_boxes_json'});
writetable(manual,fullfile(output_root,'synthetic_rois.csv'));
trials = prepare_frozen_trials(fullfile(output_root,'synthetic_manifest.csv'),"final", ...
    freeze_path,RoiCsv=fullfile(output_root,'synthetic_rois.csv'));
assert(trials.video_file(1) == video && nnz(trials.roi_status == "ok") == 1);

original = run_benchmark(trials(1,:),"final",candidates);
shared = run_benchmark(trials(1,:),"final",candidates,ShareSpatialExtraction=true,TraceFirstA=true);
assert(isequaln(original.predictions,shared.predictions));
assert(~isempty(shared.trace.rgb_data.raw_rgb) && ~isempty(shared.trace.estimate.power));
broken = candidates;
broken(2).overrides.spatial_filter = 'invalid_synthetic_filter';
result = run_benchmark(trials(1,:),"final",broken,ShareSpatialExtraction=true);
assert(result.predictions.valid_estimate(result.predictions.method == "A"));
assert(~result.predictions.valid_estimate(result.predictions.method == "B"));

destination = fullfile(output_root,'synthetic_report');
worker = run_frozen_evaluation(trials,freeze_path,destination,Worker=1,Workers=2);
assert(isequal(worker.completed_indices,1:2:54));
assert(length(dir(fullfile(destination,'checkpoints','*.mat'))) == 27);
assert(~isfile(fullfile(destination,'final_predictions.csv')));
try
    run_frozen_evaluation(trials,freeze_path,destination,AggregateOnly=true);
    error('rppg:ExpectedMissingCheckpoint','Merge-only invocation filled an unfinished shard.');
catch missing
    assert(strcmp(missing.identifier,'rppg:MissingFrozenCheckpoint'));
end
worker = run_frozen_evaluation(trials,freeze_path,destination,Worker=2,Workers=2);
assert(isequal(worker.completed_indices,2:2:54));
result = run_frozen_evaluation(trials,freeze_path,destination,AggregateOnly=true);
assert(sum(result.primary.metrics.n_total(isnan(result.primary.metrics.distance_m))) == 216);
assert(height(readtable(fullfile(destination,'pooled_pos_predictions.csv'))) == 54);
assert(height(result.d_vs_pos.pairs) == 54 && sum(result.d_vs_pos.pairs.paired) == 1);
assert(height(result.distance_gates) == 24 && ~any(result.distance_gates.absolute_pass));
assert(height(result.within_subject_repeats) == 72 && height(result.repeats) == 84);
assert(length(dir(fullfile(destination,'checkpoints','*.mat'))) == 54);
assert(isfile(fullfile(destination,'example_signal.png')));

previous = dir(fullfile(destination,'checkpoints','*.mat'));
again = run_frozen_evaluation(trials,freeze_path,destination);
assert(isequaln(result.distance_gates,again.distance_gates));
assert(isequal([previous.datenum],[dir(fullfile(destination,'checkpoints','*.mat')).datenum]));
fprintf('PASS: frozen manifest, spatial sharing equivalence, B fallback, 216+54 rows, reports and resume.\n');

trials.sha256 = repmat(string(repmat('a',1,64)),height(trials),1);
video_only = trials;
video_only.gt_bpm(:) = NaN;
blind_destination = fullfile(output_root,'synthetic_blind_run');
run_frozen_evaluation(video_only,freeze_path,blind_destination,Worker=1,Workers=2);
run_frozen_evaluation(video_only,freeze_path,blind_destination,Worker=2,Workers=2);
blind = run_frozen_evaluation(video_only,freeze_path,blind_destination,AggregateOnly=true,ExportBlindObservations=true);
assert(blind.attempts == 270 && ~isfile(fullfile(blind_destination,'final_predictions.csv')));
joined = run_frozen_evaluation(trials,freeze_path,fullfile(output_root,'synthetic_joined'), ...
    AggregateOnly=true,BlindObservationsPath=blind.observation_file);
assert(isequaln(result.distance_gates,joined.distance_gates) ...
    && isequaln(result.d_vs_pos.metrics,joined.d_vs_pos.metrics) ...
    && height(joined.d_vs_pos.subject_metrics) == 21);
trials.sha256(1) = string(repmat('b',1,64));
try
    run_frozen_evaluation(trials,freeze_path,fullfile(output_root,'synthetic_wrong_identity'), ...
        AggregateOnly=true,BlindObservationsPath=blind.observation_file);
    error('rppg:AcceptedWrongBlindIdentity','The blind join accepted an incorrect original digest.');
catch failure
    assert(strcmp(failure.identifier,'rppg:BlindObservationMismatch'));
end
fprintf('PASS: blind video processing and local reference join reproduce the direct report.\n');

if nargin >= 2
    stream = System.IO.File.OpenRead(char(ffmpeg_path));
    close_stream = onCleanup(@() stream.Dispose()); %#ok<NASGU>
    hasher = System.Security.Cryptography.SHA256.Create();
    close_hasher = onCleanup(@() hasher.Dispose()); %#ok<NASGU>
    digest = lower(reshape(dec2hex(uint8(hasher.ComputeHash(stream)),2)',1,[]));
    original_decoder = getenv('RPPG_FIELD_FFMPEG');
    restore_decoder = onCleanup(@() setenv('RPPG_FIELD_FFMPEG',original_decoder)); %#ok<NASGU>
    setenv('RPPG_FIELD_FFMPEG',ffmpeg_path);
    fixture_pin = freeze;
    fixture_pin.field_decoder = struct('name',"ffmpeg_native_pts_rgb24",'acceleration',"none",'sha256',digest);
    fixture_pin_path = fullfile(output_root,'synthetic_pts_freeze.json');
    writelines(jsonencode(fixture_pin),fixture_pin_path);
    trials.display_width = repmat(48,height(trials),1);
    trials.display_height = repmat(40,height(trials),1);
    field_mode = fullfile(output_root,'synthetic_pts_worker');
    run_frozen_evaluation(trials,fixture_pin_path,field_mode,Worker=1,Workers=54);
    published = load(fullfile(field_mode,'checkpoints','001.mat'),'part');
    audit = published.part.frame_check;
    assert(audit.n_frames == 900 && audit.excluded_boundary_s == 60 ...
        && audit.max_presentation_delta_s <= 1e-6 && audit.verification_route == "analysis_decode");
    fprintf('PASS: pinned field decoder, native analysis timestamps and the excluded boundary in a frozen checkpoint.\n');
end

independent_root = fullfile(output_root,'synthetic-ubfc');
mkdir(independent_root);
number = (1:14)';
seed = table("held"+number,"subject"+number,"fixture_"+number+".avi", ...
    'VariableNames',{'video_id','subject_id','video_file'});
independent_manifest = fullfile(independent_root,'synthetic_independent.csv');
writetable(seed,independent_manifest);
independent = prepare_frozen_trials(independent_manifest,"independent",freeze_path, ...
    ReferenceRoot=independent_root,RoiCsv=fullfile(output_root,'synthetic_rois.csv'));
independent_output = fullfile(output_root,'synthetic_independent_report');
heldout = run_frozen_evaluation(independent,freeze_path,independent_output);
assert(height(heldout.independent) == 5 && ~any(heldout.independent.passed));
assert(height(heldout.d_vs_pos.pairs) == 42 && ~any(heldout.d_vs_pos.pairs.paired));
assert(height(readtable(fullfile(independent_output,'predictions.csv'))) == 168);
fprintf('PASS: independent metrics bypass ranking, retain failure rows and report per-method gates.\n');
end

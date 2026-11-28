function run_frozen_cohort(action, split, freeze_path, run_root, options)
%RUN_FROZEN_COHORT Prepare, execute or merge one pinned cohort on the selected host.
arguments
    action (1,1) string {mustBeMember(action,["prepare","worker","aggregate","join"])}
    split (1,1) string {mustBeMember(split,["final","independent"])}
    freeze_path (1,1) string
    run_root (1,1) string
    options.Worker (1,1) double {mustBePositive,mustBeInteger} = 1
    options.Workers (1,1) double {mustBePositive,mustBeInteger} = 1
    options.ObservationPath (1,1) string = ""
end
settings = config();
freeze_text = fileread(freeze_path);
freeze = jsondecode(freeze_text);
assert(~isempty(regexp(freeze.code_commit,'^[0-9a-f]{40}$','once')), ...
    'rppg:InvalidFreeze','Use a committed evaluation freeze.');
[code_status,~] = system(sprintf('git -C "%s" diff --quiet %s -- matlab tools/run_frozen_cohort.m', ...
    settings.root_dir,freeze.code_commit));
assert(code_status == 0,'rppg:UnpinnedSources','The worktree does not match the evaluation code commit.');
if action ~= "join" && isfield(freeze,'estimation_matlab_version')
    assert(strcmp(version,freeze.estimation_matlab_version),'rppg:UnexpectedFrozenRuntime', ...
        'Worker MATLAB version does not match the calibration and freeze.');
end

manifest = fullfile(run_root,'trials.csv');
metadata = fullfile(run_root,'media.csv');
video_root = fullfile(run_root,'videos');
output = fullfile(run_root,'output');
snapshot = fullfile(run_root,'prepared.mat');
if action == "join"
    assert(split == "final" && isfile(options.ObservationPath), ...
        'rppg:MissingBlindObservation','Provide the verified final video-only observation package.');
    trials = readtable(manifest,TextType="string");
    auxiliary = readtable(metadata,TextType="string");
    [has_metadata,source] = ismember(trials.video_id,auxiliary.video_id);
    assert(all(has_metadata) && numel(unique(auxiliary.video_id)) == height(auxiliary), ...
        'rppg:InvalidFieldMetadata','Every local reference row must match one original.');
    trials.split = repmat("final",height(trials),1);
    trials.frame_pts_csv = auxiliary.frame_pts_csv(source);
    trials.sha256 = auxiliary.sha256(source);
    trials.display_width = auxiliary.display_width(source);
    trials.display_height = auxiliary.display_height(source);
    run_frozen_evaluation(trials,freeze_path,output,AggregateOnly=true, ...
        BlindObservationsPath=options.ObservationPath);
    writelines(string(version),fullfile(output,'local_report_matlab_version.txt'));
    return
end

manifest_text = fileread(manifest);
metadata_text = "";
if split == "final"
    metadata_text = fileread(metadata);
end
record = {freeze_text,manifest_text,metadata_text,version};
if action == "prepare" && ~isfile(snapshot)
    manifest_rows = readtable(manifest,TextType="string");
    if split == "independent"
        partition = readtable(fullfile(run_root,'registered_splits.csv'),TextType="string");
        assert(isequal(sort(manifest_rows.video_id),sort(partition.subjects(partition.split=="independent"))) ...
            && all(manifest_rows.subject_id=="UBFC-"+manifest_rows.video_id) ...
            && all(manifest_rows.video_file==manifest_rows.video_id+"/vid.avi") ...
            && all(isfile(fullfile(video_root,manifest_rows.video_file))) ...
            && all(isfile(fullfile(video_root,manifest_rows.video_id,"ground_truth.txt"))), ...
            'rppg:UnregisteredIndependentInputs','Use all registered independent inputs and their contact PPG data.');
        trials = prepare_frozen_trials(manifest,"independent",freeze_path, ...
            VideoRoot=video_root,ReferenceRoot=video_root);
    else
        assert(height(manifest_rows) == 54 && all(isnan(manifest_rows.gt_bpm)) ...
            && all(isfile(fullfile(video_root,manifest_rows.video_file))), ...
            'rppg:IncompleteBlindFieldInput','Prepare all 54 video inputs and omit Apple Watch records.');
        trials = prepare_frozen_trials(manifest,"final",freeze_path,VideoRoot=video_root,MetadataCsv=metadata);
        assert(all(isfile(trials.frame_pts_csv)), 'rppg:MissingFrozenPts','Provide one original PTS sidecar per video.');
        assert(~any(startsWith(trials.roi_status,"rppg:DecodedPts") | ...
            startsWith(trials.roi_status,"MATLAB:")), ...
            'rppg:FinalDecoderPreflightFailed','A field video failed decoder initialization on the first displayed frame.');
    end
    temporary = string(tempname(run_root))+".mat";
    save(temporary,'trials','record');
    movefile(temporary,snapshot);
end
prepared = load(snapshot,'trials','record');
assert(isequal(prepared.record,record),'rppg:PreparedFreezeMismatch','Prepared trials and this run pin differ.');
trials = prepared.trials;
switch action
    case "prepare"
        fprintf('PREPARED %s %d video(s), %d window(s), %d initialized ROI row(s).\n', ...
            split,numel(unique(trials.video_id)),height(trials),nnz(trials.roi_status=="ok"));
    case "worker"
        run_frozen_evaluation(trials,freeze_path,output,Worker=options.Worker,Workers=options.Workers);
    case "aggregate"
        result = run_frozen_evaluation(trials,freeze_path,output,AggregateOnly=true, ...
            ExportBlindObservations=split=="final");
        if split == "independent"
            disp(result.independent(:,["method","n_paired","MAE","valid_rate_pct","passed"]));
        else
            assert(result.attempts == 270);
        end
end
end

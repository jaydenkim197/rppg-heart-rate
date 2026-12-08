function report = evaluate_roi_geometry(video_file, boxes, face_box, interval, output_dir, options)
%EVALUATE_ROI_GEOMETRY Compare additive ROI candidates with frozen Method D.
% boxes: three one-based integer [x y width height] skin rectangles.
% face_box: initial target's enclosing face box, in decoded coordinates.
% interval and Windows: half-open seconds on the decoded input timebase.
% NativeVideo optionally supplies decoder, pts_s including the excluded end
% frame, and display_size, as in the frozen evaluator. It starts at 0.
% Detector optionally supplies @(gray, time_s) returning M-by-4 detections.
% Experiment outputs can contain subject-specific data. Use a private path.
arguments
    video_file (1,1) string
    boxes (3,4) double
    face_box (1,4) double
    interval (1,2) double
    output_dir (1,1) string = ""
    options.Windows (:,2) double = zeros(0,2)
    options.NativeVideo (1,1) struct = struct()
    options.Detector = []
end
validateattributes(interval,{'double'},{'real','finite','nonnegative','increasing'});
windows = options.Windows;
if isempty(windows), windows = interval; end
assert(all(isfinite(windows),'all') && all(windows(:,1) < windows(:,2)) && ...
    all(windows(:,1) >= interval(1) & windows(:,2) <= interval(2)), ...
    'rppg:GeometryWindows','Windows must be positive-length subintervals of the input.');
validateattributes(boxes,{'double'},{'integer','positive','finite'});
validateattributes(face_box,{'double'},{'real','finite','positive'});
assert(~any(triu(rectint(boxes,boxes),1),'all'), ...
    'rppg:GeometryOverlappingROI','The three anchor rectangles must not overlap.');
if ~isempty(options.Detector)
    assert(isa(options.Detector,'function_handle'),'rppg:GeometryDetector','Expected a detector function handle.');
end

settings = frozen_d();
settings.roi_boxes_px = boxes;
settings.analysis_interval_s = interval;
use_native = ~isempty(fieldnames(options.NativeVideo));
if use_native
    settings.field_video = options.NativeVideo;
    source = settings.field_video;
    assert(interval(1) == 0 && source.pts_s(end) >= interval(2) && ...
        all(source.pts_s(1:end-1) < interval(2)), ...
        'rppg:GeometryNativeInterval','Native comparison starts at zero and includes one excluded frame.');
    reader = FieldPtsReader(video_file,source.decoder,source.pts_s,source.display_size);
    cleanup_reader = onCleanup(@() delete(reader));
else
    reader = VideoReader(video_file);
    assert(interval(2) <= reader.Duration + 1e-6,'rppg:GeometryInterval','Interval must be inside the video.');
    reader.CurrentTime = interval(1);
end
assert(hasFrame(reader) && reader.CurrentTime < interval(2),'rppg:GeometryFrames','No frames in the interval.');

detector = options.Detector;
if isempty(detector)
    cascade = vision.CascadeObjectDetector();
    detector = @(gray,~) cascade(gray);
end
rng_state = rng;
cleanup_rng = onCleanup(@() rng(rng_state));
limits = struct('min_inlier_fraction',0.40,'min_feature_spread',0.35, ...
    'anchor_scale_range',[0.65,1.55],'max_anchor_roll_deg',35, ...
    'min_roi_correlation',0.35,'min_face_correlation',0.60, ...
    'min_visible_fraction',0.80,'max_reentry_center_diagonals',1.0, ...
    'reentry_scale_ratio_range',[0.65,1.55], ...
    'max_reentry_aspect_ratio_change',1.3);

names = ["v1_klt_ncc"; "similarity"; "similarity_guarded"; "similarity_guarded_cascade"];
tracks = cell(numel(names),1);
capacity = max(1,ceil(diff(interval)*reader.FrameRate));
for k = 2:numel(names)
    tracks{k} = allocate_track(capacity,interval);
end

n = 0;
while hasFrame(reader) && reader.CurrentTime < interval(2)
    stamp = reader.CurrentTime;
    frame = readFrame(reader);
    assert(stamp >= interval(1) && (n == 0 || stamp > tracks{2}.time_s(n)), ...
        'rppg:GeometryFrameOrder','Decoded times must increase inside the analysis interval.');
    gray = rgb2gray(frame);
    n = n + 1;
    if n == 1
        template = initialize_geometry(gray,boxes,face_box);
        unguarded = start_tracker(gray,template,settings);
        reacquiring = start_tracker(gray,template,settings);
        plain = template;
        guarded = template;
        last_face = enclosing_box(template.face);
        plain_quality = 1;
        tracked_quality = 1;
        plain_reason = "tracked";
        tracked_reason = "tracked";
        recovered = false;
        tracked_mask = true(1,3);
    else
        [unguarded,plain,plain_quality,plain_reason] = locate(unguarded,gray,settings,limits,n);
        [reacquiring,guarded,tracked_quality,tracked_reason] = locate(reacquiring,gray,settings,limits,n);
        tracked_mask = roi_appearance(gray,guarded,template,limits);
        recovered = false;
        if ~any(tracked_mask)
            [proposal,redetect_reason] = redetect(gray,stamp,detector,template,face_box,last_face,limits);
            if ~isempty(proposal)
                new_tracker = start_tracker(gray,proposal,settings);
                if ~isempty(new_tracker.object)
                    reacquiring = new_tracker;
                    guarded = proposal;
                    tracked_mask = roi_appearance(gray,guarded,template,limits);
                    tracked_quality = NaN;
                    recovered = any(tracked_mask);
                    tracked_reason = "reacquired";
                else
                    tracked_reason = "redetection_feature_failure";
                end
            else
                tracked_reason = redetect_reason;
            end
        end
    end
    plain_mask = repmat(~isempty(plain),1,3);
    appearance_mask = roi_appearance(gray,plain,template,limits);
    appearance_reason = plain_reason;
    if plain_reason == "tracked" && ~any(appearance_mask)
        appearance_reason = "roi_appearance_rejected";
    end
    if any(tracked_mask)
        last_face = enclosing_box(guarded.face);
    end
    tracks{2} = record(tracks{2},n,stamp,frame,plain,plain_mask,plain_quality, ...
        plain_reason,false,limits,n==1);
    tracks{3} = record(tracks{3},n,stamp,frame,plain,appearance_mask,plain_quality, ...
        appearance_reason,false,limits,n==1);
    tracks{4} = record(tracks{4},n,stamp,frame,guarded,tracked_mask,tracked_quality, ...
        tracked_reason,recovered,limits,n==1);
end
assert(n > 0,'rppg:GeometryFrames','No frames in the interval.');
if use_native
    assert(n == numel(source.pts_s)-1,'rppg:DecodedPtsMismatch','Unexpected frame count.');
    readFrame(reader);
    report.pts_verification_s = reader.finish();
end
for k = 2:numel(names)
    tracks{k} = rows_of(tracks{k},1:n);
end

% Use the original extractor as the comparison, retaining any failure.
baseline_failure = "";
try
    baseline = extract_rgb(video_file,settings);
    assert(isequal(baseline.time_s,tracks{2}.time_s), ...
        'rppg:GeometryMismatchedFrames','Control and candidate did not read identical times.');
    tracks{1} = baseline;
    tracks{1}.reason = repmat("tracked",n,1);
    tracks{1}.reason(~baseline.valid) = "unobserved";
    tracks{1}.reason(baseline.reacquired) = "reacquired";
catch issue
    baseline_failure = string(issue.identifier);
    if strlength(baseline_failure) == 0, baseline_failure = "baseline_error"; end
    tracks{1} = allocate_track(n,interval);
    tracks{1}.time_s = tracks{2}.time_s;
    tracks{1}.reason(:) = baseline_failure;
end

report.variants = names;
report.limits = limits;
report.tracks = tracks;
report.frames = table();
report.windows = table();
for k = 1:numel(names)
    trace = tracks{k};
    counts = trace.pixel_counts;
    frame_rows = table(repmat(names(k),n,1),(1:n)',trace.time_s,trace.reason, ...
        trace.tracking_confidence,trace.reacquired,trace.valid,all(trace.roi_valid,2), ...
        counts(:,1),counts(:,2),counts(:,3),'VariableNames', ...
        {'variant','frame','time_s','reason','inlier_fraction','reacquired','any_roi_valid', ...
        'all_rois_valid','forehead_pixels','left_cheek_pixels','right_cheek_pixels'});
    report.frames = [report.frames;frame_rows];
    for j = 1:size(windows,1)
        present = trace.time_s >= windows(j,1) & trace.time_s < windows(j,2);
        coverage = nnz(trace.valid & present)/nnz(present);
        status = "failed";
        reason = "empty_window";
        bpm = NaN;
        sqi = NaN;
        regions = 0;
        region_bpm = NaN(1,3);
        region_quality = NaN(1,3);
        if k == 1 && strlength(baseline_failure) > 0
            reason = baseline_failure;
        elseif any(present)
            method = estimate_hr(apply_method(rows_of(trace,present),'D',settings),settings);
            status = string(method.status);
            reason = string(method.failure_reason);
            bpm = method.predicted_bpm;
            sqi = method.quality;
            regions = numel(method.usable_regions);
            region_bpm = method.region_bpm;
            region_quality = method.region_quality;
        end
        result = table(names(k),windows(j,1),windows(j,2),nnz(present),coverage,status,reason,bpm,sqi,regions, ...
            region_bpm(1),region_bpm(2),region_bpm(3),region_quality(1),region_quality(2),region_quality(3), ...
            'VariableNames',{'variant','start_s','end_s','n_frames','roi_coverage','status', ...
            'failure_reason','bpm','sqi','usable_regions','forehead_bpm','left_cheek_bpm', ...
            'right_cheek_bpm','forehead_sqi','left_cheek_sqi','right_cheek_sqi'});
        report.windows = [report.windows;result];
    end
end
if strlength(output_dir) > 0
    if ~isfolder(output_dir), mkdir(output_dir); end
    writetable(report.frames,fullfile(output_dir,'roi_frames.csv'));
    writetable(report.windows,fullfile(output_dir,'roi_windows.csv'));
end
end

function settings = frozen_d()
settings = config();
freeze = jsondecode(fileread(fullfile(settings.root_dir,'configs','frozen-evaluation-v1.json')));
candidate = freeze.candidates(strcmp({freeze.candidates.method},'D'));
fields = fieldnames(candidate.overrides);
for k = 1:numel(fields)
    settings.(fields{k}) = candidate.overrides.(fields{k});
end
assert(settings.saturation_mode == "raw" && settings.spatial_filter == "none", ...
    'rppg:GeometryFrozenSignal','This comparison requires the original raw RGB Method D.');
end

function geometry = initialize_geometry(gray,boxes,face_box)
boundary = [0.5,0.5,size(gray,2)+0.5,size(gray,1)+0.5];
assert(all(boxes(:,1:2) >= face_box(1:2),'all') && ...
    all(boxes(:,1:2)+boxes(:,3:4) <= face_box(1:2)+face_box(3:4),'all') && ...
    all(face_box(1:2)-0.5 >= boundary(1:2)) && ...
    all(face_box(1:2)+face_box(3:4)-0.5 <= boundary(3:4)), ...
    'rppg:GeometryFaceBox','The face and all three enclosed ROIs must be inside the image.');
regions = [boxes;face_box];
geometry.roi = zeros(4,2,3);
geometry.samples = zeros(64,2,4);
geometry.signatures = zeros(64,4);
for k = 1:4
    rect = regions(k,:);
    [x,y] = meshgrid(rect(1)+linspace(0.12,0.88,8)*(rect(3)-1), ...
        rect(2)+linspace(0.12,0.88,8)*(rect(4)-1));
    geometry.samples(:,:,k) = [x(:),y(:)];
    geometry.signatures(:,k) = sample_gray(gray,geometry.samples(:,:,k));
    if k <= 3, geometry.roi(:,:,k) = corners(rect); end
end
geometry.face = corners(face_box);
end

function p = corners(rect)
xy = rect(1:2)-0.5;
right_bottom = xy + rect(3:4);
p = [xy;right_bottom(1),xy(2);right_bottom;xy(1),right_bottom(2)];
end

function box = enclosing_box(poly)
lower = min(poly,[],1);
box = [lower+0.5,max(poly,[],1)-lower];
end

function state = start_tracker(gray, geometry, settings)
vertices = reshape(permute(geometry.roi,[1,3,2]),[],2);
lo = max([1,1],ceil(min(vertices,[],1)));
hi = min([size(gray,2),size(gray,1)],floor(max(vertices,[],1)));
state = struct('object',[],'geometry',geometry,'origin',[],'active',[]);
if any(hi-lo+1 < 3), return; end
points = detectMinEigenFeatures(gray,'ROI',[lo,hi-lo+1]);
if points.Count < settings.klt_min_points, return; end
points = selectStrongest(points,settings.klt_max_points);
state.origin = points.Location;
state.active = true(points.Count,1);
state.object = vision.PointTracker('MaxBidirectionalError',settings.klt_max_error_px);
initialize(state.object,state.origin,gray);
end

function [state, geometry, quality, reason] = locate(state, gray, settings, limits, index)
geometry = [];
quality = 0;
reason = "feature_loss";
if isempty(state.object) || nnz(state.active) < settings.klt_min_points, return; end
[points,found] = state.object(gray);
state.active = state.active & found & all(isfinite(points),2);
if nnz(state.active) < settings.klt_min_points, return; end
origin = state.origin(state.active,:);
current = points(state.active,:);
rng(20261208+index,'twister'); % Same MSAC stream for identical frame correspondences.
[tform,inliers,status] = estgeotform2d(origin,current,"similarity",MaxDistance=settings.klt_max_error_px);
reason = "low_transform_confidence";
if status ~= 0, return; end
quality = nnz(inliers)/size(state.origin,1);
span = max(state.origin,[],1)-min(state.origin,[],1);
kept = origin(inliers,:);
spread = (max(kept,[],1)-min(kept,[],1))./max(span,1);
if nnz(inliers) < settings.klt_min_points || quality < limits.min_inlier_fraction || ...
        any(spread < limits.min_feature_spread)
    return
end
if tform.Scale < limits.anchor_scale_range(1) || tform.Scale > limits.anchor_scale_range(2) || ...
        abs(tform.RotationAngle) > limits.max_anchor_roll_deg
    reason = "implausible_pose";
    return
end
geometry = map_geometry(state.geometry,tform);
reason = "tracked";
end

function out = map_geometry(geometry,tform)
out = geometry;
for k = 1:4
    out.samples(:,:,k) = transformPointsForward(tform,geometry.samples(:,:,k));
    if k <= 3, out.roi(:,:,k) = transformPointsForward(tform,geometry.roi(:,:,k)); end
end
out.face = transformPointsForward(tform,geometry.face);
end

function accepted = roi_appearance(gray,geometry,reference,limits)
accepted = false(1,3);
if isempty(geometry), return; end
for k = 1:3
    accepted(k) = appearance(gray,geometry.samples(:,:,k),reference.signatures(:,k)) >= ...
        limits.min_roi_correlation;
end
end

function score = appearance(gray,points,reference)
sample = sample_gray(gray,points);
eligible = isfinite(sample) & isfinite(reference);
score = -Inf;
if nnz(eligible) < 0.80*numel(reference), return; end
a = sample(eligible)-mean(sample(eligible));
b = reference(eligible)-mean(reference(eligible));
denominator = norm(a)*norm(b);
if denominator > eps, score = dot(a,b)/denominator; end
end

function sample = sample_gray(gray,points)
% Crop before interpolation. The appearance check never resamples measured RGB.
lo = max([1,1],floor(min(points,[],1)));
hi = min([size(gray,2),size(gray,1)],ceil(max(points,[],1)));
sample = NaN(size(points,1),1);
if any(hi <= lo), return; end
patch = double(gray(lo(2):hi(2),lo(1):hi(1)));
sample = interp2(patch,points(:,1)-lo(1)+1,points(:,2)-lo(2)+1);
end

function [geometry,reason] = redetect(gray,stamp,detector,template,initial,last,limits)
boxes = double(detector(gray,stamp));
geometry = [];
reason = "no_redetection";
if isempty(boxes), return; end
assert(size(boxes,2) == 4,'rppg:GeometryDetections','Detector must return M-by-4 boxes.');
last_center = last(1:2)+(last(3:4)-1)/2;
center0 = initial(1:2)+(initial(3:4)-1)/2;
count = 0;
reason = "redetection_identity_unverified";
for k = 1:size(boxes,1)
    box = boxes(k,:);
    if any(~isfinite(box) | box <= 0), continue; end
    scale = sqrt(prod(box(3:4)./initial(3:4)));
    size_ratio = sqrt(prod(box(3:4)./last(3:4)));
    aspect_ratio = (box(3)/box(4))/(initial(3)/initial(4));
    center = box(1:2)+(box(3:4)-1)/2;
    if norm(center-last_center) > limits.max_reentry_center_diagonals*norm(last(3:4)) || ...
            size_ratio < limits.reentry_scale_ratio_range(1) || size_ratio > limits.reentry_scale_ratio_range(2) || ...
            max(aspect_ratio,1/aspect_ratio) > limits.max_reentry_aspect_ratio_change
        continue
    end
    proposal = map_geometry(template,simtform2d(scale,0,center-scale*center0));
    score = appearance(gray,proposal.samples(:,:,4),template.signatures(:,4));
    if score >= limits.min_face_correlation && any(roi_appearance(gray,proposal,template,limits))
        count = count+1;
        geometry = proposal;
    end
end
if count > 1
    geometry = [];
    reason = "redetection_ambiguous";
elseif count == 1
    reason = "reacquired";
end
end

function track = allocate_track(capacity,interval)
track = struct('time_s',NaN(capacity,1),'raw_rgb',NaN(capacity,3,3), ...
    'pixel_counts',zeros(capacity,3),'roi_positions',NaN(capacity,4,3), ...
    'roi_polygons',NaN(capacity,4,2,3),'valid',false(capacity,1), ...
    'roi_valid',false(capacity,3),'tracking_confidence',NaN(capacity,1), ...
    'reacquired',false(capacity,1),'reason',strings(capacity,1),'interval_s',interval);
end

function track = record(track,n,stamp,frame,geometry,mask,quality,reason,recovered,limits,first)
track.time_s(n,1) = stamp;
track.raw_rgb(n,:,:) = NaN;
track.pixel_counts(n,:) = 0;
track.roi_positions(n,:,:) = NaN;
track.roi_polygons(n,:,:,:) = NaN;
track.roi_valid(n,:) = false;
track.tracking_confidence(n,1) = quality;
track.reason(n,1) = reason;
if ~isempty(geometry)
    for k = find(mask)
        p = geometry.roi(:,:,k);
        lo = max([1,1],ceil(min(p,[],1)));
        hi = min([size(frame,2),size(frame,1)],floor(max(p,[],1)));
        if any(hi < lo), continue; end
        pixels = reshape(double(frame(lo(2):hi(2),lo(1):hi(1),:)),[],3);
        if ~first  % Preserve the exact v1 integer rectangle in the anchor frame.
            inside = poly2mask(p(:,1)-lo(1)+1,p(:,2)-lo(2)+1,hi(2)-lo(2)+1,hi(1)-lo(1)+1);
            pixels = pixels(inside(:),:);
        end
        if isempty(pixels) || size(pixels,1) < limits.min_visible_fraction*polyarea(p(:,1),p(:,2))
            continue
        end
        track.raw_rgb(n,:,k) = mean(pixels,1);
        track.pixel_counts(n,k) = size(pixels,1);
        track.roi_positions(n,:,k) = [lo,hi-lo+1];
        track.roi_polygons(n,:,:,k) = p;
        track.roi_valid(n,k) = true;
    end
end
track.valid(n,1) = any(track.roi_valid(n,:));
track.reacquired(n,1) = recovered && track.valid(n);
if any(mask) && ~track.valid(n), track.reason(n,1) = "insufficient_visible_pixels"; end
end

function subset = rows_of(track,rows)
subset = track;
fields = fieldnames(track);
for k = 1:numel(fields)
    field = fields{k};
    if strcmp(field,'interval_s') || isempty(track.(field)) || ...
            strcmp(field,'pts_verification_s')
        continue
    end
    indices = repmat({':'},1,ndims(track.(field)));
    indices{1} = rows;
    subset.(field) = track.(field)(indices{:});
end
end

function checks = selftest_roi_geometry(output_dir)
%SELFTEST_ROI_GEOMETRY Check the ROI comparison with labeled synthetic clips.
arguments
    output_dir (1,1) string = ""
end
if strlength(output_dir) > 0 && ~isfolder(output_dir), mkdir(output_dir); end
fs = 30;
boxes = [80,55,22,13;58,91,20,14;105,91,20,14];
face = [46,37,93,94];
checks = table();
modes = ["translation","rotation_scale","occlusion_and_reentry"];
for mode = modes
    [file,expected,detections,visible,returned] = fixture(mode,fs,boxes,face);
    cleanup = onCleanup(@() delete(file));
    n = numel(visible);
    if strlength(output_dir) > 0
        folder = fullfile(output_dir,mode);
    else
        folder = "";
    end
    report = evaluate_roi_geometry(file,boxes,face,[0,(n-0.75)/fs],folder, ...
        Detector=@(~,stamp) detections{min(n,round(stamp*fs)+1)});
    control = report.tracks{1};
    assert(numel(control.time_s) == n,'rppg:GeometryTestFrames','Unexpected fixture frame count.');
    checks = [checks;check(mode,"frame_clock",...
        max(abs(control.time_s-(0:n-1)'/fs)),1e-6,"<=")]; %#ok<AGROW>
    names = report.variants;
    frame_metrics = table();
    for k = 1:numel(names)
        trial = report.tracks{k};
        measured_error = corner_error(trial,expected);
        frame_metrics = [frame_metrics;table(repmat(names(k),n,1),(1:n)',visible, ...
            measured_error,trial.valid,trial.reacquired,trial.reason,'VariableNames', ...
            {'variant','frame','target_visible','max_corner_error_px','any_roi_valid', ...
            'reacquired','reason'})]; %#ok<AGROW>
        same = isequaln(control.raw_rgb(1,:,:),trial.raw_rgb(1,:,:)) && ...
            isequal(control.pixel_counts(1,:),trial.pixel_counts(1,:)) && ...
            all(trial.roi_valid(1,:));
        checks = [checks;check(mode,names(k)+"_anchor_agreement",double(same),1,"==")]; %#ok<AGROW>
    end

    similarity = report.tracks{2};
    full = report.tracks{4};
    errors = corner_error(similarity,expected);
    base_errors = corner_error(control,expected);
    if mode == "translation" || mode == "rotation_scale"
        mean_coverage = nnz(all(similarity.roi_valid,2))/n;
        checks = [checks;check(mode,"similarity_roi_coverage",mean_coverage,0.98,">="); ...
            check(mode,"similarity_corner_error_px",median(errors,'omitnan'),2,"<=")]; %#ok<AGROW>
    end
    if mode == "translation"
        d = report.windows.bpm;
        checks = [checks;check(mode,"frozen_d_similarity_75_bpm_error",abs(d(2)-75),2,"<="); ...
            check(mode,"frozen_d_control_75_bpm_error",abs(d(1)-75),2,"<=")]; %#ok<AGROW>
    elseif mode == "rotation_scale"
        common = isfinite(errors) & isfinite(base_errors);
        checks = [checks;check(mode,"common_frames_for_corner_comparison",nnz(common),60,">="); ...
            check(mode,"median_corner_error_over_control",median(errors(common))/ ...
            median(base_errors(common)),0.70,"<=")]; %#ok<AGROW>
    else
        checks = [checks;check(mode,"guarded_false_valid_frames",nnz(~visible & full.valid),0,"=="); ...
            check(mode,"distractor_rejected_frames",nnz(full.reason == "redetection_identity_unverified"),5,">="); ...
            check(mode,"ambiguous_detection_rejected_frames",nnz(full.reason == "redetection_ambiguous"),5,">=")]; %#ok<AGROW>
        for first = returned
            stop = find(~visible & (1:n)' > first,1);
            if isempty(stop), stop = n+1; end
            hit = find(full.reacquired(first:stop-1),1);
            delay = Inf;
            if ~isempty(hit), delay = hit-1; end
            checks = [checks;check(mode,"recovery_delay_from_frame_"+first,delay,2,"<=")]; %#ok<AGROW>
        end
    end
    if strlength(folder) > 0
        writetable(frame_metrics,fullfile(folder,'roi_synthetic_truth.csv'));
    end
    clear cleanup
end
if strlength(output_dir) > 0
    writetable(checks,fullfile(output_dir,'roi_synthetic_checks.csv'));
end
disp(checks);
assert(all(checks.pass),'rppg:GeometrySyntheticFailed','One or more synthetic ROI checks failed.');
end

function row = check(mode,name,value,target,rule)
switch rule
    case "<="
        pass = isfinite(value) && value <= target;
    case ">="
        pass = isfinite(value) && value >= target;
    otherwise
        pass = value == target;
end
row = table(mode,name,value,rule,target,pass,'VariableNames', ...
    {'case_name','check_name','value','rule','target','pass'});
end

function errors = corner_error(track,expected)
n = size(expected,1);
errors = NaN(n,1);
for i = find(all(track.roi_valid,2))'
    d = zeros(4,3);
    for j = 1:3
        if isfield(track,'roi_polygons')
            actual = squeeze(track.roi_polygons(i,:,:,j));
        else
            actual = box_corners(track.roi_positions(i,:,j));
        end
        target = squeeze(expected(i,:,:,j));
        d(:,j) = vecnorm(actual-target,2,2);
    end
    errors(i) = max(d,[],'all');
end
end

function [file,expected,detections,visible,returned] = fixture(mode,fs,boxes,face)
n = 240;
if mode == "occlusion_and_reentry", n = 125; end
source = RandStream('mt19937ar','Seed',531);
texture = imgaussfilt(randn(source,face(4),face(3)),0.75);
distractor = imgaussfilt(randn(source,face(4),face(3)),0.75);
output_view = imref2d([162,272]);
center = face(1:2)+(face(3:4)-1)/2;
visible = true(n,1);
returned = [];
if mode == "occlusion_and_reentry"
    visible([34:52,86:102]) = false;
    returned = [53,103];
end
expected = NaN(n,4,2,3);
detections = cell(n,1);
file = string(tempname)+".avi";
writer = VideoWriter(file,'Uncompressed AVI');
writer.FrameRate = fs;
open(writer);
cleanup_writer = onCleanup(@() close(writer));
for i = 1:n
    stamp = (i-1)/fs;
    pulse = sin(2*pi*1.25*stamp);
    rgb = zeros(face(4),face(3),3,'uint8');
    levels = [151-4*pulse,126+7*pulse,105+2*pulse];
    for k = 1:3
        rgb(:,:,k) = uint8(levels(k) + 53*texture);
    end
    frame = repmat(uint8(32),[output_view.ImageSize,3]);
    travel = round([7*sin(2*pi*0.22*stamp),4*sin(2*pi*0.31*stamp)]);
    if mode == "rotation_scale"
        angle = 15*sin(2*pi*0.39*stamp);
        scale = 1+0.15*sin(2*pi*0.26*stamp);
    else
        angle = 0;
        scale = 1;
    end
    if mode == "occlusion_and_reentry"
        travel = [0,0];
        if i >= returned(1), travel = [20,-2]; end
        if i >= returned(2), travel = [15,2]; end
    end
    if visible(i)
        pose = simtform2d(scale,angle,[0,0]);
        shift = center+travel-transformPointsForward(pose,center);
        tform = simtform2d(scale,angle,shift);
        frame = insert_face(frame,face,rgb);
        frame = imwarp(frame,tform,'OutputView',output_view,'FillValues',32);
        for k = 1:3
            expected(i,:,:,k) = transformPointsForward(tform,box_corners(boxes(k,:)));
        end
        detections{i} = [face(1:2)+travel,face(3:4)];
    elseif i >= 40 && i <= 52
        false_box = [166,37,face(3:4)];
        fake = uint8(double(rgb)+53*(distractor-texture));
        frame = insert_face(frame,false_box,fake);
        detections{i} = false_box;
    elseif i >= 96 && i <= 102
        false_boxes = [16,37,face(3:4);141,37,face(3:4)];
        frame = insert_face(frame,false_boxes(1,:),rgb);
        frame = insert_face(frame,false_boxes(2,:),rgb);
        detections{i} = false_boxes;
    end
    writeVideo(writer,frame);
end
clear cleanup_writer
end

function frame = insert_face(frame,box,face)
frame(box(2):box(2)+box(4)-1,box(1):box(1)+box(3)-1,:) = face;
end

function p = box_corners(box)
xy = box(1:2)-0.5;
last = xy+box(3:4);
p = [xy;last(1),xy(2);last;xy(1),last(2)];
end

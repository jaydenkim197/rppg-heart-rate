function report = test_roi_cascade_reentry(target_video,distractor_video,output_dir)
%TEST_ROI_CASCADE_REENTRY Check reacquisition using two public development frames.
% Repeated known crops isolate face assignment from real pose and pulse change.
% Outputs contain diagnostics only. The temporary re-encoded clip is removed.
arguments
    target_video (1,1) string
    distractor_video (1,1) string
    output_dir (1,1) string
end
assert(target_video ~= distractor_video,'rppg:ReentryFixture','Use two distinct public development clips.');
detector = vision.CascadeObjectDetector();
target = public_face(target_video,detector);
distractor = public_face(distractor_video,detector);
fs = 30;
count = 110;
first = [31,72];
returned = [47,91];
contents = repmat("target",count,1);
contents(first(1):returned(1)-1) = "blank";
contents(first(2):returned(2)-1) = "distractor";
clip = string(tempname)+".avi";
remove_clip = onCleanup(@() delete(clip));
writer = VideoWriter(clip,'Uncompressed AVI');
writer.FrameRate = fs;
open(writer);
close_writer = onCleanup(@() close(writer));
reference_boxes = NaN(count,4);
translations = zeros(count,2);
for frame = 1:count
    offset = [58,58];
    if frame >= returned(1), offset = [81,61]; end
    if frame >= returned(2), offset = [99,56]; end
    translations(frame,:) = offset-[58,58];
    image = repmat(uint8(35),[224,320,3]);
    switch contents(frame)
        case "target"
            image = paste(image,target,offset);
            reference_boxes(frame,:) = unique_face(image,detector);
        case "distractor"
            image = paste(image,distractor,[120,58]);
            assert(all(isfinite(unique_face(image,detector))), ...
                'rppg:ReentryFixture','The actual Cascade must see the distractor.');
    end
    writeVideo(writer,image);
end
clear close_writer
assert(all(isfinite(reference_boxes(contents=="target",:)),'all'), ...
    'rppg:ReentryFixture','The actual Cascade must see the target when present.');
root = fileparts(fileparts(mfilename('fullpath')));
addpath(fullfile(root,'matlab'));
freeze = jsondecode(fileread(fullfile(root,'configs','frozen-evaluation-v1.json')));
face = reference_boxes(1,:);
fractions = freeze.roi_seed.fractions;
boxes = round([face(1:2)+fractions(:,1:2).*face(3:4),fractions(:,3:4).*face(3:4)]);
result = evaluate_roi_geometry(clip,boxes,face,[0,(count-0.5)/fs],"");
frames = table();
summary = table();
for index = 1:numel(result.variants)
    track = result.tracks{index};
    assert(numel(track.valid) == count,'rppg:ReentryFixture','Unexpected decoded frame count.');
    variant = result.variants(index);
    centers = track.roi_positions(:,1:2,:) + (track.roi_positions(:,3:4,:)-1)/2;
    expected = translations + reshape((boxes(:,1:2)+(boxes(:,3:4)-1)/2)',1,2,3);
    roi_near_target = squeeze(vecnorm(centers-expected,2,2)) <= 5;
    correct = contents=="target" & track.valid & all(~track.roi_valid | roi_near_target,2);
    diagnostic = table(repmat(variant,count,1),(1:count)',contents,track.valid, ...
        correct,track.reacquired,track.reason,'VariableNames', ...
        {'variant','frame','contents','any_roi_valid','roi_near_target','reacquired','reason'});
    frames = [frames; diagnostic]; %#ok<AGROW>
    false_valid_blank = nnz(contents == "blank" & track.valid);
    false_valid_distractor = nnz(contents == "distractor" & track.valid);
    delay_blank = first_return(correct,returned(1),first(2)-1);
    delay_distractor = first_return(correct,returned(2),count);
    pass = false_valid_blank == 0 && false_valid_distractor == 0 ...
        && delay_blank <= 2 && delay_distractor <= 2 && nnz(correct) >= 0.9*nnz(contents=="target");
    row = table(variant,nnz(correct),nnz(contents=="target"), ...
        false_valid_blank,false_valid_distractor,delay_blank,delay_distractor,pass, ...
        'VariableNames',{'variant','correct_target_frames','target_frames','false_valid_blank', ...
        'false_valid_distractor','return_delay_blank_frames','return_delay_distractor_frames','pass'});
    summary = [summary; row]; %#ok<AGROW>
end
if ~isfolder(output_dir), mkdir(output_dir); end
writetable(frames,fullfile(output_dir,'cascade_reentry_frames.csv'));
writetable(summary,fullfile(output_dir,'cascade_reentry_summary.csv'));
disp(summary);
report = struct('frames',frames,'summary',summary);
end

function crop = public_face(path,detector)
reader = VideoReader(path);
image = readFrame(reader);
box = unique_face(image,detector);
assert(all(isfinite(box)), 'rppg:ReentryFixture','Expected one initial face in each public source.');
corners = [box(1:2)-0.15*box(3:4),box(1:2)+1.15*box(3:4)];
low = max(round(corners(1:2)),[1,1]);
high = min(round(corners(3:4)),[size(image,2),size(image,1)]);
crop = imresize(image(low(2):high(2),low(1):high(1),:),[126,126]);
end

function box = unique_face(image,detector)
box = detector(rgb2gray(image));
if size(box,1) ~= 1, box = NaN(1,4); end
end

function image = paste(image,crop,offset)
image(offset(2)+(1:size(crop,1)),offset(1)+(1:size(crop,2)),:) = crop;
end

function delay = first_return(valid,start,stop)
found = find(valid(start:stop),1);
delay = Inf;
if ~isempty(found), delay = found-1; end
end

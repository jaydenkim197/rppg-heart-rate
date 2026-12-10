function [tracks, nextId] = bonus_track_faces(tracks, boxes, timeS, nextId, maxMissingS)
%BONUS_TRACK_FACES Associate face detections without sharing signal buffers.

newTrack = struct('id', NaN, 'box', zeros(1, 4), 'lastSeen', timeS, ...
    'visible', true, 'times', zeros(0, 1), 'rgb', zeros(0, 3, 3), ...
    'lastUpdate', -Inf, 'bpm', NaN, 'quality', NaN, ...
    'waveTimes', zeros(0, 1), 'wave', zeros(0, 1), 'lastGood', -Inf, ...
    'status', "collecting", 'motion', []);
if isempty(tracks)
    tracks = repmat(newTrack, 1, 0);
else
    tracks = reshape(tracks, 1, []);
    tracks = tracks(timeS - [tracks.lastSeen] <= maxMissingS);
    for index = 1:numel(tracks)
        tracks(index).visible = false;
    end
end
if isempty(boxes)
    return
end
boxes = sortrows(boxes(all(isfinite(boxes), 2) & all(boxes(:, 3:4) > 0, 2), :));
if isempty(boxes)
    return
end

% Faces crossing or merging can inherit each other's geometry. Suppress
% those detections and retire the affected IDs so their samples stay separate.
[detectionDistance, detectionScale] = compare_boxes(boxes, boxes);
overlap = detectionDistance <= 0.65 & detectionScale >= 0.5;
overlap(1:size(boxes, 1) + 1:end) = false;
blocked = any(overlap, 1);
nearTrack = false(size(blocked));
if ~isempty(tracks)
    [distance, scale] = compare_boxes(vertcat(tracks.box), boxes);
    nearby = distance <= 0.72 & scale >= 0.5;
    splitTrack = sum(nearby, 2) > 1;
    blocked = blocked | sum(nearby, 1) > 1 | any(nearby(splitTrack, :), 1);
    retire = any(nearby(:, blocked), 2);
    nearTrack = any(nearby, 1);

    confident = distance <= 0.50 & scale >= 0.67 & ~retire & ~blocked;
    [trackIndexes, boxIndexes] = find(confident);
    for index = 1:numel(trackIndexes)
        trackIndex = trackIndexes(index);
        boxIndex = boxIndexes(index);
        tracks(trackIndex).box = boxes(boxIndex, :);
        tracks(trackIndex).lastSeen = timeS;
        tracks(trackIndex).visible = true;
    end
    tracks(retire) = [];
end

for boxIndex = find(~blocked & ~nearTrack)
    newTrack.id = nextId;
    newTrack.box = boxes(boxIndex, :);
    tracks(end + 1) = newTrack; %#ok<AGROW>
    nextId = nextId + 1;
end
end

function [distance, scale] = compare_boxes(first, second)
firstCenters = first(:, 1:2) + first(:, 3:4) / 2;
secondCenters = second(:, 1:2) + second(:, 3:4) / 2;
width = (first(:, 3) + second(:, 3).') / 2;
height = (first(:, 4) + second(:, 4).') / 2;
dx = (firstCenters(:, 1) - secondCenters(:, 1).') ./ width;
dy = (firstCenters(:, 2) - secondCenters(:, 2).') ./ height;
distance = hypot(dx, dy);
widthRatio = first(:, 3) ./ second(:, 3).';
heightRatio = first(:, 4) ./ second(:, 4).';
scale = min(min(widthRatio, 1 ./ widthRatio), min(heightRatio, 1 ./ heightRatio));
end

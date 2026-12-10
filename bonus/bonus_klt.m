function [motion, box, ok] = bonus_klt(gray, box, motion)
%BONUS_KLT Track the translation of one already-assigned face box.
% Initialize with MOTION=[] on a matched detection. On later frames pass
% that track's motion state and previous box. Passing an empty image releases
% the tracker. Failed updates release it and return the previous box.

minimumPoints = 6;
maximumPoints = 40;
ok = false;
if isempty(gray) || ~isa(gray, 'uint8') || ~ismatrix(gray) || ~box_in_frame(box, size(gray))
    motion = clear_motion(motion);
    return
end
frameSize = size(gray);

if isempty(motion)
    % The inner upper face excludes the silhouette and most mouth motion.
    left = ceil(box(1) + 0.16 * box(3));
    right = floor(box(1) + 0.84 * box(3));
    top = ceil(box(2) + 0.16 * box(4));
    bottom = floor(box(2) + 0.72 * box(4));
    roi = [left, top, right - left + 1, bottom - top + 1];
    if any(roi(3:4) < 8)
        return
    end
    features = detectMinEigenFeatures(gray, 'ROI', roi, 'MinQuality', 0.01);
    if features.Count < minimumPoints
        return
    end
    features = selectStrongest(features, min(maximumPoints, features.Count));
    tracker = vision.PointTracker('MaxBidirectionalError', 2, 'BlockSize', [21, 21]);
    initialize(tracker, features.Location, gray);
    motion = struct('tracker', tracker, 'points', features.Location, 'frameSize', frameSize);
    ok = true;
    return
end

if ~isequal(frameSize, motion.frameSize)
    motion = clear_motion(motion);
    return
end
[points, found] = motion.tracker(gray);
found = found & all(isfinite(points), 2) & ...
    points(:, 1) >= 1 & points(:, 1) <= frameSize(2) & ...
    points(:, 2) >= 1 & points(:, 2) <= frameSize(1);
if nnz(found) < minimumPoints
    motion = clear_motion(motion);
    return
end

points = points(found, :);
displacements = double(points) - double(motion.points(found, :));
center = median(displacements, 1);
residual = displacements - center;
inliers = hypot(residual(:, 1), residual(:, 2)) <= 2.5;
if nnz(inliers) < max(minimumPoints, ceil(0.60 * size(points, 1)))
    motion = clear_motion(motion);
    return
end

shift = median(displacements(inliers, :), 1);
updated = double(box(:).');
updated(1:2) = updated(1:2) + shift;
if any(abs(shift) > 0.40 * updated(3:4)) || ~box_in_frame(updated, frameSize)
    motion = clear_motion(motion);
    return
end

% Keep only this track's accepted points until the next matched detection.
motion.points = points(inliers, :);
setPoints(motion.tracker, motion.points);
box = updated;
ok = true;
end

function valid = box_in_frame(box, frameSize)
valid = isnumeric(box) && isreal(box) && numel(box) == 4 && ...
    all(isfinite(box(:))) && all(box(1:2) >= 1) && all(box(3:4) > 0) && ...
    box(1) + box(3) - 1 <= frameSize(2) && box(2) + box(4) - 1 <= frameSize(1);
end

function motion = clear_motion(motion)
if ~isempty(motion)
    release(motion.tracker);
end
motion = [];
end

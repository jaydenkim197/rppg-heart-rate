function report = bonus_multiperson(source, options)
%BONUS_MULTIPERSON Display independent running rPPG estimates for visible faces.
%   bonus_multiperson("webcam") uses a connected camera.
%   bonus_multiperson("people.mp4") displays a local video at its recorded pace.
%   report = bonus_multiperson("people.mp4", Show=false) evaluates without a GUI.

arguments
    source (1,1) string = "webcam"
    options.CameraIndex (1,1) double {mustBeInteger, mustBePositive} = 1
    options.Show (1,1) logical = true
    options.MaxSeconds (1,1) double {mustBePositive} = Inf
    options.MaxPeople (1,1) double {mustBeInteger, ...
        mustBeGreaterThanOrEqual(options.MaxPeople,1), mustBeLessThanOrEqual(options.MaxPeople,6)} = 4
    options.DetectionHz (1,1) double {mustBeGreaterThanOrEqual(options.DetectionHz,1), ...
        mustBeLessThanOrEqual(options.DetectionHz,15)} = 5
    options.AnalysisPeriod (1,1) double {mustBeGreaterThanOrEqual(options.AnalysisPeriod,0.25), ...
        mustBeLessThanOrEqual(options.AnalysisPeriod,2)} = 0.75
    options.WindowSeconds (1,1) double {mustBeGreaterThanOrEqual(options.WindowSeconds,8), ...
        mustBeLessThanOrEqual(options.WindowSeconds,30)} = 12
    options.MinWindowSeconds (1,1) double {mustBeGreaterThanOrEqual(options.MinWindowSeconds,5), ...
        mustBeLessThanOrEqual(options.MinWindowSeconds,30)} = 8
    options.TrackingMaxSide (1,1) double {mustBeInteger, ...
        mustBeGreaterThanOrEqual(options.TrackingMaxSide,320), ...
        mustBeLessThanOrEqual(options.TrackingMaxSide,1600)} = 720
    options.TrackWithKLT (1,1) logical = true
    options.DetectorFcn = []
    options.EstimatorFcn (1,1) function_handle = @bonus_estimate_window
    options.EstimatorLabel (1,1) string = "Method D"
end

if options.MinWindowSeconds > options.WindowSeconds
    error('bonus:InvalidWindow', 'MinWindowSeconds must be no larger than WindowSeconds.');
end
if ~isempty(options.DetectorFcn) && ~isa(options.DetectorFcn, 'function_handle')
    error('bonus:InvalidDetector', 'DetectorFcn must be empty or a function handle.');
end
signalConfig = struct('WindowSeconds', options.WindowSeconds, ...
    'MinWindowSeconds', options.MinWindowSeconds, 'MinimumFrameRate', 10, 'MaxGapSeconds', 0.5);

cameraMode = strcmpi(source, "webcam");
if cameraMode
    if exist('webcam', 'file') == 0 && exist('webcam', 'class') == 0
        error('bonus:WebcamUnavailable', ...
            'Install MATLAB Support Package for USB Webcams or pass a local video file.');
    end
    camera = webcam(options.CameraIndex);
else
    if ~isfile(source)
        error('bonus:VideoNotFound', 'Video not found: %s', source);
    end
    reader = VideoReader(source);
end

detectFaces = options.DetectorFcn;
if isempty(detectFaces)
    detector = vision.CascadeObjectDetector('FrontalFaceCART');
    detector.MergeThreshold = 5;
    detector.MinSize = [36 36];
    detectFaces = @(gray) detector(gray);
end
[tracks, nextId] = bonus_track_faces([], zeros(0, 4), 0, 1, 0.75);
lastDetection = -Inf;
lastDrawing = -Inf;
count = 0;
peakFaces = 0;
timeS = 0;
updates = table('Size', [0 7], ...
    'VariableTypes', {'double','double','double','double','double','string','double'}, ...
    'VariableNames', {'time_s','face_id','displayed_bpm','candidate_bpm', ...
    'spectral_sqi','status','bpm_age_s'});
gui = [];
if options.Show
    gui = create_display(options.MaxPeople, options.WindowSeconds, options.EstimatorLabel);
end
wallClock = tic;

while ~options.Show || isgraphics(gui.figure)
    if cameraMode
        if toc(wallClock) >= options.MaxSeconds
            break
        end
        frame = snapshot(camera);
        frameTime = toc(wallClock);
    else
        if ~hasFrame(reader) || reader.CurrentTime >= options.MaxSeconds
            break
        end
        frameTime = reader.CurrentTime;
        frame = readFrame(reader);
    end

    timeS = frameTime;
    count = count + 1;
    if count == 1 && size(frame, 3) ~= 3
        error('bonus:RgbInputRequired', 'Choose an RGB video or webcam feed.');
    end
    [geometryFrame, factors] = tracking_frame(frame, options.TrackingMaxSide);
    gray = im2gray(geometryFrame);
    [tracks, nextId, lastDetection] = update_tracks(tracks, nextId, lastDetection, ...
        gray, timeS, detectFaces, options);
    visible = find([tracks.visible]);
    peakFaces = max(peakFaces, numel(visible));
    for index = visible
        track = tracks(index);
        if track.status == "holding" && timeS - track.lastGood >= 3
            track.bpm = NaN;
            track.lastGood = -Inf;
            track.status = "low";
        end
        if isempty(track.times) || timeS > track.times(end)
            track.times(end+1, 1) = timeS;
            nativeBox = [(track.box(1:2) - 1) .* factors + 1, track.box(3:4) .* factors];
            track.rgb(end+1, :, :) = sample_skin_rgb(frame, nativeBox);
            keep = track.times >= timeS - options.WindowSeconds - 0.5;
            track.times = track.times(keep);
            track.rgb = track.rgb(keep, :, :);
        end
        if timeS - track.lastUpdate >= options.AnalysisPeriod
            estimate = options.EstimatorFcn(track.times, track.rgb, signalConfig);
            track.lastUpdate = timeS;
            track.quality = estimate.quality;
            track.waveTimes = estimate.waveTimes;
            track.wave = estimate.wave;
            track.status = string(estimate.status);
            if isfinite(estimate.bpm)
                track.bpm = estimate.bpm;
                track.lastGood = timeS;
            elseif track.status == "low" && timeS - track.lastGood < 3
                track.status = "holding";
            else
                track.bpm = NaN;
                track.lastGood = -Inf;
            end
            ageS = NaN;
            if isfinite(track.bpm)
                ageS = timeS - track.lastGood;
            end
            updates(end+1, :) = {timeS, track.id, track.bpm, estimate.bpm, ...
                track.quality, track.status, ageS}; %#ok<AGROW>
        end
        tracks(index) = track;
    end
    if options.Show && timeS - lastDrawing >= 1 / 15 && isgraphics(gui.figure)
        update_display(gui, geometryFrame, tracks(visible), timeS);
        lastDrawing = timeS;
    end
    if options.Show
        drawnow limitrate
        if ~cameraMode && isgraphics(gui.figure)
            pause(max(0, min(0.08, timeS + 1 / reader.FrameRate - toc(wallClock))));
        end
    end
end
if options.Show && isgraphics(gui.figure)
    if ~cameraMode
        gui.figure.Name = 'Multi-person rPPG | Playback finished';
    end
    drawnow
end
report = struct('frames', count, 'processed_through_s', timeS, ...
    'ids_created', nextId - 1, 'max_simultaneous_faces', peakFaces, ...
    'estimator', options.EstimatorLabel, 'updates', updates);
end

function [geometryFrame, factors] = tracking_frame(frame, maxSide)
% Use one geometry coordinate system. Read the color values from native pixels.
scale = min(1, maxSide / max(size(frame, 1), size(frame, 2)));
geometryFrame = frame;
if scale < 1
    geometryFrame = imresize(frame, scale);
end
factors = [size(frame, 2) / size(geometryFrame, 2), size(frame, 1) / size(geometryFrame, 1)];
end

function [tracks, nextId, lastDetection] = update_tracks(tracks, nextId, lastDetection, ...
    gray, timeS, detectFaces, options)
redetect = timeS - lastDetection >= 1 / options.DetectionHz;
if options.TrackWithKLT
    lost = false(size(tracks));
    for index = find([tracks.visible])
        if ~isempty(tracks(index).motion)
            [tracks(index).motion, tracks(index).box, ok] = ...
                bonus_klt(gray, tracks(index).box, tracks(index).motion);
            lost(index) = ~ok;
        end
    end
    tracks(lost) = [];
    redetect = redetect || any(lost) || overlapping_tracks(tracks([tracks.visible]));
end
if ~redetect
    return
end
for index = 1:numel(tracks)
    if ~isempty(tracks(index).motion)
        tracks(index).motion = bonus_klt([], [], tracks(index).motion);
    end
end
boxes = double(detectFaces(gray));
if isempty(boxes)
    boxes = zeros(0, 4);
elseif ~ismatrix(boxes) || size(boxes, 2) ~= 4
    error('bonus:InvalidDetections', 'DetectorFcn must return N-by-4 face boxes.');
end
boxes = boxes(all(isfinite(boxes), 2) & all(boxes(:, 3:4) > 0, 2), :);
[~, biggest] = sort(boxes(:, 3) .* boxes(:, 4), 'descend');
boxes = boxes(biggest(1:min(options.MaxPeople, numel(biggest))), :);
[tracks, nextId] = bonus_track_faces(tracks, boxes, timeS, nextId, 0.75);
lastDetection = timeS;
if options.TrackWithKLT
    for index = find([tracks.visible])
        tracks(index).motion = bonus_klt(gray, tracks(index).box, []);
    end
end
end

function overlaps = overlapping_tracks(tracks)
overlaps = false;
if numel(tracks) < 2
    return
end
boxes = vertcat(tracks.box);
centers = boxes(:, 1:2) + boxes(:, 3:4) / 2;
widths = (boxes(:, 3) + boxes(:, 3).') / 2;
heights = (boxes(:, 4) + boxes(:, 4).') / 2;
dx = (centers(:, 1) - centers(:, 1).') ./ widths;
dy = (centers(:, 2) - centers(:, 2).') ./ heights;
overlaps = any(triu(hypot(dx, dy) <= 0.65, 1), 'all');
end

function rgb = sample_skin_rgb(frame, box)
% Region geometry follows the team-selected rppg_auto.m (forehead, left, right).
relative = [0.28 0.19 0.44 0.12; 0.15 0.55 0.22 0.17; 0.63 0.55 0.22 0.17];
rgb = NaN(1, 3, 3);
for region = 1:size(relative, 1)
    roi = relative(region, :);
    x1 = max(1, round(box(1) + roi(1) * box(3)));
    x2 = min(size(frame, 2), round(box(1) + (roi(1) + roi(3)) * box(3)) - 1);
    y1 = max(1, round(box(2) + roi(2) * box(4)));
    y2 = min(size(frame, 1), round(box(2) + (roi(2) + roi(4)) * box(4)) - 1);
    if x2 >= x1 && y2 >= y1 && (x2-x1+1) * (y2-y1+1) >= 16
        rgb(1, :, region) = mean(reshape(frame(y1:y2, x1:x2, :), [], 3), 1);
    end
end
end

function gui = create_display(maxPeople, windowSeconds, estimatorLabel)
gui.estimatorLabel = char(estimatorLabel);
gui.figure = figure('Name', 'Multi-person rPPG', 'NumberTitle', 'off', ...
    'Color', [0.97 0.98 0.99], 'Position', [100 100 1160 680]);
gui.video = axes(gui.figure, 'Position', [0.035 0.10 0.54 0.80]);
gui.image = image(gui.video, zeros(240, 320, 3, 'uint8'));
axis(gui.video, 'image', 'off');
gui.summary = annotation(gui.figure, 'textbox', [0.045 0.91 0.52 0.065], ...
    'String', 'Waiting for video', 'EdgeColor', 'none', 'FontSize', 14, ...
    'Color', [0.12 0.19 0.26], 'FontWeight', 'bold');
gui.colors = [0.02 0.53 0.45; 0.14 0.35 0.72; 0.65 0.24 0.16; ...
    0.50 0.20 0.66; 0.60 0.36 0.02; 0.15 0.42 0.32];
rowHeight = 0.89 / maxPeople;
for slot = 1:maxPeople
    gui.box(slot) = rectangle(gui.video, 'Position', [1 1 1 1], ...
        'LineWidth', 2, 'Visible', 'off');
    gui.label(slot) = text(gui.video, 1, 1, '', 'Color', 'w', 'Margin', 3, ...
        'FontWeight', 'bold', 'FontSize', 10, 'Clipping', 'on', 'Visible', 'off');
    gui.axes(slot) = axes(gui.figure, 'Position', ...
        [0.64, 0.08 + (maxPeople - slot) * rowHeight, 0.32, rowHeight * 0.66]);
    gui.trace(slot) = plot(gui.axes(slot), NaN, NaN, 'LineWidth', 1.3);
    xlim(gui.axes(slot), [-windowSeconds 0]);
    grid(gui.axes(slot), 'on');
    gui.axes(slot).YTick = [];
    gui.axes(slot).Visible = 'off';
    gui.title(slot) = title(gui.axes(slot), '', 'FontSize', 10, 'Interpreter', 'none');
end
end

function update_display(gui, frame, tracks, timeS)
set(gui.image, 'CData', frame, 'XData', [1 size(frame, 2)], 'YData', [1 size(frame, 1)]);
gui.video.XLim = [0.5 size(frame, 2)+0.5];
gui.video.YLim = [0.5 size(frame, 1)+0.5];
set(gui.summary, 'String', sprintf('rPPG | %s     %.1f s     %d visible', ...
    gui.estimatorLabel, timeS, numel(tracks)));
rowHeight = 0.89 / max(1, numel(tracks));
for slot = 1:numel(gui.box)
    if slot > numel(tracks)
        set(gui.box(slot), 'Visible', 'off');
        set(gui.label(slot), 'Visible', 'off');
        set(gui.trace(slot), 'XData', NaN, 'YData', NaN);
        set(gui.title(slot), 'String', '');
        set(gui.axes(slot), 'Visible', 'off');
        continue
    end
    set(gui.axes(slot), 'Visible', 'on', 'Position', ...
        [0.64, 0.08 + (numel(tracks)-slot) * rowHeight, 0.32, rowHeight * 0.66]);
    if slot == numel(tracks)
        gui.axes(slot).XLabel.String = 'Seconds before current frame';
    else
        gui.axes(slot).XLabel.String = '';
    end
    track = tracks(slot);
    color = gui.colors(mod(track.id-1, size(gui.colors, 1))+1, :);
    bpmText = '-- BPM';
    if isfinite(track.bpm)
        bpmText = sprintf('%.1f BPM', track.bpm);
    end
    qualityText = '--';
    if isfinite(track.quality)
        qualityText = sprintf('%.2f', track.quality);
    end
    statusText = char(track.status);
    if track.status == "holding"
        statusText = sprintf('hold %.1f s', timeS - track.lastGood);
    end
    label = sprintf('ID %d  |  %s', track.id, bpmText);
    set(gui.box(slot), 'Position', track.box, 'EdgeColor', color, 'Visible', 'on');
    set(gui.label(slot), 'String', label, 'BackgroundColor', color, ...
        'Position', [track.box(1) + 3, track.box(2) + 13, 0], 'Visible', 'on');
    set(gui.trace(slot), 'XData', track.waveTimes - timeS, 'YData', track.wave, 'Color', color);
    set(gui.title(slot), 'String', sprintf('%s  |  SQI %s  |  %s', ...
        label, qualityText, statusText), 'Color', color);
end
end

function estimate = bonus_estimate_window(times, roiRgb, config)
%BONUS_ESTIMATE_WINDOW Run team Method D on observed trailing ROI RGB windows.
% ROIRGB is samples-by-[R G B]-by-[forehead left cheek right cheek].
% The estimator uses the Method D signal stages from feat/evaluation d2ba48c.

estimate = struct('bpm', NaN, 'quality', NaN, 'waveTimes', zeros(0, 1), ...
    'wave', zeros(0, 1), 'status', "collecting", 'roiBpm', NaN(1, 3), ...
    'roiQuality', NaN(1, 3), 'validRoiCount', 0, 'representativeRoi', NaN);
if isempty(times) && isempty(roiRgb)
    return
end
if ~isnumeric(times) || ~isreal(times) || ~isvector(times) || ...
        ~isnumeric(roiRgb) || ~isreal(roiRgb) || ...
        ~isequal(size(roiRgb), [numel(times), 3, 3]) || ...
        any(~isfinite(times)) || any(diff(times) <= 0)
    estimate.status = "invalid";
    return
end

team = struct('band', [0.7, 3.0], 'posWindow', 1.6, 'order', 2, ...
    'minimumCoverage', 0.90, 'minimumBandFraction', 0.001, ...
    'minimumQuality', 0.15, 'qualityHalfWidth', 0.10);
streamEnd = double(times(end));
relativeTimes = double(times(:)) - streamEnd;
inWindow = relativeTimes >= -config.WindowSeconds - 1e-6;
relativeTimes = relativeTimes(inWindow);
roiRgb = double(roiRgb(inWindow, :, :));
if numel(relativeTimes) < 2
    return
end

% Use track-frame cadence, not the cadence of a single ROI with missing data.
frameRate = 1 / median(diff(relativeTimes));
results = repmat(struct('bpm', NaN, 'quality', NaN, 'times', zeros(0, 1), ...
    'wave', zeros(0, 1), 'status', "invalid"), 1, 3);
for region = 1:3
    results(region) = estimate_roi(relativeTimes, roiRgb(:, :, region), ...
        frameRate, config, team, results(region));
end

estimate.roiBpm = [results.bpm];
estimate.roiQuality = [results.quality];
accepted = isfinite(estimate.roiBpm);
estimate.validRoiCount = nnz(accepted);
if any(accepted)
    % Method D weights accepted ROI BPM and quality by their peak quality.
    weights = estimate.roiQuality(accepted);
    weights = weights / sum(weights);
    estimate.bpm = sum(weights .* estimate.roiBpm(accepted));
    estimate.quality = sum(weights .* estimate.roiQuality(accepted));
    estimate.status = "moderate";
    if estimate.quality >= 0.50
        estimate.status = "high";
    end
    candidates = find(accepted);
elseif any([results.status] == "low")
    estimate.status = "low";
    candidates = find([results.status] == "low");
elseif any([results.status] == "collecting")
    return
else
    estimate.status = "invalid";
    return
end

[~, best] = max(estimate.roiQuality(candidates));
region = candidates(best);
estimate.representativeRoi = region;
estimate.waveTimes = results(region).times + streamEnd;
estimate.wave = results(region).wave;
if estimate.status == "low"
    estimate.quality = results(region).quality;
end
end

function result = estimate_roi(times, rgb, frameRate, config, team, result)
timeTolerance = 1e-6;
intensity = sum(rgb, 2);
observed = all(isfinite(rgb) & rgb >= 0, 2) & isfinite(intensity) & intensity > eps;
if ~observed(end)
    return
end

observedRows = find(observed);
observedTimes = times(observedRows);
lastGap = find(diff(observedTimes) > config.MaxGapSeconds + timeTolerance, 1, 'last');
if ~isempty(lastGap)
    observedRows = observedRows(lastGap + 1:end);
    observedTimes = observedTimes(lastGap + 1:end);
end
duration = -observedTimes(1);
if duration < max(config.MinWindowSeconds, team.posWindow) - timeTolerance
    result.status = "collecting";
    return
end

missingCoverage = numel(observedRows) / (numel(times) - observedRows(1) + 1);
actualRate = (numel(observedRows) - 1) / duration;
if ~isfinite(frameRate) || frameRate <= 2 * team.band(2) || ...
        actualRate < config.MinimumFrameRate - timeTolerance || ...
        min(missingCoverage, actualRate / frameRate) < team.minimumCoverage - timeTolerance
    return
end

% Anchor to the newest observed sample. Never extrapolate a future sample.
intervals = floor(duration * frameRate + timeTolerance);
uniformTimes = (-intervals:0)' / frameRate;
uniformTimes(1) = max(uniformTimes(1), observedTimes(1));
uniformRgb = interp1(observedTimes, rgb(observedRows, :), uniformTimes, 'linear');
pulse = pos_signal(uniformRgb, frameRate, team.posWindow);
result = estimate_signal(pulse, uniformTimes, frameRate, team, result);
end

function pulse = pos_signal(rgb, frameRate, windowSeconds)
% Team POS: normalized 1.6 s sliding projection and overlap-add.
sampleCount = size(rgb, 1);
windowLength = max(3, round(windowSeconds * frameRate));
pulse = NaN(sampleCount, 1);
if sampleCount < windowLength || any(~isfinite(rgb), 'all')
    return
end
signal = zeros(sampleCount, 1);
coverage = zeros(sampleCount, 1);
for start = 1:sampleCount - windowLength + 1
    indices = start:start + windowLength - 1;
    window = rgb(indices, :);
    channelMeans = mean(window, 1);
    if any(channelMeans <= eps)
        continue
    end
    normalized = window ./ channelMeans;
    s1 = normalized(:, 2) - normalized(:, 3);
    s2 = normalized(:, 2) + normalized(:, 3) - 2 * normalized(:, 1);
    spread = std(s2);
    if spread <= 1e-12
        continue
    end
    h = s1 + (std(s1) / spread) * s2;
    signal(indices) = signal(indices) + (h - mean(h));
    coverage(indices) = coverage(indices) + 1;
end
if all(coverage > 0)
    pulse = signal;
end
end

function result = estimate_signal(signal, times, frameRate, team, result)
sampleCount = numel(signal);
if sampleCount < 4 || any(~isfinite(signal))
    return
end
signal = detrend(signal, 'linear');
if std(signal) <= 1e-10
    return
end

% Apply the team's frequency-domain Butterworth-shaped response with reflection.
pad = min(sampleCount - 1, round(3 * frameRate));
padded = [flipud(signal(2:pad + 1)); signal; flipud(signal(end - pad:end - 1))];
paddedCount = numel(padded);
indices = (0:paddedCount - 1)';
paddedHz = min(indices, paddedCount - indices) * frameRate / paddedCount;
highPass = zeros(paddedCount, 1);
nonzero = paddedHz > 0;
highPass(nonzero) = 1 ./ (1 + (team.band(1) ./ paddedHz(nonzero)).^(2 * team.order));
lowPass = 1 ./ (1 + (paddedHz / team.band(2)).^(2 * team.order));
filtered = real(ifft(fft(padded) .* highPass .* lowPass));
wave = filtered(pad + 1:pad + sampleCount);
if std(wave) <= 1e-10
    return
end

window = 0.5 - 0.5 * cos(2 * pi * (0:sampleCount - 1)' / (sampleCount - 1));
freq = (0:floor(sampleCount / 2))' * frameRate / sampleCount;
transformed = fft((wave - mean(wave)) .* window);
power = abs(transformed(1:numel(freq))).^2;
band = find(freq >= team.band(1) & freq <= team.band(2));
bandEnergy = sum(power(band));
if isempty(band) || bandEnergy <= eps
    return
end
raw = fft(signal .* window);
rawPower = abs(raw(1:numel(freq))).^2;
if sum(rawPower(band)) / max(sum(rawPower), eps) < team.minimumBandFraction
    return
end

[~, offset] = max(power(band));
peak = band(offset);
peakHz = freq(peak);
if peak > band(1) && peak < band(end)
    neighbors = log(max(power(peak - 1:peak + 1), realmin));
    curvature = neighbors(1) - 2 * neighbors(2) + neighbors(3);
    if curvature < -eps
        delta = max(-0.5, min(0.5, 0.5 * (neighbors(1) - neighbors(3)) / curvature));
        peakHz = peakHz + delta * frameRate / sampleCount;
    end
end
nearPeak = abs(freq(band) - peakHz) <= team.qualityHalfWidth;
result.quality = sum(power(band(nearPeak))) / bandEnergy;
result.times = times;
result.wave = wave;
if result.quality < team.minimumQuality
    result.status = "low";
else
    result.bpm = 60 * peakHz;
    result.status = "ok";
end
end

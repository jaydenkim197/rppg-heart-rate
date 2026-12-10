function bonus_selftest()
%BONUS_SELFTEST Verify independent pulse streams and conservative ID handling.

times = (0:1/20:12)';
config = struct('WindowSeconds', 12, 'MinWindowSeconds', 8, ...
    'MinimumFrameRate', 10, 'MaxGapSeconds', 0.5);
boxes = [30 50 90 94; 250 50 92 94];
[tracks, nextId] = bonus_track_faces([], boxes, 0, 1, 0.75);
expected = [72 102];
actual = NaN(size(expected));
for index = 1:2
    pulse = sin(2 * pi * (expected(index) / 60) * times);
    rgb = [130+0.1*pulse, 100+2*pulse, 92-0.7*pulse];
    tracks(index).times = times;
    tracks(index).rgb = repmat(rgb, 1, 1, 3);
end

[tracks, ~] = bonus_track_faces(tracks, flipud(boxes + [3 1 0 0]), 0.2, nextId, 0.75);
assert(isequal([tracks.id], [1 2]), 'Changed detection order swapped face IDs.');
for index = 1:2
    result = bonus_estimate_window(tracks(index).times, tracks(index).rgb, config);
    actual(index) = result.bpm;
    assert(result.status == "high" && abs(result.bpm-expected(index)) < 1, ...
        'An isolated input did not produce the expected BPM.');
    assert(result.validRoiCount == 3 && abs(result.waveTimes(end)-times(end)) < 1e-6, ...
        'All three regions and an observed-time waveform are required.');
end
result = bonus_estimate_window(times(1:80), tracks(1).rgb(1:80, :, :), config);
assert(result.status == "collecting" && isnan(result.bpm), 'Warm-up emitted a BPM.');

near = [30 50 90 94; 90 50 90 94];
[tracks, nextId] = bonus_track_faces([], near, 0, 1, 0.75);
assert(numel(tracks) == 2, 'Separated detections need independent identities.');
[tracks, nextId] = bonus_track_faces(tracks, [60 50 90 94], 0.1, nextId, 0.75);
assert(isempty(tracks), 'Ambiguous merging should retire both affected identities.');
[tracks, ~] = bonus_track_faces(tracks, near, 0.2, nextId, 0.75);
assert(isequal([tracks.id], [3 4]) && all(arrayfun(@(x) isempty(x.rgb), tracks)), ...
    'Faces that separate after an ambiguous merge need fresh histories.');

fprintf('PASS: independent Method D inputs %.0f and %.0f BPM -> %.3f and %.3f BPM.\n', ...
    expected(1), expected(2), actual(1), actual(2));
disp('PASS: warm-up, stable detection ordering, and fresh IDs after ambiguous overlap.');
end

function clip = load_face_rgb_observations(path, regions)
%LOAD_FACE_RGB_OBSERVATIONS Check and load original-pixel ROI frame observations.
observations = readtable(path,'Delimiter',',','TextType','string');
require_columns(observations,{'frame_index','time_s'});
count = height(observations);
time_s = observations.time_s;
index = observations.frame_index;
if count < 2 || ~isnumeric(time_s) || any(~isfinite(time_s)) || any(diff(time_s) <= 0) ...
        || ~isnumeric(index) || ~ismember(index(1),[0 1]) || any(diff(index) ~= 1)
    error('rppg:InvalidDetectorFrameOrder','Frame indices and native presentation times must be ordered.');
end
raw_rgb = NaN(count,3,3);
pixel_counts = zeros(count,3);
roi_valid = false(count,3);
for r = 1:numel(regions)
    prefix = string(regions{r}) + "_";
    columns = cellstr(prefix + ["r","g","b","pixels","valid"]);
    require_columns(observations, columns);
    raw_rgb(:,:,r) = numbers(observations,columns(1:3));
    pixel_counts(:,r) = numbers(observations,columns(4));
    valid = ismember(lower(string(observations.(columns{5}))), ["1","true"]);
    values = raw_rgb(:,:,r);
    invalid = ~isfinite(pixel_counts(:,r)) | pixel_counts(:,r) < 1 ...
        | pixel_counts(:,r) ~= fix(pixel_counts(:,r)) | any(~isfinite(values) | values < 0 | values > 255,2);
    if any(valid & invalid)
        error('rppg:InvalidDetectorRgb','A valid observation must contain finite raw RGB and positive pixel count.');
    end
    roi_valid(:,r) = valid;
    raw_rgb(~valid,:,r) = NaN;
    pixel_counts(~valid,r) = 0;
end
clip = struct('time_s',time_s, 'raw_rgb',raw_rgb, 'pixel_counts',pixel_counts, ...
    'roi_valid',roi_valid, 'valid',any(roi_valid,2));
end

function values = numbers(t, columns)
values = NaN(height(t),numel(columns));
for k = 1:numel(columns)
    value = t.(columns{k});
    if isnumeric(value)
        values(:,k) = double(value);
    else
        values(:,k) = str2double(string(value));
    end
end
end

function require_columns(t, columns)
if ~all(ismember(columns,t.Properties.VariableNames))
    error('rppg:InvalidDetectorColumns','The observations or manifest are missing required columns.');
end
end

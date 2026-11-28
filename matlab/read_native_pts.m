function [expected,boundary] = read_native_pts(path,interval)
%READ_NATIVE_PTS Load the original presentation times and first excluded frame.
try
    data = readtable(path,'Delimiter',',');
    pts = data.pts_s;
    assert(numel(pts) >= 2 && all(isfinite(pts)) && pts(1) == 0 && all(diff(pts) > 0) ...
        && pts(end) >= interval(2) && isequal(data.frame_index,(1:height(data))'));
catch
    error('rppg:UnusablePtsSidecar','The native frame presentation table is incomplete or invalid.');
end
expected = pts(pts >= interval(1) & pts < interval(2));
boundary = pts(find(pts >= interval(2),1));
end

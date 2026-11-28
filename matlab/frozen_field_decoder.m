function decoder = frozen_field_decoder(freeze)
%FROZEN_FIELD_DECODER Resolve the pinned field executable without a machine-specific path.
decoder = struct();
if ~isfield(freeze,'field_decoder')
    return
end
pin = freeze.field_decoder;
requested = string(pin.acceleration);
file = string(getenv('RPPG_FIELD_FFMPEG'));
digest = lower(string(pin.sha256));
assert(string(pin.name) == "ffmpeg_native_pts_rgb24" ...
    && ismember(requested,["cuda","none"]) && ~isempty(regexp(digest,'^[0-9a-f]{64}$','once')) ...
    && isfile(file), 'rppg:InvalidFieldDecoderPin', ...
    'Set RPPG_FIELD_FFMPEG to the pinned FFmpeg executable before field decode.');
assert(NET.isNETSupported,'rppg:MissingDotNet','The pinned Windows field reader needs MATLAB .NET support.');
stream = System.IO.File.OpenRead(char(file));
close_stream = onCleanup(@() stream.Dispose()); %#ok<NASGU>
algorithm = System.Security.Cryptography.SHA256.Create();
close_algorithm = onCleanup(@() algorithm.Dispose()); %#ok<NASGU>
actual = lower(string(reshape(dec2hex(uint8(algorithm.ComputeHash(stream)),2)',1,[])));
assert(actual == digest,'rppg:FieldDecoderHashMismatch','The field decoder executable differs from the frozen version.');
decoder = struct('path',file,'acceleration',requested);
end

classdef FieldPtsReader < handle
    %FIELDPTSREADER Stream displayed RGB and verify FFmpeg's emitted frame PTS.
    properties (SetAccess=private)
        CurrentTime = 0
        Duration
        FrameRate
    end

    properties (Access=private)
        expected
        display_size
        index = 1
        process
        stream
        buffer
        diagnostic
    end

    methods
        function obj = FieldPtsReader(video_file, decoder, expected, display_size)
            obj.expected = expected(:);
            obj.display_size = double(reshape(display_size,1,[]));
            assert(~isempty(expected) && expected(1) == 0 && all(isfinite(expected)) ...
                && all(diff(expected) > 0), 'rppg:UnusablePtsSidecar','Expected an ordered zero-based native timeline.');
            validateattributes(obj.display_size,{'double'},{'integer','positive','size',[1,2]});
            obj.Duration = expected(end);
            if numel(expected) > 1
                obj.FrameRate = 1/median(diff(expected));
            else
                obj.FrameRate = NaN;
            end
            args = ["-hide_banner","-nostdin","-nostats","-xerror","-threads","2"];
            if decoder.acceleration ~= "none"
                args = [args,"-hwaccel",decoder.acceleration];
            end
            args = [args,"-copyts","-i",string(video_file),"-map","0:v:0","-an","-sn","-dn", ...
                "-filter_threads","1","-vf","sidedata=mode=delete,format=rgb24,showinfo=checksum=0", ...
                "-frames:v",string(numel(expected)),"-fps_mode","passthrough", ...
                "-c:v","rawvideo","-threads","1","-f","rawvideo","pipe:1"];
            quote = string(char(34));
            assert(~any(contains(args,quote)),'rppg:InvalidFieldPath','Invalid quote in decoder arguments.');
            start_info = System.Diagnostics.ProcessStartInfo();
            start_info.FileName = char(decoder.path);
            start_info.Arguments = char(join(quote+args+quote," "));
            start_info.UseShellExecute = false;
            start_info.CreateNoWindow = true;
            start_info.RedirectStandardOutput = true;
            start_info.RedirectStandardError = true;
            obj.buffer = NET.createArray('System.Byte',3*prod(obj.display_size));
            obj.process = System.Diagnostics.Process.Start(start_info);
            obj.stream = obj.process.StandardOutput.BaseStream;
            obj.diagnostic = obj.process.StandardError.ReadToEndAsync();
        end

        function available = hasFrame(obj)
            available = obj.index <= numel(obj.expected);
        end

        function frame = readFrame(obj)
            assert(obj.hasFrame(),'rppg:DecodedPtsMismatch','Read beyond the verified window boundary.');
            bytes = 3*prod(obj.display_size);
            offset = 0;
            while offset < bytes
                received = obj.stream.Read(obj.buffer,offset,bytes-offset);
                if received == 0
                    error('rppg:DecodedPtsMismatch','Decoder ended before all expected RGB frames arrived.');
                end
                offset = offset+double(received);
            end
            pixels = uint8(obj.buffer);
            frame = permute(reshape(pixels,[3,obj.display_size(2),obj.display_size(1)]),[3,2,1]);
            obj.index = obj.index+1;
            if obj.hasFrame()
                obj.CurrentTime = obj.expected(obj.index);
            else
                obj.CurrentTime = Inf;
            end
        end

        function max_difference = finish(obj)
            assert(~obj.hasFrame(),'rppg:DecodedPtsMismatch','The decoder boundary RGB frame was not read.');
            last_byte = obj.stream.ReadByte();
            obj.process.WaitForExit();
            assert(last_byte < 0 && obj.process.ExitCode == 0,'rppg:DecodedPtsMismatch', ...
                'The decoder returned extra data or did not complete successfully.');
            log = char(obj.diagnostic.Result);
            times = regexp(log,'config in time_base: (\d+)/(\d+)','tokens');
            assert(numel(times) == 1,'rppg:DecodedPtsMismatch','One native decoder time base is required.');
            rate = str2double(times{1});
            records = regexp(log,'\]\s+n:\s*(\d+)\s+pts:\s*([+-]?\d+)[^\r\n]*?\s+s:(\d+)x(\d+)', 'tokens');
            n = numel(obj.expected);
            assert(numel(records) >= n,'rppg:DecodedPtsMismatch','Decoder PTS entries are missing.');
            values = str2double(vertcat(records{1:n}));
            max_difference = max(abs(values(:,2)*(rate(1)/rate(2))-obj.expected));
            assert(isequal(values(:,1),(0:n-1)') && all(values(:,3:4) == fliplr(obj.display_size),'all') ...
                && max_difference <= 1e-6,'rppg:DecodedPtsMismatch', ...
                'Decoded frame order, displayed shape or timestamp differs from the native MOV sidecar.');
        end

        function delete(obj)
            if ~isempty(obj.process)
                if ~obj.process.HasExited
                    obj.process.Kill();
                    obj.process.WaitForExit();
                end
                obj.process.Dispose();
            end
        end
    end
end

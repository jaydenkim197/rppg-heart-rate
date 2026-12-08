function [instant, tracked, state] = recovery_spectral_peak(signal, boxes, times, endpoint, state, settings, design)
%RECOVERY_SPECTRAL_PEAK Score measured POS peaks using space, motion, and past observations.
% Contact PPG and Watch data are deliberately absent from this interface.
if nargin == 0
    selftest();
    return
end
available = true(1,size(signal.values,2));
br = signal;
br.method = 'POS';
for index = numel(available):-1:1
    br.values = signal.values(:,index);
    regions(index) = estimate_hr(br,settings); %#ok<AGROW>
    available(index) = strcmp(regions(index).status,'ok');
end
instant = failure("insufficient_spectral_regions");
tracked = instant;
if nnz(available) < design.region_minimum
    return
end
regions = regions(available);
frequency = regions(1).frequency_hz;
band = frequency >= settings.heart_band_hz(1) & frequency <= settings.heart_band_hz(2);
frequency = frequency(band);
spectra = [regions.power];
resolution = regions(1).fs / numel(regions(1).time_s);
distance = design.max_peak_distance_in_unpadded_bins * resolution;
[joint, support] = observations(frequency,spectra(band,:),distance,design);
geometry = motion_peak_strength(regions(1).time_s,boxes,times,band,frequency,distance,settings,design);
at_motion_peak = geometry >= design.motion_band_concentration_at_peak;
joint(at_motion_peak) = joint(at_motion_peak) * design.motion_score_multiplier;
instant = choose_peak(frequency,joint,support,at_motion_peak,distance,design);

interval = endpoint-state.time;
if isfinite(state.bpm) && interval > 0 && interval <= design.prior_max_windows*design.delta_step_s
    scale = design.temporal_scale_bpm_per_update * interval/design.delta_step_s;
    proximity = exp(-0.5*((60*frequency-state.bpm)/scale).^2);
    joint = joint .* (design.temporal_floor_multiplier+(1-design.temporal_floor_multiplier)*proximity);
end
tracked = choose_peak(frequency,joint,support,at_motion_peak,distance,design);
if isfinite(tracked.bpm)
    state = struct('bpm',tracked.bpm,'time',endpoint);
end
end

function [score,support] = observations(frequency,power,distance,design)
score = zeros(size(frequency));
support = score;
for region = 1:size(power,2)
    p = power(:,region);
    peaks = local_peaks(p);
    strong = peaks(p(peaks) >= max(p)*design.region_relative_peak_amplitude^2);
    for bin = strong'
        nearby = abs(frequency-frequency(bin)) <= distance;
        concentration = sum(p(nearby))/sum(p);
        if concentration >= design.region_minimum_band_concentration
            support(bin) = support(bin)+1;
        end
    end
end
% Centers must be actual local ROI peaks. Measure support from all ROIs at
% the same center and favor amplitude near that center over a broad band.
for bin = find(support > 0)'
    qualifying = false(1,size(power,2));
    strength = zeros(size(qualifying));
    nearby = abs(frequency-frequency(bin)) <= distance;
    for region = 1:size(power,2)
        p = power(:,region);
        peaks = local_peaks(p);
        concentration = sum(p(nearby))/sum(p);
        qualifying(region) = any(nearby(peaks) & p(peaks) >= max(p)*design.region_relative_peak_amplitude^2) ...
            && concentration >= design.region_minimum_band_concentration;
        strength(region) = concentration*sqrt(p(bin)/max(p));
    end
    support(bin) = nnz(qualifying);
    if support(bin) >= design.region_minimum
        score(bin) = sum(strength(qualifying))/size(power,2);
    end
end
end

function strength = motion_peak_strength(sample_time,boxes,box_time,band,frequency,radius,settings,design)
strength = zeros(size(frequency));
count = numel(sample_time);
taper = 0.54-0.46*cos(2*pi*(0:count-1)'/(count-1));
nfft = count*settings.fft_padding_factor;
for region = 1:size(boxes,3)
    center = boxes(:,1:2,region)+boxes(:,3:4,region)/2;
    if any(~isfinite(center),'all')
        continue
    end
    if ~isequal(sample_time,box_time)
        center = interp1(box_time,center,sample_time,'linear');
    end
    if any(~isfinite(center),'all')
        continue
    end
    for axis = 1:2
        position = detrend(center(:,axis));
        if sqrt(mean(position.^2)) < design.motion_minimum_rms_px
            continue
        end
        p = abs(fft(position.*taper,nfft)).^2;
        p = p(1:floor(nfft/2)+1);
        total = sum(p);
        p = p(band);
        if total <= 0 || isempty(p)
            continue
        end
        for bin = local_peaks(p)'
            nearby = abs(frequency-frequency(bin)) <= radius;
            concentration = sum(p(nearby))/total;
            strength(nearby) = max(strength(nearby),concentration);
        end
    end
end
end

function selected = choose_peak(frequency,score,support,at_motion_peak,radius,design)
selected = failure("no_shared_spectral_peak");
[best,choice] = max(score);
if best <= 0
    return
end
second = max([0; score(abs(frequency-frequency(choice)) > radius)]);
selected.margin = (best-second)/best;
selected.support = support(choice);
if at_motion_peak(choice)
    selected.reason = "geometry_linked_dominant_peak";
    return
end
if selected.margin < design.isolated_bin_margin
    selected.reason = "ambiguous_shared_spectral_peaks";
    return
end
selected.reason = "";
selected.bpm = frequency(choice)*60;
end

function peaks = local_peaks(power)
peaks = find(power >= [0;power(1:end-1)] & power > [power(2:end);0]);
end

function selected = failure(reason)
selected = struct('bpm',NaN,'reason',reason,'margin',NaN,'support',0);
end

function selftest()
root = fileparts(fileparts(mfilename('fullpath')));
addpath(fullfile(root,'matlab'));
design = jsondecode(fileread(fullfile(root,'configs','recovery-spectral-development-v1.json')));
plan = jsondecode(fileread(fullfile(root,design.base_plan)));
design.delta_step_s = plan.delta_step_s;
freeze = jsondecode(fileread(fullfile(root,plan.method_d_config)));
settings = config();
method = freeze.candidates(strcmp({freeze.candidates.name},'frozen_D_roi_pos'));
for field = string(fieldnames(method.overrides))'
    settings.(field) = method.overrides.(field);
end
t = (0:299)'/30;
true_pulse = sin(2*pi*1.8*t);
artifact = sin(2*pi*1.05*t);
state = struct('bpm',NaN,'time',-Inf);
signal = struct('time_s',t,'method','D','values',repmat(true_pulse,1,3));
boxes = repmat(reshape([10 10 8 8],1,4,1),numel(t),1,3);
[a,b,state] = recovery_spectral_peak(signal,boxes,t,30,state,settings,design);
assert(abs(a.bpm-108) <= 1.5 && a.bpm == b.bpm,'Clean shared spectral peak was lost.');
signal.values = [true_pulse,artifact,NaN(size(t))];
[~,b,skipped] = recovery_spectral_peak(signal,boxes,t,35,state,settings,design);
assert(isnan(b.bpm) && isequal(state,skipped),'Separated peaks should fail without a BPM average.');
signal.values = repmat(true_pulse+1.15*artifact,1,3);
boxes(:,1,:) = boxes(:,1,:)+repmat(2*artifact,1,1,3);
[a,b] = recovery_spectral_peak(signal,boxes,t,35,state,settings,design);
assert(abs(a.bpm-108) <= 1.5 && abs(b.bpm-108) <= 1.5,'Geometry-linked periodic artifact was not suppressed.');
signal.values = repmat(artifact,1,3);
[~,b] = recovery_spectral_peak(signal,boxes,t,40,state,settings,design);
assert(isnan(b.bpm) && b.reason == "geometry_linked_dominant_peak",'Motion-only ridge should not be published.');
boxes(:,1,:) = 10;
[~,b] = recovery_spectral_peak(signal,boxes,t,50,state,settings,design);
assert(abs(b.bpm-63) <= 1.5,'Previous observation should expire and permit reacquisition.');
fprintf('recovery_spectral_peak selftest passed\n');
end

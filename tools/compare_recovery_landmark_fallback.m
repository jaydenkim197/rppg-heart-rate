function report = compare_recovery_landmark_fallback(design_name)
%COMPARE_RECOVERY_LANDMARK_FALLBACK Score missing-window fallbacks on registered development data.
arguments
    design_name (1,1) string {mustBeMember(design_name,["recovery-landmark-fallback", ...
        "recovery-landmark-fallback-same-window","recovery-landmark-fallback-causal"])} = "recovery-landmark-fallback"
end
root = fileparts(fileparts(mfilename('fullpath')));
design = jsondecode(fileread(fullfile(root,'configs',design_name+"-v1.json")));
colors = readtable(fullfile(root,'results','recovery-roi-color-interaction','predictions.csv'), ...
    'TextType','string');
base = readtable(fullfile(root,'results','recovery-spectral-development','predictions.csv'), ...
    'TextType','string');
base = base(ismember(base.method,["D30","D10"]),:);
keys = {'subject','end_s','reference_bpm'};
fields = {'subject','end_s','width_s','method','reference_bpm','predicted_bpm','failure_reason'};
rows = base(:,fields);
choices = table();
names = strings(1,numel(design.ordered_candidates));
for index = 1:numel(names)
    order = reshape(string(design.ordered_candidates{index}),1,[]);
    names(index) = join(order,"_then_");
    if isfield(design,'maximum_preferred_change_bpm')
        names(index) = names(index)+"_causal";
    end
    combined = sortrows(colors(colors.method == order(1),fields),{'subject','end_s'});
    chosen = repmat("no_valid_estimate",height(combined),1);
    chosen(isfinite(combined.predicted_bpm)) = order(1);
    reasons = order(1)+"="+outcome(combined);
    observed_bpm = combined.predicted_bpm;
    combined.method(:) = names(index);
    for source = order(2:end)
        fallback = sortrows(base(base.method == source,fields),{'subject','end_s'});
        assert(isequaln(combined(:,keys),fallback(:,keys)), ...
            'rppg:RecoveryFallbackReference','Candidate and fallback must share the same analysis endpoints and reference.');
        replacement = ~isfinite(combined.predicted_bpm) & isfinite(fallback.predicted_bpm);
        combined.predicted_bpm(replacement) = fallback.predicted_bpm(replacement);
        combined.failure_reason(replacement) = fallback.failure_reason(replacement);
        chosen(replacement) = source;
        reasons = reasons+" | "+source+"="+outcome(fallback);
        observed_bpm = [observed_bpm,fallback.predicted_bpm]; %#ok<AGROW>
    end
    if isfield(design,'maximum_preferred_change_bpm')
        [combined,chosen] = prefer_observed_continuity(combined,chosen,observed_bpm,order,design);
    end
    chosen_table = table(combined.subject,combined.end_s,combined.method,chosen,reasons, ...
        'VariableNames',{'subject','end_s','method','selected_source','component_status'});
    choices = [choices;chosen_table]; %#ok<AGROW>
    rows = [rows;combined]; %#ok<AGROW>
end
report = validate_recovery_signal_holdout('summarize-development',rows,names);
gains = ismember(report.gates.labels,["common_mae_gain_bpm","common_delta_mae_gain_bpm"]);
passed = false(size(names));
minimum_gain = NaN(size(names));
for index = 1:numel(names)
    matches = report.gates.candidate == names(index);
    passed(index) = all(report.gates.pass(matches));
    minimum_gain(index) = min(report.gates.observed(matches & gains));
end
report.selected = "";
if any(passed)
    eligible = find(passed);
    [~,position] = max(minimum_gain(eligible));
    report.selected = names(eligible(position));
end
out = fullfile(root,'results',design_name);
if ~isfolder(out), mkdir(out); end
writetable(rows,fullfile(out,'predictions.csv'));
writetable(choices,fullfile(out,'selected_sources.csv'));
writetable(report.metrics,fullfile(out,'metrics.csv'));
writetable(report.gates,fullfile(out,'gates.csv'));
writetable(report.subject_metrics,fullfile(out,'subject_metrics.csv'));
fprintf('Recovery fallback development winner: %s\n',report.selected);
disp(report.metrics(:,{'method','comparison_baseline','valid_pct','common_mae_bpm','common_delta_mae_bpm'}));
end

function [combined,chosen] = prefer_observed_continuity(combined,chosen,observed,order,design)
for row = 2:height(combined)
    adjacent = combined.subject(row) == combined.subject(row-1) ...
        && combined.end_s(row)-combined.end_s(row-1) == design.endpoint_step_s;
    previous = combined.predicted_bpm(row-1);
    leading = combined.predicted_bpm(row);
    if ~adjacent || ~isfinite(previous) || ~isfinite(leading) ...
            || abs(leading-previous) <= design.maximum_preferred_change_bpm
        continue
    end
    preferred = find(abs(observed(row,:)-previous) <= design.maximum_preferred_change_bpm,1);
    if ~isempty(preferred)
        combined.predicted_bpm(row) = observed(row,preferred);
        chosen(row) = order(preferred);
    end
end
end

function status = outcome(rows)
status = string(rows.failure_reason);
status(ismissing(status) | strlength(status) == 0) = "failure_reason_missing";
status(isfinite(rows.predicted_bpm)) = "ok";
end

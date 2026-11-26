#!/bin/bash
# write-result.sh EXIT_CODE | clear — machine-readable end of a ralph run.
#
# Called by ralph-loop.sh from its EXIT trap (never by the agent). Writes, into the evidence directory:
#   result.json        what happened (exit code, reason, verdict, counts, ...)
#   verify-report.md   the last acceptance report, or a note that none was produced
# `clear` removes both at startup so a stale result is never read as the current one.
#
# Inputs (environment, all optional):
#   RESULT_REASON              overrides the reason derived from the exit code (e.g. usage_limit for exit 6)
#   RALPH_VERIFY_STATE         PASS | FAIL | NONE  (NONE: the final verification did not run)
#   RALPH_VERIFY_REPORT_FILE   file holding the printed acceptance report
#   RESULT_ITERATIONS, RESULT_COST, RALPH_AGENT
#   RESULT_STARTED             epoch seconds when the run started (-> started_at and duration_s)
#
# It never fails: a problem here must not change the loop's exit code.
GATES_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
. "$GATES_DIR/common.sh" 2>/dev/null # its last command may return 1 (RALPH_NO_EXT), so check the function instead of the status
type evidence_dir >/dev/null 2>&1 || exit 0

EVID=$(evidence_dir 2>/dev/null) || exit 0
[ -n "$EVID" ] || exit 0

if [ "${1:-}" = "clear" ]; then
    rm -f "$EVID/result.json" "$EVID/verify-report.md" 2>/dev/null
    exit 0
fi

code=${1:-}
case "$code" in '' | *[!0-9]*) exit 0 ;; esac
command -v jq >/dev/null 2>&1 || exit 0

case "$code" in
0) reason=complete ;;
1) reason=no_plan ;;
2) reason=blocked ;;
3) reason=max_iterations ;;
4) reason=max_cost ;;
5) reason=complete_with_warnings ;;
6) reason=env_error ;;
7) reason=no_progress ;;
8) reason=wrong_branch ;;
*) reason=agent_error ;;
esac
[ -n "${RESULT_REASON:-}" ] && reason=$RESULT_REASON

verify=${RALPH_VERIFY_STATE:-NONE}
case "$verify" in PASS | FAIL | NONE) ;; *) verify=NONE ;; esac

report=${RALPH_VERIFY_REPORT_FILE:-}
met="" total="" c_met="" c_unmet="" c_unproven=""
if [ -n "$report" ] && [ -s "$report" ]; then
    # VERIFY agent format: "Coverage: X/Y deliverables fully met" and "Criteria: A ✓ / B ✗ / C ?"
    # verify.sh format:    "Deliverables closed: X/Y"
    line=$(sed -nE 's/^Coverage:[[:space:]]*([0-9]+)\/([0-9]+).*/\1 \2/p' "$report" | tail -n 1)
    [ -n "$line" ] || line=$(sed -nE 's/^Deliverables closed:[[:space:]]*([0-9]+)\/([0-9]+).*/\1 \2/p' "$report" | tail -n 1)
    [ -n "$line" ] && read -r met total <<<"$line"
    line=$(sed -nE 's/^Criteria:[[:space:]]*([0-9]+)[^0-9]+([0-9]+)[^0-9]+([0-9]+).*/\1 \2 \3/p' "$report" | tail -n 1)
    [ -n "$line" ] && read -r c_met c_unmet c_unproven <<<"$line"
    if [ -z "$c_met" ]; then
        # No summary line: count the audit table rows ("AC<n> | STATUS | evidence", grouped under "Deliverable N:"). Fails closed: only
        # a bare MET (any case, any emphasis) is met; NOT MET is unmet; anything else (UNPROVEN, PENDING, BLOCKED, "MET (partial)", an
        # unknown word) is unproven.
        rows=$(awk '
            function cls(s) { s = toupper(s); gsub(/[*`_]/, "", s); gsub(/^[ \t]+|[ \t]+$/, "", s); if (s ~ /NOT MET/) return "u"; if (s == "MET") return "m"; return "p" }
            /^[ \t]*Deliverable[ \t]+[0-9]+/ { cur = $2 + 0; ids[cur] = 1; next }
            {
                n = split($0, f, "|")
                for (i = 1; i < n; i++) if (f[i] ~ /^[ \t]*(D[0-9]+[ \t]+)?AC[0-9]+[ \t]*$/) {
                    if (match(f[i], /D[0-9]+/)) { cur = substr(f[i], RSTART + 1, RLENGTH - 1) + 0; ids[cur] = 1 }
                    c = cls(f[i + 1]); tot[c]++; found++
                    if (cur > 0) { rowsin[cur]++; if (c != "m") bad[cur] = 1 }
                    break
                }
            }
            END {
                if (!found) exit
                d = 0; full = 0
                for (k in ids) { d++; if (rowsin[k] > 0 && !bad[k]) full++ }
                printf "%d %d %d %s %s\n", tot["m"], tot["u"], tot["p"], (d > 0 ? d : ""), (d > 0 ? full : "")
            }' "$report")
        if [ -n "$rows" ]; then
            read -r c_met c_unmet c_unproven d_total d_met <<<"$rows"
            [ -z "$total" ] && [ -n "$d_total" ] && { total=$d_total; met=$d_met; }
        fi
    fi
fi

# The criteria that are not met, for whoever plans the next round: [{deliverable, ac, status, note}]. Same fail-closed rule:
# anything but a bare MET is listed ("unmet" for NOT MET, "unproven" otherwise). deliverable is null when the rows name none.
unmet_json="[]"
if [ -n "$report" ] && [ -s "$report" ]; then
    unmet_json=$(awk -F'|' '
        function cls(s) { s = toupper(s); gsub(/[*`_]/, "", s); gsub(/^[ \t]+|[ \t]+$/, "", s); if (s ~ /NOT MET/) return "unmet"; if (s == "MET") return "met"; return "unproven" }
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        /^[ \t]*Deliverable[ \t]+[0-9]+/ { split($0, w, /[ \t:]+/); for (k in w) if (w[k] ~ /^[0-9]+$/) { cur = w[k]; break }; next }
        {
            for (i = 1; i < NF; i++) if ($i ~ /^[ \t]*(D[0-9]+[ \t]+)?AC[0-9]+[ \t]*$/) {
                id = trim($i); dd = cur
                if (match(id, /^D[0-9]+/)) { dd = substr(id, 2, RLENGTH - 1); sub(/^D[0-9]+[ \t]+/, "", id) }
                c = cls($(i + 1))
                if (c != "met") printf "%s\t%s\t%s\t%s\n", dd, substr(id, 3), c, trim($(i + 2))
                break
            }
        }' "$report" | jq -R -s -c 'split("\n") | map(select(. != "") | split("\t")) | map({deliverable: (.[0] | if . == "" then null else tonumber end), ac: (.[1] | tonumber), status: .[2], note: (.[3] // "")})' 2>/dev/null) || unmet_json="[]"
    [ -n "$unmet_json" ] || unmet_json="[]"
fi

plan=$(ls -t ACTION_PLAN_[0-9]*.md 2>/dev/null | head -n 1)
cost=""
[ "${RALPH_AGENT:-}" = "claude" ] && cost=${RESULT_COST:-}
sha=$(git rev-parse --verify -q HEAD 2>/dev/null)
started="" duration=""
case "${RESULT_STARTED:-}" in
'' | *[!0-9]*) ;;
*)
    started=$(date -u -r "$RESULT_STARTED" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$RESULT_STARTED" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
    duration=$(($(date +%s) - RESULT_STARTED))
    ;;
esac

mkdir -p "$EVID" 2>/dev/null || exit 0
tmp=$(mktemp "$EVID/.result-XXXXXX" 2>/dev/null) || exit 0
if jq -n \
    --argjson code "$code" --arg reason "$reason" --arg verify "$verify" \
    --arg met "$met" --arg total "$total" --arg cmet "$c_met" --arg cunmet "$c_unmet" --arg cunproven "$c_unproven" \
    --argjson unmet "$unmet_json" --arg envreason "${RESULT_ENV_REASON:-}" --arg iterations "${RESULT_ITERATIONS:-}" --arg cost "$cost" --arg agent "${RALPH_AGENT:-}" \
    --arg sha "$sha" --arg plan "$plan" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg started "$started" --arg duration "$duration" '
    def num: if . == "" then null else (tonumber? // null) end;
    def str: if . == "" then null else . end;
    {
        schema_version: 1,
        exit_code: $code,
        reason: $reason,
        verify_result: $verify,
        deliverables_met: ($met | num),
        deliverables_total: ($total | num),
        criteria_met: ($cmet | num),
        criteria_unmet: ($cunmet | num),
        criteria_unproven: ($cunproven | num),
        iterations: ($iterations | num),
        cost_usd: ($cost | num),
        agent: ($agent | str),
        head_sha: ($sha | str),
        plan_file: ($plan | str),
        started_at: ($started | str),
        duration_s: ($duration | num),
        env_reason: ($envreason | str),
        unmet: $unmet,
        finished_at: $finished
    }' >"$tmp" 2>/dev/null; then
    mv -f "$tmp" "$EVID/result.json"
else
    rm -f "$tmp"
fi

if [ -n "$report" ] && [ -s "$report" ]; then
    cp "$report" "$EVID/verify-report.md" 2>/dev/null
else
    printf 'No acceptance report was produced in this run (exit code %s, reason %s).\n' "$code" "$reason" >"$EVID/verify-report.md" 2>/dev/null
fi
exit 0

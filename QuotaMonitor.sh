#!/bin/bash
#=============================================================================
# HPC Quota Monitor for NYU Ultraviolet
# Checks lab quotas, saves daily reports, and flags warnings/errors.
# Sends a weekly summary email on a configurable day (default: Monday).
# Sends an immediate alert email if any lab hits the error threshold.
# Supports generalized combined-lab block-quota checks (optional).
# Appends to a TSV tracking file every week on the configured day.
#
# Mail dispatch:
#   - Uses `mailx` to send mail. Each EMAIL_RECIPIENTS entry is its own
#     argument. s-nail rejects a single comma-joined recipient string.
#   - LOGIN_NODES is a bash array of one or more login-node hostnames.
#     When the script is not already running on one of those hosts
#     (for example under scrontab on a compute node), it SSHes to each
#     entry in order until mailx accepts the message.
#   - An empty LOGIN_NODES array sends mail locally.
#   - LOGIN_NODE is ignored. A warning is written to the run log if it is set.
#
# Run log (cron.log):
#   - Path defaults to ${REPORT_DIR}/cron.log; override via RUN_LOG in config.
#   - Each run appends a RUN START line, MAIL SENT/FAIL lines, a RUN END line,
#     and any stderr output from the script (mmlsquota, ssh, mailx, etc.).
#   - Lab-quota warnings/errors are NOT written to cron.log; they live in
#     the daily report and the emails. cron.log is for actual script errors.
#=============================================================================

# ── Load Configuration ──────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/quota_monitor.conf"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: Config file not found: ${CONFIG_FILE}" >&2
    echo "Copy quota_monitor.conf.template to quota_monitor.conf and fill in your values." >&2
    exit 1
fi

source "$CONFIG_FILE"

# ── Non-sensitive Defaults (can be overridden in config) ────────────────────
RETENTION_DAYS=${RETENTION_DAYS:-30}
WARNING_THRESHOLD=${WARNING_THRESHOLD:-80}
ERROR_THRESHOLD=${ERROR_THRESHOLD:-90}
WEEKLY_EMAIL_DAY=${WEEKLY_EMAIL_DAY:-1}
TSV_TRACKING_ENABLED=${TSV_TRACKING_ENABLED:-true}
EMAIL_ENABLED=${EMAIL_ENABLED:-true}
BOX_W=${BOX_W:-72}
# One or more login hosts. Empty means send mail on this machine.
if [[ -z ${LOGIN_NODES+x} ]]; then
    declare -a LOGIN_NODES=()
fi

# Derive TSV path from REPORT_DIR if not explicitly set in config
TSV_FILE="${TSV_FILE:-${REPORT_DIR}/allweeks_tracking_quota.tsv}"

# Derive run-log path from REPORT_DIR if not explicitly set in config
RUN_LOG="${RUN_LOG:-${REPORT_DIR}/cron.log}"

# ── Ensure required binaries are on PATH ────────────────────────────────────
export PATH="/usr/lpp/mmfs/bin:$PATH"

# ── Setup ───────────────────────────────────────────────────────────────────
mkdir -p "$REPORT_DIR"
mkdir -p "$(dirname "$RUN_LOG")"

TODAY=$(date +%Y-%m-%d)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
DAY_OF_WEEK=$(date +%u)   # 1=Mon … 7=Sun
REPORT_FILE="${REPORT_DIR}/quota_report_${TODAY}.txt"

# ── Helper: append a timestamped structured line to cron.log ────────────────
log_run() {
    local msg="$1"
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$msg" >> "$RUN_LOG"
}

# ── Log run start, then send all stderr to the same cron.log ───────────────
log_run "RUN START  host=$(hostname)  script=${BASH_SOURCE[0]}"
exec 2>> "$RUN_LOG"

if [[ -n "${LOGIN_NODE:-}" ]]; then
    log_run "WARN       LOGIN_NODE is ignored (was \"${LOGIN_NODE}\"); set LOGIN_NODES instead"
    echo "WARNING: LOGIN_NODE is ignored; set LOGIN_NODES instead." >&2
fi

# Arrays to collect issues
declare -a WARNINGS=()
declare -a ERRORS=()

# Associative arrays to hold parsed values per lab (for TSV and combined check)
declare -A LAB_BLOCK_USED
declare -A LAB_BLOCK_QUOTA
declare -A LAB_BLOCK_LIMIT
declare -A LAB_FILE_USED
declare -A LAB_FILE_QUOTA
declare -A LAB_FILE_LIMIT
declare -A LAB_BLOCK_PCT
declare -A LAB_FILE_PCT

# Arrays to hold combined-check results (for TSV output)
declare -a COMBINED_LABELS=()
declare -a COMBINED_BLOCK_USED_ARR=()
declare -a COMBINED_BLOCK_TOTAL_ARR=()
declare -a COMBINED_PCT_ARR=()
declare -a COMBINED_THRESHOLD_ARR=()

# ── Helper: calculate percent (integer) ─────────────────────────────────────
calc_pct() {
    local used=$1
    local quota=$2
    if [[ "$quota" -eq 0 ]]; then
        echo 0
    else
        echo $(( (used * 100) / quota ))
    fi
}

# ── Helper: print a padded box line ─────────────────────────────────────────
box_line() {
    local border="$1"
    local text="$2"
    local text_len=${#text}
    local inner=$(( BOX_W - 2 ))
    local pad=$(( inner - text_len ))
    if (( pad < 0 )); then pad=0; fi
    printf "%s%s%*s%s\n" "$border" "$text" "$pad" "" "$border"
}

# ── Helper: print a horizontal rule ────────────────────────────────────────
box_rule() {
    local left="$1"
    local fill="$2"
    local right="$3"
    local inner=$(( BOX_W - 2 ))
    printf "%s" "$left"
    for (( i=0; i<inner; i++ )); do printf "%s" "$fill"; done
    printf "%s\n" "$right"
}

# ── Helper: print a title line inside a horizontal rule ─────────────────────
box_rule_with_text() {
    local left="$1"
    local fill="$2"
    local right="$3"
    local text="$4"
    local text_len=${#text}
    local inner=$(( BOX_W - 2 ))
    local remaining=$(( inner - text_len ))
    if (( remaining < 0 )); then remaining=0; fi
    printf "%s%s" "$left" "$text"
    for (( i=0; i<remaining; i++ )); do printf "%s" "$fill"; done
    printf "%s\n" "$right"
}

# ── Helper: join email recipients into comma-separated string ───────────────
join_emails() {
    local IFS=","
    echo "${EMAIL_RECIPIENTS[*]}"
}

# ── Helper: build a mailx command with one argument per recipient ───────────
# Arguments: subject, attachment, recipient...
# Prints a shell command. The attachment is omitted when empty or missing.
_mailx_command() {
    local subject="$1"
    local attachment="$2"
    shift 2

    local cmd="mailx -s $(printf '%q' "$subject")"
    if [[ -n "$attachment" && -f "$attachment" ]]; then
        cmd+=" -a $(printf '%q' "$attachment")"
    fi
    cmd+=" --"
    local addr
    for addr in "$@"; do
        cmd+=" $(printf '%q' "$addr")"
    done
    printf '%s' "$cmd"
}

# ── Helper: dispatch mail locally via mailx ─────────────────────────────────
# Arguments: subject, body, attachment, recipient...
_dispatch_local_mail() {
    local subject="$1"
    local body="$2"
    local attachment="$3"
    shift 3

    if ! command -v mailx &> /dev/null; then
        echo "ERROR: mailx not found on $(hostname); cannot send email." >&2
        return 127
    fi

    local mail_cmd
    mail_cmd=$(_mailx_command "$subject" "$attachment" "$@")
    echo -e "$body" | bash --noprofile --norc -c "$mail_cmd"
    return $?
}

# ── Helper: dispatch mail via ssh to a remote host (e.g., a login node) ────
# Arguments: subject, body, attachment, remote, recipient...
_dispatch_remote_mail() {
    local subject="$1"
    local body="$2"
    local attachment="$3"
    local remote="$4"
    shift 4

    local mail_cmd script remote_cmd
    mail_cmd=$(_mailx_command "$subject" "$attachment" "$@")
    # Quote the whole script once so the remote shell sees separate mailx
    # arguments. bash --noprofile --norc avoids login-node module noise.
    script="
        if ! command -v mailx >/dev/null 2>&1; then
            echo \"ERROR: mailx not found on remote host\" >&2
            exit 127
        fi
        ${mail_cmd}
    "
    remote_cmd="bash --noprofile --norc -c $(printf '%q' "$script")"

    echo -e "$body" | ssh -o BatchMode=yes \
                          -o StrictHostKeyChecking=accept-new \
                          -o ConnectTimeout=10 \
                          "$remote" "$remote_cmd"
    return $?
}

# ── Helper: true when this host is one of LOGIN_NODES ──────────────────────
_running_on_login_node() {
    local current_short="${1%%.*}"
    local node
    for node in "${LOGIN_NODES[@]}"; do
        if [[ "$current_short" == "${node%%.*}" ]]; then
            return 0
        fi
    done
    return 1
}

# ── Helper: send an email with optional attachment ──────────────────────────
# Arguments: subject, body, attachment, kind
# Recipients come from EMAIL_RECIPIENTS. kind is "weekly", "alert", or "test".
send_email() {
    local subject="$1"
    local body="$2"
    local attachment="$3"
    local kind="${4:-generic}"
    local email_to
    email_to=$(join_emails)

    if [[ ${#EMAIL_RECIPIENTS[@]} -eq 0 ]]; then
        echo "ERROR: EMAIL_RECIPIENTS is empty; mail not sent." >&2
        log_run "MAIL FAIL  kind=${kind}  rc=64  via=  to=  subject=\"${subject}\""
        return 64
    fi

    local current_host rc via
    current_host=$(hostname)
    rc=1
    via=""

    if [[ ${#LOGIN_NODES[@]} -eq 0 ]] || _running_on_login_node "$current_host"; then
        _dispatch_local_mail "$subject" "$body" "$attachment" "${EMAIL_RECIPIENTS[@]}"
        rc=$?
        via="local"
    else
        local node
        for node in "${LOGIN_NODES[@]}"; do
            _dispatch_remote_mail "$subject" "$body" "$attachment" "$node" "${EMAIL_RECIPIENTS[@]}"
            rc=$?
            if [[ $rc -eq 0 ]]; then
                via="$node"
                break
            fi
            echo "ERROR: ssh-based mail dispatch to ${node} failed (rc=${rc})." >&2
            log_run "MAIL FAIL  kind=${kind}  rc=${rc}  via=${node}  to=${email_to}  subject=\"${subject}\""
        done
        if [[ -z "$via" ]]; then
            echo "ERROR: all LOGIN_NODES failed; falling back to local dispatch on ${current_host}." >&2
            _dispatch_local_mail "$subject" "$body" "$attachment" "${EMAIL_RECIPIENTS[@]}"
            rc=$?
            via="local"
        fi
    fi

    if [[ $rc -eq 0 ]]; then
        log_run "MAIL SENT  kind=${kind}  via=${via}  to=${email_to}  subject=\"${subject}\""
    else
        log_run "MAIL FAIL  kind=${kind}  rc=${rc}  via=${via}  to=${email_to}  subject=\"${subject}\""
    fi
    return $rc
}

# ── Optional mail-path test (no quota collection, no TSV append) ────────────
if [[ "${1:-}" == "--mail-test" ]]; then
    send_email "[HPC Quota mail test] ${TODAY}" \
        "HPC quota mail-path test.\nHost: $(hostname)\nDate: ${TIMESTAMP}\n" \
        "" "test"
    mail_test_rc=$?
    log_run "RUN END    mail-test rc=${mail_test_rc}"
    exit $mail_test_rc
fi

# ── Header ──────────────────────────────────────────────────────────────────
{
    box_rule "╔" "═" "╗"
    box_line "║" "          NYU Ultraviolet HPC - Daily Quota Report"
    box_line "║" "          Generated: ${TIMESTAMP}"
    box_rule "╚" "═" "╝"
    echo ""
} > "$REPORT_FILE"

# ── Collect quota data for each lab ─────────────────────────────────────────
for labname in "${labs[@]}"; do
    data_labname="data_${labname}"

    {
        echo "──────────────────────────────────────────────────────────────────────"
        echo "  ${data_labname}"
        echo "──────────────────────────────────────────────────────────────────────"
    } >> "$REPORT_FILE"

    # Capture mmlsquota output
    quota_output=$(mmlsquota -j "$data_labname" --block-size T gpfs 2>&1)

    echo "$quota_output" >> "$REPORT_FILE"
    echo "" >> "$REPORT_FILE"

    # ── Parse the data line ──────────────────────────────────────────────
    data_line=$(echo "$quota_output" | grep -E '^gpfs\s')

    if [[ -z "$data_line" ]]; then
        echo "  WARNING: Could not parse quota output for ${data_labname}" >> "$REPORT_FILE"
        echo "" >> "$REPORT_FILE"
        WARNINGS+=("${labname}|PARSE_ERROR|Could not read quota data|N/A|N/A")
        continue
    fi

    cleaned=$(echo "$data_line" | tr '|' ' ')
    read -ra fields <<< "$cleaned"

    block_used=${fields[2]}
    block_quota=${fields[3]}
    block_limit=${fields[4]}

    file_used=${fields[7]}
    file_quota=${fields[8]}
    file_limit=${fields[9]}

    LAB_BLOCK_USED[$labname]=$block_used
    LAB_BLOCK_QUOTA[$labname]=$block_quota
    LAB_BLOCK_LIMIT[$labname]=$block_limit
    LAB_FILE_USED[$labname]=$file_used
    LAB_FILE_QUOTA[$labname]=$file_quota
    LAB_FILE_LIMIT[$labname]=$file_limit

    # ── Evaluate block (storage) usage ───────────────────────────────────
    block_pct=$(calc_pct "$block_used" "$block_quota")
    LAB_BLOCK_PCT[$labname]=$block_pct

    if [[ "$block_pct" -ge "$ERROR_THRESHOLD" ]]; then
        ERRORS+=("${labname}|STORAGE|${block_used}TB / ${block_quota}TB (${block_pct}%)|quota=${block_quota}TB|limit=${block_limit}TB")
    elif [[ "$block_pct" -ge "$WARNING_THRESHOLD" ]]; then
        WARNINGS+=("${labname}|STORAGE|${block_used}TB / ${block_quota}TB (${block_pct}%)|quota=${block_quota}TB|limit=${block_limit}TB")
    fi

    # ── Evaluate file (inode) usage ──────────────────────────────────────
    file_pct=$(calc_pct "$file_used" "$file_quota")
    LAB_FILE_PCT[$labname]=$file_pct

    if [[ "$file_pct" -ge "$ERROR_THRESHOLD" ]]; then
        ERRORS+=("${labname}|FILES|${file_used} / ${file_quota} files (${file_pct}%)|quota=${file_quota}|limit=${file_limit}")
    elif [[ "$file_pct" -ge "$WARNING_THRESHOLD" ]]; then
        WARNINGS+=("${labname}|FILES|${file_used} / ${file_quota} files (${file_pct}%)|quota=${file_quota}|limit=${file_limit}")
    fi

done

# ══════════════════════════════════════════════════════════════════════════════
#  COMBINED LAB CHECKS (block quota only) — generalized
# ══════════════════════════════════════════════════════════════════════════════
if [[ ${#COMBINED_LAB_PAIRS[@]} -gt 0 ]]; then

    {
        echo ""
        echo "══════════════════════════════════════════════════════════════════════"
        echo "  COMBINED LAB CHECKS (block storage)"
        echo "══════════════════════════════════════════════════════════════════════"
    } >> "$REPORT_FILE"

    for pair_entry in "${COMBINED_LAB_PAIRS[@]}"; do

        IFS=':' read -r clab1 clab2 ctotal cthreshold clabel <<< "$pair_entry"

        ctotal=${ctotal:-10}
        cthreshold=${cthreshold:-$ERROR_THRESHOLD}
        clabel=${clabel:-"${clab1}+${clab2}_COMBINED"}

        clab1_block=${LAB_BLOCK_USED[$clab1]:-0}
        clab2_block=${LAB_BLOCK_USED[$clab2]:-0}
        c_combined_used=$(( clab1_block + clab2_block ))
        c_combined_pct=$(calc_pct "$c_combined_used" "$ctotal")

        COMBINED_LABELS+=("$clabel")
        COMBINED_BLOCK_USED_ARR+=("$c_combined_used")
        COMBINED_BLOCK_TOTAL_ARR+=("$ctotal")
        COMBINED_PCT_ARR+=("$c_combined_pct")
        COMBINED_THRESHOLD_ARR+=("$cthreshold")

        {
            echo ""
            echo "  ── ${clabel} ──"
            echo "  ${clab1} block used : ${clab1_block} TB"
            echo "  ${clab2} block used : ${clab2_block} TB"
            echo "  Combined used       : ${c_combined_used} TB / ${ctotal} TB (${c_combined_pct}%)"
            echo "  Error threshold     : ${cthreshold}%"
            if [[ "$c_combined_pct" -ge "$cthreshold" ]]; then
                echo "  STATUS: *** ERROR — combined usage at or above threshold ***"
            elif [[ "$c_combined_pct" -ge "$WARNING_THRESHOLD" ]]; then
                echo "  STATUS: WARNING — combined usage approaching threshold"
            else
                echo "  STATUS: OK"
            fi
        } >> "$REPORT_FILE"

        if [[ "$c_combined_pct" -ge "$cthreshold" ]]; then
            ERRORS+=("${clabel}|STORAGE|${c_combined_used}TB / ${ctotal}TB (${c_combined_pct}%)|combined_quota=${ctotal}TB|N/A")
        elif [[ "$c_combined_pct" -ge "$WARNING_THRESHOLD" ]]; then
            WARNINGS+=("${clabel}|STORAGE|${c_combined_used}TB / ${ctotal}TB (${c_combined_pct}%)|combined_quota=${ctotal}TB|N/A")
        fi

    done

    echo "" >> "$REPORT_FILE"

fi

# ══════════════════════════════════════════════════════════════════════════════
#  SUMMARY REPORTS
# ══════════════════════════════════════════════════════════════════════════════
{
    echo ""
    box_rule "╔" "═" "╗"
    box_line "║" "                    SUMMARY REPORTS"
    box_rule "╚" "═" "╝"
    echo ""

    # ── ERROR report ─────────────────────────────────────────────────────
    box_rule_with_text "┌" "─" "┐" "── [ERRORS] (>=${ERROR_THRESHOLD}% capacity) "

    if [[ ${#ERRORS[@]} -eq 0 ]]; then
        box_line "│" "  None -- all labs are below error threshold."
    else
        box_line "│" "  ${#ERRORS[@]} issue(s) found:"
        box_line "│" ""
        for entry in "${ERRORS[@]}"; do
            IFS='|' read -r lab type usage quota limit <<< "$entry"
            box_line "│" "  $(printf '%-28s [%s]' "$lab" "$type")"
            box_line "│" "    Usage : ${usage}"
            box_line "│" "    Quota : ${quota}    Hard limit : ${limit}"
            box_line "│" ""
        done
    fi
    box_rule "└" "─" "┘"
    echo ""

    # ── WARNING report ───────────────────────────────────────────────────
    box_rule_with_text "┌" "─" "┐" "── [WARNINGS] (>=${WARNING_THRESHOLD}% capacity) "

    if [[ ${#WARNINGS[@]} -eq 0 ]]; then
        box_line "│" "  None -- all labs are below warning threshold."
    else
        box_line "│" "  ${#WARNINGS[@]} issue(s) found:"
        box_line "│" ""
        for entry in "${WARNINGS[@]}"; do
            IFS='|' read -r lab type usage quota limit <<< "$entry"
            box_line "│" "  $(printf '%-28s [%s]' "$lab" "$type")"
            box_line "│" "    Usage : ${usage}"
            box_line "│" "    Quota : ${quota}    Hard limit : ${limit}"
            box_line "│" ""
        done
    fi
    box_rule "└" "─" "┘"
    echo ""

    echo "Total labs checked : ${#labs[@]}"
    echo "Combined checks    : ${#COMBINED_LAB_PAIRS[@]}"
    echo "Errors             : ${#ERRORS[@]}"
    echo "Warnings           : ${#WARNINGS[@]}"
    echo ""

} >> "$REPORT_FILE"

# ── Purge reports older than RETENTION_DAYS ─────────────────────────────────
find "$REPORT_DIR" -name "quota_report_*.txt" -mtime +${RETENTION_DAYS} -delete

# ══════════════════════════════════════════════════════════════════════════════
#  TSV TRACKING FILE
# ══════════════════════════════════════════════════════════════════════════════
if [[ "$TSV_TRACKING_ENABLED" == true && "$DAY_OF_WEEK" -eq "$WEEKLY_EMAIL_DAY" ]]; then

    if [[ ! -f "$TSV_FILE" ]]; then
        printf "Date\tLab\tBlock\tBlockQuota\tBlockPercentage\tBlockThreshold\tFiles\tFileQuota\tFilePercent\tFileThreshold\tThreshold\n" > "$TSV_FILE"
    fi

    THRESHOLD_DECIMAL=$(awk "BEGIN {printf \"%.2f\", ${ERROR_THRESHOLD}/100}")

    for labname in "${labs[@]}"; do
        bu=${LAB_BLOCK_USED[$labname]:-NA}
        bq=${LAB_BLOCK_QUOTA[$labname]:-NA}
        bp=${LAB_BLOCK_PCT[$labname]:-NA}
        fu=${LAB_FILE_USED[$labname]:-NA}
        fq=${LAB_FILE_QUOTA[$labname]:-NA}
        fp=${LAB_FILE_PCT[$labname]:-NA}

        if [[ "$bp" != "NA" && "$bp" -ge "$ERROR_THRESHOLD" ]]; then bt="Yes"; else bt="No"; fi
        if [[ "$fp" != "NA" && "$fp" -ge "$ERROR_THRESHOLD" ]]; then ft="Yes"; else ft="No"; fi

        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
            "$TODAY" "$labname" "$bu" "$bq" "$bp" "$bt" "$fu" "$fq" "$fp" "$ft" "$THRESHOLD_DECIMAL" \
            >> "$TSV_FILE"
    done

    for idx in "${!COMBINED_LABELS[@]}"; do
        clabel=${COMBINED_LABELS[$idx]}
        cbu=${COMBINED_BLOCK_USED_ARR[$idx]}
        cbtotal=${COMBINED_BLOCK_TOTAL_ARR[$idx]}
        cpct=${COMBINED_PCT_ARR[$idx]}
        cthr=${COMBINED_THRESHOLD_ARR[$idx]}

        cthr_decimal=$(awk "BEGIN {printf \"%.2f\", ${cthr}/100}")
        if [[ "$cpct" -ge "$cthr" ]]; then cbt="Yes"; else cbt="No"; fi

        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
            "$TODAY" "$clabel" "$cbu" "$cbtotal" "$cpct" "$cbt" "NA" "NA" "NA" "NA" "$cthr_decimal" \
            >> "$TSV_FILE"
    done

fi

# ══════════════════════════════════════════════════════════════════════════════
#  EMAIL NOTIFICATIONS
# ══════════════════════════════════════════════════════════════════════════════
if [[ "$EMAIL_ENABLED" == true ]]; then

    EMAIL_BODY="NYU Ultraviolet HPC Quota Report\n"
    EMAIL_BODY+="Date: ${TIMESTAMP}\n"
    EMAIL_BODY+="========================================\n\n"

    if [[ ${#ERRORS[@]} -gt 0 ]]; then
        EMAIL_BODY+="ERRORS (>=${ERROR_THRESHOLD}% capacity): ${#ERRORS[@]} issue(s)\n"
        EMAIL_BODY+="----------------------------------------\n"
        for entry in "${ERRORS[@]}"; do
            IFS='|' read -r lab type usage quota limit <<< "$entry"
            EMAIL_BODY+="  Lab     : ${lab}\n"
            EMAIL_BODY+="  Type    : ${type}\n"
            EMAIL_BODY+="  Usage   : ${usage}\n"
            EMAIL_BODY+="  Quota   : ${quota}    Hard limit: ${limit}\n\n"
        done
    fi

    if [[ ${#WARNINGS[@]} -gt 0 ]]; then
        EMAIL_BODY+="WARNINGS (>=${WARNING_THRESHOLD}% capacity): ${#WARNINGS[@]} issue(s)\n"
        EMAIL_BODY+="----------------------------------------\n"
        for entry in "${WARNINGS[@]}"; do
            IFS='|' read -r lab type usage quota limit <<< "$entry"
            EMAIL_BODY+="  Lab     : ${lab}\n"
            EMAIL_BODY+="  Type    : ${type}\n"
            EMAIL_BODY+="  Usage   : ${usage}\n"
            EMAIL_BODY+="  Quota   : ${quota}    Hard limit: ${limit}\n\n"
        done
    fi

    EMAIL_BODY+="\nTotal labs checked : ${#labs[@]}\n"
    EMAIL_BODY+="Combined checks    : ${#COMBINED_LAB_PAIRS[@]}\n"
    EMAIL_BODY+="Errors             : ${#ERRORS[@]}\n"
    EMAIL_BODY+="Warnings           : ${#WARNINGS[@]}\n\n"
    EMAIL_BODY+="Full report attached: quota_report_${TODAY}.txt\n"

    if [[ "$DAY_OF_WEEK" -eq "$WEEKLY_EMAIL_DAY" ]]; then
        WEEKLY_SUBJECT="[Weekly CVRC Bioinformatics HPC Quota Check] ${TODAY}"
        send_email "$WEEKLY_SUBJECT" "$EMAIL_BODY" "$REPORT_FILE" "weekly"
    fi

    if [[ ${#ERRORS[@]} -gt 0 ]]; then
        error_labs=""
        for entry in "${ERRORS[@]}"; do
            IFS='|' read -r lab _ _ _ _ <<< "$entry"
            error_labs+="${lab}, "
        done
        error_labs=${error_labs%, }

        ALERT_SUBJECT="[HPC Quota ALERT] Lab(s) near quota: ${error_labs} - ${TODAY}"
        send_email "$ALERT_SUBJECT" "$EMAIL_BODY" "$REPORT_FILE" "alert"
    fi
fi

# ── Print to stdout too ────────────────────────────────────────────────────
cat "$REPORT_FILE"

# ── Determine exit code based on lab quota severity ────────────────────────
if [[ ${#ERRORS[@]} -gt 0 ]]; then
    EXIT_CODE=2
elif [[ ${#WARNINGS[@]} -gt 0 ]]; then
    EXIT_CODE=1
else
    EXIT_CODE=0
fi

log_run "RUN END    errors=${#ERRORS[@]}  warnings=${#WARNINGS[@]}  labs=${#labs[@]}  combined=${#COMBINED_LAB_PAIRS[@]}  exit=${EXIT_CODE}"

exit $EXIT_CODE

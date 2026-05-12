#!/bin/bash
#=============================================================================
# HPC Quota Monitor for NYU Ultraviolet
# Checks lab quotas, saves daily reports, and flags warnings/errors.
# Sends a weekly summary email on a configurable day (default: Monday).
# Sends an immediate alert email if any lab hits the error threshold.
# Supports generalized combined-lab block-quota checks (optional).
# Appends to a TSV tracking file every week on the configured day.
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

# Derive TSV path from REPORT_DIR if not explicitly set in config
TSV_FILE="${TSV_FILE:-${REPORT_DIR}/allweeks_tracking_quota.tsv}"

# ── Ensure required binaries are on PATH ────────────────────────────────────
export PATH="/usr/lpp/mmfs/bin:$PATH"

# ── Setup ───────────────────────────────────────────────────────────────────
mkdir -p "$REPORT_DIR"
TODAY=$(date +%Y-%m-%d)
TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')
DAY_OF_WEEK=$(date +%u)   # 1=Mon … 7=Sun
REPORT_FILE="${REPORT_DIR}/quota_report_${TODAY}.txt"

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

# ── Helper: send an email with optional attachment ──────────────────────────
send_email() {
    local subject="$1"
    local body="$2"
    local attachment="$3"
    local email_to
    email_to=$(join_emails)

    if command -v mutt &> /dev/null; then
        echo -e "$body" | mutt -s "$subject" -a "$attachment" -- "$email_to"
    elif command -v mailx &> /dev/null; then
        echo -e "$body" | mailx -s "$subject" -a "$attachment" "$email_to"
    elif command -v mail &> /dev/null; then
        echo -e "$body" | mail -s "$subject" "$email_to"
    else
        echo "WARNING: No mail command found. Email not sent." >&2
    fi
}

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

    # Remove the pipe character so columns are cleanly space-separated
    cleaned=$(echo "$data_line" | tr '|' ' ')

    # Read fields into an array
    read -ra fields <<< "$cleaned"

    block_used=${fields[2]}
    block_quota=${fields[3]}
    block_limit=${fields[4]}

    file_used=${fields[7]}
    file_quota=${fields[8]}
    file_limit=${fields[9]}

    # Store parsed values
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
#  Each entry in COMBINED_LAB_PAIRS is formatted as:
#    "lab1:lab2:total_tb:error_threshold_pct:label"
#  This section is skipped entirely if COMBINED_LAB_PAIRS is empty or unset.
# ══════════════════════════════════════════════════════════════════════════════
if [[ ${#COMBINED_LAB_PAIRS[@]} -gt 0 ]]; then

    {
        echo ""
        echo "══════════════════════════════════════════════════════════════════════"
        echo "  COMBINED LAB CHECKS (block storage)"
        echo "══════════════════════════════════════════════════════════════════════"
    } >> "$REPORT_FILE"

    for pair_entry in "${COMBINED_LAB_PAIRS[@]}"; do

        # Parse the colon-separated fields
        IFS=':' read -r clab1 clab2 ctotal cthreshold clabel <<< "$pair_entry"

        # Apply defaults if fields are missing
        ctotal=${ctotal:-10}
        cthreshold=${cthreshold:-$ERROR_THRESHOLD}
        clabel=${clabel:-"${clab1}+${clab2}_COMBINED"}

        # Get block usage for each lab (default 0 if not found)
        clab1_block=${LAB_BLOCK_USED[$clab1]:-0}
        clab2_block=${LAB_BLOCK_USED[$clab2]:-0}
        c_combined_used=$(( clab1_block + clab2_block ))
        c_combined_pct=$(calc_pct "$c_combined_used" "$ctotal")

        # Store for TSV output
        COMBINED_LABELS+=("$clabel")
        COMBINED_BLOCK_USED_ARR+=("$c_combined_used")
        COMBINED_BLOCK_TOTAL_ARR+=("$ctotal")
        COMBINED_PCT_ARR+=("$c_combined_pct")
        COMBINED_THRESHOLD_ARR+=("$cthreshold")

        # Report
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

        # Add to ERRORS/WARNINGS arrays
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
#  TSV TRACKING FILE (appended every week on WEEKLY_EMAIL_DAY, if enabled)
# ══════════════════════════════════════════════════════════════════════════════
if [[ "$TSV_TRACKING_ENABLED" == true && "$DAY_OF_WEEK" -eq "$WEEKLY_EMAIL_DAY" ]]; then

    # Write header if the file doesn't exist yet
    if [[ ! -f "$TSV_FILE" ]]; then
        printf "Date\tLab\tBlock\tBlockQuota\tBlockPercentage\tBlockThreshold\tFiles\tFileQuota\tFilePercent\tFileThreshold\tThreshold\n" > "$TSV_FILE"
    fi

    THRESHOLD_DECIMAL=$(awk "BEGIN {printf \"%.2f\", ${ERROR_THRESHOLD}/100}")

    # ── Individual lab rows ──────────────────────────────────────────────
    for labname in "${labs[@]}"; do
        bu=${LAB_BLOCK_USED[$labname]:-NA}
        bq=${LAB_BLOCK_QUOTA[$labname]:-NA}
        bp=${LAB_BLOCK_PCT[$labname]:-NA}
        fu=${LAB_FILE_USED[$labname]:-NA}
        fq=${LAB_FILE_QUOTA[$labname]:-NA}
        fp=${LAB_FILE_PCT[$labname]:-NA}

        if [[ "$bp" != "NA" && "$bp" -ge "$ERROR_THRESHOLD" ]]; then
            bt="Yes"
        else
            bt="No"
        fi

        if [[ "$fp" != "NA" && "$fp" -ge "$ERROR_THRESHOLD" ]]; then
            ft="Yes"
        else
            ft="No"
        fi

        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
            "$TODAY" "$labname" "$bu" "$bq" "$bp" "$bt" "$fu" "$fq" "$fp" "$ft" "$THRESHOLD_DECIMAL" \
            >> "$TSV_FILE"
    done

    # ── Combined lab rows (if any) ──────────────────────────────────────
    for idx in "${!COMBINED_LABELS[@]}"; do
        clabel=${COMBINED_LABELS[$idx]}
        cbu=${COMBINED_BLOCK_USED_ARR[$idx]}
        cbtotal=${COMBINED_BLOCK_TOTAL_ARR[$idx]}
        cpct=${COMBINED_PCT_ARR[$idx]}
        cthr=${COMBINED_THRESHOLD_ARR[$idx]}

        cthr_decimal=$(awk "BEGIN {printf \"%.2f\", ${cthr}/100}")

        if [[ "$cpct" -ge "$cthr" ]]; then
            cbt="Yes"
        else
            cbt="No"
        fi

        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
            "$TODAY" "$clabel" "$cbu" "$cbtotal" "$cpct" "$cbt" "NA" "NA" "NA" "NA" "$cthr_decimal" \
            >> "$TSV_FILE"
    done

fi

# ══════════════════════════════════════════════════════════════════════════════
#  EMAIL NOTIFICATIONS
# ══════════════════════════════════════════════════════════════════════════════
if [[ "$EMAIL_ENABLED" == true ]]; then

    # ── Build a reusable plain-text email body ──────────────────────────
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

    # ── (1) Weekly scheduled email ──────────────────────────────────────
    if [[ "$DAY_OF_WEEK" -eq "$WEEKLY_EMAIL_DAY" ]]; then
        WEEKLY_SUBJECT="[Weekly CVRC Bioinformatics HPC Quota Check] ${TODAY}"
        send_email "$WEEKLY_SUBJECT" "$EMAIL_BODY" "$REPORT_FILE"
    fi

    # ── (2) Error alert email (any day, only if errors exist) ───────────
    if [[ ${#ERRORS[@]} -gt 0 ]]; then
        # Build a list of offending lab names for the subject line
        error_labs=""
        for entry in "${ERRORS[@]}"; do
            IFS='|' read -r lab _ _ _ _ <<< "$entry"
            error_labs+="${lab}, "
        done
        error_labs=${error_labs%, }   # trim trailing comma

        ALERT_SUBJECT="[HPC Quota ALERT] Lab(s) near quota: ${error_labs} - ${TODAY}"

        # Avoid sending two identical emails if today is also the weekly day
        if [[ "$DAY_OF_WEEK" -ne "$WEEKLY_EMAIL_DAY" ]]; then
            send_email "$ALERT_SUBJECT" "$EMAIL_BODY" "$REPORT_FILE"
        else
            # On the weekly day, send the alert as a second email so the
            # urgent subject line is visible alongside the weekly summary
            send_email "$ALERT_SUBJECT" "$EMAIL_BODY" "$REPORT_FILE"
        fi
    fi
fi

# ── Print to stdout too ────────────────────────────────────────────────────
cat "$REPORT_FILE"

# ── Exit code reflects severity ─────────────────────────────────────────────
if [[ ${#ERRORS[@]} -gt 0 ]]; then
    exit 2
elif [[ ${#WARNINGS[@]} -gt 0 ]]; then
    exit 1
else
    exit 0
fi

# HPC Quota Monitor

A bash script that checks GPFS storage quotas for multiple labs on NYULH's Ultraviolet HPC cluster. It runs daily via crontab or scrontab, generates formatted reports, tracks usage over time, and sends email notifications when labs approach their storage limits.


## What the Script Does

- Queries `mmlsquota` for each lab's block (TB) and file (inode) usage from a list of given labs
- Compares usage against configurable error threshold (default, 90% of block / file limits)
- Generates a formatted daily report saved to the reports directory
- Optionally checks combined block usage across paired labs (e.g., cvrcbioinfolab + fishmanlab sharing a joint allocation)
- Sends a weekly summary email on a configurable day of the week (default, Monday)
- Sends an immediate alert email any day a lab exceeds the error threshold
- Appends a row per lab to a TSV tracking file each week for longitudinal analysis
- Purges daily report files older than a configurable retention period (default, 30 days)
- Daily .txt reports older than RETENTION_DAYS are automatically deleted. The TSV tracking file is never purged.
- The script exits with code 0 (all clear), 1 (warnings only), or 2 (errors present).
- On the weekly email day, both the weekly summary and any error alerts are sent as separate emails so the alert subject line remains visible.
- Writes a structured run log (`RUN_LOG`, default `${REPORT_DIR}/cron.log`) with `RUN START`, `MAIL SENT`/`MAIL FAIL`, `RUN END`, and captured stderr
- Sends mail via `mailx`; when running on a compute node, can SSH to `LOGIN_NODE` to dispatch mail
- Quota warnings/errors stay in the daily report and emails, not the run log

<br/>

## Setup

1. Clone the repository

```
git clone https://github.com/FerrenaAlexander/HPC_QuotaTracking_CVRC
cd HPC_QuotaTracking_CVRC
```

2. Create and edit your config file

Copy the template to create your local config file:

```
cp quota_monitor.conf.template quota_monitor.conf
```

Then open quota_monitor.conf and fill in your values (REPORT_DIR, EMAIL_RECIPIENTS, labs, etc).

```
nano quota_monitor.conf
```

3. Make the script executable (optional)

```
chmod +x QuotaMonitor.sh
```

Not strictly required if you invoke it with /bin/bash script.sh, but good practice.

4. Configure scheduling

**Option A (scrontab)** is recommended on BigPurple. Use **Option B (crontab)** only if you still run the job directly on a login node.

### Option A — scrontab (recommended on BigPurple)

On BigPurple, crontab on login nodes may no longer be available. Use scrontab instead, which submits the job to a compute node.

1. Set `LOGIN_NODE` in `quota_monitor.conf` (e.g. `LOGIN_NODE="bigpurple-ln1"`). Compute nodes typically cannot send mail directly; the script SSHs to the login node to dispatch email via `mailx`.

2. **Passwordless SSH is required.** Compute nodes must be able to reach the login node without a password prompt, for example:

```
ssh bigpurple-ln1
```

If this prompts for a password when run from a compute node, remote mail dispatch will fail. Set up SSH keys or site-equivalent access before relying on scrontab.

3. Edit your scrontab:

```
scrontab -e
```

Add SLURM directives and a daily schedule. Stdout is discarded; SLURM stderr goes to `/dev/null` because the script writes its own structured audit log to `RUN_LOG`:

```
#SCRON --partition=cpu_dev
#SCRON --time=00:15:00
#SCRON --job-name=quotacheck
#SCRON --output=/dev/null
#SCRON --error=/dev/null
0 8 * * * /bin/bash /path/to/QuotaMonitor.sh > /dev/null
```

Verify with:

```
scrontab -l
```

### Option B — crontab (login node, legacy)

SSH to a specific login node (crontabs are per-node, so always use the same one):

```
ssh bigpurple-ln1
crontab -e
```

Add the following line to run the check daily at 8:00 AM. Stdout is discarded; the script writes its own audit log to `RUN_LOG`:

```
0 8 * * * /bin/bash /path/to/QuotaMonitor.sh > /dev/null
```

`LOGIN_NODE` can be left unset when running directly on a login node.

Save and exit (`:wq` then return in vim).

Verify with:

```
crontab -l
```

Then exit the login node:

```
exit
```

5. After collecting data for a few weeks, you can use something like the Analyze_WeeklyTracking.R script to visualize trends, analyze etc.


<br/>


## Configuration

All sensitive and site-specific settings live in quota_monitor.conf (not tracked by git). Copy the template to get started:

    cp quota_monitor.conf.template quota_monitor.conf

Then edit quota_monitor.conf with your values.


### Parameters in quota_monitor.conf

Parameter               | Description                                                  | Default
----------------------- | ------------------------------------------------------------ | -------
REPORT_DIR              | Directory where daily reports and the TSV file are saved     | (must be set)
TSV_FILE                | Path to the weekly tracking TSV                              | REPORT_DIR/allweeks_tracking_quota.tsv
RUN_LOG                 | Structured audit log path                                    | REPORT_DIR/cron.log
EMAIL_RECIPIENTS        | Array of email addresses to notify                           | (must be set)
labs                    | Array of lab names to check; will append "data_" prefix to each     | (must be set)
COMBINED_LAB_PAIRS      | Array of paired lab checks (see below)                       | empty (disabled)
WARNING_THRESHOLD       | Percent usage that triggers a warning (no email)             | 80
ERROR_THRESHOLD         | Percent usage that triggers an error (sends email)           | 90
RETENTION_DAYS          | Days to keep daily .txt report files                         | 30
WEEKLY_EMAIL_DAY        | Day of week to send summary email (1=Mon, 7=Sun, may vary by OS)             | 1 (Monday)
TSV_TRACKING_ENABLED    | Whether to append to the TSV file weekly                     | true
EMAIL_ENABLED           | Whether to send any emails at all                            | true
LOGIN_NODE              | Login node hostname for SSH mail dispatch from compute nodes | unset (local mail)

Set `LOGIN_NODE` when running under scrontab on a compute node so mail is dispatched via SSH to a login node with a working MTA. Leave it unset when running under crontab directly on a login node. When `LOGIN_NODE` is set, passwordless SSH from compute nodes to that host is required.


### Combined Lab Pairs

To check two labs against a shared allocation, add entries to COMBINED_LAB_PAIRS in the config file. Each entry is a colon-separated string:

    "lab1:lab2:combined_total_TB:error_threshold_pct:display_label"

Example:

    COMBINED_LAB_PAIRS=(
        "cvrcbioinfolab:fishmanlab:10:90:cvrc+fishman_COMBINED"
    )

Fields after lab2 are optional and will use sensible defaults if omitted. Leave the array empty or comment out all entries to skip combined checks entirely.


<br/>

## Output Files

File                                      | Description
----------------------------------------- | -----------------------------------------------------------
reports/quota_report_YYYY-MM-DD.txt       | Daily formatted report with per-lab quotas and summary
reports/allweeks_tracking_quota.tsv       | Cumulative weekly tracking file (appended each Monday)
cron.log                                  | Structured run log: timestamps, mail-send events, exit summary, and captured stderr (mmlsquota, ssh, mailx). Quota warnings/errors live in the daily report, not here.

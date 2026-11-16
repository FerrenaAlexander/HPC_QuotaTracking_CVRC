# 0.5
2026_11_16 s-nail on Ultraviolet login nodes rejects a comma-joined recipient
argument, so weekly mail stopped after the 2026-09-28 send. Pass each
EMAIL_RECIPIENTS entry to mailx as its own argument.
Remove LOGIN_NODE. LOGIN_NODES is a bash array of one or more login-node
hostnames; send_email() tries each in order until mailx accepts the message.
An empty LOGIN_NODES array sends mail locally. A leftover LOGIN_NODE setting
is ignored and recorded in the run log.
Add QuotaMonitor.sh --mail-test to send one test message without collecting
quotas or appending the weekly TSV.

# 0.4
2026_06_16 crontab no longer works on bigpurple. add scrontab support.
email seems to not work consistently with scrontab;

add LOGIN_NODE config option: when set, send_email() ssh's to the
specified host (typically a login node with a working local MTA) to
dispatch mail. Enables mail delivery from compute-node-only schedulers
like scrontab.
add RUN_LOG config option: structured cron.log with timestamped
RUN START / MAIL SENT / MAIL FAIL / RUN END lines, plus any captured
stderr from the script (mmlsquota, ssh, mailx) appended in place.
Lab-quota warnings/errors are not written to cron.log; they remain
in the daily report and emails.
simplify mail dispatch to mailx only (removed mutt and plain mail
fallbacks since mailx is what's available on bigpurple login nodes
and supports attachments).
remote ssh command runs under `bash --noprofile --norc` to suppress
module autoload "Loading ..." noise from the login node's profile.

# 0.3
2026_05_12 add separate config file for options. 
make the double lab combined check generalized.

# 0.2
2026_04_17 added weekly reports on monday, and appending lines to csv.

# 0.1
2026_04_13 got the initial daily check running.

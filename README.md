i made a script to check the quotas, and with claude made it pretty, show summary reports, repeat daily saving the last 30 days of reports, and send emails if any warnings.

to adjust the daily run: crontab command

0. write / adjust script and make it executable
chmod +x <script>
./script --> to run interactively
(actually this is not completely necessary, can use bash script)

1. run below command., it will open a vim editor with a list of cron commands. press "i" to edit. esc to "normal mode", ":wq" and return within normal mode to exit
### FIRST, SSH to bigpurple-ln1
# there are 4 login nodes, each has its own crontab; put it all on the same one...
# yes, you can ssh from login-node to login node (even if you are already on ln1)
ssh bigpurple-ln1
crontab -e

2. paste the following line. it will append onyl ERRORS to the cron.log file
it will email at 8am each day
0 8 * * * /bin/bash /gpfs/data/cvrcbioinfolab/af1778/dataprojects/QUOTACHECK/dailyquotacheck/QuotaMonitor.sh > /dev/null 2>> /gpfs/data/cvrcbioinfolab/af1778/dataprojects/QUOTACHECK/dailyquotacheck/cron.log

3. exit the vim with 
:wq

4. check the cron queue
crontab -l


5. exit the login node we ssh-d to

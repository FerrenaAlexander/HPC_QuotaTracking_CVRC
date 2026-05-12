library(tidyverse)
library(data.table)

set.seed(54321)

setwd("/gpfs/data/cvrcbioinfolab/af1778/dataprojects/QUOTACHECK/dailyquotacheck/")

infile = "reports/allweeks_tracking_quota.tsv"

indat <- as.data.frame(data.table::fread(infile))


ggplot(indat, aes(Date, BlockPercentage, shape=BlockThreshold,col=Lab))+
  geom_point()+
  geom_line(aes(group = Lab))

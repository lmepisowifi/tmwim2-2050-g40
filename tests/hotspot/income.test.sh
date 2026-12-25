#!/bin/bash
# Daily, monthly and yearly income: over midnight, New Year and a power cut with an unknown date, the sales chart, the resets and the estimate for the month.
. "$(dirname "$0")/../lib/env.sh"; . "$LIB/hotspot.sh"
new_shop; open_shop
i() { OUT=$(sh $H/income.sh "$@"); }; add() { sh $H/income.sh add $1; }
all() { i get; echo "$(f daily) $(f monthly) $(f yearly) $(f total)"; }; days() { i days $1 ${2:-$1}; js "' '.join('%s=%d'%(k[5:],v) for k,v in sorted(d['days'].items()))"; }; hour() { i days $1 $1; js "d['hours'][$2]"; }
month() { i get; f est_month; }
had() { printf 'INCOME_DAY="%s"\nINCOME_MONTH="%s"\nINCOME_YEAR="%s"\nINCOME_DAILY="%s"\nINCOME_MONTHLY="%s"\nINCOME_YEARLY="61000"\nINCOME_TOTAL="98000"\n' $1 ${1%-*} ${1%%-*} $2 $3 > $D/income.env; }
told() { wait_for "grep -qs '^$1' $T/alerts" 5; grep -c "^$1" $T/alerts; }

sect "midnight and New Year"
at '2026-12-31 09:00'; had 2026-12-31 0 5400; add 20; at '2026-12-31 23:59:50'; add 5; ck "the last day of the year" "$(all)" "25 5425 61025 98025"
at '2027-01-01 00:00:03'; add 10; ck "New Year: day, month and year start again, the total does not" "$(all)" "10 10 10 98035"; ck "one report each for the day, the month and the year" "$(told daily_report) $(told monthly_report) $(told yearly_report)" "1 1 1"
has "the report of the day has its sales" "$(grep -A9 ^daily_report $T/alerts)" 25; has "the one of the month" "$(grep -A9 ^monthly_report $T/alerts | tr -d ,)" 5425; has "and of the year" "$(grep -A9 ^yearly_report $T/alerts | tr -d ,)" 61025
all > /dev/null; ck "no second report" "$(grep -c _report $T/alerts)" 3; ck "the chart has both days" "$(days 2026-12-30 2027-01-02)" "12-31=25 01-01=10"
at '2027-01-31 23:00'; add 7; at '2027-02-01 01:00'; add 3; ck "a new month in the same year" "$(all)" "3 3 20 98045"; at '2027-02-02 00:00'; ck "a new day without a sale" "$(all)" "0 3 20 98045"

sect "the date is not known after a power cut"
at '2027-02-02 10:00'; add 5; unset_date; add 7; ck "a sale counts for the last known day, nothing starts again" "$(all)" "12 15 32 98057"; at '2027-02-02 12:00'; ck "the date is back, still the same day" "$(all)" "12 15 32 98057"
unset_date; add 9; at '2027-02-03 06:10'; ck "the date is back on the next day" "$(all)" "0 24 41 98066"; ck "the chart" "$(days 2027-02-01 2027-02-03)" "02-01=3 02-02=21 02-03=0"
at '2027-02-04 01:00'; echo 1 > /tmp/ntp_synced; add 6; ck "the clock runs, but was not confirmed for long: nothing starts again" "$(all)" "6 30 47 98072"

sect "the chart: days and hours"
rm -f $D/income*; at '2026-12-23 09:15'; had 2026-12-23 40 4200; add 5; at '2026-12-23 08:10'; add 10; at '2026-12-23 19:59:59'; add 20; at '2026-12-23 00:01'; add 1; ck "the hours of a day" "$(hour 2026-12-23 0) $(hour 2026-12-23 8) $(hour 2026-12-23 9) $(hour 2026-12-23 19) $(days 2026-12-23)" "1 10 5 20 12-23=76"
i reset daily; add 4; ck "'Today' reset: the counter starts again, the chart does not" "$(all | cut -d' ' -f1) $(days 2026-12-23)" "4 12-23=80"; at '2026-12-24 00:00:30'; all > /dev/null; all > /dev/null; ck "the next day" "$(days 2026-12-23 2026-12-24) $(hour 2026-12-23 19)" "12-23=80 12-24=0 20"
add 7; cp $D/income.env $T/e0; at '2026-12-25 10:00'; add 9; cp $T/e0 $D/income.env; add 9; ck "a power cut between the two files: the day counts once" "$(days 2026-12-24 2026-12-25)" "12-24=7 12-25=9"
at '2026-12-30 12:00'; add 50; ck "off for some days" "$(days 2026-12-25 2026-12-31)" "12-25=9 12-30=50"; printf '2026-12-29 7' >> $D/income_days.txt; echo >> $D/income_days.txt; echo 'x;y 5 1' >> $D/income_days.txt; ck "damaged lines are left out" "$(days 2026-12-29 2026-12-30)" "12-30=50"
for x in "" 2026-1-1 '2026-12-0x' '2026-12-01;id' ../x; do i days "$x" 2026-12-01; ck "a bad date '$x'" "$(f ok)" false; done
at '2027-01-15 12:00'; add 1; awk 'BEGIN { for (k = 0; k < 1250; k++) printf "2020-01-%02d 1 %d\n", k % 28 + 1, k }' > $D/income_days.txt; at '2027-01-16 12:00'; add 1; ck "after more than three years the oldest days go, the newest stay" "$([ $(wc -l < $D/income_days.txt) -le 1200 ] && echo short) $(days 2027-01-15)" "short 01-15=1"

sect "resets"
rm -f $D/income*; at '2026-05-10 12:00'; add 30; for x in "daily 0 30 30 30" "monthly 0 0 30 30" "yearly 0 0 0 30" "total 0 0 0 0"; do i reset ${x%% *}; ck "reset ${x%% *}" "$(all)" "${x#* }"; done; i reset everything; ck "nonsense resets nothing" "$OUT" ""
add -5; add x; add 0; add ""; ck "nonsense is not a sale" "$(all)" "0 0 0 0"; for k in 1 2 3 4 5 6 7 8; do add 5 & done; wait %1 %2 %3 %4 %5 %6 %7 %8 2>/dev/null; ck "eight sales at the same moment" "$(all)" "40 40 40 40"

sect "the estimate for the month"
at '2026-12-11 00:00'; had 2026-12-11 0 1000; ck "10 of 31 days, P1000" "$(month)" 3100; at '2027-02-15 00:00'; had 2027-02-15 0 1400; ck "February" "$(month)" 2800; at '2028-02-15 00:00'; had 2028-02-15 0 1400; ck "in a leap year" "$(month)" 2900
at '2026-12-01 00:05'; had 2026-12-01 5 5; ck "the first coin of a month is not a fortune" "$([ $(month) -le 160 ] && echo small)" small; at '2026-12-31 23:59:30'; had 2026-12-31 50 6000; ck "the last minute: the sales themselves" "$(month)" 6000; at '2026-12-09 08:09:08'; had 2026-12-09 0 0; ck "nothing sold, on the 9th at 08:09" "$(month)" 0
rm -f $D/income*; at '2026-12-20 00:00'; add 100; at '2026-12-22 00:00'; ck "installed on the 20th: P100 in 2 days, 10 days left" "$(month)" 600; i reset monthly; add 300; at '2026-12-25 00:00'; ck "the month was reset on the 22nd: P300 in 3 days, 7 days left" "$(month)" 1000
finish

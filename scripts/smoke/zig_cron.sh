# a one-second task runs more than once
echo '1s echo beat >> beats' > tab
timeout 5 $OUT/bin/zig-cron tab || [ $? = 124 ]
[ "$(wc -l < beats)" -ge 2 ]

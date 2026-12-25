# its SHA-256d benchmark runs, and without arguments it says how to use it
timeout 100 $OUT/bin/stratum-engine --benchmark
! $OUT/bin/stratum-engine > u; grep -q Usage u

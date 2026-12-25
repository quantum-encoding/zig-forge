# the scripted scenarios, one named scenario and a short fuzz run
export CHAOS_TUI=0
$OUT/bin/zig_chaos_rocket --no-tui; $OUT/bin/zig_chaos_rocket --no-tui --scenario=ARIANE; $OUT/bin/zig_chaos_rocket --no-tui --mode=fuzz --iterations=1000

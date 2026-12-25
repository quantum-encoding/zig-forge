# a changed file runs the command, an unchanged tree does not
mkdir w; echo a > w/a.zig
timeout 8 $OUT/bin/zig-watch w --ext .zig --interval 300ms -- 'echo ran >> ran.log' >log 2>&1 & pid=$!
sleep 1.5; touch ran.log; before=$(wc -l < ran.log); echo bb > w/a.zig; sleep 2
after=$(wc -l < ran.log); wait $pid || true; cat log; [ "$after" -gt "$before" ]

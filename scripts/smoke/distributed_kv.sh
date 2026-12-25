# one node starts and elects itself leader; its client says when nothing listens
# os: linux
timeout 4 $OUT/bin/kv-server --id 1 --port 18341 --data data >log 2>&1 || [ $? = 124 ]
cat log; grep -q 'Status: Leader' log
timeout 20 $OUT/bin/kv-client --nodes 127.0.0.1:18349 get k >o 2>&1 || [ $? != 124 ]; cat o; grep -q unreachable o

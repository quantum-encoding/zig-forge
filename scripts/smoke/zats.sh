# a message goes from zats-pub through zats-server to zats-sub
port=18342
$OUT/bin/zats-server --port $port >server.log 2>&1 & s=$!
sleep 1
$OUT/bin/zats-sub --server 127.0.0.1:$port 'smoke.*' >sub.log 2>&1 & u=$!
trap 'kill $s $u; cat server.log sub.log' EXIT
sleep 1
$OUT/bin/zats-pub --server 127.0.0.1:$port smoke.a 'hello there'
sleep 1; grep -q 'hello there' sub.log

# the dashboard and /api/stats answer
$OUT/bin/zigix-tsdb >log 2>&1 & p=$!; trap 'kill $p; cat log' EXIT; sleep 1
curl -fsS -m 5 http://127.0.0.1:8081/api/stats | python3 -c 'import json,sys;print(json.load(sys.stdin))'; curl -fsS -m 5 http://127.0.0.1:8081/ | grep -q 'Zigix TSDB'

# three requests from a JSON Lines file reach a Python server
echo hi > x.txt; python3 -m http.server 18347 --bind 127.0.0.1 >/dev/null 2>&1 & p=$!; trap 'kill $p' EXIT; sleep 1
for i in 1 2 3; do echo '{"id":"'$i'","method":"GET","url":"http://127.0.0.1:18347/x.txt"}'; done > r.jsonl
$OUT/bin/quantum-curl -f r.jsonl > o; cat o; [ "$(grep -c '"status": *200' o)" = 3 ]

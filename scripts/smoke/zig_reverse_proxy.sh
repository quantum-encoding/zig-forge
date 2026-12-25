# pages from the backends named in the config file come through unchanged, again and again
seq 1 50000 > big.txt; python3 -m http.server 18344 --bind 127.0.0.1 >back.log 2>&1 & b=$!
echo '{"listen":{"addr":"127.0.0.1","port":18345},"backends":{"files":[{"host":"127.0.0.1","port":18344}]},"routes":[{"path":"/","backend":"files"}]}' > c.json
sleep 1; $OUT/bin/edge-proxy -c c.json >p.log 2>&1 & p=$!
trap 'kill $b $p; cat p.log back.log' EXIT; sleep 1
for i in 1 2 3; do curl -fsS -m 10 http://127.0.0.1:18345/big.txt | cmp - big.txt; done
curl -fsSI -m 5 http://127.0.0.1:18345/big.txt | grep -i content-length
[ "$(curl -sS -m 5 -o e -w '%{http_code}' http://127.0.0.1:18345/none)" = 404 ]

# answers /healthz, and refuses notifications without a login
mkdir data; $OUT/bin/jesternet-server -h 127.0.0.1 -p 18343 -d data >log 2>&1 & pid=$!
trap 'kill $pid; cat log' EXIT; sleep 1
curl -fsS -m 5 http://127.0.0.1:18343/healthz
[ "$(curl -sS -m 5 -o /dev/null -w "%{http_code}" http://127.0.0.1:18343/api/notifications/recent)" = 401 ]

# finds the one port that listens
python3 -m http.server 18346 --bind 127.0.0.1 >/dev/null 2>&1 & p=$!
trap 'kill $p' EXIT; sleep 1; $OUT/bin/zig-port-scanner --ports=18340-18350 127.0.0.1 2>&1 | tee o; grep -q 18346 o; ! grep -qE '18349.*open' o
! $OUT/bin/zig-port-scanner --port=18346 127.0.0.1

#!/bin/bash
# autobahn.sh BIN OUT: Autobahn's suite against websocket-echo_server and websocket-echo_client in BIN.
# Needs docker (with sudo) and python3; reports go to OUT.
B=$1; O=$(mkdir -p "$2/s" "$2/c" && cd "$2" && pwd)
cat > $O/client.json <<J
{"outdir":"/r/s","servers":[{"agent":"zig_server","url":"ws://127.0.0.1:9101"}],"cases":["*"],"exclude-cases":["12.*","13.*"],"exclude-agent-cases":{}}
J
cat > $O/server.json <<J
{"url":"ws://127.0.0.1:9102","outdir":"/r/c","cases":["*"],"exclude-cases":["12.*","13.*"],"exclude-agent-cases":{}}
J
$B/websocket-echo_server 9101 2>$O/echo.log & E=$!; sleep .5
sudo docker run --rm --network host -v $O:/r crossbario/autobahn-testsuite wstest -m fuzzingclient -s /r/client.json >$O/s.log 2>&1 &
sudo docker run -d --rm --name ab --network host -v $O:/r crossbario/autobahn-testsuite wstest -m fuzzingserver -s /r/server.json >/dev/null; sleep 5
$B/websocket-echo_client ws://127.0.0.1:9102 301 zig_client 2>$O/ec.log; wait %2; sudo docker kill ab >/dev/null; kill $E
python3 - $O <<'P'
import json,sys,collections
for k in "sc":
    try: d=json.load(open(f"{sys.argv[1]}/{k}/index.json"))
    except Exception as e: print(k,e); continue
    for a,c in d.items():
        print(a,len(c),collections.Counter(x["behavior"] for x in c.values()),collections.Counter(x["behaviorClose"] for x in c.values()))
        print([(n,x["behavior"],x["behaviorClose"]) for n,x in c.items() if x["behavior"] not in("OK",) or x["behaviorClose"]!="OK"][:30])
P

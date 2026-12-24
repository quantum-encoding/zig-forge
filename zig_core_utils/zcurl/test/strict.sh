#!/bin/bash
# strict.sh ZCURL: where zcurl is stricter than curl, against audit/web.py
T=$(cd "$(dirname "$1")" && pwd)/$(basename "$1"); HERE=$(cd "$(dirname "$0")" && pwd)
[ -x "$T" ] || { echo "strict.sh: no program at $1"; exit 1; }
D=$(mktemp -d); export T D
trap 'find "$D" -mindepth 1 -delete; rmdir "$D"' EXIT
cd "$D" || exit 1
unset http_proxy https_proxy HTTPS_PROXY all_proxy ALL_PROXY no_proxy
python3 "$HERE/../../audit/web.py" '
n=0 bad=0
# A server at $L whose queue is full, so that it answers no more connections. macOS
# keeps at least 128 waiting, whatever is asked for.
exec 9< <(exec python3 -c "
import socket, sys, time
s = socket.socket(); s.bind((\"127.0.0.1\", 0)); s.listen(0)
c = [socket.socket() for i in range(200)]
for x in c: x.setblocking(False); x.connect_ex(s.getsockname())
print(s.getsockname()[1], flush=True); sys.stdout.close(); time.sleep(600)"); K=$!
read -r p <&9; L=http://127.0.0.1:$p
# is NAME STATUS TEXT COMMAND...: the exit status, and a part of what is written
is() { name=$1 st=$2 text=$3; shift 3; got=$("$@" 2>&1); r=$?; n=$((n+1))
  [ $r = $st ] && [[ $got == *"$text"* ]] || { bad=$((bad+1)); echo "FAIL $name: status $r, output: $got"; }; }
no() { name=$1 text=$2; shift 2; got=$("$@" 2>&1); n=$((n+1)); [[ $got != *"$text"* ]] || { bad=$((bad+1)); echo "FAIL $name: $got"; }; }
left() { [ -z "$(find . -name ".z*")" ]; }
is "no -k" 2 "--cacert" $T -k https://localhost/
is "no --location-trusted" 2 "never follow" $T --location-trusted $U/a
is "no part of a form is lost" 2 "--form-string" $T -F "a=b;c" $U/form
is "no data with GET" 2 "cannot send data" $T -X GET -d a $U/echo
is "an address with a zone" 3 "zone" $T -sS "http://[fe80::1%25lo]/"
is "public addresses only, IPv6" 7 "not public" $T -sS --public-only $V/a
is "the answers on the way to too many redirects" 47 "Location: /hops/2" $T -sSiL --max-redirs 1 $U/hops/4
is "no --tlsv1.3" 2 "tlsv1.3" $T --tlsv1.3 $U/a
is "no unknown methods" 2 "PURGE" $T -X PURGE $U/a
is "no patterns" 3 "use -g" $T -sS "$U/{a,b}"
is "a password is needed" 2 "NAME:PASSWORD" $T -u me $U/a
is "a line end in a header" 2 "line end" $T -sS -H "X: a
Y: b" $U/echo
is "a length that is wrong" 2 "Content-Length" $T -sS -d abc -H "Content-Length: 5" $U/echo
is "a length that is right" 0 "content-length: 3" $T -sS -d abc -H "Content-Length: 3" $U/echo
is "a value of -w that is not known" 2 "remote_ip" $T -w "%{remote_ip}" $U/a
is "own headers stay on a host" 0 "x-key: 1" $T -sSL -H "X-Key: 1" "$U/to/302?/echo"
no "own headers elsewhere" "x-key" $T -sSL -H "X-Key: 1" "$U/to/302?$Q/echo"
no "cookies elsewhere" "cookie" $T -sSL -b a=b "$U/to/302?$Q/echo"
no "passwords elsewhere" "authorization" $T -sSL -u a:b "$U/to/302?$Q/echo"
is "a redirect to another kind" 1 "" $T -sSL "$U/to/302?ftp://127.0.0.1/"
is "a redirect that --proto-redir forbids" 2 "proto-redir" $T -sSL --proto-redir =https "$U/to/302?/a"
is "public addresses only" 7 "not public" $T -sS --public-only $U/a
is "the secret in -v" 0 "Authorization: [not shown]" $T -v -u a:b $U/a
no "the secret in -v" "YTpi" $T -v -u a:b $U/a
is "a proxy" 0 "does not use proxies" env http_proxy=http://127.0.0.1:1 $T $U/a
is "a certificate that is not trusted" 60 "--cacert" $T -sS $S/a
is "a certificate that is trusted" 0 "a page" $T -sS --cacert $C $S/a
is "the same by a variable" 0 "a page" env CURL_CA_BUNDLE=$C $T -sS $S/a
is "a certificate for another name" 60 "host name" $T -sS --cacert $C ${S/localhost/127.0.0.1}/a
is "https to an IPv6 address, not trusted" 60 "" $T -sS $X/a
is "https to an IPv6 address" 0 "a page" $T -sS --cacert $C $X/a
is "a redirect to it" 0 "agent yes" $T -gsSL --cacert $C "$S/to/302?$X/echo"
is "an expired certificate" 60 "expired" $T -sS --cacert $C $EXPIRED/a
is "a certificate of an unknown issuer" 60 "unknown issuer" $T -sS --cacert $C $STRANGER/a
is "a certificate signed by one who is no authority" 60 "" $T -sS --cacert $C $FORGED/a
no "nothing is asked of such a server" "a page" $T -sSv --cacert $C $FORGED/a
is "a redirect to an expired certificate" 60 "expired" $T -sSL --cacert $C "$S/to/302?$EXPIRED/a"
is "a file without certificates" 77 "certificate file" $T -sS --cacert /dev/null $S/a
is "from https to http" 1 "not followed" $T -sSL --cacert $C "$S/to/302?$U/a"
echo keep > f; ln -s f link; ln -s gone dangling
is "a link" 23 "symbolic link" $T -sS -o link $U/a
is "a link to nothing" 23 "symbolic link" $T -sS -o dangling $U/a
is "a link stays" 0 keep cat f
[ ! -e gone ] || { bad=$((bad+1)); echo "FAIL a link to nothing was followed"; }
for w in short cut drop junk; do $T -s -o f $U/$w; is "the old file after /$w" 0 keep cat f; $T -s -o new $U/$w
  [ ! -e new ] && left || { bad=$((bad+1)); echo "FAIL something left after /$w"; }; done
$T -s --compressed -o f $U/badgzip; is "the old file after a wrong checksum" 0 keep cat f
$T -s -o f $U/slow & p=$!; sleep 0.5; kill $p; wait $p 2>/dev/null; is "the old file after a signal" 0 keep cat f
left || { bad=$((bad+1)); echo "FAIL a file left after a signal"; }
chmod 640 f; $T -s -o f $U/a; is "a replaced file" 0 "of two lines" cat f; is "its mode" 0 "-rw-r-----" ls -l f
is "answers before a retry" 0 free $T -s --retry 2 --retry-delay 1 $U/busy/2/x
no "answers before a retry" busy $T -s --retry 2 --retry-delay 1 $U/busy/2/y
is "Retry-After" 0 "Will retry in 2 seconds. 1 retry left." $T --retry 1 "$U/busy/1/z?after"
is "no time left to retry" 0 busy $T -s --retry 5 --retry-delay 9 --retry-max-time 3 $U/busy/9/t
is "standard output by name" 0 "a page" $T -s -o /dev/stdout $U/a
is "no answer to a connection" 28 "Connection timed out" $T -sS --connect-timeout 0.3 $L/
is "a connection in time" 0 two $T -sS --connect-timeout 0.8 $U/slow
is "bytes come at once" 28 one $T -sS -m 0.5 $U/slow
head -c 30000000 /dev/zero > big
for u in $U $S; do is "an early refusal" 0 "413" $T -sS --cacert $C -w "%{http_code}" -T big $u/early/413
is "an early refusal with -f" 22 413 $T -sSf --cacert $C -T big $u/early/413
is "an early redirect" 55 "not followed" $T -sSL --cacert $C -T big "$u/early/307?/a"; done
echo keep > f; $T -sL -o f -T big "$U/early/307?/a"; is "the old file after an early redirect" 0 keep cat f
kill $K; echo "$n checks, $bad bad"; [ $bad = 0 ]'

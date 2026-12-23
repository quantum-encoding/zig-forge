!ref curl
!setup
mkdir -p srv; echo page > srv/a; printf 'bin\0x' > srv/b
!end
$T -s file:///etc/hostname
$T
$T --bogus
$T -s http://127.0.0.1:1/
$T -s http://nosuch.invalid/
$T -s bogus://x
cd srv; p=$((20000+$$%20000)); python3 -m http.server $p >/dev/null 2>&1 & sleep 1; p=$((20000+$$%20000)); $T -s http://127.0.0.1:$p/a; $T -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:$p/none; $T -sf http://127.0.0.1:$p/none; echo $?; $T -sI http://127.0.0.1:$p/a | head -1 | tr -d '\r'; kill %1

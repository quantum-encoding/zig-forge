!ref ping
[root] $T -c 1 127.0.0.1 | head -1 | cut -d' ' -f1-2
[root] $T -c 1 -q 127.0.0.1 >/dev/null; echo $?
[root] $T -c 1 -W 1 192.0.2.1 > /dev/null; echo $?
$T nosuch.invalid
$T

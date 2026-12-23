$T systemd -x
$T -x systemd
$T nosuchproc
$T
$T -l -x systemd
$T -a -x systemd | wc -l
$T -c systemd | wc -l
$T -u root -x systemd
$T -f 'sbin/init'
$T -P 1 -x sshd | wc -l
$T -n -x systemd
$T -o systemd
$T -v systemd | wc -l | awk '{print ($1>5)}'
$T -d , 'kworker' | tr -d '0-9'
$T --bogus
$T '['
$T -U 0 -x systemd
$T -i SYSTEMD -x
sleep 77 & $T -x sleep -P $$ | wc -l; kill %1
$T a b

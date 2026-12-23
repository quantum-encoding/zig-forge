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

# Processes these cases start, told apart by the parent. Run as zkill.t says.
!setup
cp /bin/sleep zcuslp
!end
./zcuslp 81 & $T -P $$ zcuslp | grep -c .; kill $!
./zcuslp 81 & ./zcuslp 81 & $T -c -P $$ zcuslp; kill %1 %2
./zcuslp 81 & sleep .1; $T -l -P $$ -x zcuslp | sed 's/[0-9]* //'; kill $!
./zcuslp 81 & sleep .1; $T -a -P $$ zcusl | sed 's/[0-9]* //'; kill $!
./zcuslp 81 & sleep .1; $T -P $$ -f 'zcuslp 81' | grep -c .; kill $!
./zcuslp 81 & sleep .1; $T -P $$ -x -f 'zcuslp'; echo $?; kill $!
./zcuslp 81 & sleep .1; $T -P $$ -x -f './zcuslp 8.' | grep -c .; kill $!
./zcuslp 81 & sleep .1; $T -P $$ -x 'zcusl'; echo $?; kill $!
./zcuslp 81 & sleep .1; $T -P $$ -x 'zcusl|zcuslp' | grep -c .; kill $!
./zcuslp 81 & sleep .1; $T -P $$ -i ZCUSLP | grep -c .; $T -P $$ ZCUSLP; echo $?; kill $!
./zcuslp 81 & a=$!; sleep .1; ./zcuslp 82 & b=$!; sleep .1; [ "$($T -P $$ -n zcuslp)" = $b ] && echo n; [ "$($T -P $$ -o zcuslp)" = $a ] && echo o; kill $a $b
./zcuslp 81 & a=$!; ./zcuslp 82 & b=$!; sleep .1; [ "$($T -d , -P $$ zcuslp)" = $a,$b ] && echo yes; [ "$($T -d '' -P $$ zcuslp)" = $a$b ] && echo yes; kill $a $b
./zcuslp 81 & sleep .1; $T -P $$,999999999 -x zcuslp | grep -c .; kill $!
./zcuslp 81 & sleep .1; for o in "-u $(id -u)" "-u $(id -un)" "-U $(id -u)" "-G $(id -g)" "-u root" "-G root" "-g 0" "-s 0" "-g 1" "-r S" "-r Z" "-r RS" "-O 0" "-O 100" "-t ?" "-t pts/0"; do $T -P $$ $o zcuslp | grep -c .; done; kill $!
./zcuslp 81 & kill -STOP $!; sleep .1; $T -P $$ -r T zcuslp | grep -c .; kill -9 $!
./zcuslp 81 & sleep 1.3; $T -P $$ -O 1 zcuslp | grep -c .; kill $!
[nofs] ./zcuslp 81 & echo $! > p; sleep .1; $T -F p | grep -c .; $T -F p zcunone; echo $?; $T -F p -x zcuslp | grep -c .; $T -L -F p; echo $?; kill $!
[nofs] ./zcuslp 81 & echo $! > p; sleep .1; (flock -x 9; $T -L -F p | grep -c .) 9>>p; kill $!
./zcuslp 81 & sleep .1; $T -P $$ -v zcunone | grep -c "^$!\$"; $T -P $$ -H zcuslp; echo $?; kill $!
for x in x '' 0 -1 1x; do printf '%s\n' "$x" > p; $T -F p; echo $?; done
$T -F nofile
$T -F .
$T -L x
$T -L -F p x
$T -u nosuch
$T -G nosuch
$T -g x
$T -s x
$T -P x
$T -u ''
$T -P ''
$T -n -o x
$T -n -v x
$T -v -v x
$T -n -n x
$T -f
$T -x
$T -c zcunone
$T --signal BOGUS x
$T zcuveryverylongname
$T 'zcuveryverylong|name'
$T -f zcuveryverylongname
$T '('
$T 'zcu{2,1}'
$T --nslist bogus x
$T --cgroup /zcunone
$T -d
$T -9 zcunone
cp zcuslp 'a (b) c'; ./'a (b) c' 81 & sleep .1; $T -l -P $$ '^a ' | sed 's/[0-9]* //'; $T -P $$ -x 'a .b. c' | grep -c .; kill $!
bash -c 'exec -a "$(printf "x\ny\tz\303\251")" ./zcuslp 81' & sleep .2; $T -a -P $$ zcuslp | sed 's/^[0-9]* //' | od -c; kill $!
[utf8] bash -c 'exec -a "$(printf "x\ny\tz\303\251")" ./zcuslp 81' & sleep .2; $T -a -P $$ zcuslp | sed 's/^[0-9]* //' | od -c; kill $!

$T echo hi
$T
$T nosuchcmd
$T /etc/passwd
$T false
$T sh -c 'exit 9'
$T --bogus
$T sh -c 'trap | wc -l; kill -HUP $$; echo alive'
$T echo hi 2>&1 | cat
POSIXLY_CORRECT=1 $T nosuchcmd
script -qec "$T echo hi" /dev/null < /dev/null | tr -d '\r'
script -qec "$T sh -c 'echo e >&2'" /dev/null | tr -d '\r'
$T echo -n x
$T -- echo x
$T -x echo
$T ""
$T .
$T ./f
$T echo hi > /dev/full
$T echo hi >&-
$T sh -c "echo e >&2" >&-
script -qec "$T echo hi" /dev/null | tr -d "\r"; cat nohup.out
script -qec "$T echo hi > o" /dev/null | tr -d "\r"; cat o
script -qec "$T echo hi 2> e" /dev/null | tr -d "\r"; cat e nohup.out
script -qec "$T nosuch" /dev/null | tr -d "\r"; cat nohup.out
script -qec "$T cat" /dev/null | tr -d "\r"; cat nohup.out
echo old > nohup.out; script -qec "$T echo hi" /dev/null | tr -d "\r"; cat nohup.out
chmod 555 .; script -qec "HOME=/nonexistent $T echo hi" /dev/null | tr -d "\r"; ls
mkdir nohup.out; script -qec "HOME=/nonexistent $T echo hi; echo \$?" /dev/null | tr -d "\r"
mkdir nohup.out h; script -qec "HOME=$PWD/h $T echo hi; echo \$?" /dev/null | tr -d "\r"; cat h/nohup.out
umask 777; script -qec "$T echo hi" /dev/null | tr -d "\r"; ls -l nohup.out | cut -c1-10
script -qec "$T echo hi >&-" /dev/null | tr -d "\r"; cat nohup.out
printf "echo script\n" > s; chmod +x s; $T ./s
# standard streams closed: nothing meant for one may land in a file
$T echo hi <&-; cat nohup.out 2>/dev/null
$T echo hi >&-; cat nohup.out 2>/dev/null
$T echo hi 2>&-; cat nohup.out 2>/dev/null
$T echo hi <&- >&- 2>&-; cat nohup.out 2>/dev/null

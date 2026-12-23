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

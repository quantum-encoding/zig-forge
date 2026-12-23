!ref sudo
$T -V | wc -l
$T -h | wc -l
$T
$T --bogus
[root] $T id
[root] $T -u t id
[root] $T -u '#1000' id
[root] $T -u nosuch id
[root] $T -u t -g daemon id
[root] $T env | sort
[root] A=1 $T env | grep A=
[root] A=1 $T -E env | grep ^A=
[root] $T A=5 env | grep ^A=
[root] $T -u t env | sort
[root] LD_PRELOAD=x IFS=y PATH=/evil:$PATH $T env | sort
[root] $T -n true
[root] $T -l | wc -l
[root] $T -s echo hi
[root] $T -i pwd
[root] $T nosuchcmd
[root] $T sh -c 'exit 7'
[root] $T -- id -u
[root] $T -k
[root] $T -D / pwd
$T -n id

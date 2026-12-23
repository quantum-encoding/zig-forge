$T
$T -s
$T -f
$T --bogus
$T newname
[root] o=$(uname -n); unshare -u sh -c "$T zz; uname -n"
$T --short
$T --fqdn
$T -d
$T -i
$T --bogus
$T -s > /dev/full
$T a b
$T -F nofile
$T ""
[root] unshare -u sh -c "$T a.b.c; $T; $T -s; uname -n"
[root] unshare -u sh -c "$T -- a_b; uname -n"
[root] unshare -u sh -c "$T -- -ab; uname -n"
[root] unshare -u sh -c "$T ab-; uname -n"
[root] unshare -u sh -c "$T a..b; uname -n"
[root] unshare -u sh -c "$T \"a b\"; uname -n"
[root] printf "# c\n\n zork \nx\n" > n; unshare -u sh -c "$T -F n; uname -n"
[root] : > n; unshare -u sh -c "$T -F n; uname -n" | wc -l
[root] unshare -u sh -c "$T $(head -c 65 /dev/zero | tr '\0' a); uname -n" | wc -l
$T newname; echo $?

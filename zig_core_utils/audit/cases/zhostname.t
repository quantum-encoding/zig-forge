$T
$T -s
$T -f
$T --bogus
$T newname
[root] o=$(uname -n); unshare -u sh -c "$T zz; uname -n"

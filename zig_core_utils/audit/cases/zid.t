$T
$T -u
$T -g
$T -G
$T -un
$T -gn
$T -Gn
$T -ru
$T -rg
$T -n
$T -r
$T -z
$T -uz | od -c
$T -Gnz | od -c
$T root
$T t
$T -u t
$T -Gn t
$T -G daemon
$T 0
$T 1000
$T nosuch
$T root nosuch t
$T root t
$T -u root daemon
$T -ug
$T -Z
$T --bogus
$T -a
$T ''
$T +0
[root] $T
[root] setpriv --reuid=12345 --regid=54321 --clear-groups $T
[root] setpriv --reuid=12345 --regid=54321 --clear-groups $T -un
[root] setpriv --reuid=12345 --regid=54321 --groups=7,8 $T -Gn
[root] setpriv --reuid=1000 --euid=0 $T
$T > /dev/full

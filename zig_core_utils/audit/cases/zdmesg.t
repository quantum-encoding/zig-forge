# Forms of output and choice on recorded logs: zdmesg/test/anchors.py. These read the log
# of the running kernel, and ask for its controls without the right to them.
!ref dmesg
[root] $T | md5sum
[root] $T -S | md5sum
[root] $T -t | md5sum
[root] $T -x | md5sum
[root] $T -r | md5sum
[root] $T -S -r | md5sum
[root] $T -d | md5sum
[root] $T -e --color=never | md5sum
[root] $T -J | md5sum
[root] $T -k | md5sum
[root] $T -u | md5sum
[root] $T -l err,warn | md5sum
[root] $T -l warn+ | md5sum
[root] $T -f daemon,user | md5sum
[root] $T --time-format=raw | md5sum
[root] $T -s 4000 -S | md5sum
[root] timeout 1 $T -w | md5sum
[root] timeout 1 $T -W | md5sum
[root] $T > /dev/full; echo $?
[root] $T | head -1
$T | head -1; echo $?
$T -S | head -1
$T -C; echo $?
$T -c | head -1
$T -n 1; echo $?
$T -D; echo $?
$T -E; echo $?
$T -w | head -1
$T -n bogus; echo $?
$T --bogus; echo $?
$T x; echo $?
$T -l bogus; echo $?
$T -f bogus; echo $?
$T -F nofile; echo $?
$T -C -D; echo $?
$T -V | wc -l

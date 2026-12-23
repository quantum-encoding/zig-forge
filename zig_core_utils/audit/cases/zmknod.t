!setup
echo a > a
!end
$T p p
$T -m 600 p p
$T p p 1 2
$T p
$T
$T p x
$T c c 1 3
[root] $T c c 1 3
[root] $T b b 7 9
[root] $T c u 0x1 03
[root] $T -m 600 c c 1 3
[root] $T c c 1
[root] $T c c x 3
[root] $T a c 1 3
$T a p
[root] $T c c 99999999999 3

!setup
seq 1 20 > f; printf 'a\nSEC\nb\nc\nSEC\nd\n' > g
!end
$T f 5
$T f 5 10
$T f 5 '{2}'
$T f 5 '{*}'
$T g /SEC/
$T g /SEC/ '{*}'
$T g /SEC/ '{1}'
$T g /SEC/ '{5}'
$T g /SEC/+1
$T g /SEC/-1
$T g %SEC%
$T g %SEC% /SEC/
$T -s g /SEC/
$T -k g /SEC/ '{5}'
$T -z g 1 /SEC/
$T -f out g /SEC/
$T -n 3 g /SEC/
$T -b %03x g /SEC/
$T -b bogus g /SEC/
$T --suppress-matched g /SEC/ '{*}'
$T f 50
$T f 10 5
$T f 5 5
$T f 0
$T g /nomatch/
$T g /SEC
$T g bogus
$T f
$T
$T nofile 5
$T - 5 < f
$T --bogus f 5
$T g '/[/'

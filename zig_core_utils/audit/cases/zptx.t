!setup
printf 'the quick brown fox\njumps over the lazy dog\n' > f; printf 'the\n' > i; mkdir d
!end
$T f
$T -f f
$T -w 40 f
$T -G f
$T -A f
$T -r f
$T -i i f
$T -o i f
$T -O f
$T -T f
$T -M X -O f
$T -g 5 f
$T -F / f
$T -W '[a-z]*' f
$T -b i f
$T nofile
$T d
$T --bogus
$T < f
$T -R f

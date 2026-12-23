!setup
printf 'a\n\nb\n\n\nc\n' > f; printf '\\:\\:\\:\nhead\n\\:\\:\nbody\nb2\n\\:\nfoot\n' > s; mkdir d
!end
$T f
$T -b a f
$T -b n f
$T -b t f
$T -b pb f
$T -b p'^[ac]' f
$T -b x f
$T s
$T -h a -f a s
$T -p -h a s
$T -v 10 f
$T -v -5 -b a f
$T -i 5 f
$T -i -1 f
$T -n ln f
$T -n rz f
$T -n rn f
$T -n x f
$T -w 3 f
$T -w 0 f
$T -s : f
$T -s '' f
$T -l 2 -b a f
$T -d xy f
$T -d x f
$T f f
$T < f
$T - < f
$T nofile f
$T d
$T --bogus
$T -v x f
printf 'no nl' | $T
$T f > /dev/full

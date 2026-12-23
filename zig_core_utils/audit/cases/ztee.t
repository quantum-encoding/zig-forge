!setup
printf 'x\ny' > f; mkdir d; echo old > o
!end
$T a < f
$T a b < f
$T -a o < f
$T o < f
$T < f
$T d < f
$T d a < f
$T nodir/a a < f
$T /dev/full a < f
$T a < f > /dev/full
$T -i a < f
$T --bogus
seq 1 200000 | $T a | md5sum; md5sum a; rm a
seq 1 200000 | $T a | head -1; rm a
seq 1 200000 | $T -p a | head -1; wc -l a; rm a
seq 1 20000 | $T --output-error=warn a | true; wc -l a; rm a
seq 1 200000 | $T --output-error=exit /dev/full a > /dev/null; rm a
$T --output-error=bogus
$T - < f
printf '\0\377' | $T a | od -c

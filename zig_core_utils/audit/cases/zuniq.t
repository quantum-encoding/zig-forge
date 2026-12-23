!setup
printf 'a\na\nb\nB\nc\nc\nc\na\n' > f; printf '1 x\n2 x\n3 y\n' > g; mkdir d; : > e; printf 'a\na' > n
!end
$T f
$T -c f
$T -d f
$T -u f
$T -D f
$T -i f
$T -ci f
$T --all-repeated=prepend f
$T --all-repeated=separate f
$T --all-repeated=bogus f
$T --group f
$T --group=prepend f
$T --group=append f
$T --group=both f
$T --group -c f
$T -f 1 g
$T -s 2 g
$T -w 1 f
$T -w 0 f
$T -f x g
$T -du f
$T -cD f
$T f out
$T f nodir/x
$T f g h
$T < f
$T - < f
$T n
$T -c n
$T e
$T nofile
$T d
$T -z f | od -c
$T --bogus
$T -1 g
$T +1 g
seq 1 300000 | $T | md5sum
$T f > /dev/full
printf 'a\0b\na\0c\n' | $T | od -c
awk 'BEGIN{for(j=0;j<2;j++){for(i=0;i<100000;i++)printf "x";print ""}}' | $T | wc

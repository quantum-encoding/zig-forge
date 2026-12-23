$T /a/b
$T /a/b.c .c
$T /a/b/ 
$T /
$T //
$T ''
$T a
$T a a
$T ab b
$T a/b//
$T -a /a/b /c/d
$T -s .c /a/b.c /c/d.c
$T -z /a/b | od -c
$T -as .c x.c
$T
$T a b c
$T --bogus
$T --suffix=.c x.c
$T -- -a
$T /a/b > /dev/full

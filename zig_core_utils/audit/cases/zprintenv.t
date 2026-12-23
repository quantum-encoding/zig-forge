$T | sort
$T HOME
$T HOME TZ
$T nosuch
$T HOME nosuch
$T -0 HOME | od -c
$T --bogus
$T A=B
$T HOME > /dev/full
X= $T X
X=a=b $T X
X=$'a\nb' $T X | od -c
$T -0 | tr "\0" "\n" | sort
$T --null HOME | od -c
$T HOME -0
$T -- HOME
$T HOME HOME
$T ""
env -i $T
env -i $T; echo $?
env -i A=1 B=2 $T
env -i A=1 B=2 $T B A
env -i A=1 $T A=1
$T -x
$T HO
$T HOMEX
$T > /dev/full

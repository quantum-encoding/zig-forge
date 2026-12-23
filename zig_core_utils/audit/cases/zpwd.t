!setup
mkdir d; ln -s d l
!end
$T
cd l; PWD=$PWD $T
cd l; $T -L
cd l; $T -P
cd l; $T -L -P
cd l; PWD=/bogus $T -L
cd l; PWD=/w/../w $T -L
$T x
$T --bogus
mkdir g; cd g; rmdir ../g; $T
$T > /dev/full
unset PWD; $T -L

!setup
seq 1 2000 > in; printf 'Hello World\n' > h; printf 'aaaaaaaaaaaaaaaaaaaa' > o
!end
$T if=in of=out status=none
$T if=in of=out 2>&1 | head -2
$T < in status=none
$T if=in of=out bs=100 count=3 status=none
$T if=in of=out bs=100 count=3 status=noxfer
$T if=in of=out ibs=7 obs=13 status=noxfer
$T if=in of=out bs=1k skip=2 status=none
$T if=in of=out bs=1k skip=200 status=noxfer
$T if=h of=o conv=notrunc status=none
$T if=h of=o status=none
$T if=h of=o seek=1 bs=5 status=none
$T if=h of=o seek=1 bs=5 conv=notrunc status=none
$T if=h of=new seek=3 bs=5 status=none
$T if=h of=o conv=notrunc oflag=append status=none
$T if=h conv=ucase status=none
$T if=h conv=lcase status=none
$T if=h conv=swab status=none
printf abc | $T conv=swab status=none
$T if=h conv=sync bs=20 status=noxfer | od -c
$T if=h conv=block cbs=20 status=none | od -c
printf 'ab  cd  ' | $T conv=unblock cbs=4 status=none | od -c
$T if=h conv=ascii status=none | od -c
$T if=h conv=ebcdic status=none | od -c
$T if=h conv=ibm status=none | od -c
$T if=nofile
$T of=nodir/x if=h
$T bogus=1
$T bs=0
$T bs=x
$T count=x
$T conv=bogus
$T status=bogus
$T iflag=bogus
$T --bogus
$T if=h of=o conv=excl status=none
$T if=h of=n1 conv=excl status=none
$T if=h of=n1 conv=nocreat status=none
$T if=in of=out bs=1K count=1 status=none
$T if=in of=out bs=1kB count=1 status=none
$T if=in of=out bs=2x3 count=1 status=none
$T if=in of=out bs=10b count=1 status=none
$T if=in of=out bs=1M status=noxfer
$T if=in of=out bs=10 count=25B iflag=count_bytes status=none
$T if=in of=out bs=10 count=25B status=none
$T if=in of=out bs=10 skip=25 iflag=skip_bytes status=none
$T if=in of=out bs=10 seek=25 oflag=seek_bytes status=none
(sleep .1; echo a; sleep .2; echo b) | $T bs=100 count=1 status=noxfer
(echo a; sleep .3; echo b) | $T bs=100 count=1 iflag=fullblock status=noxfer
(echo a; sleep .3; echo b) | $T bs=100 status=noxfer
$T if=in of=/dev/full status=noxfer
$T if=/dev/zero of=out bs=1M count=3 status=none
$T if=/dev/zero of=out bs=4096 seek=1000000 count=1 status=none; stat -c '%s' out; rm out
$T if=/dev/null of=o status=none
$T if=/dev/null of=o conv=notrunc status=none
$T if=in of=out conv=fsync status=none
$T if=in of=out conv=fdatasync status=none
head -c 1000000 /dev/zero | $T of=out conv=sparse bs=64k status=none; stat -c '%s %b' out
$T if=in of=out count=0 status=noxfer
$T if=in of=out bs=99999999999999999999
$T if=in of=out count=-1
(dd bs=5 count=1 status=none; $T bs=5 count=1 status=none) < in
$T if=in skip=1 bs=5 count=1 status=none; $T if=in iseek=1 bs=5 count=1 status=none
cat in | $T skip=3 bs=10 count=1 iflag=fullblock status=none
$T if=in of=out oseek=1 bs=10 status=none
$T if=in bs=1k | head -c 5
$T if=d; mkdir d; $T if=d
$T if=in of=in conv=notrunc bs=1k count=1 status=none
chmod 000 in; $T if=in

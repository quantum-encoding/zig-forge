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
$T if=in bs=1k status=none | head -c 5
$T if=d; mkdir d; $T if=d status=noxfer
$T if=in of=in conv=notrunc bs=1k count=1 status=none
chmod 000 in; $T if=in
# Numbers
$T if=in of=out bs=K count=1 status=noxfer
$T if=in of=out bs=0x5
$T if=in of=out count=0x5 status=none
$T if=in of=out bs=2xK count=1 status=noxfer
$T if=in of=out bs=5m
$T if=in of=out bs=1MD status=noxfer
$T if=in of=out bs=1kD count=1 status=noxfer
$T if=in of=out 'bs= +5' count=2 status=noxfer
$T if=in of=out bs=5Bx2 count=3 status=noxfer
$T if=in of=out bs=2x
$T if=in of=out bs=1w count=1c status=noxfer
$T if=in of=out bs=9223372036854775807
$T if=in of=out count=9223372036854775807 status=noxfer
$T if=in of=out count=9223372036854775808
[huge] $T if=in of=out seek=16E
[huge] $T if=in of=out bs=10 seek=9223372036854775807
[huge] $T if=in of=out bs=1K seek=9223372036854775807
[huge] $T if=in of=out bs=1K seek=9223372036854775807 conv=notrunc status=noxfer
$T if=in of=out cbs=0
$T count=
# Operands
$T foo
$T if
$T -
$T -x
$T -- if=in of=out status=none
$T if=in --help | head -c 5
$T if=in of=
$T if=
$T IF=in
$T if=nofile if=in of=out status=none
$T conv=
$T conv=lcase,bogus
$T conv=lcase, if=in
$T iflag=
$T conv=ascii,ibm
$T conv=lcase,ucase
$T conv=block,unblock cbs=5 if=in
$T conv=block,unblock if=in status=noxfer
$T conv=excl,nocreat if=in
$T oflag=fullblock if=in
$T iflag=direct,nocache if=in
$T oflag=count_bytes if=in of=out count=3 status=none
$T status=none,noxfer if=in of=out
$T status=default if=in of=out
# What is left of an output file
$T if=nofile of=o
$T if=h of=o bs=0
$T if=h of=o seek=5B status=none
$T if=h of=o seek=5B bs=10 status=none
$T if=h of=o seek=15B bs=10 status=none
$T if=h of=o seek=15B bs=10 conv=notrunc status=none
$T if=h of=o seek=100 bs=1 count=0 status=none
$T if=h of=o count=0 status=none
$T if=h of=o count=0 conv=notrunc status=none
mkdir d; $T if=d of=o status=noxfer
mkdir d; $T if=h of=d
chmod 400 o; $T if=h of=o
chmod 200 o; $T if=h of=o seek=1 bs=5 status=none; chmod 600 o
ln -s o l; $T if=h of=l status=none
ln -s o l; $T if=h of=l oflag=nofollow status=none
ln -s h l; $T if=l iflag=nofollow
ln -s new l; $T if=h of=l status=none
ln -s new l; $T if=h of=l conv=excl status=none
ln -s new l; $T if=h of=l conv=nocreat status=none
umask 077; $T if=h of=n1 status=none
$T if=h of=o oflag=append status=none
$T if=h conv=notrunc oflag=append status=none >>o
$T if=o of=o bs=5 conv=notrunc seek=1 count=2 status=noxfer
# Skipping and counting
$T if=in bs=100 skip=89 status=noxfer
$T if=in bs=8893 skip=1 status=noxfer
$T if=in bs=8892 skip=1 status=noxfer
$T if=in bs=100 skip=1000 status=none
$T if=in bs=10 skip=5B count=7B status=noxfer
$T if=in bs=10 count=20B status=noxfer
$T if=in ibs=10 obs=3 count=2 skip=1 status=noxfer
cat in | $T bs=10 skip=1000 iflag=fullblock status=noxfer
cat in | $T bs=10 skip=25B count=5B iflag=fullblock status=noxfer
(echo a; sleep .2; echo b; sleep .2; echo c) | $T bs=5 skip=1 status=noxfer
(echo a; sleep .2; echo b; sleep .2; echo c; sleep .2; echo d) | $T bs=5 count=4 status=noxfer
(echo a; sleep .2; echo b; sleep .2; echo c) | $T bs=5 count=3 status=none
cat h | (sleep .1; $T bs=2 seek=3 status=noxfer) | od -c
(echo one; echo two) > x; ($T bs=4 count=1 status=none; cat) < x
$T < in > out bs=10 seek=2 count=1 status=none
# Errors while copying
$T if=in of=/dev/full bs=100 status=noxfer
$T if=in of=/dev/full obs=100 status=noxfer
$T if=in of=/dev/full obs=1M status=noxfer
$T if=in of=/dev/full count=0 status=noxfer
$T if=in bs=1 status=noxfer | true
$T if=in <&- of=out status=noxfer
$T of=out <&- status=noxfer
$T if=in >&- status=noxfer
ulimit -f 1; trap '' XFSZ; $T if=/dev/zero of=out bs=1000 count=9 status=noxfer
mkfifo p; $T if=h of=p oflag=nonblock
mkfifo p; $T if=p iflag=nonblock status=noxfer
$T if=h iflag=directory
$T iflag=directory < h
# Conversions
$T if=h conv=ascii,ucase status=none | od -An -tx1
$T if=h conv=ebcdic,ucase status=none | od -An -tx1
$T if=h conv=ibm,block cbs=20 status=none | od -An -tx1
$T if=h conv=ebcdic cbs=20 status=none | $T conv=ascii cbs=20 status=none
for i in $(seq 0 255); do printf "\\$(printf %o $i)"; done > all; for c in ascii ebcdic ibm lcase ucase swab; do $T if=all conv=$c status=none | cksum; done
$T if=in conv=block cbs=3 ibs=7 obs=11 status=noxfer | cksum
$T if=in conv=unblock cbs=6 ibs=7 obs=11 status=noxfer | cksum
printf 'a  \nbcdefg\n\nh' | $T conv=block cbs=4 status=noxfer | od -c
printf 'a   bc d    x ' | $T conv=unblock cbs=4 status=noxfer | od -c
printf 'a  \nbcdefg\n' | $T conv=block,sync cbs=4 bs=8 status=noxfer | od -c
$T if=in conv=swab bs=7 status=noxfer | cksum
$T if=in conv=swab ibs=5 obs=3 status=noxfer | cksum
$T if=in conv=sync bs=1000 status=noxfer | cksum
$T if=in conv=sync ibs=1000 obs=512 status=noxfer | cksum
printf x | $T conv=swab bs=1 status=noxfer | od -c
(head -c 5000 /dev/zero; echo x; head -c 5000 /dev/zero) > z; $T if=z of=o conv=sparse bs=100 status=noxfer; cksum o
(head -c 5000 /dev/zero; echo x; head -c 5000 /dev/zero) > z; $T if=z of=o conv=sparse,notrunc bs=100 status=noxfer; cksum o
head -c 5000 /dev/zero | $T conv=sparse bs=100 status=none | wc -c
$T if=/dev/zero bs=1M count=20 of=out conv=sparse status=none; stat -c '%s %b' out; rm out
$T if=in of=out oflag=sync,dsync status=none
$T if=in of=out oflag=nocache status=none
$T if=in of=out iflag=nocache,noatime status=none
$T if=in of=out bs=4096 oflag=direct status=noxfer; cksum out
[root] $T if=in of=out bs=4096 iflag=noatime status=noxfer
# Statistics
$T if=/dev/zero of=/dev/null bs=1 count=1 2>&1 | sed 's/, [0-9.e-]* s, .*//'
for n in 0 2 999 1000 1023 1024 1500 9949 9950 10239 1048575 1048576 99999999 1000000000; do $T if=/dev/zero of=/dev/null bs=1M count=${n}B iflag=fullblock 2>&1 | tail -1 | sed 's/, [0-9.e-]* s, .*//'; done
$T if=in of=out status=progress 2>&1 | tail -1 | sed 's/, [0-9.e-]* s, .*//'
for n in 5 999999; do (head -c $n /dev/zero; sleep .1) | $T of=/dev/null 2>&1 | tail -1 | grep -c ' 0.1[0-9]* s, [0-9.]* [kM]B/s$'; done
# Signals
($T if=/dev/zero of=/dev/null bs=1 & p=$!; sleep .3; kill -INT $p; wait $p; echo $?) 2>&1 | grep -c 'records in\|records out\|copied'
[nostderr] $T if=/dev/zero of=/dev/null & p=$!; sleep .3; kill -INT $p; wait $p; echo $?
(mkfifo p; $T if=p of=o bs=1 & p=$!; exec 5>p; echo ab >&5; sleep .3; kill -USR1 $p; sleep .3; echo c >&5; exec 5>&-; wait $p; echo $?) 2>&1 | sed 's/, [0-9.e-]* s, .*//'
# standard streams closed: nothing meant for one may land in a file
[nostderr] printf 'data\n' > in1; printf 'old\n' > out1; $T if=in1 of=out1 <&-; cat out1
[nostderr] printf 'data\n' > in1; printf 'old\n' > out1; $T if=in1 of=out1 >&-; cat out1
[nostderr] printf 'data\n' > in1; printf 'old\n' > out1; $T if=in1 of=out1 2>&-; cat out1
[nostderr] printf 'data\n' > in1; printf 'old\n' > out1; $T if=in1 of=out1 <&- >&- 2>&-; cat out1
[nostderr] printf 'data\n' > in1; printf 'old\n' > out1; $T of=out1 < in1 >&-; cat out1
[nostderr] printf 'data\n' > in1; printf 'old\n' > out1; $T of=out1 < in1 2>&-; cat out1
[nostderr] printf 'data\n' > in1; printf 'old\n' > out1; $T if=in1 of=out1 bs=1 count=2 conv=notrunc <&- >&- 2>&-; cat out1

!setup
mkdir -p d/sub e; printf 'hello\n' > d/a; printf 'bbb' > d/sub/b; ln -s a d/l; ln d/a d/h; chmod 600 d/sub/b; touch -d '2001-02-03 04:05:06' d/a d/sub/b d/sub d
M='--mtime=2001-02-03 --sort=name'; tar $M -cf ref.tar d; tar $M -czf ref.tgz d; tar $M -cJf ref.txz d; tar $M --format=pax --pax-option=exthdr.name=%d/p/%f,delete=atime,delete=ctime -cf pax.tar d; tar $M --format=ustar -cf us.tar d
!end
$T cf o.tar d; tar tvf o.tar | sort; rm o.tar
$T -cf o.tar d; mkdir x; tar xpf o.tar -C x; rm o.tar
$T -czf o.tgz d; tar tzf o.tgz | sort; rm o.tgz
$T cf - d | tar tf - | sort
$T cvf o.tar d; rm o.tar
$T tf ref.tar
$T tvf ref.tar
$T -tf ref.tgz
$T tzf ref.tgz
$T tf ref.txz
$T xf ref.tar -C e
$T xpf ref.tar -C e
$T xvf ref.tar -C e
$T xzf ref.tgz -C e
$T xf pax.tar -C e
$T xf us.tar -C e
cat ref.tar | $T xf - -C e
cat ref.tar | $T x -C e
$T xf ref.tar -C e d/a
$T xf ref.tar -C e d/sub
$T xf ref.tar -C e nofile
$T xf nofile.tar
$T cf o.tar nofile; rm -f o.tar
$T cf o.tar
$T
$T xf ref.tar -C nodir
$T xOf ref.tar d/a
$T xf ref.tar --strip-components=1 -C e
$T cf o.tar --exclude=sub d; tar tf o.tar | sort; rm o.tar
$T cf o.tar -C d a sub; tar tf o.tar | sort; rm o.tar
$T rf ref.tar e; tar tf ref.tar | sort
echo garbage > g.tar; $T tf g.tar
echo garbage > g.tar; $T xf g.tar -C e
head -c 5000 ref.tar > tr.tar; $T xf tr.tar -C e
: > z.tar; $T tf z.tar
head -c 10240 /dev/zero > z.tar; $T tf z.tar
echo pwned > /w/evil-$$ 2>/dev/null; python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('../up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));i=tarfile.TarInfo('ok');i.size=2;t.addfile(i,io.BytesIO(b'y\n'));t.close()"; mkdir -p q/r; cd q/r; $T xf ../../ev.tar; echo $?
python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('/w/s0-abs/up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; cd e; $T xf ../ev.tar; echo $?
python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('s');i.type=tarfile.SYMTYPE;i.linkname='..';t.addfile(i);i=tarfile.TarInfo('s/up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; cd e; $T xf ../ev.tar; echo $?
python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('h');i.type=tarfile.LNKTYPE;i.linkname='../d/a';t.addfile(i);i=tarfile.TarInfo('h');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; cd e; $T xf ../ev.tar; echo $?
n=$(printf 'n%.0s' $(seq 1 150)); echo l > d/$n; $T cf o.tar d; mkdir x; tar xf o.tar -C x; rm o.tar
n=$(printf 'n%.0s' $(seq 1 150)); echo l > d/$n; tar cf o.tar d; $T xf o.tar -C e; rm o.tar
n=$(printf 'n%.0s' $(seq 1 150)); mkdir -p d/$n/$n; echo l > d/$n/$n/f; $T cf o.tar d; mkdir x; tar xf o.tar -C x; rm o.tar
n=$(printf 'n%.0s' $(seq 1 150)); ln -s $n d/ll; $T cf o.tar d; mkdir x; tar xf o.tar -C x; rm o.tar
truncate -s 9G big; $T cf - big | tar tvf - | awk '{print $3}'; rm big
[root] chown 1:2 d/a; $T cf o.tar d; mkdir x; tar xpf o.tar -C x; rm o.tar
[root] chown 1:2 d/a; tar cf o.tar d; $T xpf o.tar -C e; rm o.tar
mkfifo d/p; $T cf o.tar d; mkdir x; tar xf o.tar -C x; rm o.tar
chmod 000 d/a; $T cf o.tar d; echo $?; rm -f o.tar
echo keep > e/k; mkdir e/d; ln -s ../../keepme e/d/a; echo orig > keepme; $T xf ref.tar -C e; cat keepme
mkdir e/d; echo old > e/d/a; $T xkf ref.tar -C e; echo $?
$T --bogus
$T cf /dev/full d
$T xf ref.tar -C e --keep-newer-files
$T cf o.tar d ./d/a; tar tf o.tar | sort; rm o.tar
$T cf o.tar /etc/hostname; tar tf o.tar; rm o.tar
cp d/a 'sp ace'; $T cf o.tar 'sp ace'; tar tf o.tar; rm o.tar
$T df ref.tar
[nostderr] chmod 000 d/a; $T cf o.tar d; echo $?; tar tf o.tar | sort; rm -f o.tar
[root] mkdir m; mount -t tmpfs -o size=16k tmpfs m; head -c 100000 /dev/zero > d/big; $T cf m/o.tar d 2>/dev/null; echo $?; umount m

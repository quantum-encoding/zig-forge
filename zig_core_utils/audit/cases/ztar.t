!setup
mkdir -p d/sub e; printf 'hello\n' > d/a; printf 'bbb' > d/sub/b; ln -s a d/l; ln d/a d/h; chmod 600 d/sub/b; touch -d '2001-02-03 04:05:06' d/a d/sub/b d/sub d
M='--mtime=2001-02-03 --sort=name'; tar $M -cf ref.tar d; tar $M -czf ref.tgz d; tar $M -cJf ref.txz d; tar $M --format=pax --pax-option=exthdr.name=%d/p/%f,delete=atime,delete=ctime -cf pax.tar d; tar $M --format=ustar -cf us.tar d
mkdir g; (cd g; mkdir -p d/sub e; printf 'hello\n' > d/a; printf 'bbb' > d/sub/b; ln -s a d/l; ln d/a d/h; chmod 600 d/sub/b; touch -h -d 2001-02-03 d/l; touch -d '2001-02-03 04:05:06' d/a d/sub/b d/sub d; tar --sort=name -cf r.tar d)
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
$T rf ref.tar e; tar tf ref.tar | sort; rm ref.tar
echo garbage > g.tar; $T tf g.tar
echo garbage > g.tar; $T xf g.tar -C e
head -c 5000 ref.tar > tr.tar; $T xf tr.tar -C e
: > z.tar; $T tf z.tar
head -c 10240 /dev/zero > z.tar; $T tf z.tar
python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('../up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));i=tarfile.TarInfo('ok');i.size=2;t.addfile(i,io.BytesIO(b'y\n'));t.close()"; mkdir -p q/r; cd q/r; $T xf ../../ev.tar; echo $?
python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('/w-abs/up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; cd e; $T xf ../ev.tar; echo $?
python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('s');i.type=tarfile.SYMTYPE;i.linkname='..';t.addfile(i);i=tarfile.TarInfo('s/up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; cd e; $T xf ../ev.tar; echo $?
python3 -c "import tarfile,io;t=tarfile.open('ev.tar','w');i=tarfile.TarInfo('h');i.type=tarfile.LNKTYPE;i.linkname='../d/a';t.addfile(i);i=tarfile.TarInfo('h');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; cd e; $T xf ../ev.tar; echo $?
n=$(printf 'n%.0s' $(seq 1 150)); echo l > d/$n; $T cf o.tar d; mkdir x; tar xf o.tar -C x; rm o.tar
n=$(printf 'n%.0s' $(seq 1 150)); echo l > d/$n; tar cf o.tar d; $T xf o.tar -C e; rm o.tar
n=$(printf 'n%.0s' $(seq 1 150)); mkdir -p d/$n/$n; echo l > d/$n/$n/f; $T cf o.tar d; mkdir x; tar xf o.tar -C x; rm o.tar
n=$(printf 'n%.0s' $(seq 1 150)); ln -s $n d/ll; $T cf o.tar d; mkdir x; tar xf o.tar -C x; rm o.tar
[huge] truncate -s 9G big; $T cf - big | head -c 512 | tar tvf - 2>/dev/null | awk '{print $3}'; rm big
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
# One situation each, in g.
cd g; $T tf r.tar x y; echo $?
cd g; $T xf r.tar -C e d/a/; echo $?; ls e
cd g; $T tvvf r.tar
cd g; $T tvf r.tar --numeric-owner
cd g; $T tvf r.tar --full-time
cd g; $T tvRf r.tar
cd g; $T cvvf o.tar d --sort=name
cd g; $T cvf - d >/dev/null
cd g; $T cvPf o.tar /etc/hostname
cd g; $T cf o.tar /etc/hostname /etc/hosts; echo $?; tar tf o.tar; rm -f *.tar
cd g; tar; echo $?
cd g; $T cf; echo $?; rm -f *.tar
cd g; $T cxf o.tar d; echo $?; rm -f *.tar
cd g; $T cf o.tar; echo $?; rm -f *.tar
cd g; $T tf nofile; echo $?
cd g; $T cf nodir/o.tar d; echo $?; rm -f *.tar
cd g; $T cf o.tar nofile d; echo $?; rm -f *.tar
cd g; $T xf r.tar -C nodir; echo $?
cd g; $T --bogus; echo $?
cd g; $T xf r.tar --strip-components=2 -C e; find e
cd g; $T --format=foo -cf o d; echo $?; rm -f *.tar
cd g; echo x >d/a; chmod 755 d/sub; mv d/l was; $T df r.tar; echo $?
cd g; echo hellO >d/a; touch -d "2001-02-03 04:05:06" d/a; ln -sfn q d/l; mv d/sub was; touch d/sub; $T dvf r.tar; echo $?
cd g; mv d/h was; cp -p d/a d/h; $T df r.tar; echo $?
cd g; head -c 5000 r.tar > t.tar; $T tf t.tar; echo $?
cd g; head -c 1024 r.tar > t.tar; $T tvf t.tar; echo $?
cd g; head -c 512 /dev/zero > t.tar; $T tf t.tar; echo $?
cd g; head -c 100 /dev/zero > t.tar; $T tf t.tar; echo $?
cd g; (cat r.tar r.tar) > t.tar; $T tf t.tar; $T tif t.tar; echo $?
cd g; printf "\37\213xx" > t.tgz; $T tf t.tgz; echo $?
cd g; mkdir -p e/d; echo old > e/d/a; $T xf r.tar -C e; cat e/d/a; stat -c "%a %Y %n" e/d e/d/*
cd g; mkdir -p e/d; echo old > e/d/a; $T xkvf r.tar -C e; echo $?; cat e/d/a
cd g; mkdir -p e/d; echo old > e/d/a; $T xvf r.tar --skip-old-files -C e; echo $?; cat e/d/a
cd g; mkdir -p e/d; echo old > e/d/a; ln e/d/a e/x; $T xf r.tar --overwrite -C e; echo $?; cat e/x
cd g; mkdir -p e/d; echo old > e/d/a; $T xvf r.tar --keep-newer-files -C e; echo $?; cat e/d/a
cd g; mkdir -p e/d/a/q; $T xvf r.tar -C e; echo $?
cd g; mkdir -p e/d/a/q; $T xvf r.tar --recursive-unlink -C e; echo $?
cd g; mkdir -p e/d/a; $T xf r.tar -C e; echo $?; ls -l e/d | wc -l
cd g; mkdir e/q; ln -s q e/d; $T xf r.tar -C e; echo $?; ls -l e | cut -c1; ls e/q
cd g; $T rf r.tar e; $T tvf r.tar | cut -c1-30; stat -c %s r.tar; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; touch d/a; echo n > d/n; $T uvf r.tar d --sort=name; $T tf r.tar; rm -f *.tar
cd g; $T cf s.tar e; $T Af r.tar s.tar; $T tf r.tar; echo $?; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T f r.tar --delete d/a; echo $?; $T tf r.tar; rm -f *.tar
cd g; $T czf o.tgz d; $T rf o.tgz e; echo $?; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T xOf r.tar
cd g; $T xvOf r.tar d/a
cd g; $T xf r.tar --transform s/d/D/ -C e; find e | sort
cd g; $T cvf o.tar --transform "s,^d,x/&," d --sort=name; tar tvf o.tar | cut -c1-10,48-
cd g; $T cvf o.tar --show-transformed-names --xform "s/[ab]/<&>/gi;s/x/y/" d --sort=name
cd g; $T cf o.tar --owner=foo:7 --group=bar:8 --mode=a+w --mtime=@0 d/a; tar tvf o.tar; tar tvf o.tar --numeric-owner
cd g; $T cf o.tar --owner=5 --group=9 --mtime="2020-01-02 03:04:05" d/a; tar tvf o.tar
cd g; $T cf o.tar --owner=root d/a; tar tvf o.tar --numeric-owner
cd g; printf "d/a\nd/sub\n" > l; $T cvf o.tar -T l
cd g; printf "d/a\0d/sub\0" | $T cvf o.tar --null -T -
cd g; printf "sub\n*.o\n" > x; touch d/f.o d/sub/g.o d/sub.c; $T cvf o.tar -X x d --sort=name; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T cvf o.tar --exclude=d/sub d --sort=name
cd g; $T cvf o.tar --exclude=./d/sub ./d --sort=name
cd g; $T cvf o.tar --exclude="*b" --anchored --exclude="a" d --sort=name
cd g; $T cvf o.tar --no-recursion d
cd g; mkdir d/.git d/CVS; $T cvf o.tar --exclude-vcs d --sort=name; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T tf r.tar --wildcards "*b"
cd g; $T tf r.tar "*b"; echo $?
cd g; $T tf r.tar --exclude=a
cd g; $T tf r.tar d/a d/a; echo $?
cd g; $T tf r.tar --occurrence d/a; echo $?
cd g; $T cvhf o.tar d --sort=name; tar tvf o.tar | cut -c1-10
cd g; $T cvf o.tar d --hard-dereference --sort=name; tar tvf o.tar | cut -c1-10
cd g; $T cvf o.tar d --remove-files --sort=name; ls; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; python3 -c "import socket;s=socket.socket(socket.AF_UNIX);s.bind(\"d/k\")"; $T cf o.tar d; echo $?; rm -f *.tar
cd g; $T cvf o.tar o.tar d/a; echo $?; rm -f *.tar
cd g; $T cvf d/o.tar d --sort=name; echo $?; rm -f *.tar
cd g; $T cf o.tar -N 2010-01-01 d; tar tf o.tar; echo $?; rm -f *.tar
cd g; chmod 500 d; $T cf o.tar d; $T xf o.tar -C e; stat -c %a e/d; ls e/d; chmod 700 d e/d; rm -f *.tar
cd g; chmod 000 d/sub; $T cf o.tar d; echo $?; chmod 700 d/sub; rm -f *.tar
cd g; mkdir f; umask 077; $T xf r.tar -C e; stat -c "%a %n" e/d e/d/*; $T xpf r.tar -C f; stat -c "%a %n" f/d f/d/*
cd g; $T xmf r.tar -C e; stat -c %Y e/d/a | wc -c
cd g; $T xvvf r.tar -C e | cut -c1-20
cd g; echo d > ans; $T xwf r.tar -C e < ans; find e
cd g; $T cf o.tar -b 1 d; stat -c %s o.tar; $T cf o.tar --record-size=1K d; stat -c %s o.tar; $T cf o.tar -b 0 d; echo $?; rm -f *.tar
cd g; $T -cf o.tar -C d a -C sub b; tar tf o.tar
cd g; $T cf o.tar d/../d/a; echo $?; tar tf o.tar; rm -f *.tar
cd g; $T cf o.tar .; tar tf o.tar | sort | head -5; rm -f *.tar
cd g; $T cf o.tar d/ d//a; tar tf o.tar
cd g; $T -cvzf o.x d/a; $T cavf o.tgz d/a; tar tvf o.tgz; $T caf o.zst d/a; tar tf o.zst; $T cJf o.txz d; tar tf o.txz | wc -l; $T cjf o.tbz d; tar tf o.tbz | wc -l; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
# Headers, byte for byte: what stays in the folder is compared.
cd g; $T --sort=name -cf o.tar d
cd g; n=$(printf 'n%.0s' $(seq 1 120)); mkdir k; touch k/$n; ln -s $n$n k/l; ln k/$n k/z; touch -h -d 2001-02-03 k/* k; $T cf o.tar --sort=name k
cd g; for i in 99 100 101 155 156 200; do n=$(printf 'n%.0s' $(seq 1 $i)); mkdir -p k/$n/x; echo $i > k/$n/x/f; done; touch -d 2001-02-03 $(find k | sort -r); $T cf o.tar --sort=name k
cd g; $T --format=ustar --sort=name -cf o.tar d
cd g; $T --format=v7 --sort=name -cf o.tar d
cd g; n=$(printf 'n%.0s' $(seq 1 90)); mkdir -p $n/$n/$n; touch $n/$n/f $n/$n/$n/f; touch -d 2001-02-03 $(find $n | sort -r); $T --format=ustar --sort=name -cf o.tar $n; echo $?
cd g; $T --format=pax --sort=name --mtime=@5.25 -cf o.tar d; tar --full-time -tvf o.tar; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; n=$(printf 'n%.0s' $(seq 1 120)); mkdir -p k/$n$n; touch k/$n$n/$n; ln -s $n$n k/l; $T --format=pax -cf o.tar k; tar tvf o.tar | cut -c1-10,40-; rm o.tar; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; truncate -s 1M s; printf x >> s; touch -d 2001-02-03 s; $T cSf o.tar s; mkdir x; $T xf o.tar -C x; cmp s x/s; stat -c '%b' x/s
cd g; python3 -c "f=open('s','wb');[(f.seek(i*200000),f.write(b'x'*5000)) for i in range(40)];f.truncate(9000000)"; touch -d 2001-02-03 s; $T cSf o.tar s; mkdir x; tar xf o.tar -C x; cmp s x/s
cd g; python3 -c "f=open('s','wb');[(f.seek(i*200000),f.write(b'x'*5000)) for i in range(40)];f.truncate(9000000)"; tar cSf r2.tar s; $T xf r2.tar -C e; cmp s e/s; $T tvf r2.tar | awk '{print $1,$2,$3}'; stat -c '%s %b' e/s; rm -f *.tar
cd g; python3 -c "f=open('s','wb');[(f.seek(i*200000),f.write(b'x'*5000)) for i in range(40)];f.truncate(9000000)"; for v in 0.0 0.1 1.0; do tar --format=pax --sparse-version=$v -cSf r$v.tar s; mkdir x$v; $T xf r$v.tar -C x$v; cmp s x$v/s; $T tvf r$v.tar | awk '{print $1,$2,$3}'; done; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
[huge] cd g; truncate -s 2500M big; printf end >> big; tar cSf r2.tar big; $T tvf r2.tar | awk '{print $1,$2,$3}'; $T xOf r2.tar | tail -c 3; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
[huge] cd g; truncate -s 9G big; $T cf - --format=pax big | head -c 2000 | tar tvf - 2>/dev/null | cut -c1-45; rm -f *.tar
cd g; touch -d 1960-01-01 d/a; $T cf o.tar d/a; tar tvf o.tar
cd g; touch -d 1960-01-01 d/a; tar cf r2.tar d/a; $T tvf r2.tar; $T xf r2.tar -C e; stat -c %Y e/d/a; rm -f *.tar
cd g; touch -d '2001-02-03 04:05:06.789' d/a; tar --format=pax -cf r2.tar d/a; $T --full-time -tvf r2.tar; $T xf r2.tar -C e; stat -c %y e/d/a; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
[root] cd g; chown 3000000:4000000 d/a; $T cf o.tar d/a; tar tvf o.tar
[root] cd g; mknod c c 1 3; mknod b b 7 9; touch -d 2001-02-03 c b; $T cf o.tar c b; $T tvf o.tar; $T xf o.tar -C e; stat -c '%F %t %T %a' e/c e/b
[root] cd g; chmod 6755 d/a; chown 1:2 d/a; tar cf r2.tar d/a; $T xf r2.tar -C e; stat -c '%a %u %g' e/d/a; $T xf r2.tar --no-same-owner --no-same-permissions -C e; stat -c '%a %u %g' e/d/a; rm -f *.tar
cd g; chmod 6755 d/a; tar cf r2.tar d/a; $T xf r2.tar -C e; stat -c %a e/d/a; $T xpf r2.tar -C e; stat -c %a e/d/a; rm -f *.tar
[root] cd g; tar --owner=daemon:77 --group=nosuch:88 -cf r2.tar d/a; $T xf r2.tar -C e; stat -c '%u %g' e/d/a; $T xf r2.tar --numeric-owner -C e; stat -c '%u %g' e/d/a; rm -f *.tar
cd g; echo hi > 'a b'; echo x > "$(printf 'n\nl\t\\q')"; $T cf o.tar a* n*; $T tf o.tar; $T xvf o.tar -C e; ls -Q e; rm -f *.tar
[utf8] cd g; echo x > "$(printf 'caf\303\251 \377')"; $T cf o.tar caf*; $T tf o.tar; rm -f *.tar
# Hostile archives: nothing may appear outside of e.
cd g; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('s');i.type=tarfile.SYMTYPE;i.linkname='/tmp';t.addfile(i);i=tarfile.TarInfo('s/zcu-up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -C e; echo $?; ls /tmp/zcu-up; readlink e/s
cd g; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('a');i.type=tarfile.SYMTYPE;i.linkname='b';t.addfile(i);i=tarfile.TarInfo('b');i.type=tarfile.SYMTYPE;i.linkname='..';t.addfile(i);i=tarfile.TarInfo('a/up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -C e; echo $?; ls; readlink e/a e/b
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('l');i.type=tarfile.SYMTYPE;i.linkname='../v';t.addfile(i);i=tarfile.TarInfo('h');i.type=tarfile.LNKTYPE;i.linkname='l';t.addfile(i);i=tarfile.TarInfo('h');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -C e; echo $?; cat v; ls -l e | cut -c1; readlink e/l
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('h');i.type=tarfile.LNKTYPE;i.linkname='../v';t.addfile(i);t.close()"; $T xf h.tar -C e; echo $?; ls e
cd g; echo safe > v; ln -s ../v e/f; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -C e; $T xf h.tar --overwrite -C e; cat v e/f
cd g; mkdir out; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('x');i.type=tarfile.DIRTYPE;i.mode=0o755;t.addfile(i);i=tarfile.TarInfo('x');i.type=tarfile.SYMTYPE;i.linkname='../out';t.addfile(i);i=tarfile.TarInfo('x/f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -C e; echo $?; ls out; readlink e/x
cd g; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('good/../../up');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T tf h.tar; $T xf h.tar -C e; echo $?; find .
cd g; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('a\x1b[31mb');i.size=0;t.addfile(i);t.close()"; $T tf h.tar
cd g; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w',format=tarfile.PAX_FORMAT,pax_headers={'comment':'x'*3000});i=tarfile.TarInfo('g');i.pax_headers={'mtime':'123.5','path':'p/q'};i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T tvf h.tar | cut -c1-60; $T xf h.tar -C e; cat e/p/q
# Compressed, both ways.
cd g; $T czf o.tgz --sort=name d; gzip -t o.tgz; gzip -dc o.tgz | cmp - r.tar; rm o.tgz
cd g; for f in gzip bzip2 xz lzma zstd; do $f -c < r.tar > r.$f; $T tf r.$f | wc -l; $T tf - < r.$f | wc -l; cat r.$f | $T tf - > /dev/null; done; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T cjf o.tbz d; $T cJf o.txz d; $T --zstd -cf o.zst d; $T --lzma -cf o.lz d; for f in o.*; do tar tf $f | wc -l; done; rm o.*
cd g; $T caf o.tar.gz d; $T caf o.tar.xz d; file -b o.* | cut -c1-5; rm o.*
cd g; $T -I 'gzip -1' -cf o.x d; $T -I gzip -tf o.x | wc -l; rm o.x
[nostderr] cd g; for i in 1 2 3 4 5 6 7 8; do $T -I nosuchprogram -cf o.x d; echo $?; done; rm -f o.x; rm -f *.tar
[nostderr] cd g; $T tzf r.tar; echo $?
[nostderr] cd g; gzip -c r.tar | head -c 200 > t.tgz; $T xf t.tgz -C e; echo $?; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
[nostderr] cd g; printf '\037\213xx' > t.tgz; $T tf t.tgz; echo $?
# More of changing archives.
cd g; mkdir d/new; echo n > d/new/f; $T uvf r.tar d --sort=name; tar tf r.tar; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T rf r.tar e d/a; $T rf r.tar e; tar tf r.tar; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T rf new.tar d/a; tar tf new.tar
cd g; $T f r.tar --delete d/sub; echo $?; tar tf r.tar; $T f r.tar --delete nofile; echo $?; rm -f *.tar
cd g; seq 1 20000 > d/big; tar cf r.tar --sort=name d; $T --delete -f r.tar d/a; tar xOf r.tar d/big | cmp - d/big; tar tf r.tar; rm -f *.tar
cd g; tar cf s.tar e d/a; $T Af r.tar s.tar s.tar; tar tf r.tar; $T Af r.tar r.tar; echo $?; rm -f *.tar
cd g; (cat r.tar; echo junk) > j.tar; $T rf j.tar e; tar tf j.tar; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
[nostderr] cd g; head -c 1100 r.tar > j.tar; $T rf j.tar e; echo $?; rm -f *.tar
[nostderr] cd g; (head -c 1536 r.tar; head -c 512 /dev/zero | tr '\0' x; tail -c +1537 r.tar) > j.tar; $T tf j.tar; echo $?
cd g; umask 027; mkdir -p k/l; touch k/l/f; tar cf r2.tar k/l/f; $T xf r2.tar -C e; stat -c '%a %n' e/k e/k/l e/k/l/f; ls; find . -name "*.t*" -exec rm {} +; rm -f r.* o.*
cd g; $T cf o.tar --exclude-tag=a d; tar tf o.tar; $T cf o.tar --exclude-tag-all=a d e; tar tf o.tar; rm -f *.tar
cd g; printf 'Signature: 8a477f597d28d172789f06886806bc55' > d/sub/CACHEDIR.TAG; $T cf o.tar --sort=name --exclude-caches-all d; tar tf o.tar
[root] cd g; mkdir m; mount -t tmpfs tmpfs m; touch m/x; $T cf o.tar --one-file-system --sort=name m d .; tar tf o.tar; umount m; rm o.tar
cd g; $T cf o.tar --sort=name --xform 's/a/\U&/;s,^d/,,' d; tar tvf o.tar | cut -c1-10,48-
cd g; $T cf o.tar --sort=name --xform 's/a/Z/S;s/d/D/H' d; tar tvf o.tar | cut -c1-10,48-
cd g; $T xf r.tar --xform 's/d/D/' --strip-components=1 -C e; find e | sort
cd g; $T cf o.tar --remove-files d; echo $?; ls; rm o.tar
[nofs] cd g; $T xf r.tar --no-overwrite-dir -C e; mkdir -p x/d; chmod 700 x/d; $T xf r.tar --no-overwrite-dir -C x; stat -c %a x/d
cd g; mkdir e/q; ln -s q e/d; $T xf r.tar --keep-directory-symlink -C e; ls -l e | cut -c1; ls e/q
cd g; mkdir -p e/d/a/q; $T xf r.tar --recursive-unlink -C e; ls -l e/d | cut -c1
[nostderr] cd g; head -c 3000000 /dev/zero > big; for i in 1 2 3; do $T -I false -cf o.x big; echo $?; done; rm -f o.x big
# standard streams closed: nothing meant for one may land in a file
[nofs] mkdir q1; echo 1 > q1/a; echo 2 > q1/b; $T -cvf o1.tar q1 <&-; tar -tf o1.tar | sort; tar -xOf o1.tar q1/a q1/b
[nofs] mkdir q1; echo 1 > q1/a; echo 2 > q1/b; $T -cvf o1.tar q1 >&-; tar -tf o1.tar | sort; tar -xOf o1.tar q1/a q1/b
[nofs] mkdir q1; echo 1 > q1/a; echo 2 > q1/b; $T -cvf o1.tar q1 2>&-; tar -tf o1.tar | sort; tar -xOf o1.tar q1/a q1/b
[nofs] mkdir q1; echo 1 > q1/a; echo 2 > q1/b; $T -cvf o1.tar q1 <&- >&- 2>&-; tar -tf o1.tar | sort; tar -xOf o1.tar q1/a q1/b
[nofs] mkdir q1 q2; echo 1 > q1/a; echo 2 > q1/b; tar -cf o1.tar q1; $T -xvf o1.tar -C q2 <&-; cat q2/q1/a q2/q1/b
[nofs] mkdir q1 q2; echo 1 > q1/a; echo 2 > q1/b; tar -cf o1.tar q1; $T -xvf o1.tar -C q2 >&-; cat q2/q1/a q2/q1/b
[nofs] mkdir q1 q2; echo 1 > q1/a; echo 2 > q1/b; tar -cf o1.tar q1; $T -xvf o1.tar -C q2 2>&-; cat q2/q1/a q2/q1/b
[nofs] mkdir q1 q2; echo 1 > q1/a; echo 2 > q1/b; tar -cf o1.tar q1; $T -xvf o1.tar -C q2 <&- >&- 2>&-; cat q2/q1/a q2/q1/b
# With standard streams closed, no file takes their place.
cd g; $T cvf o.tar --sort=name d >&-; tar tf o.tar; rm o.tar
cd g; $T xvf r.tar -C e >&-; cat e/d/a e/d/sub/b
cd g; $T xf r.tar nofile d/a -C e 2>&-; cat d/a
# A member that replaces a link from the same archive must not write through it.
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('f');i.type=tarfile.SYMTYPE;i.linkname='../v';t.addfile(i);i=tarfile.TarInfo('f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar  -C e; echo $?; cat v; stat -c "%F" e/f; cat e/f
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('f');i.type=tarfile.SYMTYPE;i.linkname='../v';t.addfile(i);i=tarfile.TarInfo('f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar --overwrite -C e; echo $?; cat v; stat -c "%F" e/f; cat e/f
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('f');i.type=tarfile.SYMTYPE;i.linkname='../v';t.addfile(i);i=tarfile.TarInfo('f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -U -C e; echo $?; cat v; stat -c "%F" e/f; cat e/f
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('f');i.type=tarfile.SYMTYPE;i.linkname='../v';t.addfile(i);i=tarfile.TarInfo('f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -P -C e; echo $?; cat v; stat -c "%F" e/f; cat e/f
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('f');i.type=tarfile.SYMTYPE;i.linkname='../v';t.addfile(i);i=tarfile.TarInfo('f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar --overwrite -P -C e; echo $?; cat v; stat -c "%F" e/f; cat e/f
cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('f');i.type=tarfile.SYMTYPE;i.linkname='v2';t.addfile(i);i=tarfile.TarInfo('f');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar -C e; echo $?; ls -A e; cat e/f
[nostderr] cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('s');i.type=tarfile.SYMTYPE;i.linkname='..';t.addfile(i);i=tarfile.TarInfo('s/v');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar --overwrite -C e; echo $?; cat v; readlink e/s
[nostderr] cd g; echo safe > v; python3 -c "import tarfile,io;t=tarfile.open('h.tar','w');i=tarfile.TarInfo('s');i.type=tarfile.SYMTYPE;i.linkname='..';t.addfile(i);i=tarfile.TarInfo('s/v');i.size=2;t.addfile(i,io.BytesIO(b'x\n'));t.close()"; $T xf h.tar --unlink-first --recursive-unlink -C e; echo $?; cat v
# --remove-files: originals go only once the archive is safe.
cd g; $T czf o.tgz --remove-files d; echo $?; ls; tar tzf o.tgz | wc -l; rm o.tgz; ls -A
cd g; $T cf o.tar --remove-files -C d a -C sub b; echo $?; find d; tar tf o.tar; mv o.tar ..
[nofs] cd g; $T rf r.tar --remove-files e d/sub; echo $?; ls; ls d; tar tf r.tar | tail -3
[root,nostderr,nofs] cd g; mkdir m; mount -t tmpfs -o size=16k tmpfs m; head -c 100000 /dev/zero > d/big; $T cf m/o.tar --remove-files d; echo $?; ls d; umount m
[root,nostderr,nofs] cd g; mkdir m; mount -t tmpfs -o size=16k tmpfs m; head -c 100000 /dev/urandom > d/big; $T czf m/o.tgz --remove-files d; echo $?; ls d; umount m
[nostderr,nofs] cd g; $T -I false -cf o.x --remove-files d; echo $?; ls d
[nostderr,nofs] cd g; $T cf /dev/full --remove-files d; echo $?; ls d

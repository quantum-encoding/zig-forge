!setup
mkdir d
!end
f=$($T); test -f $f && stat -c '%a %s' $f; echo ${#f} ${f%/*}; rm $f
f=$($T -d); test -d $f && stat -c %a $f; rmdir $f
f=$($T foo.XXXXXX); echo ${#f} ${f%.*}; stat -c '%a %F' $f; rm $f
f=$($T foo.XXX); echo ${#f} ${f%.*}; rm $f
$T foo.XX
$T foo
$T foo.XXXXXX.txt | sed 's/foo\..*\.txt/ok/'; rm -f foo*
$T --suffix=.c fooXXXX | sed 's/foo....\.c/ok/'; rm -f foo*
$T --suffix=.c foo
$T --suffix=a/b fooXXXX
$T -d d/XXXXXX | cut -c1-2; rmdir d/*
$T -u foo.XXXXXX | cut -c1-4; ls
$T -p d x.XXXX | cut -c1-4; rm d/*
$T --tmpdir=d x.XXXX | cut -c1-4; rm d/*
$T --tmpdir=d a/x.XXXX
$T -p d /x.XXXX
TMPDIR=$PWD/d $T >/dev/null; ls d | wc -l; rm d/*
TMPDIR=$PWD/d $T -t x.XXX > /dev/null; ls d | cut -c1-2; rm d/*
$T -t a/x.XXX
$T nodir/x.XXX
$T -q nodir/x.XXX
$T a.XXX b.XXX
$T --bogus
chmod 555 d; $T d/XXX
umask 0; f=$($T foo.XXXXXX); stat -c %a $f; rm $f
umask 777; f=$($T foo.XXXXXX); stat -c %a $f; rm -f $f
for i in $(seq 1 40); do $T fXXXX; done | sort -u | wc -l; rm f*
$T XXXXaXXXbXX | cut -c1-4; rm -f XXXX*
TMPDIR=/nonexistent $T
$T ''
# standard streams closed: nothing meant for one may land in a file
[nofs] $T -p . zzXXXXXX <&- | wc -l; ls | grep -c '^zz......$'; cat zz??????
[nofs] $T -p . zzXXXXXX >&-; ls | grep -c '^zz......$'; cat zz??????
[nofs] $T -p . zzXXXXXX 2>&- | wc -l; ls | grep -c '^zz......$'; cat zz??????
[nofs] $T -p . zzXXXXXX <&- >&- 2>&-; ls | grep -c '^zz......$'; cat zz??????

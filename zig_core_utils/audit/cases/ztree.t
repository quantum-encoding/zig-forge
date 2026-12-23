!setup
mkdir -p d/sub/deep e; echo hello > d/a.txt; : > d/.hid; ln -s a.txt d/lnk; ln -s nowhere d/dang; : > 'd/sp ace'; : > d/B; ln -s ../sub d/sub/up; chmod 755 d/B
!end
$T d
$T
$T -a d
$T -d d
$T -L 1 d
$T -L 0 d
$T -f d
$T -i d
$T --noreport d
$T -s d
$T -p d
$T -h d
$T -F d
$T -P '*.txt' d
$T -I 'sub' d
$T --dirsfirst d
$T -r d
$T -J d
$T -X d
$T nodir
$T d e
$T -C d
$T -n d
$T --bogus
$T -Q d
$T --charset=ascii d
[utf8] $T d
$T -l d
$T --du -s d | tail -1
$T -t d | tail -1
$T -x d
$T -u -g d
$T d/a.txt
chmod 000 d/sub; $T d
$T -o out d
!setup
export LC_ALL=C; mkdir -p d/sub/deep d/empty e d/ow d/st m/a m/b; echo hello > d/a.txt; ln -s a.txt d/lnk; ln -s nowhere d/dang; : > d/B; chmod 755 d/B; mkfifo d/p; : > d/a9; : > d/a10; : > d/x.tar; chmod 4755 d/a9; : > d/g; chmod 2755 d/g; chmod 1777 d/st; chmod o+w d/ow; ln -s sub d/sl; ln -s /dev/null d/dn; echo z > d/sub/z; ln d/a.txt d/hl; ln -s sl d/s2; : > d/.hid; mkdir d/.hd; : > d/.hd/q; : > m/b/f; : > 'd/sp ace'; : > "$(printf 'd/n\nl')"; : > "$(printf 'd/e\033[1m')"; : > "$(printf 'd/\303\251')"; : > "$(printf 'd/q"\\&<>')"; head -c 123456 /dev/zero > d/big; mkdir names; : > "$(printf 'names/\377')"; : > "$(printf 'names/\302\205x')"; ln -s "$(printf 'a\nb c')" names/ln; find . -exec touch -h -d '2020-01-02 03:04:05' {} +; touch -d '2001-02-03 04:05:06' d/a.txt; touch -d '2090-01-01' d/sub/z; touch -d '1999-01-01' d/B
!end
# Lines and names
$T --charset=utf-8 d
$T -S d/sub; $T --charset=cp437 d
$T -A d
$T -N d
$T -q d
$T -Q d
[utf8] LC_ALL=C.UTF-8 $T d names
[utf8] LC_ALL=C.UTF-8 $T -Q names d
[utf8] LC_ALL=C.UTF-8 $T -q names
$T names; $T -Q names; $T -q names; $T -N names
$T --charset=bogus d/sub; TREE_CHARSET=utf-8 $T d/sub
$T -df d
$T -if d/sub .
$T -f d/; $T -f .; $T -f ./d/sub; $T -f $PWD/d/sub | sed "s#$PWD#P#"
$T d/sub d/sub/ e
# Details
$T -pugs d
$T -pughD d
$T -D d; $T -D --timefmt '%Y-%m' d/sub; $T --timefmt=%Y d/sub
$T -s -h --si d; $T --si d/sub
$T --inodes --device d | wc -l
$T -F d
$T --du d
$T --du -h d
$T --du --si d
$T --du -s -a d; $T --du -L 1 d; $T --du -d d; $T --du e
$T --metafirst -ps d
truncate -s 5M s1; truncate -s 1500 s2; truncate -s 10240 s3; truncate -s 1023 s4; truncate -s 1G s5; truncate -s 9999999 s6; truncate -s 10485759 s7; $T -h -P 's?'; $T --si -P 's?'; $T -s -P 's?'; rm s?
[root] chown 12345:54321 d/B; $T -ug d
# Following
$T -l d
ln -s .. d/sub/up; $T -l d; $T -la d; $T -ld d
$T -lL 2 d; $T -lL 1 d
$T d/s2; $T d/dang; $T d/lnk; $T -l d/sl; $T -L 1 d/sl
[root] mkdir d/mnt; mount -t tmpfs t d/mnt; : > d/mnt/in; $T -x d; $T d; umount d/mnt
# Order
$T -t d
$T -v d
$T -U d | sort
$T -tr d; $T -vr d
$T --sort=size d; $T --sort size -r d; $T --sort=version d; $T --sort=name d; $T --sort=mtime d; $T --sort=none d | sort
$T --sort bogus d
$T --dirsfirst d; $T --filesfirst d; $T --dirsfirst -r d; $T --dirsfirst -t d
$T -vt d; $T -tv d
# Choosing
$T -P 'a*|B' d
$T -P sub --matchdirs d; $T --matchdirs -P 'st|z' --prune d; $T --prune --matchdirs -P deep d; $T -d --matchdirs -P deep d
$T -P 'A*' --ignore-case d; $T -I 'S*' --ignore-case d
$T -I 'a*' -I '*b' d; $T -I 'sub/' d; $T -I 'sub|ow' d; $T -I '*/' d; $T -I d d
$T -P 'a[!.]*' d; $T -P '[a-c]*' d; $T -P '[^a]*' d; $T -P 'A?TXT' --ignore-case d; $T -P 'a\.txt' d; $T -P '[' d; $T -P '*x*' -P g d; $T -P 'B|' d; $T -P '*/' d; $T -P 'sub/' d; $T -P 'sub/z' d; $T -P '\*' d
$T -a -P '.h*' d; $T -a -I '.h*' d; $T -a -P '*' d
$T --prune d; $T --prune -a d; $T --prune -L 1 d; $T --prune -d d; $T --prune -P '*.txt' d; $T --prune -l d
$T -d -P sub d; $T -d -I sub d
$T --filelimit 3 d; $T --filelimit=2 m d/sub .; $T --filelimit x d/sub; $T --filelimit 2 -J m d/sub
# Ignore files
printf '*.txt\n!hl\nsub/\n' > d/.gitignore; $T --gitignore d; $T -a --gitignore d
printf '/a.txt\n# c\n\nsub/z\n*.tar\n!x.tar\n' > d/.gitignore; $T --gitignore d
mkdir -p g/a/b g/c; touch g/a/b/x g/a/y.o g/c/z.o g/z.o g/keep.o g/b g/c/b; printf '*.o\n!keep.o\n/b\n' > g/.gitignore; echo '!y.o' > g/a/.gitignore; $T --gitignore g; printf 'b/\n' > g/.gitignore; $T --gitignore g; printf 'a/b\n' > g/.gitignore; $T --gitignore g; printf '**/b\n' > g/.gitignore; $T --gitignore g; printf 'c/**\n' > g/.gitignore; $T --gitignore g; printf 'a/**/x\nb \n' > g/.gitignore; $T --gitignore g
printf '*.txt\n' > gi; $T --gitfile=gi d; $T --gitfile gi d; $T --gitfile=none d
echo z > .gitignore; $T --gitignore d
# Data
: > d/ok; rm d/e*m; [ 1 ]; $T -X d; $T -X e; $T -X -ps d/sub
rm d/e*m; $T -J e; $T -J d/sub e; $T -J -d d; $T -J --noreport d/sub; $T -X --noreport d/sub; $T -Jl d; $T -Xl d; $T -Jf d/sub
rm d/e*m; $T -J -pugsD --timefmt %Y d; $T -J -pugh d/sub; $T -J --du d; $T -X --du d; $T -JX d/sub; $T -XJ d/sub; $T -Ji d/sub; $T -Xi d/sub
# What goes wrong
$T d nodir e; $T --noreport nodir; $T ''; $T -- -x
chmod 000 m/a; $T m; $T -d m; $T -F m; $T -L 1 m; $T -X m; chmod 755 m/a
$T -L; $T -L x d; $T -L -1 d; $T -L1 d/sub; $T -L2 -L1 d
$T -P; $T -I; $T -o; $T --filelimit; $T --sort; $T --timefmt; $T --timefmt= d; $T --gitfile
[nostderr] $T -y; $T -b d
$T -o out d/sub; cat out
$T -aa e; $T --; $T -- d/sub; $T d/sub -a; $T -ad d
# Colour
TERM=xterm $T -C d
TERM=xterm LS_COLORS='no=0:fi=9:rs=0:di=1:ln=36:pi=34:so=35:bd=1;1:cd=1;2:or=31:mi=41:ex=33:su=37;41:sg=30;43:tw=30;42:ow=34;42:st=37;44:*.txt=32:*.tar=01;31' $T -CF d
TERM=xterm LS_COLORS='ln=target:di=1:ex=33:*.txt=32' $T -C d; TERM=xterm TREE_COLORS='di=7' LS_COLORS='di=1' $T -C d; TERM=xterm LS_COLORS= $T -C d
TERM=xterm LS_COLORS='no=4:rs=7:di=1' $T -C d/sub; TERM=xterm LS_COLORS='lc=<:rc=>:ec=E:di=1' $T -C d/sub; TERM=xterm LS_COLORS='*z=5:*=6' $T -C d/sub; TERM=xterm LS_COLORS='or=31' $T -C d; TERM=xterm LS_COLORS='di=:fi=:ln=35' $T -C d; TERM=xterm LS_COLORS=garbage $T -C d/sub
TERM=xterm $T -Cn d/sub; TERM=xterm $T -nC d/sub; TERM=xterm NO_COLOR=1 $T -C d/sub; TERM=xterm CLICOLOR_FORCE=1 $T d/sub; TERM=xterm CLICOLOR=1 $T d/sub; $T -C d/sub; TERM=dumb $T -C d/sub; TERM=xterm $T -Cl d; TERM=xterm $T -Cp --charset=utf-8 d/sub; TERM=xterm $T -CJ d/sub
mkdir x; for e in bat BAT com COM exe tar tgz arj taz lzh zip z Z gz bz2 tbz2 deb rpm jar rar zoo jpg jpeg gif bmp ppm tga xbm xpm tif png mov mpg mpeg avi ogg mp3 wav xz tbz txt flac rm wmv asf; do : > x/f.$e; done; TERM=xterm $T -C x
p=d/empty; for i in $(seq 1 60); do p=$p/n; mkdir $p; done; $T d/empty; $T -J d/empty | tail -5; $T --du d/empty | tail -2

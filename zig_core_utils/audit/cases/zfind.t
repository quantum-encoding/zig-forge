!ref find
!setup
mkdir -p d/sub/deep e; echo hello > d/a.txt; echo bb > d/sub/b.TXT; : > d/empty; ln -s a.txt d/lnk; ln -s nowhere d/dang; ln -s ../d e/loop; chmod 755 d/a.txt; mkfifo d/p; touch -d 2001-01-01 d/a.txt; touch -d 2020-01-01 d/empty; : > d/.hid; : > 'd/sp ace'; head -c 3000 /dev/zero > d/big
!end
[sorted] $T d
[sorted] $T
[sorted] $T .
[sorted] $T d e
[sorted] $T d -name '*.txt'
[sorted] $T d -iname '*.txt'
[sorted] $T d -type f
[sorted] $T d -type d
[sorted] $T d -type l
[sorted] $T d -type p
[sorted] $T d -type f,d
[sorted] $T d -type z
[sorted] $T d -maxdepth 1
[sorted] $T d -mindepth 2
[sorted] $T d -maxdepth 0
[sorted] $T d -path '*sub*'
[sorted] $T d -regex '.*b.*'
[sorted] $T d -iregex '.*TXT'
[sorted] $T d -size 0
[sorted] $T d -size +1k
[sorted] $T d -size -2
[sorted] $T d -size 3000c
[sorted] $T d -size 1M
[sorted] $T d -empty
[sorted] $T d -perm 755
[sorted] $T d -perm -100
[sorted] $T d -perm /111
[sorted] $T d -perm u=rwx,go=rx
[sorted] $T d -newer d/empty
[sorted] $T d -mtime +100
[sorted] $T d -mtime -1
[sorted] $T d -mmin -5
[sorted] $T d -newermt 2010-01-01 -type f
[sorted] $T d -user t
[sorted] $T d -user nosuch
[sorted] $T d -uid 1000 -type f
[sorted] $T d -nouser
[sorted] $T d -links 1 -type f
[sorted] $T d -name a.txt -o -name empty
[sorted] $T d '(' -name a.txt -o -name empty ')' -print
[sorted] $T d ! -type f
[sorted] $T d -not -name '*a*'
[sorted] $T d -name a.txt -o -name empty -print
[sorted] $T d -name sub -prune -o -print
[sorted] $T d -name sub -prune
[sorted] $T d -print0 | tr '\0' '\n' | sort
[sorted] $T d -printf '%p %f %h %s %m %y %d %l\n'
[sorted] $T d -type f -printf '%TY-%Tm %u %g %n %P\n'
[sorted] $T d -type f -exec echo {} ';'
$T d -type f -name 'a*' -exec echo x{}y z ';'
$T d -type f -name 'a*' -exec false ';'
$T d -type f -name 'a*' -exec nosuch ';'
[sorted] $T d -type f -exec echo {} + | tr ' ' '\n' | sort
$T d -name a.txt -execdir pwd ';'
$T d -name a.txt -ok echo {} ';' < /dev/null
$T d -name a.txt -exec echo {}
$T d -name a.txt -delete
$T d -delete
$T d -type f -delete
$T d -empty -delete
$T d -name nomatch -delete
$T d -name sub -delete
$T d -delete -name a.txt
[sorted] $T -L e -maxdepth 2
[sorted] $T -L e
[sorted] $T -H e/loop -maxdepth 1
[sorted] $T e/loop
[sorted] $T d -follow -type l
$T d -quit
$T d -name a.txt -quit
[sorted] $T d -depth
$T d/sub -depth
$T nofile
$T nofile d/sub
$T d -bogus
$T --bogus
$T d -name
$T d '(' -name a
$T d -name a ')'
$T d -a
$T d -type f -a
$T d -maxdepth x
chmod 000 d/sub; $T d | sort
$T d -name a.txt -ls | awk '{print $3,$4,$5,$7,$NF}'
$T d -samefile d/a.txt
$T d -inum 1
[sorted] $T d -true
[sorted] $T d -false
[sorted] $T d -name '[ab].*'
[sorted] $T d -name '.*'
[sorted] $T d -lname 'a*'
[sorted] $T d -readable -type f
[sorted] $T d -executable -type f
$T d -name a.txt -print -print
$T d -name a.txt , -name empty -print
$T d -fprint out; wc -l out; rm out
[sorted] $T d -xdev -type f
$T d -type f -name 'a*' -print > /dev/full
[sorted] $T d/ -maxdepth 1
[sorted] $T d// -maxdepth 1
[sorted] $T ./d -maxdepth 1
$T d -anewer d/empty | wc -l
[sorted] $T d -wholename 'd/sub'
$T . -name a
$T . -name
$T . -a
$T . -type f -a
$T -name a.txt -maxdepth 1
$T . x -maxdepth 0
$T . -name a x
$T . -type
$T . -type ff
$T . -type f,
$T . -user nosuch
$T . -group nosuch
$T . -exec echo
$T . -size x
$T . -perm x
$T . -newer nofile
$T . -mtime x
$T . '(' ')'
$T . '!'
$T . -o -name a
$T -f
$T . -printf '%q %'
$T d/a.txt -printf '%5s|%-8f|%08s|%.3f|%M|%#m|%U:%G|%h|%H|%P|%i\n' | sed 's/|[0-9]*$//'
$T d/a.txt -printf '%T@ %TY-%Tm-%Td %TH:%TM:%TS %T+ %t|%Ta %Tb %Tj %TZ %TD %TT\n'
$T d/lnk d/dang d/p -printf '%y %Y %l\n'
$T d/a.txt d/empty d/big -printf '%s %b %k %S\n'
$T d/a.txt -printf 'a\tb\101\\\n%%\n'
$T d/a.txt -printf 'x\cy'
$T . -regex '['
$T . -exec echo {} {} +
$T . -regextype bogus -regex a
[sorted] $T d -regextype posix-extended -regex 'd/(a|e).*[xt]y?'
[sorted] $T d -regextype sed -regex 'd/[a-c]\{1\}.*'
$T . -newermt bogus
[sorted] $T d -newermt '2010-01-01' ! -newermt '2021-01-01'
$T d -delete -prune
$T . -links x
$T ''
$T d -maxdepth 1 -name 'a*' -fprintf o '%f\n' ; cat o; rm o
$T d -maxdepth 1 -name 'a*' -fprint o -fprint0 o2; od -c o2; rm o o2
$T d/a.txt -ls | awk '{print $3,$4,$5,$6,$7,$8,$9,$10,$11}'
$T d/lnk -ls | awk '{print $11,$12,$13}'
$T d/a.txt -execdir echo {} ';'
$T d/a.txt d/empty -execdir echo {} +
$T d/a.txt -exec sh -c 'echo $0; exit 3' {} ';'; echo $?
$T d/a.txt -exec sh -c 'exit 3' {} +; echo $?
$T d/a.txt -exec false ';' -o -print
PATH=.:$PATH $T d -execdir echo {} ';'
echo y | $T d/a.txt -ok echo {} ';'
[sorted] $T d -xtype f
[sorted] $T d -xtype l
[sorted] $T -L d -xtype l
[sorted] $T d -type d -o -type l
$T d -size -1
[sorted] $T d -size 1
[sorted] $T d -size +2k
$T d/a.txt -perm -u=x,g=r
$T d/a.txt -perm +x
$T d/a.txt -perm 0755 -perm -0111 -perm /0001
$T d -maxdepth 0 -empty
[sorted] $T d -links +1
[sorted] $T d -ipath '*SUB*'
[sorted] $T d -ilname 'A*'
$T d -mtime 0 -maxdepth 0
[sorted] $T d -mtime +1000
[sorted] $T d -daystart -mtime -1 -type p
[sorted] $T d -name sub -prune , -type p
[sorted] $T d -mindepth 1 -maxdepth 1
$T d/sub/ d/sub -maxdepth 0 -printf '%p %f %h\n'
$T / -maxdepth 0 -printf '%p|%f|%h\n'
$T d -type p -o -quit
p=d; mkdir -p deep; (cd deep; for i in $(seq 1 180); do mkdir dddddddddddddddddddd; cd dddddddddddddddddddd; done; echo > leaf); $T deep -name leaf | wc -c; $T deep -printf '%d\n' | tail -1; $T deep -depth -printf '%d\n' | head -1; $T deep -delete; ls
mkdir m; (cd m; seq 1 3000 | xargs touch); $T m -type f -exec echo {} + | wc -lw; $T m -type f -exec echo {} ';' | wc -l; $T m -name '1*' -delete; ls m | wc -l
[root] $T /proc -maxdepth 0 -fstype proc
[root] chown 12345:54321 d/a.txt; $T d -nouser; $T d -nogroup; $T d -uid 12345; $T d -user 12345
ln d/a.txt d/hl; $T d -samefile d/hl | sort
mkdir -p L/a; ln -s .. L/a/up; $T -L L | sort
chmod 555 d; $T d -name a.txt -delete
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 out1 -fprint o1 -print <&-; cat o1 in1
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 out1 -fprint o1 -print >&-; cat o1 in1
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 out1 -fprint o1 -print 2>&-; cat o1 in1
printf 'data\n' > in1; printf 'old\n' > out1; $T in1 out1 -fprint o1 -print <&- >&- 2>&-; cat o1 in1

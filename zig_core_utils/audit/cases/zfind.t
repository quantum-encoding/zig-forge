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

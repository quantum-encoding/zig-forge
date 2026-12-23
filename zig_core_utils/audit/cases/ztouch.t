!setup
echo a > a; echo r > r; touch -d '2001-02-03 04:05:06.7' r; touch -d '1999-01-01' a; mkdir d; ln -s a sl; ln -s nowhere dang
!end
$T n
$T a
$T -c n
$T -d '2020-01-02 03:04:05' a
$T -d '2020-01-02' a
$T -d '2020-01-02T03:04:05Z' a
$T -d '2020-01-02 03:04:05.123456789' a
$T -d '2020-01-02 03:04:05 +0200' a
$T -d @86400 a
$T -d @-5 a
$T -d @1.5 a
$T -d 'Jan 5 2020 10:00' a
$T -d '5 Jan 2020' a
$T -d bogus a
$T -t 202001020304 a
$T -t 202001020304.05 a
$T -t 2001020304 a
$T -t 7001020304 a
$T -t 13320000 a
$T -t 1 a
$T -r r a
$T -r nofile a
$T -r r -d '+1 day' a
$T -a -d 2020-01-02 a; stat -c '%X %Y' a
$T -m -d 2020-01-02 a; stat -c '%Y' a
$T --time=access -d 2020-01-02 a; stat -c '%X %Y' a
$T --time=modify -d 2020-01-02 a; stat -c '%Y' a
$T --time=bogus a
$T sl -d 2020-01-01
$T -h -d 2020-01-01 sl; stat -c %Y sl a
$T dang
$T -h dang
$T -c dang
$T d -d 2020-01-01
$T nodir/x
$T
$T --bogus
$T ''
$T a n nodir/x n2
$T -f n
chmod 000 a; $T a -d 2020-01-01
TZ=America/New_York $T -d '2020-07-01 12:00' a
TZ=America/New_York $T -t 202007011200 a
$T -d '' a; test $(($(date +%s)-$(stat -c %Y a))) -lt 100000 && echo today; touch -d 2000-01-01 a
$T - > n
[root] $T /etc/hostname

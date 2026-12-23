!setup
seq 1 100 > f; printf 'a\tb\nlong line here that goes on and on and on past the width of columns for sure yes it does indeed\n' > g; touch -d 2020-01-02 f g; mkdir d
!end
$T f
$T -t f
$T -l 20 f
$T -l 10 f
$T -h TITLE f
$T -3 f
$T -3 -a f
$T -2 -t f
$T -n f
$T -n:3 -t f
$T -d f
$T -m f g
$T -m -t f g
$T -o 4 -t f
$T -w 40 -2 -t f
$T -W 20 -t g
$T +2 f
$T +2:2 -l 20 f
$T -s, -3 -t f
$T -S'|' -3 -t f
$T -e4 -t g
$T -F -t f
$T -D %Y f
$T -N 5 -n -t f
$T -T f
$T -J -m f g -t
$T nofile
$T d
$T --bogus
$T -r nofile
$T < /dev/null
$T -l x f
$T +99 f

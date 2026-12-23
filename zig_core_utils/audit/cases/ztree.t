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

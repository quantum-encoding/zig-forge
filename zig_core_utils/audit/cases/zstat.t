!setup
printf 'hello\n' > a; chmod 640 a; touch -d '2001-02-03 04:05:06.123456789' a; ln -s a sl; mkdir d; : > e; mkfifo p; ln a h
!end
$T a | sed '/^Change/d;/^Access: 2/d;/Birth/d;/Inode/d'
$T -c %a a
$T -c '%a %A %f %F %g %G %h %n %N %s %u %U %y %Y' a
$T -c '%F %N' sl
$T -L -c '%F %N' sl
$T -c '%F' a d e p /dev/null
$T -c '%b %B %o' a
$T -c '%t %T %r' /dev/null
$T -c '%m' /proc/version
$T -c '%d %D' a | wc -w
$T -c '%w' a | wc -c
$T -c '%.3Y %.Y' a
$T -c '%10s|%-10s|%010s' a a a
$T -c '%%' a
$T -c 'a\nb' a
$T --printf 'a\nb\t%s\x41\101' a
$T --printf '%s' a
$T -c '%q' a
$T -c '%' a
$T -c '%i' a | wc -l
$T -t a | awk '{print NF}'
$T -f / | wc -l
$T -f -c '%T %t %s %S %l %n' /proc
$T -f -t /proc
$T nofile
$T nofile a -c %n
$T
$T --bogus
$T -c '%X %x' a | wc -w
$T - < a -c %n | cat
TZ=Asia/Kolkata $T -c %y a
[root] chown 12345:54321 a; $T -c '%U %G' a
$T -c '%#a %+s' a
$T --format=%n a d
[root] mknod n c 5 300; $T -c '%t %T %Hr %Lr %Hd' n | wc -w
$T --cached=never -c %n a

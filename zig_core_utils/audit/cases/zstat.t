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
$T sl | head -1
touch 'a b'; $T 'a b' | head -1; $T -c %N 'a b'
$T /dev/null | sed -n '2p;4p' | sed 's/Device: [0-9,]*//;s/Inode: [0-9]*//;s/IO Block: [0-9]*//;s/ *$//'
$T -c '[%-6a][%06a][%#a][%.4a][%+a]' a
$T -c '[%8s][%-8s][%08s][%.8s][%+s][% s]' a
$T -c '[%8.2n][%-8n][%.0n]' a
$T -c '[%#f][%#10f][%#010f][%-#10f][%.8f]' a
$T -c '[%8h][%.3h]' a
$T -c '[%.0Y][%.1Y][%.9Y][%.12Y][%20.3Y][%-20.3Y][%020.3Y][%+.2Y]' a
touch -d @-1.25 a; $T -c '[%Y][%.Y][%.1Y][%.2Y][%.3Y][%.0Y] %y' a
touch -d @-0.5 a; $T -c '[%Y][%.Y][%.1Y][%.0Y] %y' a
touch -d @0.999 a; $T -c '[%Y][%.Y][%.1Y]' a
$T -c '[%30y][%-40y][%.10y]' a
$T -c '%5%' a
$T -c '%-' a
$T -c '%Hs %Ln %H' a
$T -c '%5q|%k' a
$T -c 'a%' a d
$T --printf 'a%' a
$T --printf '\q\8\"\e\' a
$T --printf '\1234\x4g\x\0' a
$T --printf '%n\n' a d
$T -c %n --printf '%s\n' a
$T -t -c %n a
$T -f -c '%n %N %z' /
$T -f -c '%l %S' /proc
$T -f /proc | sed -n '1p;3p' | sed 's/ID: [0-9a-f]*//'
$T -f - < a
$T -f nofile
$T --cached=bogus a
$T -c '%m' /proc / /dev/null /etc/passwd
[root] mkdir 'm p'; mount -t tmpfs tmpfs 'm p'; touch 'm p/f'; $T -c '%m' 'm p/f' 'm p' | sed "s#$W##;s#/s[0-9]*/#/#"; umount 'm p'
$T -c %C a
$T ''
$T a >/dev/full
$T -L dang
[root] mknod n b 259 70000; $T -c '%t %T %r %R %Hr %Lr %F' n
$T -c %F a/ d/

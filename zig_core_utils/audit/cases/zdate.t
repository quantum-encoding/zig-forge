$T +%Y | wc -c
$T -d @0
$T -u -d @0
$T -d @0 +%s
$T -d @0 '+%a %A %b %B %c %C %d %D %e %F %g %G %h %H %I %j %k %l %m %M %n %N %p %P %q %r %R %S %t %T %u %U %V %w %W %x %X %y %Y %z %Z %%'
$T -d @1700000000 '+%-d|%_d|%05d|%^a|%#Z|%10Y|%-H|%_H|%_10d|%+4Y'
$T -d @1700000000.123456789 '+%N %3N %6N %-N %_N %s.%3N'
$T -d @0 '+%:z %::z %:::z %z'
TZ=Asia/Kolkata $T -d @0 '+%:z %::z %:::z %z %Z'
TZ=America/New_York $T -d @1700000000
TZ=America/New_York $T -d @1690000000
TZ=Europe/London $T -d '2024-07-01 12:00' +%s
TZ=EST5EDT $T -d @1690000000
TZ=EST5EDT,M3.2.0,M11.1.0 $T -d @1690000000
TZ=Australia/Sydney $T -d @4000000000
TZ=Bogus/Zone $T -d @0
TZ=XYZ-3 $T -d @0
TZ=":Asia/Tokyo" $T -d @0
$T -d '2020-01-02'
$T -d '2020-01-02 03:04:05'
$T -d '2020-01-02T03:04:05'
$T -d '2020-01-02T03:04:05Z'
$T -d '2020-01-02T03:04:05+02:00'
$T -d '2020-01-02 03:04:05 EST'
$T -d '2020-01-02 +1 day'
$T -d '2020-01-02 1 month ago'
$T -d '2020-01-31 +1 month'
$T -d '2020-01-02 next week'
$T -d '2020-01-02 yesterday'
$T -d '2020-01-02 12:00 tomorrow'
$T -d 'Jan 2 2020 3pm'
$T -d '2 January 2020 15:04'
$T -d '1/2/2020'
$T -d '20200102'
$T -d '20200102 1530'
$T -d 'Thu, 02 Jan 2020 03:04:05 +0000'
$T -d '2020-02-30'
$T -d '2020-13-01'
$T -d '25:00'
$T -d bogus
$T -d ''  | wc -l
$T -d now | wc -l
$T -d 'today' +%Y-%m-%d | wc -c
$T -d '2 days ago' +%Y | wc -c
$T -d 'last friday' +%a
$T -d 'monday' +%a
$T -d '2020-01-02 monday'
$T -d '@1e3'
$T -d @-1
$T -d @99999999999
$T -d @253402300800
$T -I -d @0
$T -Iseconds -d @0
$T -Ins -d @0
$T -Iminutes -d @0
$T -Ihours -d @0
$T -Ibogus -d @0
$T -R -d @0
$T --rfc-3339=seconds -d @0
$T --rfc-3339=date -d @0
$T --rfc-3339=ns -d @0
$T --rfc-3339=bogus -d @0
touch -d '2001-02-03 04:05:06' f; $T -r f
$T -r nofile
printf '@0\n@86400\n' > f; $T -f f
printf '@0\nbad\n@86400\n' > f; $T -f f
$T -d @0 +%Q
$T -d @0 +%
$T -d @0 +
$T -d @0 +a +b
$T -d @0 bogus
$T --bogus
$T -s @0
$T 010203042020
$T -d '1970-01-01 00:00:00.5' +%s.%N
$T --date=@5 +%s
$T -d 'TZ="Asia/Tokyo" 2020-01-01 09:00'
$T -d @0 +%s > /dev/full
$T -u +%Z
$T -d '2020-W01-1'
$T -d '12am' +%H; $T -d 'noon' +%H:%M
$T -d '2024-02-29 +1 year' +%F
$T -d '1 Jan' +%m-%d
$T -d '00:00:60'
$T --resolution
$T -d @0 +%Ey%Od
for y in $(seq 1968 2032); do for d in 01-01 01-02 01-03 01-04 02-28 03-01 12-28 12-29 12-30 12-31; do echo $y-$d; done; done > l; $T -f l '+%F %G-W%V-%u %g %U %W %j %a' | md5sum
for i in $(seq 0 400); do echo @$((i*8000003-900000000)); done > l; for z in America/New_York Europe/London Australia/Lord_Howe Asia/Kathmandu America/Sao_Paulo Africa/Casablanca Pacific/Apia; do TZ=$z $T -f l '+%F %T %z %Z'; done | md5sum
for i in $(seq 0 300); do echo "2024-03-0$((i%9+1)) $((i%24)):$((i%6))0 $i days"; echo "2024-10-15 02:30 $i hours ago"; echo "2023-01-31 +$i month"; done > l; for z in America/New_York Europe/London Australia/Lord_Howe; do TZ=$z $T -f l '+%F %T %z'; done | md5sum
$T -d '99999999999 days'
[nostdout] $T -d '999999999999999 hours'
[nostdout] $T -d @99999999999999999

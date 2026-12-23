$T --to=si 1000 1500 999 1000000 123456789
$T --to=iec 1024 1536 1023 1048576
$T --to=iec-i 1024 2048
$T --from=si 1K 2.5M 1G
$T --from=iec 1K 1M
$T --from=iec-i 1Ki
$T --from=auto 1K 1Ki
$T --from=si 1Ki
$T --from=si x
$T 1K
$T 100
$T --to=si --suffix=B 5000
$T --to=si --padding=10 5000
$T --to=si --padding=-10 5000 | cat -A
$T --round=up --to=si 1001
$T --round=down --to=si 1999
$T --round=nearest --to=si 1550
$T --round=towards-zero --to=si 1999
$T --format=%.2f --to=si 1234
$T --format=%10.1f 5
$T --format=%05f 5
$T --format=%d 5
$T --grouping 1000000
$T --from-unit=1024 5
$T --to-unit=1000 5000
printf 'a 1000 b\nc 2000 d\n' | $T --field 2 --to=si
printf 'a:1000\n' | $T -d: --field 2 --to=si
printf '1000 2000 3000\n' | $T --field 2- --to=si
printf 'h\n1000\n' | $T --header --to=si
printf '1000\nx\n2000\n' | $T --to=si
printf '1000\nx\n2000\n' | $T --invalid=warn --to=si
printf '1000\nx\n2000\n' | $T --invalid=ignore --to=si
printf '1000\nx\n2000\n' | $T --invalid=fail --to=si
$T --to=bogus 1
$T --bogus
$T -- -1500
$T --to=si -- -1500
$T --to=iec 0
$T --to=si 99999 999999 9999999
$T 1.5
$T --to=si 1e5
$T ''
$T --to=iec 10240 102400 1000

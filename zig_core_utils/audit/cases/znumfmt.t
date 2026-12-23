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
# from probes: scaling, units, fields, formats
$T --from=si 1.5K
$T --from=si 1.K
$T --from=si .5K
$T --from=si 1k
$T --from=si 1m
$T --from=si 1KB
$T --from=iec 1KiB
$T --from=iec-i 1K
$T --from=iec-i 1Ki
$T --from=auto 1Kix
$T --from=si 1 K
$T --from=si --suffix=B 1KB
$T --suffix=B 1B
$T 1 K
$T 1 x
$T 1e3
$T +1
$T -- -1
$T 0x10
$T 123456789012345678
$T 1234567890123456789
$T 12345678901234567890
$T 1234567890123456789012345678901234567
$T 1.123456789012345678901
$T --from=si 1Q
$T --from=si 100000Q
$T --from=si 999999999999999999Q
$T --padding=0 1
$T --padding=x 1
$T --padding=5 1
$T --padding=-5 1
$T --from-unit=0 1
$T --from-unit=x 1
$T --from-unit=1K 1
$T --from-unit=1Ki 1
$T --from-unit=512 4
$T --to-unit=1M 4000000
$T --to-unit=3 10
$T --round=up --to-unit=3 -- -10 10
$T --round=nearest --to-unit=4 10
$T --round=x 1
$T --field=0 1
$T --field=x 1
$T --field=1,3 1
$T --field=2-1 1
$T --field=- 1
$T --field=1 --field=2 1
$T -d ab 1
$T --header=0 1
$T --header=x 1
$T --header=-1 1
$T --invalid=x 1
$T --from=x 1
$T --to=x 1
$T --to=auto 1
$T "--format=%f" 1.5
$T "--format=%.1f" 1.55
$T "--format=%'f" 1000
$T "--format=%010f" 5
$T "--format=%-10f|" 5
$T "--format=%s" 1
$T "--format=%f%f" 1
$T --format=x 1
$T "--format=%" 1
$T "--format=%5" 1
$T "--format=%.f" 1.5
$T "--format=%.x" 1
$T "--format=a%%%fb" 1
$T "--format=%+f" 1
$T "--format=%#f" 1
$T "--format=%f" --padding=5 1
$T "--format=%f" --grouping 1
$T --grouping --to=si 1000
$T --grouping 1000
$T "--format=%0'10f" 1
$T --debug 1
$T --debug --to=si 1
$T --debug --grouping 1000
$T --debug --header 1
$T --from=si --to=iec 1K
$T "--format=%.3f" --to=si 1234567
$T "--format=%.0f" --to=si 1555
$T "--format=%.1f" --to=si 5
$T --to=si "--format=%6.1f" 1500
$T --unit-separator= 1
$T --to=si 1 9 10 99 999 1000 1001 1099 1100 1101 9900 9901 9999 10000 10001 99999 999499 999500 999999 1000000
$T --to=iec 1 1023 1024 1025 9999 10188 10189 10239 10240 10241 1048575 1048576 10737418239
$T --to=iec-i 1 1023 1024 10240 1048576
$T --to=si 999999999999999999999999999999999 9999999999999999999999999999999999
$T --to=si --round=down 1099 9999 99999 999999 -- -1099 -9999
$T --to=si --round=up 1001 9999 -- -1001 -9999
$T --to=si --round=nearest 1049 1050 1051 9949 9950 999499 999500 -- -1050
$T --to=si --round=from-zero -- 1001 -1001
$T --to=si --round=towards-zero -- 1999 -1999
$T --round=up 1.5 -- -1.5
$T --round=nearest --format=%.0f 0.5 1.5 2.5 -- -2.5
$T --to-unit=1000 1 1500 1000000
$T --from-unit=1024 --to=iec 1 1000
$T --from=si 1K 1k 1M 1G 1T 1P 1E 1Z
$T --from=iec 1.5K 1k 1Y
$T --from=auto 1 1K 1Ki 1.5Mi
$T --from=iec-i 1 1Ki 1ki
$T --from=si --to=iec 1K 1M 1Q
$T --from=iec-i --to=si 1Gi
$T '1 K'
$T --from=si '1 K' ' 1K' '1K '
$T --from=si '1  Kx'
$T 1K
$T 007 -- -007
$T 1. 
$T 1.-5
$T .5 0.50 00.125
$T -- -.5
$T --
$T '-5'
$T ''
$T ' '
$T ' 5' '5 ' '5 6'
$T --suffix=B --to=si 1500 1500B B
$T --suffix=B --from=si 1KB 1K
$T --suffix=KB --from=si 1KB
$T --padding=8 --suffix=B 5
$T --to=si --padding=-8 --suffix=B 5000 | cat -A
printf '\n5\n' | $T
printf '5\n\n' | $T --invalid=ignore
printf '' | $T
printf '5' | $T | od -c
printf '1000\0002000' | $T -z --to=si | od -c
printf '  5  6 \n' | $T --field 2 --to=si | cat -A
printf 'a  1500  b\n' | $T --field 2 --to=si | cat -A
printf 'a  1500  b\n' | $T --field 2 --to=si --padding=8 | cat -A
printf 'a\t1500\tb\n' | $T --field 2 --to=si | cat -A
printf ' 1500 b\n    1500 b\n1500   b\n' | $T --to=si | cat -A
printf '1500 2500 3500 4500\n' | $T --to=si --field 1,3-
printf '1500 2500 3500 4500\n' | $T --to=si --field -2
printf '1500 2500 3500 4500\n' | $T --to=si --field 3-4,1
printf '1500 2500\n' | $T --to=si --field 5
printf 'a: 1500 :b\n' | $T -d: --field 2 --to=si | cat -A
printf 'a::1500\n' | $T -d: --field 3 --to=si
printf 'a::1500\n' | $T -d: --field 2 --to=si
printf '1500 2500\n' | $T -d ' ' --field 2 --to=si --padding=8
printf 'a b\n1000 2000\n' | $T --header --to=si --field -
printf 'a\nb\n1000\n' | $T --header=2 --to=si
printf 'a\n' | $T --header=5 --to=si
printf 'x\ny\n1000\n' | $T --invalid=warn --to=si --debug
printf 'x\n' | $T --invalid=fail --debug; echo $?
printf 'x 1000\n1000 y\n' | $T --invalid=fail --to=si --field -; echo $?
$T --invalid=warn 1K 1Q; echo $?
$T --format='%8.2f|' --to=si 1 1234 1234567
$T --format='%-8.2f|' --to=iec 1 1234 1234567
$T --format='%08.2f|' --to=si 1 1234 -- -1234
$T --format='<%.3f>' 1 1.5 1.23456
$T --format='%f' 1.5 2.25 3
$T --format='% f' 1
$T --format='%08f' --padding=12 5
$T --format='%5f' --padding=12 5
$T --format='%.-1f' 5
$T --format='%.99999999999999999999f' 5
$T --format=%5.0f --to=si 1555 15555 155555
$T --format=%.2f --to=si 999999 1000000
$T --field=1 --field=1 5
$T --to-unit=0 5
$T --from-unit=1x 5
$T --from-unit=1KB 5
$T --from-unit=2Mi --to=iec 5
$T 999999999999999999 1000000000000000000
$T 1000000000000000000.5
$T 0.1 0.10 0.100
$T --from=si 1.234567K
$T --from=si --format=%.2f 1.234567K
seq 1 30000 | $T --to=si | md5sum
seq 1 7 200000 | $T --to=iec --padding=9 | md5sum
seq 0.1 0.37 3000 | $T --round=nearest --format=%.1f | md5sum
awk 'BEGIN{for(i=1;i<3000;i++)printf "f%d %d%s x\n",i,i*7,substr("KMGTP",i%5+1,1)}' | $T --from=iec --to=si --field 2 | md5sum
yes 1000 | $T --to=si | head -2
$T 5 > /dev/full
$T <&-
$T < /

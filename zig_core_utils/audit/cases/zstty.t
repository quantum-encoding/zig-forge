$T
$T -a < /dev/null
script -qec "$T -a" /dev/null | tr -d '\r'
script -qec "$T" /dev/null | tr -d '\r'
script -qec "$T -g" /dev/null | tr -d '\r'
script -qec "$T size" /dev/null | tr -d '\r'
script -qec "$T speed" /dev/null | tr -d '\r'
script -qec "$T rows 30 cols 100; $T size" /dev/null | tr -d '\r'
script -qec "$T -echo; $T -a" /dev/null | tr -d '\r'
script -qec "$T raw; $T -a" /dev/null | tr -d '\r'
script -qec "$T raw; $T sane; $T -a" /dev/null | tr -d '\r'
script -qec "$T cbreak; $T -a" /dev/null | tr -d '\r'
script -qec "$T intr ^X; $T -a" /dev/null | tr -d '\r'
script -qec "$T erase ^H; $T" /dev/null | tr -d '\r'
script -qec "$T 9600; $T speed" /dev/null | tr -d '\r'
script -qec "$T bogus" /dev/null | tr -d '\r'
script -qec "g=\$($T -g); $T raw; $T \$g; $T -a" /dev/null | tr -d '\r'
script -qec "$T min 5 time 3 -icanon; $T -a" /dev/null | tr -d '\r'
$T -F /dev/null
$T -F nofile
$T --bogus
$T bogus

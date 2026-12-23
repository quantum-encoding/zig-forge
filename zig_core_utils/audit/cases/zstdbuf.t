$T -o0 echo x
$T -oL echo x
$T -o1K echo x
$T -i0 cat < /dev/null
$T -e0 sh -c 'echo x >&2'
$T -iL echo
$T -ox echo
$T echo
$T
$T -oL
$T -oL nosuch
$T -oL /etc/passwd
$T --bogus
$T -oL sh -c 'exit 4'
$T -oL env | grep -c STDBUF
(echo a; sleep .3; echo b) | $T -oL cut -c1 | (read x; echo $x; cat)

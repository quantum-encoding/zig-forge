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
# The warning about commands that are not ours goes to standard error, hence nostderr.
[nostderr] for m in L 0 1 512 1K 2k 1KiB 1KB 1M 3G 1E 0K ' 5'; do $T -o "$m" env | grep _STDBUF; $T -e "$m" env | grep _STDBUF; done
[nostderr] $T -i 5 -o L -e 0 env | grep _STDBUF | sort
[nostderr] _STDBUF_O=7 X=y $T -o3 sh -c 'echo $_STDBUF_O $X'
$T -o 1Z echo; $T -o 1Y echo; $T -o 1R echo; $T -o 1t echo; $T -o '' echo; $T -o -1 echo; $T -o 1.5 echo; $T -o 1Kb echo; $T -o l echo
$T -o 99999999999999999999 echo; echo $?
[nostderr] $T --output=L --error=0 echo x
$T -o
$T -x
[nostderr] $T -oL sh -c 'kill -9 $$'; echo $?
$T -oL .; echo $?
$T -oL ''; echo $?
# Does it work: when does each line arrive, in units of 0.4 s? With the command that
# belongs to the tool under test, cut or zcut. (By default they differ: ours sends
# what it has before it waits, GNU's does not.)
!setup
cat > when <<'E'
c=cut; d=$(dirname "$T"); [ -x "$d/zcut" ] && c=$d/zcut
s=$(date +%s%N)
(echo a; sleep .6; echo b) | "$@" "$c" -c1 | while read x; do echo $x $(( ($(date +%s%N) - s) / 400000000 )); done
E
!end
bash when $T -oL
bash when $T -o0
# standard streams closed: nothing meant for one may land in a file
printf 'q1\n' > in1; $T -oL tee q2 < in1 >&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T -oL tee q2 < in1 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T -oL tee q2 <&- >&- 2>&-; cat q1 q2 2>/dev/null
printf 'q1\n' > in1; $T -oL tee q2 <&-; cat q1 q2 2>/dev/null

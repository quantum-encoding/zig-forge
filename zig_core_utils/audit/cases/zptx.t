!setup
printf 'the quick brown fox\njumps over the lazy dog\n' > f; printf 'the\n' > i; mkdir d
!end
$T f
$T -f f
$T -w 40 f
$T -G f
$T -A f
$T -r f
$T -i i f
$T -o i f
$T -O f
$T -T f
$T -M X -O f
$T -g 5 f
$T -F / f
$T -b i f
$T nofile
$T d
$T --bogus
$T < f
$T -R f
# options
$T -g 0 f
$T -g x f
$T -g -1 f
$T -w 0 f
$T -w x f
$T -w 1 f
$T -w 10 f
$T -w 200 f
$T -w 30 -g 8 f
$T --width=50 --gap-size=2 --ignore-case f
$T -F '' -w 30 f
$T -F '...' -w 30 f
$T -F '\x2a\055\n' -w 30 f
$T --flag-truncation=xx -w 40 f
$T -A -w 60 f
$T -A -R -w 60 f
$T -A < f
$T -A - f < i
$T -r -R f
$T -r -w 40 f
$T -r -A f
$T -T -r f
$T -O -r f
$T -O -A f
$T -O -R -A f
$T --format=roff f
$T --format=tex f
$T --format=t f
$T --format=x f
$T --macro-name=YY --format=tex f
$T -G f
$T -G f out; cat out
$T -G -r f
$T -G -T f
$T -G f out x
$T -t -G f
$T -i i -o f f
$T -i nofile f
$T -o nofile f
$T -b nofile f
printf 'THE\nFox\n' > ig; $T -f -i ig f
printf 'THE\nFox\n' > ig; $T -i ig f
printf 'fox\nthe\nlazy' > on; $T -o on f
printf 'fox\nthe\nlazy' > on; $T -f -o on -i i f
printf '' > on; $T -o on f
printf ' \n' > br; $T -b br f
printf 'aeiou' > br; $T -b br f
printf 'o' > br; $T -G -b br f
$T -W '\w+' f
$T -W '[a-z]+' -w 40 f
$T -W '' f
$T -W '[' f
$T -W 'o.' f
$T -S '\n' f
$T -S '' -w 60 f
$T -S 'x*' f
$T -S 'o' -w 40 f
$T --sentence-regexp='\n' -A f f
$T --word-regexp='...' f
$T -C f
$T -x f
# text
printf 'One sentence here.  Two is there. Three\nis last! Four?\n' | $T
printf 'One sentence here.  Two is there. Three\nis last! Four?\n' | $T -f -w 40
printf 'One sentence here.  Two is there. Three\nis last! Four?\n' | $T -r
printf 'ref1 one two three\nref2 four five\nref3 six\n' | $T -r
printf 'ref1 one two three\nref2 four five\nref3 six\n' | $T -r -R -w 40
printf 'a "quoted" b$c %%d & #e _f {g} \\\\h\n' | $T -T
printf 'a "quoted" b$c %%d & #e _f {g} \\\\h\n' | $T -O
printf 'caf\303\251 na\303\257ve \303\251t\303\251\n' | $T
printf 'caf\303\251 na\303\257ve \303\251t\303\251\n' | $T -T
[utf8] printf 'caf\303\251 na\303\257ve \303\251t\303\251\n' | $T
printf 'b a B A b a\n' | $T
printf 'b a B A b a\n' | $T -f
printf 'x1 y2 z-3 foo_bar\n' | $T
printf 'a\tb\vc\fd  e\n' | $T | cat -A
printf 'a\0b c\n' | $T | od -c | head -5
printf 'no newline' | $T
printf '' | $T
printf '\n\n\n' | $T
printf '   leading and trailing   \n' | $T -w 40
awk 'BEGIN{for(i=0;i<300;i++)printf "%s%s", substr("abcdefghijklmnopqrstuvwxyz",1+i*7%23,1+i%9), i%13?" ":(i%2?".\n":"\n")}' > x; $T x | md5sum
awk 'BEGIN{for(i=0;i<300;i++)printf "%s%s", substr("abcdefghijklmnopqrstuvwxyz",1+i*7%23,1+i%9), i%13?" ":(i%2?".\n":"\n")}' > x; $T -A -f -w 50 x f | md5sum
awk 'BEGIN{for(i=0;i<300;i++)printf "%s%s", substr("abcdefghijklmnopqrstuvwxyz",1+i*7%23,1+i%9), i%13?" ":(i%2?".\n":"\n")}' > x; $T -r -w 90 x f | md5sum
awk 'BEGIN{for(i=0;i<300;i++)printf "%s%s", substr("abcdefghijklmnopqrstuvwxyz",1+i*7%23,1+i%9), i%13?" ":(i%2?".\n":"\n")}' > x; $T -G x | md5sum
awk 'BEGIN{for(i=0;i<20000;i++)printf "w%d%s", i%977, i%17?" ":"\n"}' > x; $T -S '\n' x | md5sum
awk 'BEGIN{for(i=0;i<20000;i++)printf "w%d%s", i%977, i%17?" ":"\n"}' > x; $T x > /dev/full
$T <&-
$T f >&-
[utf8] printf 'caf\303\251 na\303\257ve \303\251t\303\251\n' | $T -W '\w+'
$T -G f out >&-; wc -l < out
# standard streams closed: nothing meant for one may land in a file
echo word > in1; $T -G in1 out1 <&-; cat out1
echo word > in1; $T -G in1 out1 >&-; cat out1
echo word > in1; $T -G in1 out1 2>&-; cat out1
echo word > in1; $T -G in1 out1 <&- >&- 2>&-; cat out1

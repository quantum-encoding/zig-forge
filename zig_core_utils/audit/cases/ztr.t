echo hello | $T a-z A-Z
echo hello | $T '[:lower:]' '[:upper:]'
echo hello | $T -d l
echo hello | $T -s l
echo aabbcc | $T -s a-z
echo aabbcc | $T -s a-b x
echo hello | $T -cd 'el\n'
echo hello | $T -c 'el' X
echo hello | $T -C 'el\n' X
echo hello | $T -t helo ab
echo hello | $T helo ab
echo hello | $T a-e
echo hello | $T
echo hello | $T a b c
echo hello | $T -d a b
echo hello | $T -ds l o
echo hello | $T '\145' E
echo 'a	b' | $T '\t' ' '
echo 'a-b' | $T 'a\-' xy
echo 'a-b' | $T -- - _
echo hello | $T z-a x
echo hello | $T '[x*]' y
echo hello | $T a-z '[x*]'
echo hello | $T a-z 'A[x*3]Z'
echo hello | $T '[=l=]' L
echo hello | $T '[:bogus:]' x
echo hello | $T '[:alpha:]' '[:digit:]'
echo 'hi 12' | $T -d '[:digit:][:space:]'
echo 'hi 12' | $T '[:punct:][:alnum:]' x
echo hello | $T l ''
echo hello | $T '' x
echo hello | $T -d ''
printf '\0a\377' | $T '\0\377' XY
printf 'h\303\251' | $T '\303\251' ab
[utf8] printf 'h\303\251' | $T '\303' a | od -c
echo hello | $T 'l\' 'x\'
echo hello | $T --bogus
seq 1 200000 | $T -d '\n' | md5sum
yes | head -c 1000000 | $T y n | md5sum
echo a | $T a b > /dev/full
echo ABC | $T A-C x-z
echo hello | $T -s '' 
echo hello | $T -sc a-z x
echo '[a]' | $T '[a]' '(b)'
echo '[a]' | $T -d '[]'
seq 1 1000000 | $T 1 2 | head -1

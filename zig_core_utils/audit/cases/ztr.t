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
# option handling
echo hello | $T -A l L
echo hello | $T --comp l X
echo hello | $T --delete l
echo hello | $T --squeeze-repeats l
echo hello | $T --truncate-set1 helo ab
echo hello | $T l L -s
echo hello | $T -s l -d
echo hello | $T -d
echo hello | $T -ds l
echo hello | $T -ds a b c
echo hello | $T -s a b c
echo hello | $T a
echo hello | $T -d a b c
echo hello | $T --delete=x l
echo hello | $T -dl
# escapes
printf 'a\\b\n' | $T '\\' /
printf 'a\\b\n' | $T 'a\' xy
printf 'abc\n' | $T '\a\b\f\n\r\t\v' ABFNRTV
printf 'abcn\n' | $T '\n' N
printf 'a8b\n' | $T '\18' XY
printf 'a\0338\n' | $T '\338' XY
printf ' 0\n' | $T '\400' XY
printf ' 5!\n' | $T -d '\501'
printf 'azq\n' | $T '\z\q' ZQ
printf 'a-z\n' | $T 'a\-z' 123
printf '[:a]\n' | $T '\[:a:]' 12345
printf 'a[=]\n' | $T '[=]' 123
# ranges
echo 'a-c' | $T -- 'a-' XY
echo 'a-c' | $T -- '-a' XY
echo 'a-c' | $T -- 'a--' XY
echo '+,-./' | $T -- '+--' abc
echo abcdef | $T a-c-e 12345
echo hello | $T a-a x
echo hello | $T 'z-a' ''
echo hello | $T '\377-\001' x
echo hello | $T a-e x-z
# classes and equivalents
printf 'aZ5 \t!\001\177\200\n' | $T '[:alnum:]' x | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -d '[:alpha:]' | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -d '[:blank:]' | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -d '[:cntrl:]' | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -d '[:graph:]' | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -d '[:print:]' | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -d '[:punct:]' | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -d '[:space:]' | od -c
printf 'aZ5fG \t!\001\177\200\n' | $T -d '[:xdigit:]' | od -c
printf 'aZ5 \t!\001\177\200\n' | $T -cd '[:print:]' | od -c
echo hello | $T '[::]' x
echo hello | $T '[==]' x
echo hello | $T '[=ab=]' x
echo hello | $T a '[=b=]'
echo hello | $T '[:*]' x
echo ':::h' | $T -d '[:*2]'
echo hello | $T helo '[:*3]x'
echo hello | $T '[:lower' x
echo 'Hello' | $T '[:upper:][:lower:]' '[:lower:][:upper:]'
echo 'Hello' | $T '[:upper:]' '[:upper:]'
echo 'Hello' | $T 'a[:upper:]' 'b[:lower:]'
echo 'Hello' | $T 'ab[:upper:]' 'b[:lower:]'
echo 'Hello' | $T '[:upper:]a' '[:lower:]b'
echo 'Hello' | $T 'a-z' '[:upper:]'
echo 'Hello' | $T '[:alpha:]' '[:upper:]'
echo 'Hello' | $T '[:upper:]' 'a-z'
echo 'Hello' | $T '[:upper:][:lower:]' 'a-z[:upper:]'
echo 'Hello 12' | $T '[:upper:][:digit:]' '[:lower:]'
echo 'Hello 12' | $T '[:lower:][:digit:]' '[:upper:]#'
echo 'Hello' | $T -c '[:upper:]' '[:lower:]'
echo 'Hello' | $T -c '[:upper:]' x
echo 'Hello' | $T -c '[:upper:]' xy
echo 'Hello' | $T -c '[:upper:]\n' '[x*]'
echo 'HHello' | $T -s '[:upper:]' '[:lower:]'
echo 'HHello' | $T -ds '[:upper:]' '[:alpha:]'
echo 'HHello' | $T -ds '[:upper:]' '[=l=]'
# repeats
echo hello | $T a-z 'A[x*]Z'
echo hello | $T a-z '[x*][y*]'
echo hello | $T a-z '[x*010]y'
echo hello | $T a-z '[x*08]y'
echo hello | $T a-z '[x*0]y'
echo hello | $T a-z '[x*1a]y'
echo hello | $T a-z '[x*99999999999999999999999]y'
echo hello | $T a-z '[x*99999999999]y'
echo hello | $T '[a*5]b' xyz
echo hello | $T -s '[l*]'
echo hello | $T -d '[l*]'
echo hello | $T -ds a '[l*]'
echo hello | $T a-e '[\n*3]x' | od -c
echo hello | $T a-z '[]*]' 
echo 'a]' | $T 'a]' '[x*'
# length rules
echo hello | $T -t a-z 'A-C'
echo hello | $T -t a-z ''
echo hello | $T -t a-z '[:upper:]'
echo hello | $T -ct 'a' 'b'
echo hello | $T -c '\n' ''
echo hello | $T -cs 'el\n' 'xy'
echo hello | $T a-z A-C
echo hello | $T a-c A-Z
echo hello | $T aa xy
echo aab | $T aa xy
echo hello | $T -s l xl
echo 'aabbcc' | $T -s abc xxy
echo 'aabbccdd' | $T -cs 'a' '[\n*]'
echo hello | $T -c a-z '\001-\377' | od -c
# data
printf '' | $T a b
printf 'no newline' | $T n N
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' | $T '\0-\377' '\1-\377\0' | od -c
awk 'BEGIN{for(i=0;i<256;i++)printf "%c",i}' | $T -d '\0-\100' | md5sum
yes 'aa  bb' | head -c 3000000 | $T -s ' a' | md5sum
yes 'aa  bb' | head -c 3000000 | $T -s 'a-z ' 'A-Z\n' | md5sum
yes 'aa  bb' | head -c 3000000 | $T -ds 'b\n' 'a ' | md5sum
yes 'aa  bb' | head -c 3000000 | $T -d ' ' | md5sum
yes 'aaaa' | $T -d '\n' | head -c 100000 | md5sum
head -c 1000000 /dev/zero | $T -s '\0' | od -c
head -c 1000000 /dev/zero | $T '\0' x | md5sum
yes | $T y n > /dev/full
yes | $T -s y > /dev/full
$T a b < /
$T a b <&-
echo a | $T a b >&-

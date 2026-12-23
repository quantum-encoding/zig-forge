!setup
printf 'hello\n' > a; : > .hid; mkdir -p d/sub e; echo xx > d/x; ln -s a sl; ln -s nowhere dang; ln -s d dl; ln a hard; printf '#!/bin/sh\n' > ex; chmod 755 ex; mkfifo p; head -c 5000 /dev/zero > big; : > 'sp ace'; : > a10; : > a9; touch -d '2001-02-03 04:05:06.5' a; touch -d '2002-01-01' big ex .hid a10 a9; touch -d '2003-01-01' d e p 'sp ace'; touch -h -d '2004-01-01' sl dang dl; touch -d '2005-01-01' . d/x d/sub; touch -a -d 2010-01-01 big
!end
$T
$T -1
$T -a
$T -A
$T -l
$T -la | grep -v ' [.][.]$'
$T -ln
$T -lh
$T -lh --si
$T -li | awk '{print NF}'
$T -ls
$T -s
$T -sh
$T -F
$T -p
$T --file-type
$T -d
$T -d d e
$T -R
$T -lR
$T d e
$T d a
$T a d
$T -t
$T -tr
$T -S
$T -Sr
$T -X
$T -v
$T -U a10 a9 a
$T -f | sort
$T -c -1 | wc -l
$T -lu big
$T -ltu | wc -l
$T -m
$T -x
$T -C
$T -C -w 30
$T -x -w 30
$T -w 20
$T -w 0 -C
$T -Q
$T -b
$T -N
$T -q
$T --quoting-style=shell-always
$T --quoting-style=c
$T -g
$T -o
$T -G -l
$T -lL
$T -L
$T -H dl
$T dl
$T -l dl
$T -l dl/
$T -ld dl
$T dang
$T -L dang
$T nofile
$T nofile a
$T -l --time-style=full-iso a
$T -l --time-style=long-iso a
$T -l --time-style=iso a
$T -l --time-style=+%Y a
$T -l --full-time a
$T --time-style=bogus -l
$T --color=always
$T --color=always -l
$T --color=never
$T --color=auto
$T --color=bogus
$T --group-directories-first
$T -I 'a*'
$T --hide='a*'
$T -B
$T -l --block-size=1K big
$T -l --block-size=1 big
$T -s --block-size=1K big
$T -k -s big
$T -r
$T --sort=size
$T --sort=none a a10
$T --bogus
$T -l /dev/null
$T -l /dev/zero /dev/tty
printf x > "$(printf 'new\nline')"; $T
printf x > "$(printf 'new\nline')"; $T -b
printf x > "$(printf 'bad\377utf')"; $T
[utf8] printf x > "$(printf 'bad\377utf')"; $T
printf x > "$(printf 'esc\033[31m')"; $T -q
[utf8] : > "$(printf 'h\303\251')"; $T -C
printf x > "it's"; $T -Q
chmod 000 d; $T d
chmod 000 d; $T -l d a
chmod 400 d; $T d
chmod 400 d; $T -l d
chmod 7777 ex; $T -l ex
chmod 1000 ex; chmod 2644 a; chmod 4644 big; $T -l
[root] mknod n c 1 3; mknod m b 8 300; $T -l n m a
[root] chown 12345:54321 a; $T -l a
mkdir m; cd m; seq 1 3000 | xargs touch; $T | md5sum; $T -C -w 80 | md5sum
$T > /dev/full
$T -Z a
$T --zero
$T -1 --hyperlink=never
$T -lc a | awk '{print NF}'
TZ=America/New_York $T -l a
$T '' 
$T ''
$T -D
$T -T 0 -C
$T --author -l a
$T -R d dl
$T -l | head -1
touch -d '+10 minutes' a; $T -l a | awk '{print NF}'
LS_COLORS='di=1' $T --color=always
TERM=xterm $T --color=always
TERM=xterm $T --color=always -l
TERM=xterm $T --color=always -C -w 40
TERM=xterm $T --color=always -F
LS_COLORS='*.c=31:*a=32:ln=target:or=41:mi=42:mh=44' $T --color=always -l
LS_COLORS='bogus' $T --color=always
LS_COLORS='ow=35:tw=36:st=33' $T --color=always d; chmod 1777 d; chmod 777 e; LS_COLORS='ow=35:tw=36:st=33' $T --color=always
chmod 4755 ex; chmod 2755 hard; TERM=xterm $T --color=always
$T --hyperlink=always d
$T -lF
$T -l --file-type
$T -m -w 20
$T -m -w 0
$T -i -d . | wc -w
$T -s -C -w 60
$T --time=birth -l a | wc -w
$T --time=atime -l big
$T -t --time=ctime a10 a9 | sort
$T --sort=width
$T --sort=version
$T -lh --block-size=M big
$T -s --block-size=K
$T --block-size=bogus
$T -l --block-size=human-readable
$T -w x
$T -T x
$T --format=long a
$T --format=bogus
$T -lgo
$T -1l a
$T -l1 a
$T -a -A
$T -Sl
$T -ltr
$T -d */
$T -R e d
$T -U d | sort
mkdir L; ln -s .. L/up; $T -RL L
$T -l --time-style='+%F
%T' a ex
TIME_STYLE=long-iso $T -l a
QUOTING_STYLE=c $T
$T -Qm
$T -l -G
$T --context a
: > 'a:b'; mkdir 'c:d'; $T -R; $T --quoting-style=shell-escape -R 'c:d' d
$T --quoting-style=locale
$T --quoting-style=escape
$T --quoting-style=shell-escape -C -w 60
$T --quoting-style=shell -x -w 60
script -qec "stty cols 50; $T" /dev/null
script -qec "stty cols 50; $T -l" /dev/null
script -qec "stty cols 50; $T --color=auto" /dev/null

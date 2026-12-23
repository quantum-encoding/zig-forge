$T
$T -l root
$T -l t
$T -l nosuch
$T -l root t nosuch
$T -s
$T -f
$T -w
$T -i
$T -q
$T -fw
$T -fq
$T -l
$T -b -l root
$T -lb root
$T -lh root
$T -lp root
$T -lbhp root
$T -ls root
$T -s root
$T -f root
$T nosuch
$T system
$T system files
$T --lookup
$T --bogus
$T -x
$T -lb nosuch
[utf8] $T
[utf8] $T -q
$T -l root > /dev/full
# Without systemd or utmp: a /run of its own.
[root,nofs] unshare --mount --propagation private sh -c 'mount -t tmpfs none /run && $T'
# Users of a passwd file of its own.
[root,nofs] printf 'pat:x:12345:12345:pat & co & x,room,,:%s/h:/bin/sh\nbob:x:12346:12346::%s/none:\nroot:x:0:0:root:/root:/bin/sh\n' $PWD $PWD > pw; mkdir h; chown -R 12345 h; unshare --mount --propagation private sh -c 'mount --bind pw /etc/passwd && $T -l pat'
[root,nofs] printf 'pat:x:12345:12345:pat & co & x,room,,:%s/h:/bin/sh\nbob:x:12346:12346::%s/none:\nroot:x:0:0:root:/root:/bin/sh\n' $PWD $PWD > pw; mkdir h; chown -R 12345 h; unshare --mount --propagation private sh -c 'mount --bind pw /etc/passwd && $T -l bob pat nobody'
[root,nofs] printf 'pat:x:12345:12345:pat & co & x,room,,:%s/h:/bin/sh\nbob:x:12346:12346::%s/none:\nroot:x:0:0:root:/root:/bin/sh\n' $PWD $PWD > pw; mkdir h; echo proj > h/.project; printf 'plan\nmore' > h/.plan; chown -R 12345 h; unshare --mount --propagation private sh -c 'mount --bind pw /etc/passwd && $T -l pat'
[root,nofs] printf 'pat:x:12345:12345:pat & co & x,room,,:%s/h:/bin/sh\nbob:x:12346:12346::%s/none:\nroot:x:0:0:root:/root:/bin/sh\n' $PWD $PWD > pw; mkdir h; echo proj > h/.project; echo plan > h/.plan; chown -R 12345 h; unshare --mount --propagation private sh -c 'mount --bind pw /etc/passwd && $T -lh pat'
[root,nofs] printf 'pat:x:12345:12345:pat & co & x,room,,:%s/h:/bin/sh\nbob:x:12346:12346::%s/none:\nroot:x:0:0:root:/root:/bin/sh\n' $PWD $PWD > pw; mkdir h; echo proj > h/.project; echo plan > h/.plan; chown -R 12345 h; unshare --mount --propagation private sh -c 'mount --bind pw /etc/passwd && $T -lp pat'
[root,nofs] printf 'pat:x:12345:12345:pat & co & x,room,,:%s/h:/bin/sh\nbob:x:12346:12346::%s/none:\nroot:x:0:0:root:/root:/bin/sh\n' $PWD $PWD > pw; mkdir h; echo proj > h/.project; chown -R 12345 h; unshare --mount --propagation private sh -c 'mount --bind pw /etc/passwd && $T -lb pat'
[root,nofs] printf 'pat:x:12345:12345:pat & co & x,room,,:%s/h:/bin/sh\nbob:x:12346:12346::%s/none:\nroot:x:0:0:root:/root:/bin/sh\n' $PWD $PWD > pw; mkdir h; : > h/.plan; chown -R 12345 h; unshare --mount --propagation private sh -c 'mount --bind pw /etc/passwd && $T -l pat'

# Options with --prefix, crashes at every step, running at the same time and hostile homes are
# in zuseradd/test/anchors.py. These work on /etc, /home and the mailboxes themselves, on copies
# mounted there for each case alone, as root on a test machine only.
!ref usermod
!setup
mkdir h v; cp -a /etc e; echo skel > e/skel/file; ln -s file e/skel/link; mkdir -m 700 e/skel/dir; printf 'bob:x:1500:1500:Bob B:/home/bob:/bin/bash\ncat:x:1501:100::/home/cat:/bin/sh\n' >> e/passwd
printf 'bob:x:1500:\nteam:x:1600:bob,cat\n' >> e/group; printf 'bob:!::\nteam:!::bob,cat\n' >> e/gshadow; printf 'bob:$6$abc:19000:0:99999:7:::\ncat:!:19000:0:99999:7:::\n' >> e/shadow
mkdir h/bob h/cat; echo b > h/bob/f; echo root > h/bob/other; chown -R 1500:1500 h/bob; chown 0:0 h/bob/other; chown 1501:100 h/cat; echo mail > v/bob; chown 1500:8 v/bob; chmod 660 v/bob; printf 'GROUP=100\nCREATE_MAIL_SPOOL=no\n' >> e/default/useradd; mkdir o; cp -a e/passwd e/group e/shadow e/gshadow o
for d in h v; do find $d | sort | xargs -r -d '\n' stat -c '%A %u %g %n'; done > l1
!end
!define
L() { for d in h v; do find $d | sort | xargs -r -d '\n' stat -c '%A %u %g %n'; done; }
N() { unshare -m --propagation private --pid --fork --kill-child --mount-proc bash -c 'mount --bind e /etc; mount --bind h /home; mount --bind v /var/spool/mail; for c; do bash -c "$c"; echo "= $?"; done' x "$@"; D; }
D() { for f in passwd group shadow gshadow; do stat -c '%a %u %g' e/$f; diff o/$f e/$f; done; L > l2; diff l1 l2; ls e | grep -E 'lock$|[+]$|journal'; }
!end
[root,nofs] N "\$T -c 'New Name' bob"
[root,nofs] N "\$T -s /bin/sh bob"
[root,nofs] N "\$T -s /nosuch bob"
[root,nofs] N "\$T -d /home/new bob"
[root,nofs] N "\$T -d /home/new -m bob"
[root,nofs] N "\$T -m bob"
[root,nofs] N "\$T -d /home/cat -m bob"
[root,nofs] N "\$T -d /home/a/b/c -m bob"
[root,nofs] N "\$T -l rob bob"
[root,nofs] N "\$T -l rob -d /home/rob -m bob"
[root,nofs] N "\$T -l cat bob"
[root,nofs] N "\$T -l 'a:b' bob"
[root,nofs] N "\$T -l bob bob"
[root,nofs] N "\$T -u 1700 bob"
[root,nofs] N "\$T -u 1501 bob"
[root,nofs] N "\$T -o -u 1501 bob"
[root,nofs] N "\$T -u 0 bob"
[root,nofs] N "\$T -u 1500 bob"
[root,nofs] N "\$T -g team bob"
[root,nofs] N "\$T -g 1600 bob"
[root,nofs] N "\$T -g nosuch bob"
[root,nofs] N "\$T -G mail bob"
[root,nofs] N "\$T -G mail,adm bob"
[root,nofs] N "\$T -G '' bob"
[root,nofs] N "\$T -aG mail bob"
[root,nofs] N "\$T -rG team bob"
[root,nofs] N "\$T -a bob"
[root,nofs] N "\$T -G nosuch bob"
[root,nofs] N "\$T -aG team bob"
[root,nofs] N "\$T -L bob"
[root,nofs] N "\$T -L bob" "\$T -L bob"
[root,nofs] N "\$T -L bob" "\$T -U bob"
[root,nofs] N "\$T -U bob"
[root,nofs] N "\$T -U cat"
[root,nofs] N "\$T -p '\$6\$new' bob"
[root,nofs] N "\$T -p 'a:b' bob"
[root,nofs] N "\$T -L -U bob"
[root,nofs] N "\$T -e 2030-01-02 bob"
[root,nofs] N "\$T -e '' bob"
[root,nofs] N "\$T -e 1 bob"
[root,nofs] N "\$T -e 2030-13-01 bob"
[root,nofs] N "\$T -f 5 bob"
[root,nofs] N "\$T -f -1 bob"
[root,nofs] N "\$T -f x bob"
[root,nofs] N "\$T nosuch"
[root,nofs] N "\$T bob"
[root,nofs] N "\$T"
[root,nofs] N "\$T -c x bob cat"
[root,nofs] N "\$T --bogus bob"
[root,nofs] N "\$T -c 'a:b' bob"
[root,nofs] N "setpriv --reuid=1500 sleep 30 & sleep .3; \$T -u 1700 bob; kill %1"
[root,nofs] N "setpriv --reuid=1500 sleep 30 & sleep .3; \$T -l rob bob; kill %1"
[root,nofs] N "setpriv --reuid=1500 sleep 30 & sleep .3; \$T -aG mail bob; kill %1"
[root,nofs] N "ln -s /etc/shadow /home/bob/l" "\$T -u 1700 bob"
[root,nofs] N "ln /home/bob/other /home/bob/other2; chmod 4755 /home/bob/f" "\$T -u 1700 bob"
[root,nofs] N "sed -i '/^bob/d' /etc/shadow" "\$T -L bob"
$T bob; echo $?
$T --help > /dev/null

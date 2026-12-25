# Options with --prefix, crashes at every step, running at the same time and hostile homes are
# in zuseradd/test/anchors.py. These work on /etc, /home and the mailboxes themselves, on copies
# mounted there for each case alone, as root on a test machine only.
!ref userdel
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
[root,nofs] N "\$T bob"
[root,nofs] N "\$T cat"
[root,nofs] N "\$T -r bob"
[root,nofs] N "\$T -r cat"
[root,nofs] N "\$T -f bob"
[root,nofs] N "\$T -rf bob"
[root,nofs] N "\$T nosuch"
[root,nofs] N "\$T"
[root,nofs] N "\$T bob cat"
[root,nofs] N "\$T --bogus bob"
[root,nofs] N "\$T bob" "\$T bob"
[root,nofs] N "\$T ''"
[root,nofs] N "\$T root"
[root,nofs] N "setpriv --reuid=1500 sleep 30 & sleep .3; \$T bob; kill %1"
[root,nofs] N "setpriv --reuid=1500 sleep 30 & sleep .3; \$T -f bob; kill %1"
[root,nofs] N "chown 0:0 /home/bob" "\$T -r bob"
[root,nofs] N "ln -s /etc /home/bob/l" "\$T -r bob"
[root,nofs] N "mv /home/bob /home/real; ln -s /home/real /home/bob" "\$T -r bob"
[root,nofs] N "sed -i 's#/home/bob:#/:#' /etc/passwd" "\$T -r bob"
[root,nofs] N "sed -i 's#/home/bob:#/home:#' /etc/passwd" "\$T -r bob"
[root,nofs] N "sed -i 's#/home/cat:#/home/bob/cat:#' /etc/passwd" "\$T -r bob"
[root,nofs] N "mount -t tmpfs x /home/bob; chown 1500 /home/bob" "\$T -r bob"
[root,nofs] N "mount -t tmpfs x /home/bob/other2 2>/dev/null; mkdir /home/bob/m; mount -t tmpfs x /home/bob/m; echo k > /home/bob/m/k" "\$T -r bob;cat /home/bob/m/k"
[root,nofs] N "rmdir /home/cat" "\$T -r cat"
[root,nofs] N "sed -i 's/^bob:x:1500:\$/bob:x:1500:cat/' /etc/group" "\$T bob"
[root,nofs] N "sed -i 's/^cat:x:1501:100/cat:x:1501:1500/' /etc/passwd" "\$T bob"
[root,nofs] N "sed -i '/^bob/d' /etc/shadow" "\$T bob"
$T bob; echo $?
$T --help > /dev/null

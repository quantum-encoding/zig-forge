# Options with --prefix, crashes at every step, running at the same time and hostile homes are
# in zuseradd/test/anchors.py. These work on /etc, /home and the mailboxes themselves, on copies
# mounted there for each case alone, as root on a test machine only.
!ref useradd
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
[root,nofs] N "\$T ann"
[root,nofs] N "\$T -m ann"
[root,nofs] N "\$T -m -s /bin/bash -c 'Ann A' ann"
[root,nofs] N "\$T -m -G team,mail ann"
[root,nofs] N "\$T -r sys"
[root,nofs] N "\$T -r -m sys"
[root,nofs] N "\$T -u 1700 -m ann"
[root,nofs] N "\$T -u 1500 ann"
[root,nofs] N "\$T -o -u 1500 ann"
[root,nofs] N "\$T -g team ann"
[root,nofs] N "\$T -g 1600 ann"
[root,nofs] N "\$T -g nogroup1 ann"
[root,nofs] N "\$T -N ann"
[root,nofs] N "\$T -U ann"
[root,nofs] N "\$T -m -d /home/x/y ann"
[root,nofs] N "\$T -M ann"
[root,nofs] N "\$T -b /home/base -m ann"
[root,nofs] N "\$T -e 2030-01-02 -f 7 ann"
[root,nofs] N "\$T -e never ann"
[root,nofs] N "\$T -p '\$6\$x' ann"
[root,nofs] N "\$T -m -k /nodir ann"
[root,nofs] N "\$T bob"
[root,nofs] N "\$T team"
[root,nofs] N "\$T -m cat2" "\$T -m cat3"
[root,nofs] N "\$T 'a:b'"
[root,nofs] N "\$T ''"
[root,nofs] N "\$T -- -x"
[root,nofs] N "\$T Ann"
[root,nofs] N "\$T 1000"
[root,nofs] N "\$T 'a b'"
[root,nofs] N "\$T ../x"
[root,nofs] N "\$T -c 'a:b' ann"
[root,nofs] N "\$T -s /nosuch ann"
[root,nofs] N "\$T -s rel ann"
[root,nofs] N "\$T -d rel ann"
[root,nofs] N "\$T -G nosuch ann"
[root,nofs] N "\$T -m bob2" "\$T bob2"
[root,nofs] N "\$T abcdefghijklmnopqrstuvwxyzabcdefg"
[root,nofs] N "\$T -u -1 ann"
[root,nofs] N "\$T -u 4294967295 ann"
[root,nofs] N "\$T -u x ann"
[root,nofs] N "\$T"
[root,nofs] N "\$T a b"
[root,nofs] N "\$T --bogus a"
[root,nofs] N "mkdir /home/ann; echo mine > /home/ann/f" "\$T -m ann"
[root,nofs] N "ln -s /home/cat /home/ann" "\$T -m ann"
[root,nofs] N "sed -i '/^cat/d' /etc/passwd" "\$T cat"
[root,nofs] N "echo 'bob:x:1:1::/:/bin/sh' >> /etc/passwd" "\$T ann"
[root,nofs] N "echo broken >> /etc/passwd" "\$T ann"
[root,nofs] N "printf 'last:x:9:9::/:/bin/sh' >> /etc/passwd" "\$T ann"
[root,nofs] N "mv /etc/gshadow /etc/gs" "\$T ann"
[root,nofs] N "chmod 600 /etc/shadow" "\$T ann"
[root,nofs] N "echo 'USERGROUPS_ENAB no' >> /etc/login.defs" "\$T ann"
[root,nofs] N "echo CREATE_MAIL_SPOOL=yes >> /etc/default/useradd" "\$T ann"
[root,nofs] N "echo GROUP= > /etc/default/useradd" "\$T -N ann"
[root,nofs] N "echo 'CREATE_HOME yes' >> /etc/login.defs" "\$T ann"
[root,nofs] N "sed -i 's/^UID_MIN.*/UID_MIN 1500/; s/^UID_MAX.*/UID_MAX 1502/' /etc/login.defs" "\$T u1" "\$T u2"
$T bob; echo $?
$T --help > /dev/null

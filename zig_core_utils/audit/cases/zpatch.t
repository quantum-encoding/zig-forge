# Patches that lead outside, and random ones, are in zpatch/test/; these are the command
# line, modes and times, backups, rejects, errors, and what stays when writing fails.
!ref patch
!setup
seq 30 > f; sed 's/^5$/five/; s/^20$/twenty/' f > g; export TZ=UTC; touch -d '2001-02-03 04:05:06' f g; diff -u f g > p; diff -c f g > pc; diff f g > pn; sed 's/ b\/f/ b\/f/; s/^--- f/--- a\/f/; s/^+++ g/+++ b\/f/' p > p1
sed '3,7d' f > h; sed 's/^18$/x/' f > one; mkdir d; cp f d/f; printf -- '--- /dev/null\n+++ b/new\n@@ -0,0 +1,2 @@\n+a\n+b\n' > pnew; (cat <<'P'
--- a/one
+++ /dev/null
@@ -1,2 +0,0 @@
-1
-2
P
) > pdel; printf '1\n2\n' > two; sed 's/one/two/' pdel > pdel2
sed 's/five/FIVE/; s/twenty/TWENTY/' g > g2; touch -d '2001-02-03 04:05:06' g2; diff -u g g2 > p2; chmod 751 f; find . -exec touch -h -d '2001-02-03 04:05:06 UTC' {} +; touch .
!end
$T f p; cat f
$T f < p; cat f
$T < p; cat f g
$T -p0 < p; cat f
$T -p1 < p1; cat f
$T -p0 < p1; ls
$T -p2 < p1; ls
$T < p1; cat f
$T -p1 -i p1; cat f
$T -i nofile
$T f nofile
$T nofile p
$T f p extra
$T --input=p f; cat f
$T f pc; cat f
$T f pn; cat f
$T -c f pc; cat f
$T -u f pc; cat f
$T -n f pn; cat f
$T -u f p
$T -d d -p1 < p1; cat d/f f
$T -d nodir -p1 < p1
$T -d d -i ../p1 -p1; cat d/f
$T -R g p; cat g
$T -R f p; cat f
$T -t f p; $T -t f p; echo $?; cat f
$T -N f p; $T -N f p; echo $?; cat f; ls
$T -f f p; $T -f f p; echo $?; ls
$T -s f p
$T --quiet f p; cat f
$T --verbose f p; cat f
$T --dry-run f p; cat f; ls
$T --dry-run -p1 < pnew; ls
$T -b f p; ls; cat f.orig
$T -b f p; $T -b f p2; ls; cat f f.orig
$T -b -z .bak f p; ls; cat f.bak
$T -b --suffix=.bak f p; ls
$T -z .bak f p; ls
$T -b -B pre- f p; ls
$T -b -B bak/ f p; ls bak
$T -b -Y pre. d/f p; ls d
$T -b -V numbered f p; ls
$T -b -V numbered f p; $T -b -V t f p2; ls
$T -V simple -b f p; ls
$T -V existing -b f p; ls
$T -V bad -b f p; ls
$T -V none -b f p; ls
VERSION_CONTROL=numbered $T -b f p; ls
SIMPLE_BACKUP_SUFFIX=.old $T -b f p; ls
PATCH_VERSION_CONTROL=numbered VERSION_CONTROL=simple $T -b f p; ls
$T --backup-if-mismatch h p; ls; cat h
$T h p; ls; cat h
$T --no-backup-if-mismatch h p; ls
$T --posix h p; ls
POSIXLY_CORRECT=1 $T h p; ls
$T one p; cat one
$T -F0 h p; ls; cat h.rej
$T -F3 h p; ls
$T -F x h p
$T --fuzz=1 h p; ls
$T -r r h p; ls; cat r
$T -r - h p; ls
$T -r /dev/null -F0 h p; ls
$T --reject-format=context h p; cat h.rej
$T --reject-format=unified h pc; cat h.rej
$T --reject-format=bad h p
$T h pn; cat h.rej
$T -o out f p; cat out f; ls
$T -o - f p; ls
$T -o out h p; ls; cat out
$T -o out nofile p; ls
[nostderr] $T -o /dev/full f p; echo $?; ls
$T -o - f p > /dev/full; echo $?
$T -E two pdel2; ls
$T two pdel2; ls
$T -p1 < pdel2; ls
echo 3 >> two; $T -p1 < pdel2; ls; cat two
$T -p1 < pnew; ls; cat new; stat -c %a new
umask 077; $T -p1 < pnew; stat -c %a new
echo old > new; $T -p1 < pnew; ls; cat new
sed 's,new,x/y/new,' pnew | $T -p1; find x
sed 's,new,x/y/new,' pnew | $T -p0; find . -name new
sed 's,b/new,x/y/new,' pnew | $T; find . -name new
sed 's/two/x/' pdel | $T -p1; ls
cat p1 pnew pdel2 | $T -p1; ls; cat f
(echo junk text; echo; cat p1; echo trailing junk) | $T -p1; cat f
sed 's/$/\r/' p | $T f; cat -v f
sed 's/$/\r/' p | $T --binary f; ls
sed 's/^/  /' p | $T f; cat f
echo garbage | $T f; echo $?
: | $T f; echo $?
$T f < /dev/null
$T f <&-
head -8 p | $T f; echo $?; cat f; ls
sed 's/@@ -2,7 +2,7 @@/@@ -2,9 +2,7 @@/' p | $T f; echo $?; ls
sed 's/@@ -2,7/@@ -2x7/' p | $T f; echo $?; ls
sed 's/@@ -2,7/@@ -99999999999999999999,7/' p | $T f; echo $?; ls
sed 's/@@ -2,7/@@ -2,4611686018427387904/' p | $T f; echo $?; ls
sed 's/-2,7 +2,7/-12,7 +12,7/' p | $T f; cat f
printf 'x\ny' > a; printf 'x\nz' > b; touch -d 2001-02-03 *; diff -u a b | $T a; od -c a
printf 'x\ny' > a; printf 'x\ny\n' > b; touch -d 2001-02-03 *; diff -u a b | $T a; od -c a
printf 'x\ny\n' > a; printf 'x\ny' > b; touch -d 2001-02-03 *; diff -u a b | $T a; od -c a
printf 'a\0b\n' > a; printf 'a\0c\n' > b; touch -d 2001-02-03 *; diff -au a b | $T a; od -c a
printf 'x\n' > a; touch b; touch -d 2001-02-03 *; diff -u a b | $T a; ls -s a; wc -c a
$T f p; stat -c '%a %Y' f
chmod 444 f; $T f p; echo $?; stat -c %a f; cat f
chmod 444 f; $T --read-only=ignore f p; echo $?; stat -c %a f
chmod 444 f; $T --read-only=fail f p; echo $?; stat -c %a f; ls
chmod 0 f; $T f p; echo $?; ls -l f | cut -c1-10
[nostderr] chmod 555 .; $T f p; echo $?; chmod 755 .; ls
[nostderr] chmod 555 d; $T d/f p; echo $?; chmod 755 d; ls d
chmod 555 d; $T -F0 -p1 -d d < p2; echo $?; chmod 755 d; ls d
[root] chown 1:2 f; $T f p; stat -c '%u %g %a' f
[root] chown 1:2 f; chmod 6755 f; $T f p; stat -c '%u %g %a' f
[root] mknod n c 1 3; $T -f -r n -F0 h p; $T -o n f p; ls -l n | cut -c1; cat f
mkfifo n; (timeout 5 cat n > got &); $T -o n f p; sleep .2; ls -l n | cut -c1; cat got
chmod 600 f; umask 022; $T -s -o out f p; stat -c %a out | cut -c2-
[root] setfattr -n user.k -v v f; $T f p; getfattr -d f
ln f hard; $T f p; stat -c %h f hard; cat hard
ln f f.orig; $T -b f p; ls -A; stat -c %h f f.orig; cmp f g
ln -s f l; $T l p; ls -l l | cut -c1-10; cat f
$T d p
mkfifo ff; $T ff p
[nostderr,nostdout] $T /dev/null p
cp f 'a b'; touch -d 2001-02-03 *; diff -u 'a b' g > q; cat q; $T < q; cat 'a b'
cp f $'a\tb'; touch -d 2001-02-03 *; diff -u $'a\tb' g > q; $T < q; cat $'a\tb'
cp f é; touch -d 2001-02-03 *; diff -u é g > q; $T < q; cat é
printf 'diff --git a/f b/f\nold mode 100751\nnew mode 100644\n' | $T -p1; stat -c %a f
printf 'diff --git a/f b/f\nold mode 100644\nnew mode 100755\n' | $T -p1; stat -c %a f
printf 'diff --git a/f b/f\nold mode 100751\nnew mode 104777\n' | $T -p1; stat -c %a f
printf 'diff --git a/f b/r\nsimilarity index 100%%\nrename from f\nrename to r\n' | $T -p1; ls; stat -c %a r
printf 'diff --git a/f b/r\nsimilarity index 100%%\ncopy from f\ncopy to r\n' | $T -p1; ls; cat r
printf 'diff --git a/f b/two\nsimilarity index 100%%\nrename from f\nrename to two\n' | $T -p1; ls; cat two
printf 'diff --git a/n b/n\nnew file mode 100755\nindex 0..1\n--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+x\n' | $T -p1; stat -c %a n; cat n
printf 'diff --git a/n b/n\nnew file mode 104777\nindex 0..1\n--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+x\n' | $T -p1; stat -c %a n; cat n
printf 'diff --git a/n b/n\nnew file mode 100644\nindex 0..1\n' | $T -p1; ls
printf 'diff --git a/n b/n\nnew file mode 120000\n--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+f\n\\ No newline at end of file\n' | $T -p1; readlink n
printf 'diff --git a/two b/two\ndeleted file mode 100644\n--- a/two\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-1\n-2\n' | $T -p1; ls
printf 'Index: f\n' | cat - p | $T; cat f
printf 'Prereq: 7\n' | cat - p | $T f; cat f
printf 'Prereq: nope\n' | cat - p | $T -f f; echo $?; ls
printf 'Prereq: nope\n' | cat - p | $T -t f; echo $?; ls
printf '1,2c1\n< a\n' | $T f; echo $?; ls
printf '3d2\n< 3\n' | $T f; cat f
printf '3a4\n> new\n' | $T f; cat f
$T -l f p; cat f
sed 's/^ 4$/ 4  /' p | $T -l f; cat f
sed 's/^ 4$/ 4  /' p | $T f; echo $?; ls
$T -v | head -1 | wc -l
$T --help > /dev/null
$T --help > /dev/full
$T --bogus f p
$T -p x f p
$T -p -1 f p
$T -p 99999999999999999999 f p
$T --strip=1 < p1; cat f
$T --strip
$T --dry f p; ls
$T --re f p
$T f -b p; ls
$T f p > /dev/full; echo $?; cat f
$T f p >&-; echo $?; cat f
printf 'y\n' | $T one pdel; echo $?; ls
[root,nostderr,nofs] mkdir m; mount -t tmpfs -o size=16k tmpfs m; seq 2000 > m/f; (seq 2000; seq 3000) > n; touch -d 2001-02-03 *; diff -u m/f n > q; $T m/f q; echo $?; ls m; cmp <(seq 2000) m/f; umount m
[root,nostderr,nofs] mkdir m; mount -t tmpfs -o size=16k tmpfs m; seq 2000 > m/f; (seq 2000; seq 3000) > n; touch -d 2001-02-03 *; diff -u m/f n > q; $T -b m/f q; echo $?; ls m; umount m
(ulimit -f 1; trap '' XFSZ; seq 1000 > w; seq 1000 | sed 's/^5$/x/' > n; touch -d 2001-02-03 *; diff -u w n > q; $T w q; echo $?; ls)
seq 100000 > big; sed 's/^5$/x/; s/^99990$/y/' big > n; touch -d 2001-02-03 *; diff -u big n | $T big; cmp big n
$T -p1 < p1 & $T -p1 -d d < p1 & wait; cat f d/f
!setup
mkdir a; seq 9 > a/x; mkdir -p s/t; echo k > s/t/only; echo k > s/keep
!end
printf -- '--- s/t/only\n+++ /dev/null\n@@ -1 +0,0 @@\n-k\n' | $T -p0; find s
printf -- '--- s/t/only\n+++ /dev/null\n@@ -1 +0,0 @@\n-k\n' | $T -p0 --dry-run; find s
printf -- '--- s/t/only\n+++ /dev/null\n@@ -1 +0,0 @@\n-k\n' | $T -p0 -b; find s
printf -- '--- a/x\t2001-01-01 00:00:00 +0000\n+++ a/x\t2002-02-02 00:00:00 +0000\n@@ -1,3 +1,3 @@\n 1\n-2\n+z\n 3\n' | $T -p0; cat a/x
printf -- '--- a/n\t1970-01-01 00:00:00 +0000\n+++ a/n\t2002-02-02 00:00:00 +0000\n@@ -0,0 +1 @@\n+z\n' | $T -p0; cat a/n
printf -- '--- s/keep\t2001-01-01 00:00:00 +0000\n+++ s/keep\t1970-01-01 00:00:00 +0000\n@@ -1 +0,0 @@\n-k\n' | $T -p0; find s

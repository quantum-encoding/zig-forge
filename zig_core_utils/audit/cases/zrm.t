!setup
echo a > a; echo b > b; mkdir -p d/sub/deep em; echo x > d/sub/x; ln -s d dl; ln -s nowhere dang; echo w > w; chmod 444 w; mkdir keep; echo k > keep/k; ln -s ../keep d/kl
!end
$T a
$T a b
$T -v a b
$T nofile
$T -f nofile
$T -f nofile a
$T a nofile b
$T d
$T -r d
$T -rv d
$T -R d
$T -rf d nofile
$T -d em
$T -d d
$T -dv em
$T em
$T dl
$T -r dl
$T -r dl/
$T dl/
$T dang
$T
$T -f
$T .
$T -r .
$T -r ..
$T -rf ./ 
$T -r d/.
$T -r d/..
$T -rf d/sub/..
cd d; $T -rf ../d/.
$T -i a < /dev/null
echo y | $T -i a
echo n | $T -i a
yes | $T -ri d
echo n | $T -ri d
yes n | $T -ri d
printf 'y\ny\nn\n' | $T -ri d
$T -I a b < /dev/null
echo y | $T -I a b w d -r
echo n | $T -Ir d
$T --interactive=never a
$T --interactive=once a b
echo n | $T --interactive=always a
$T w < /dev/null
$T -f w
$T --bogus a
$T -- a
echo > -x; $T -x
echo > -x; $T -- -x
echo > -x; $T ./-x
$T a/
$T a/b
chmod 555 d/sub; $T -r d < /dev/null
chmod 555 d/sub; $T -rf d
chmod 000 d/sub; $T -rf d
chmod 000 em; $T -rf em
$T --preserve-root -r d
$T --one-file-system -r d
$T ''
$T -rf ''
mkfifo p; $T p
$T a a
$T -rf d d
p=d; for i in $(seq 1 300); do p=$p/ddddddddddddddddddddd; done; mkdir -p d; (cd d; for i in $(seq 1 300); do mkdir ddddddddddddddddddddd; cd ddddddddddddddddddddd; done; echo > leaf); $T -rf d; ls
mkdir many; (cd many; seq 1 3000 | xargs touch); $T -r many
[root] mkdir -p r/m; mount -t tmpfs tmpfs r/m; echo > r/m/f; $T -rf --one-file-system r; echo $?; ls r/m; umount r/m
[root] mkdir -p r/m; mount -t tmpfs tmpfs r/m; echo > r/m/f; $T -rf r; echo $?; ls r/m; umount r/m
$T -fr d em
$T -r d -v | sort
$T -rfi a < /dev/null
$T -if a < /dev/null
# standard streams closed: nothing meant for one may land in a file
printf 'data\n' > in1; printf 'old\n' > out1; $T -v in1 <&- >&- 2>&-; ls in1 2>&1 | wc -l; cat out1

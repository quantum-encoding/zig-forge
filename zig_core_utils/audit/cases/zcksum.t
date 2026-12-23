!setup
printf 'hello world\n' > f; : > e; mkdir d; head -c 1000000 /dev/zero > z
!end
$T f
$T f e z
$T < f
$T nofile f
$T d
$T -a bsd f
$T -a sysv f
$T -a crc f
$T -a md5 f
$T -a sha1 f
$T -a sha224 f
$T -a sha256 f
$T -a sha384 f
$T -a sha512 f
$T -a blake2b f
$T -a sm3 f
$T -a bogus f
$T -a blake2b -l 128 f
$T -a sha256 --untagged f
$T -a sha256 f > c; $T -c c
$T -a sha256 --raw f | od -An -tx1
$T -a sha256 --base64 f
$T --bogus
$T f > /dev/full

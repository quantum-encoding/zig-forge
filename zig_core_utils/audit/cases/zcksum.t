!setup
printf 'hello world\n' > f; : > e; mkdir d; head -c 1000000 /dev/zero > z; printf x > 'a\b'; printf x > "$(printf 'n\nl')"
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
for a in md5 sha1 sha224 sha256 sha384 sha512 blake2b sm3; do $T -a $a f e z > q; cat q; cksum -c q; $T -c q; $T -a $a -c q; $T --untagged -a $a f e z > q; cat q; $T -a $a -c q; $T -c -w q; done
for a in md5 sha1 sha224 sha256 sha384 sha512 blake2b sm3; do $T --base64 -a $a f e z > q; cat q; $T -c q; $T -a $a -c q; $T --base64 --untagged -a $a f e z > q; cat q; $T -a $a -c -w q; done
for a in md5 sha1 sha224 sha256 sha384 sha512 blake2b sm3; do cksum -a $a f e z | sed 's/= ./= 0/' > q; $T -c q; cksum -a $a --base64 f e z | sed 's/= ./= 0/' > q; $T -c q; done
for a in bsd sysv crc crc32b md5 sha1 sha224 sha256 sha384 sha512 blake2b sm3; do $T -a $a < f; $T -a $a - < f; $T -a $a --raw f | od -An -tx1; $T -a $a --base64 f; $T -a $a -z f 'a\b' n* | od -c; $T -a $a 'a\b' n*; $T -a $a --untagged f 'a\b'; done
for a in bsd sysv crc crc32b; do $T -a $a -c f; $T -a $a -b f; $T -a $a --untagged -t f; $T -a $a --tag f; done
for i in 0 1 2 3 4 5 6 7 8 9 15 16 17 255 256 257 1023 1024 1025 65535 65536 65537 131071 131073; do for a in bsd sysv crc crc32b sm3; do seq 1 40000 | head -c $i | $T -a $a; done; done
seq 1 3000000 | $T; seq 1 3000000 | $T -a crc32b; seq 1 3000000 | $T -a bsd; seq 1 3000000 | $T -a sysv
for a in md5 sha1 sha224 sha256 sha384 sha512 blake2b sm3; do $T -a $a f; done > q; $T -c q; $T -a sha1 -c -w q; $T -c --strict q
$T f e > q; $T -c q; $T -c -w q
$T -a crc32b f e | sed 's/^/CRC32B /' > q; $T -c -w q
echo 'CRC (f) = 00000000' > q; $T -c -w q
echo 'SHA3-256 (f) = 00' > q; $T -c -w q
echo 'BSD (f) = 0000' > q; $T -c -w q
$T -a md5 -c nofile
$T -c < /dev/null
$T -a blake2b -l 128 f > q; cat q; $T -c q; $T -a blake2b -c q; $T -a blake2b -l 256 -c q
$T -a blake2b -l 128 --untagged f > q; cat q; $T -a blake2b -c q; $T -a blake2b -l 128 -c q; $T -a blake2b -l 256 -c q
$T -a blake2b -l 128 --base64 f > q; cat q; $T -c q; $T -a blake2b -c q
$T -a blake2b -l 128 --base64 --untagged f > q; cat q; $T -a blake2b -c -w q; $T -a blake2b -l 128 -c -w q
$T -a blake2b --base64 --untagged f > q; $T -a blake2b -c -w q; $T -a blake2b -l 512 -c -w q
$T -a sha256 --base64 f | sed 's/=$//' > q; $T -c -w q
$T -a sha256 --base64 f | sed 's/=$/x/' > q; $T -c -w q
$T -a sha256 --base64 f | sed 's/= ./= -/' > q; $T -c -w q
$T -a sha256 --base64 f | tr a-z A-Z > q; sed -i 's/(F)/(f)/' q; $T -c -w q
$T -a sha256 --base64 --raw f
$T --raw f e
$T --raw f | od -An -tx1
$T --raw < f | od -An -tx1
$T -a sha256 --raw nofile
$T -a sha256 --raw -c f
$T -a sha256 --base64 -c f
$T -l 128 f
$T -a sha256 -l 256 f
$T -a sha256 -l 0 f
$T -a blake2b -l 0 f
$T -a blake2b -l 520 f
$T -a blake2b -l 9 f
$T -a blake2b -l x f
$T -l 8 -a blake2b f
$T -a sha f
$T -a s f
$T -a '' f
$T -a blake f
$T -a md5 -a sha1 f
$T -a sha256 --text f
$T -a sha256 --text --untagged f
$T -a sha256 --untagged --text f
$T -a sha256 --binary f
$T -a sha256 --binary --untagged f
$T -a sha256 --untagged --binary f
$T -a sha256 --untagged --tag f
$T -a sha256 --tag --untagged f
$T -a sha256 --tag --text f
$T -t f
$T -b f
$T --tag f
$T --untagged f
$T -c --tag f
$T -c -z f
$T -c -b f
$T --strict f
$T --warn f
$T -a sha256 f gone e
$T -a sha256 f > /dev/full
$T --raw f > /dev/full
$T <&-
$T -c <&-
$T -
$T ''
$T 'a\b' n*
$T d f
$T -z f e | od -c
$T -a crc32b f d
$T -a bsd z e; $T -a sysv z e

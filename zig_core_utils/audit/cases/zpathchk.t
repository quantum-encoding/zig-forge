$T a
$T ''
$T -p 'a b'
$T -p abcdefghijklmnop
$T -p "a*"
$T -P ''
$T -P -a
$T --portability a
$T --portability 'a:b'
$T $(printf 'a%.0s' $(seq 1 300))
$T $(printf 'a/%.0s' $(seq 1 3000))
$T -p $(printf 'a/%.0s' $(seq 1 200))
$T
$T --bogus
$T a b
$T /etc/passwd/x
$T -P a/-b

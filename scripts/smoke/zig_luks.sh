# a volume opens with its passphrase and not with another, and gives back what was written
# os: linux
z=$OUT/bin/zluks; printf right > k; printf wrong > w; seq 1 9999 > data
$z format v.img --size 20971520 --key-file k --pbkdf pbkdf2 --iterations 1000; $z test v.img --key-file k; ! $z test v.img --key-file w
$z write v.img --key-file k --input data; $z read v.img --key-file k --length $(wc -c < data) --output back; cmp data back

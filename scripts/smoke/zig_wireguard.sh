# a key pair as OpenSSL computes it
k=$($OUT/bin/zwg genkey); p=$(echo "$k" | $OUT/bin/zwg pubkey)
{ printf "302e020100300506032b656e04220420" | xxd -r -p; echo "$k" | base64 -d; } | openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64 > want
[ "$p" = "$(cat want)" ]

#!/usr/bin/env bash
# Make testdata/ from outside sources: OpenSSL's view of the requests and certificates this
# library writes, and the RFCs' examples.
#
#     tools/make_anchors.sh <dir with rfc9500.txt and rfc9773.txt> <new work dir>
#
# The private keys are the published test key of RFC 9500 and throwaways left in the work dir.
set -euo pipefail
rfcs=$(cd "$1" && pwd)
mkdir "$2"
work=$(cd "$2" && pwd)
cd "$(dirname "$0")/../testdata"

block() { # file, label, text the block must contain
    python3 -I - "$@" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
for b in re.findall(r' *-----BEGIN %s-----.*?-----END %s-----' % (sys.argv[2], sys.argv[2]), text, re.S):
    if sys.argv[3] in b:
        print('\n'.join(l.strip() for l in b.split('\n')))
        break
else:
    sys.exit('not found')
PY
}
block "$rfcs/rfc9500.txt" 'EC PRIVATE KEY' MHcCAQEEIObLW92 > rfc9500-p256.sec1.txt
block "$rfcs/rfc9773.txt" CERTIFICATE MIIBQzCB66 > rfc9773-example.txt
key=rfc9500-p256.sec1.txt
openssl pkcs8 -topk8 -nocrypt -in $key -out openssl-pkcs8.txt

# RFC 8737 section 3: the hash of the key authorization.
hash=$(printf %s 'evaGxfADs6pSRb2LAv9IZf17Dt3juxGJ-PCt92wr-oA.example-thumbprint' | openssl dgst -sha256 -r | cut -d' ' -f1)
cat > "$work/req.cnf" <<CNF
[req]
distinguished_name = dn
prompt = no
string_mask = utf8only
[dn]
[san]
subjectAltName = DNS:example.com, DNS:www.example.com, DNS:xn--bcher-kva.example
[acme]
subjectAltName = DNS:example.org
1.3.6.1.5.5.7.1.31 = critical,DER:0420$hash
subjectKeyIdentifier = none
authorityKeyIdentifier = none
CNF
openssl req -new -key $key -config "$work/req.cnf" -subj / -reqexts san -outform DER -out openssl-csr.der
openssl req -x509 -key $key -config "$work/req.cnf" -subj '/CN=ACME challenge' -set_serial 0x8102030405060708090a0b0c0d0e0f10 \
    -not_before 20261224000000Z -not_after 20270101000000Z -sha256 -extensions acme -outform DER -out openssl-tls-alpn.der

# A root, an intermediate and a leaf for the RFC 9500 key.
ca() {
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$work/$1.key" -subj "/CN=$1" \
        -not_before 20200101000000Z -not_after 21200101000000Z -addext basicConstraints=critical,CA:TRUE "${@:2}" -out "$work/$1.crt"
}
ca root
ca inter -CA "$work/root.crt" -CAkey "$work/root.key"
ca other
printf 'subjectAltName=DNS:example.com,DNS:www.example.com\nextendedKeyUsage=serverAuth\nauthorityKeyIdentifier=keyid\n' > "$work/leaf.ext"
openssl req -new -key $key -subj / -config "$work/req.cnf" -out "$work/leaf.csr"
openssl x509 -req -in "$work/leaf.csr" -CA "$work/inter.crt" -CAkey "$work/inter.key" -set_serial 0x00c0ffee \
    -not_before 20250101000000Z -not_after 21000101000000Z -extfile "$work/leaf.ext" -out "$work/leaf.crt"
cat "$work/leaf.crt" "$work/inter.crt" > chain.txt
cat "$work/leaf.crt" "$work/other.crt" > chain-wrong-issuer.txt
openssl x509 -in "$work/leaf.crt" -noout -text > chain-leaf-openssl.txt

# One that signed itself, and so can follow itself in a chain of any length.
openssl req -x509 -key $key -subj /CN=self -not_before 20250101000000Z -not_after 21000101000000Z \
    -addext subjectAltName=DNS:example.com -out self-signed.txt

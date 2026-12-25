#!/usr/bin/env bash
# Write src/test_chains.zig: good and bad certificate chains, in the manner of badssl.com, made
# with OpenSSL. Every key is one that RFC 8410 or RFC 9500 published for testing (see
# src/test_keys.zig), so no private key is created.
#
#   tools/make_chains.sh <empty work dir> > src/test_chains.zig
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${1:?usage: tools/make_chains.sh <empty work dir>}"
[ -z "$(ls -A)" ] || { echo "work dir is not empty" >&2; exit 1; }

key() { # name in test_keys.zig -> PEM file
  awk -v n="pub const $1 =" 'index($0, n) { on = 1; next } on && /^;/ { exit } on { sub(/^ *\\\\/, ""); print }' "$HERE/src/test_keys.zig" > "$1.key"
  openssl pkey -in "$1.key" -noout
}
key p384_sec1; key ed25519; key p256_pkcs8; key rsa
ROOT=p384_sec1 MID=ed25519 LEAF=p256_pkcs8
FROM=20200101000000Z TO=21200101000000Z SERIAL=1

# self <out> <key> <CN> <extensions…>
self() {
  local out=$1 k=$2 cn=$3; shift 3
  { echo "[x]"; printf '%s\n' "$@"; } > "$out.ext"
  openssl req -new -key "$k.key" -subj "/CN=$cn" -out "$out.csr" 2>/dev/null
  openssl x509 -req -in "$out.csr" -key "$k.key" -not_before $FROM -not_after $TO -set_serial 1 -extfile "$out.ext" -extensions x -out "$out.pem" 2>/dev/null
}
# issue <out> <key> <CN> <issuer cert> <issuer key> <from> <to> <extensions…>
issue() {
  local out=$1 k=$2 cn=$3 ca=$4 cak=$5 from=$6 to=$7; shift 7
  { echo "[x]"; printf '%s\n' "$@"; } > "$out.ext"
  openssl req -new -key "$k.key" -subj "/CN=$cn" -out "$out.csr" 2>/dev/null
  openssl x509 -req -in "$out.csr" -CA "$ca.pem" -CAkey "$cak.key" -not_before "$from" -not_after "$to" -set_serial $((++SERIAL)) ${DIGEST:-} -extfile "$out.ext" -extensions x -out "$out.pem" 2>/dev/null
}
CA="basicConstraints=critical,CA:TRUE" SIGN="keyUsage=critical,keyCertSign"
SAN="subjectAltName=DNS:good.test,DNS:*.wild.test,IP:192.0.2.1,IP:2001:db8::1"

self root $ROOT "zig_tls test root" "$CA" "$SIGN"
self other_root $ROOT "zig_tls other root" "$CA" "$SIGN"
issue intermediate $MID "zig_tls test intermediate" root $ROOT $FROM $TO "$CA" "$SIGN"
issue not_a_ca $MID "zig_tls not a CA" root $ROOT $FROM $TO "basicConstraints=critical,CA:FALSE"
issue path_zero $MID "zig_tls path zero" root $ROOT $FROM $TO "basicConstraints=critical,CA:TRUE,pathlen:0" "$SIGN"
issue below_path_zero $MID "zig_tls below path zero" path_zero $MID $FROM $TO "$CA" "$SIGN"

issue good $LEAF good.test intermediate $MID $FROM $TO "$SAN" "keyUsage=critical,digitalSignature" "extendedKeyUsage=serverAuth"
issue good_rsa rsa good.test intermediate $MID $FROM $TO "$SAN"
issue good_p384 p384_sec1 good.test intermediate $MID $FROM $TO "$SAN"
issue good_ed25519 ed25519 good.test intermediate $MID $FROM $TO "$SAN"
issue expired $LEAF good.test intermediate $MID $FROM 20210101000000Z "$SAN"
issue not_yet_valid $LEAF good.test intermediate $MID 21100101000000Z $TO "$SAN"
issue client_only $LEAF good.test intermediate $MID $FROM $TO "$SAN" "extendedKeyUsage=clientAuth"
issue no_signing $LEAF good.test intermediate $MID $FROM $TO "$SAN" "keyUsage=critical,keyAgreement"
issue critical_unknown $LEAF good.test intermediate $MID $FROM $TO "$SAN" "1.2.3.4=critical,ASN1:NULL"
issue from_not_a_ca $LEAF good.test not_a_ca $MID $FROM $TO "$SAN"
issue too_deep $LEAF good.test below_path_zero $MID $FROM $TO "$SAN"
self self_signed $LEAF good.test "$SAN"

issue cn_only $LEAF good.test intermediate $MID $FROM $TO "keyUsage=critical,digitalSignature"
issue address_as_dns $LEAF good.test intermediate $MID $FROM $TO "subjectAltName=DNS:192.0.2.1"
DIGEST=-sha1 issue sha1 $LEAF good.test root $ROOT $FROM $TO "$SAN"
DIGEST=-sha224 issue sha224 $LEAF good.test root $ROOT $FROM $TO "$SAN"
# RFC 9500's RSA key has 1024 bits.
issue small_ca rsa "zig_tls small CA" root $ROOT $FROM $TO "$CA" "$SIGN"
issue from_small_ca $LEAF good.test small_ca rsa $FROM $TO "$SAN"
TO=20300101000000Z self old_root $ROOT "zig_tls old root" "$CA" "$SIGN"
issue from_old_root $LEAF good.test old_root $ROOT $FROM $TO "$SAN"
FROM=21100101000000Z self new_root $ROOT "zig_tls new root" "$CA" "$SIGN"
issue from_new_root $LEAF good.test new_root $ROOT $FROM $TO "$SAN"
self zero_root $ROOT "zig_tls zero root" "basicConstraints=critical,CA:TRUE,pathlen:0" "$SIGN"
issue below_zero_root $MID "zig_tls below zero root" zero_root $ROOT $FROM $TO "$CA" "$SIGN"
issue too_deep_for_root $LEAF good.test below_zero_root $MID $FROM $TO "$SAN"
# A CA that is its own issuer and no root.
self loop $MID "zig_tls loop" "$CA" "$SIGN"
issue from_loop $LEAF good.test loop $MID $FROM $TO "$SAN"
# Name constraints, not critical.
issue limited $MID "zig_tls limited" root $ROOT $FROM $TO "$CA" "$SIGN" "subjectKeyIdentifier=hash" "nameConstraints=permitted;DNS:good.test,excluded;DNS:bad.good.test,permitted;IP:192.0.2.0/255.255.255.0,permitted;email:good.test"
issue limited_inside $LEAF good.test limited $MID $FROM $TO "subjectAltName=DNS:good.test,DNS:www.good.test,IP:192.0.2.1"
issue limited_outside $LEAF good.test limited $MID $FROM $TO "subjectAltName=DNS:good.test,DNS:other.test"
issue limited_excluded $LEAF good.test limited $MID $FROM $TO "subjectAltName=DNS:good.test,DNS:www.bad.good.test"
issue limited_wildcard $LEAF good.test limited $MID $FROM $TO "subjectAltName=DNS:good.test,DNS:*.good.test"
issue limited_address $LEAF good.test limited $MID $FROM $TO "subjectAltName=DNS:good.test,IP:198.51.100.1"
issue limited_email $LEAF good.test limited $MID $FROM $TO "subjectAltName=DNS:good.test,email:a@example.com"
# The limited CA's certificate for its own next key, then a leaf that borrows its name.
issue limited_next $LEAF "zig_tls limited" limited $MID $FROM $TO "$CA" "$SIGN" "subjectAltName=DNS:other.test" "subjectKeyIdentifier=hash" "authorityKeyIdentifier=keyid"
issue below_next p384_sec1 good.test limited_next $LEAF $FROM $TO "subjectAltName=DNS:good.test"
issue limited_named_so $LEAF "zig_tls limited" limited $MID $FROM $TO "subjectAltName=DNS:good.test,DNS:other.test"
issue clients_ca $MID "zig_tls clients CA" root $ROOT $FROM $TO "$CA" "$SIGN" "extendedKeyUsage=clientAuth"
issue from_clients_ca $LEAF good.test clients_ca $MID $FROM $TO "$SAN"
self limited_root $ROOT "zig_tls limited root" "$CA" "$SIGN" "nameConstraints=permitted;DNS:elsewhere.test"
issue outside_root $LEAF good.test limited_root $ROOT $FROM $TO "$SAN"
issue leaf_with_constraints $LEAF good.test intermediate $MID $FROM $TO "$SAN" "nameConstraints=permitted;DNS:good.test"

# OpenSSL is the second opinion: it must agree about the ones a verifier can judge.
AT=1800000000
ok() { openssl verify -attime $AT -purpose sslserver -CAfile root.pem "${@:2}" "$1.pem" >/dev/null 2>&1; }
for c in good good_rsa good_p384 good_ed25519; do ok $c -untrusted intermediate.pem || { echo "openssl refuses $c" >&2; exit 1; }; done
for c in expired not_yet_valid client_only critical_unknown self_signed; do ! ok $c -untrusted intermediate.pem || { echo "openssl accepts $c" >&2; exit 1; }; done
! ok good || { echo "openssl accepts a missing intermediate" >&2; exit 1; }
! ok from_not_a_ca -untrusted not_a_ca.pem || { echo "openssl accepts from_not_a_ca" >&2; exit 1; }
cat path_zero.pem below_path_zero.pem > deep.pem
! ok too_deep -untrusted deep.pem || { echo "openssl accepts too_deep" >&2; exit 1; }

ok limited_inside -untrusted limited.pem || { echo "openssl refuses limited_inside" >&2; exit 1; }
cat limited_next.pem limited.pem > next.pem
ok below_next -untrusted next.pem || { echo "openssl refuses limited_next" >&2; exit 1; }
! ok from_clients_ca -untrusted clients_ca.pem || { echo "openssl accepts from_clients_ca" >&2; exit 1; }
for c in outside excluded address named_so; do ! ok limited_$c -untrusted limited.pem || { echo "openssl accepts limited_$c" >&2; exit 1; }; done
for c in "outside_root limited_root" "from_old_root old_root" "from_new_root new_root" "too_deep_for_root zero_root"; do
  set -- $c
  ! openssl verify -attime 1900000000 -CAfile $2.pem -untrusted below_zero_root.pem $1.pem >/dev/null 2>&1 || { echo "openssl accepts $1" >&2; exit 1; }
done
! ok from_loop -untrusted loop.pem || { echo "openssl accepts from_loop" >&2; exit 1; }

cat <<'HEAD'
//! Good and bad certificate chains in the manner of badssl.com, valid 2020 to 2120 unless their
//! name says otherwise. Generated by tools/make_chains.sh with OpenSSL, which also agreed on
//! which of them are good. All keys are published test keys (src/test_keys.zig).

HEAD
for c in root other_root intermediate not_a_ca path_zero below_path_zero good good_rsa good_p384 good_ed25519 expired not_yet_valid client_only no_signing critical_unknown from_not_a_ca too_deep self_signed \
  cn_only address_as_dns sha1 sha224 small_ca from_small_ca old_root from_old_root new_root from_new_root zero_root below_zero_root too_deep_for_root \
  loop from_loop limited limited_inside limited_outside limited_excluded limited_wildcard limited_address limited_email \
  limited_next below_next limited_named_so clients_ca from_clients_ca limited_root outside_root leaf_with_constraints; do
  echo "pub const $c ="
  openssl x509 -in $c.pem | sed 's/^/    \\\\/'
  printf ';\n\n'
done

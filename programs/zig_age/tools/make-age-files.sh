#!/bin/sh
# Makes testdata/age-1.4.0 anew: make-age-files.sh AGE DIR. AGE is age 1.4.0, DIR has to be
# new. The keys are the published test keys in ../zig_ssh/testdata.
set -eu
keys=$(cd "$(dirname "$0")/../../zig_ssh/testdata" && pwd)
mkdir "$2"
cd "$2"
printf 'read by zig_age\n' > content
"$1" -R "$keys/openssh/ed25519_1.pub" -o ed25519_1.age content
"$1" -R "$keys/keygen/ed25519_gcm.pub" -o ed25519_gcm.age content
"$1" -R "$keys/openssh/ed25519_2.pub" -R "$keys/openssh/ed25519_1.pub" -R "$keys/keygen/ed25519_gcm.pub" -o all.age content

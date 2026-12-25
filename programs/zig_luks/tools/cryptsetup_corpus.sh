#!/usr/bin/env bash
# Hold this library's verdicts on malformed and unusual headers against cryptsetup's own.
#
#   tools/cryptsetup_corpus.sh <empty work dir> <zig>
#
# Downloads the cryptsetup 2.8.1 release (checked against the pinned sha256, which is also the
# one kernel.org publishes), runs its header generators, and compares with the expectations in
# its tests/luks2-validation-test. Needs curl, jq, xxd. Nothing is taken into this repository:
# the generators are GPL-2.0-or-later.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(cd "$1" && pwd) zig=$2
[ -z "$(ls -A "$work")" ] || { echo "$work is not empty" >&2; exit 1; }
cd "$work"
curl -fsSL --max-time 300 -o cryptsetup.tar.xz \
  https://mirrors.edge.kernel.org/pub/linux/utils/cryptsetup/v2.8/cryptsetup-2.8.1.tar.xz
echo "2c3379eb76597dcab50911449b013e2697c4bffcc716dbbf0d9b0e8fbbb46fb4  cryptsetup.tar.xz" | sha256sum -c --quiet
mkdir src images shim
tar -C src --strip-components=1 -xf cryptsetup.tar.xz
tests=$work/src/tests

# jq 1.8 stops at the NUL padding that older versions ignored.
real_jq=$(command -v jq)
cat > shim/jq <<EOF
#!/bin/bash
last="\${!#}"
if [ \$# -gt 1 ] && [ -f "\$last" ]; then tr -d '\\0' < "\$last" | "$real_jq" "\${@:1:\$#-1}"; else exec "$real_jq" "\$@"; fi
EOF
# The generators' cleanup only removes their own temporary files; keep them, some hosts forbid it.
printf '#!/bin/sh\nexit 0\n' > shim/rm
chmod +x shim/jq shim/rm

xz -dc "$tests/luks2_valid_hdr.img.xz" > base.img
(cd "$here" && exec "$zig" build corpus -j2 --prefix "$work/out" --cache-dir "$work/cache") &
build=$!
cd "$tests/generators"
for g in ./generate-*.sh; do PATH=$work/shim:$PATH "$g" "$work/images" "$work/base.img" > /dev/null; done
grep -oE '^RUN +[^ ]+\s+"[RF]"' "$tests/luks2-validation-test" | awk '{print $2, $3}' | tr -d '"' > "$work/expect.txt"

wait "$build"
"$work/out/bin/luks-corpus" "$work/images" "$work/expect.txt"

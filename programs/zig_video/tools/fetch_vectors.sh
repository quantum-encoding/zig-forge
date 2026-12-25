#!/usr/bin/env bash
# Download all 242 av1-1-b8/b10 vectors of libaom v3.15.3 with their .md5 files (7.5 MB) and
# check them against the SHA-1 list in libaom's own tree.
#
# usage: fetch_vectors.sh DIR
set -euo pipefail
dir=${1:?usage: fetch_vectors.sh DIR}
mkdir -p "$dir"
cd "$dir"
curl -sSfL "https://aomedia.googlesource.com/aom/+/refs/tags/v3.15.3/test/test-data.sha1?format=TEXT" | base64 -d |
    sed 's/ \*/  /' | grep -E '  av1-1-b(8|10)-' > SHA1SUMS
awk '{print $2}' SHA1SUMS | xargs -P 8 -I{} curl -sSfL --retry 3 -o {} "https://storage.googleapis.com/aom-test-data/{}"
sha1sum -c --quiet SHA1SUMS
echo "$(ls ./*.md5 | wc -l) vectors, SHA-1 verified"

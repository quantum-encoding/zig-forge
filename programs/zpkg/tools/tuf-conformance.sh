#!/bin/bash
# Run theupdateframework/tuf-conformance against tuf-client.
#
#   tools/tuf-conformance.sh WORKDIR [pytest options]
#
# WORKDIR (outside the repository) receives the suite, checked against the digest below, and a
# Python environment with the versions the suite pins. Nothing is installed on the system.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=${1:?usage: tools/tuf-conformance.sh WORKDIR}; shift
tag=v2.5.0
sha=e46f8a54119f6b1afe07dc078e0fe9224b94c70b5b7af9f0901c5cd50739af8f
mkdir -p "$work"
if [ ! -d "$work/suite" ]; then
    curl -fsSL -o "$work/suite.tgz" "https://github.com/theupdateframework/tuf-conformance/archive/refs/tags/$tag.tar.gz"
    echo "$sha  $work/suite.tgz" | shasum -a 256 -c -
    mkdir "$work/suite"
    tar xzf "$work/suite.tgz" -C "$work/suite" --strip-components 1
fi
if [ ! -d "$work/venv" ]; then
    python3 -m venv "$work/venv"
    "$work/venv/bin/pip" -q install "securesystemslib[crypto]==1.5.0" tuf==7.0.0 pytest==9.1.1 pytest-json-report==1.5.0
fi
(cd "$here" && "${ZIG:-$HOME/.local/zig-0.17.0-p2/zig}" build tuf-client -j4)
cd "$work/suite"
PATH="$here/tools:$PATH" "$work/venv/bin/python" -m pytest tuf_conformance --entrypoint "$here/zig-out/bin/tuf-client" -q -rA "$@"

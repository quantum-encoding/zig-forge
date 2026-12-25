#!/usr/bin/env bash
# Build, test and run every directory in programs/ with the forge's Zig, one at a time.
#
#   scripts/program-sweep.sh [-w workdir] [-j jobs] [-t seconds] [-s build,test,run] [name…]
#
# Writes under the workdir (default: $TMPDIR/zig-forge-sweep), never in the tree:
#   results.tsv   name, target, step, result, detail, commit  (one row per step; a re-run replaces it)
#   logs/         <name>.<step>.log
#   cache/ out/   --cache-dir and --prefix of the builds
#
# Steps: `build` is plain `zig build`, `test` is `zig build test`, and `run` is
# scripts/smoke/<name>.sh where there is one: its first line is a comment that says what it
# does, an optional `# os: linux` or `# os: macos` limits it to that system. It runs under
# `bash -euo pipefail` in an empty directory with OUT (the install prefix), SRC (the program's
# directory) and ZIG set, and passes when it exits 0.
#
# scripts/program-status.py turns results.tsv into programs/PROGRAM_STATUS.md.
set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
. "$root/scripts/zig-toolchain.sh"
forge_zig_require

work="${TMPDIR:-/tmp}/zig-forge-sweep"
jobs=3
limit=900
steps=build,test,run
while getopts w:j:t:s: opt; do
  case "$opt" in
    w) work="$OPTARG" ;;
    j) jobs="$OPTARG" ;;
    t) limit="$OPTARG" ;;
    s) steps="$OPTARG" ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))

mkdir -p "$work/logs" "$work/cache" "$work/out" "$work/smoke" "$work/home"
work="$(cd "$work" && pwd -P)"
case "$work/" in "$root"/*) echo "error: the workdir must be outside the repo" >&2; exit 2 ;; esac
results="$work/results.tsv"
touch "$results"
export ZIG_GLOBAL_CACHE_DIR="$work/global-cache"

case "$(uname -s)" in Darwin) os=macos ;; Linux) os=linux ;; *) os=other ;; esac
target="$(uname -m)-$os"
target="${target/arm64/aarch64}"
commit="$(git -C "$root" rev-parse --short=8 HEAD)"

# macOS has no timeout(1).
limited() {
  if command -v timeout >/dev/null; then timeout -k 10 "$limit" "$@"
  else perl -e 'alarm shift; exec @ARGV' "$limit" "$@"; fi
}

record() { # name step result detail
  local tmp="$results.new"
  awk -F'\t' -v n="$1" -v t="$target" -v s="$2" '!($1==n && $2==t && $3==s)' "$results" > "$tmp"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$target" "$2" "$3" "$4" "$commit" >> "$tmp"
  mv "$tmp" "$results"
  printf '%-26s %-6s %-5s %s\n' "$1" "$2" "$3" "$4"
}

outcome() { # exit code
  case "$1" in 0) echo pass ;; 124|137|142) echo "timeout" ;; *) echo fail ;; esac
}

zig_step() { # name step args…
  local name="$1" step="$2" log="$work/logs/$1.$2.log" code detail
  shift 2
  (cd "$root/programs/$name" && limited nice -n 10 "$ZIG" build "$@" "-j$jobs" --summary all \
    --cache-dir "$work/cache" --prefix "$work/out/$name") </dev/null >"$log" 2>&1
  code=$?
  if grep -q "^error: no such step: $step" "$log"; then
    record "$name" "$step" none "no $step step"
    return
  fi
  if [ "$step" = test ]; then
    detail="$(grep -aoE '[0-9]+/[0-9]+ tests passed( \([^)]*\))?|[0-9]+ pass[^;]*' "$log" | head -1)"
  else
    detail="$(grep -aoE '[0-9]+/[0-9]+ steps succeeded' "$log" | head -1)"
  fi
  if [ "$code" != 0 ]; then
    detail="$(grep -aE 'error:|panic|Segmentation' "$log" | head -1 | cut -c1-160 | tr '\t' ' ')"
  fi
  record "$name" "$step" "$(outcome "$code")" "$detail"
}

smoke() { # name
  local name="$1" script="$root/scripts/smoke/$1.sh" log="$work/logs/$1.run.log" code only dir
  [ -f "$script" ] || return
  only="$(sed -n 's/^# os: //p' "$script")"
  [ -z "$only" ] || [ "$only" = "$os" ] || return
  dir="$(mktemp -d "$work/smoke/$name.XXXXXX")"
  (cd "$dir" && OUT="$work/out/$name" SRC="$root/programs/$name" HOME="$work/home" ZIG="$ZIG" \
    limited nice -n 10 bash -euo pipefail "$script") </dev/null >"$log" 2>&1
  code=$?
  record "$name" run "$(outcome "$code")" \
    "$([ "$code" = 0 ] && sed -n '1s/^# //p' "$script" || tail -1 "$log" | cut -c1-160 | tr '\t' ' ')"
}

names=("$@")
if [ ${#names[@]} = 0 ]; then
  for d in "$root"/programs/*/; do
    d="${d%/}"
    [ -L "$d" ] || names+=("${d##*/}")
  done
fi
for name in "${names[@]}"; do
  if [ ! -f "$root/programs/$name/build.zig" ]; then
    record "$name" build none "no build.zig"
    continue
  fi
  case "$os $name" in
    "linux zig_darwin_kit" | "linux zig_endpoint_sec") # Apple's frameworks
      for step in build test; do record "$name" "$step" none "macOS only"; done
      continue ;;
  esac
  case ",$steps," in *,build,*) zig_step "$name" build ;; esac
  case ",$steps," in *,test,*) zig_step "$name" test test ;; esac
  case ",$steps," in *,run,*) smoke "$name" ;; esac
done

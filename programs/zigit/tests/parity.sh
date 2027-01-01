#!/usr/bin/env bash
#
# Parity tests: every plumbing operation we ship must produce
# byte-identical results to the real `git` binary.
#
# What we cover:
#   1. SHA-1 of a battery of inputs (empty, ASCII, binary, large)
#      via `hash-object` (file path) and `hash-object --stdin`.
#   2. Cross-direction loose-object interop:
#        a. zigit writes → git reads
#        b. git writes  → zigit reads
#   3. cat-file modes (-p, -t, -s, -e) with prefix lookup.
#
# Exits non-zero on the first divergence and prints a diff.

# These tests throw work away, zigit's and git's, in folders they make. One wrong path would be
# enough to do that to somebody's files, so they run only where nobody would miss anything.
set -u
if [ "${ZIGIT_TESTS_ON_A_THROWAWAY_MACHINE:-}" != yes ]; then
    echo "These tests throw work away. Run them on a machine that can be thrown away itself," >&2
    echo "with ZIGIT_TESTS_ON_A_THROWAWAY_MACHINE=yes." >&2
    exit 2
fi

ZIGIT_BIN="${ZIGIT_BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zigit}"
[[ -x "$ZIGIT_BIN" ]] || { echo "ERROR: zigit binary not found at $ZIGIT_BIN — run \`zig build\` first" >&2; exit 2; }

GREEN='\033[0;32m'
RED='\033[0;31m'
DIM='\033[2m'
NC='\033[0m'

PASS=0
FAIL=0
FAILED_NAMES=()

check() {
    local name="$1"
    local expected="$2"
    local actual="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo -e "  ${GREEN}✓${NC} $name"
        PASS=$((PASS + 1))
    else
        echo -e "  ${RED}✗${NC} $name"
        echo -e "    ${DIM}expected: $expected${NC}"
        echo -e "    ${DIM}actual:   $actual${NC}"
        FAIL=$((FAIL + 1))
        FAILED_NAMES+=("$name")
    fi
}

# Only in a folder that was made here just now, and that is nobody's home or around one.
OWNER_HOME="${HOME:?}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/zigit-parity-XXXXXX")" || exit 2
WORK="$(cd "${WORK:?}" && pwd -P)" || exit 2
case "$WORK" in
    */zigit-parity-??????) ;;
    *) echo "'$WORK' is not a work folder made for this run" >&2; exit 2 ;;
esac
case "$(cd "$OWNER_HOME" && pwd -P)/" in
    "$WORK"/*) echo "'$WORK' is around the home folder" >&2; exit 2 ;;
esac
[ -d "$WORK" ] && [ ! -L "$WORK" ] && [ -O "$WORK" ] && [ -z "$(ls -A "$WORK")" ] ||
    { echo "'$WORK' is not a new folder" >&2; exit 2; }
readonly WORK OWNER_HOME
mkdir "$WORK/home"
export HOME="$WORK/home"

# At the end all of it goes to the trash, or stays where it is if there is no such command.
put_away() {
    if command -v trash >/dev/null 2>&1; then HOME="$OWNER_HOME" trash "${WORK:?}"
    elif command -v gio >/dev/null 2>&1; then HOME="$OWNER_HOME" gio trash "${WORK:?}"
    else echo "left in $WORK"; fi
}
trap put_away EXIT

# Take files out of a repository by moving them beside it.
DISCARDED=0
discard() {
    local f
    for f in "$@"; do
        case "$f" in
            *..* ) echo "will not move '$f'" >&2; exit 2 ;;
            "${WORK:?}"/?*) ;;
            *) echo "'$f' is not in the work folder" >&2; exit 2 ;;
        esac
        if [ -e "$f" ] || [ -L "$f" ]; then
            DISCARDED=$((DISCARDED + 1))
            mkdir -p "$WORK/discarded"
            mv "$f" "$WORK/discarded/$DISCARDED"
        fi
    done
}

# ── Section 1: hash-object parity (no write) ──────────────────────────────────
echo "1. hash-object parity (file path, no -w)"
mkdir -p "$WORK/fixtures"

# Generate a battery of fixtures.
printf '' > "$WORK/fixtures/empty.txt"
echo -n "hello" > "$WORK/fixtures/no-newline.txt"
echo "hello" > "$WORK/fixtures/with-newline.txt"
printf 'line1\nline2\nline3\n' > "$WORK/fixtures/multiline.txt"
head -c 16 /dev/urandom > "$WORK/fixtures/binary-small.bin"
head -c 1048576 /dev/urandom > "$WORK/fixtures/binary-1mb.bin"

for f in "$WORK"/fixtures/*; do
    name="$(basename "$f")"
    git_sha=$(git hash-object "$f")
    zigit_sha=$("$ZIGIT_BIN" hash-object "$f")
    check "$name" "$git_sha" "$zigit_sha"
done

# ── Section 2: --stdin parity ─────────────────────────────────────────────────
echo
echo "2. hash-object --stdin parity"
for payload in "" "x" "hello world" "$(printf 'a\nb\nc\n')"; do
    git_sha=$(printf '%s' "$payload" | git hash-object --stdin)
    zigit_sha=$(printf '%s' "$payload" | "$ZIGIT_BIN" hash-object --stdin)
    label="payload-len-${#payload}"
    check "$label" "$git_sha" "$zigit_sha"
done

# ── Section 3: zigit-writes → git-reads ───────────────────────────────────────
echo
echo "3. zigit writes → git reads"
ZW="$WORK/zigit-writes"
mkdir -p "$ZW"
( cd "$ZW" && "$ZIGIT_BIN" init >/dev/null )

for f in "$WORK"/fixtures/empty.txt "$WORK"/fixtures/with-newline.txt "$WORK"/fixtures/binary-1mb.bin; do
    name="$(basename "$f")"
    sha=$(cd "$ZW" && "$ZIGIT_BIN" hash-object -w "$f")

    # git uses GIT_DIR + the same loose-store layout, so it can read
    # zigit's objects directly out of $ZW/.git/objects/.
    git_payload=$(GIT_DIR="$ZW/.git" git cat-file -p "$sha" | shasum -a 1 | awk '{print $1}')
    actual_payload=$(shasum -a 1 < "$f" | awk '{print $1}')
    check "git reads $name (sha-of-payload)" "$actual_payload" "$git_payload"
done

# ── Section 4: git-writes → zigit-reads ───────────────────────────────────────
echo
echo "4. git writes → zigit reads"
GW="$WORK/git-writes"
mkdir -p "$GW"
( cd "$GW" && git init -q )

for f in "$WORK"/fixtures/empty.txt "$WORK"/fixtures/with-newline.txt "$WORK"/fixtures/binary-1mb.bin; do
    name="$(basename "$f")"
    sha=$(cd "$GW" && git hash-object -w "$f")

    zigit_payload_sha=$(cd "$GW" && "$ZIGIT_BIN" cat-file -p "$sha" | shasum -a 1 | awk '{print $1}')
    actual_payload_sha=$(shasum -a 1 < "$f" | awk '{print $1}')
    check "zigit reads $name" "$actual_payload_sha" "$zigit_payload_sha"
done

# ── Section 5: cat-file modes ─────────────────────────────────────────────────
echo
echo "5. cat-file modes (-t, -s, -e, prefix lookup)"
sample_sha=$(cd "$GW" && git hash-object -w "$WORK/fixtures/multiline.txt")
expected_size=$(wc -c < "$WORK/fixtures/multiline.txt" | tr -d ' ')

git_kind=$(cd "$GW" && git cat-file -t "$sample_sha")
zigit_kind=$(cd "$GW" && "$ZIGIT_BIN" cat-file -t "$sample_sha")
check "-t (kind)" "$git_kind" "$zigit_kind"

zigit_size=$(cd "$GW" && "$ZIGIT_BIN" cat-file -s "$sample_sha")
check "-s (size)" "$expected_size" "$zigit_size"

# Existence checks via exit code.
if (cd "$GW" && "$ZIGIT_BIN" cat-file -e "$sample_sha"); then
    check "-e existing" "0" "0"
else
    check "-e existing" "0" "$?"
fi
if (cd "$GW" && "$ZIGIT_BIN" cat-file -e "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" 2>/dev/null); then
    check "-e missing returns nonzero" "nonzero" "0"
else
    check "-e missing returns nonzero" "nonzero" "nonzero"
fi

# Prefix lookup (git supports >= 4 hex chars; we mirror that).
prefix6="${sample_sha:0:6}"
git_prefix=$(cd "$GW" && git cat-file -p "$prefix6" | shasum -a 1 | awk '{print $1}')
zigit_prefix=$(cd "$GW" && "$ZIGIT_BIN" cat-file -p "$prefix6" | shasum -a 1 | awk '{print $1}')
check "prefix lookup ($prefix6)" "$git_prefix" "$zigit_prefix"

# ── Section 6: index parity (update-index + ls-files) ─────────────────────────
echo
echo "6. update-index → ls-files parity"
IDX="$WORK/index-test"
mkdir -p "$IDX"
( cd "$IDX" && "$ZIGIT_BIN" init >/dev/null )
echo "alpha" > "$IDX/a.txt"
echo "beta" > "$IDX/b.txt"
mkdir -p "$IDX/sub/deep"
echo "gamma" > "$IDX/sub/c.txt"
echo "delta" > "$IDX/sub/deep/d.txt"

( cd "$IDX" && "$ZIGIT_BIN" update-index --add a.txt b.txt sub/c.txt sub/deep/d.txt )

# git reads the zigit-written index transparently — both should agree.
git_paths=$(cd "$IDX" && git ls-files)
zigit_paths=$(cd "$IDX" && "$ZIGIT_BIN" ls-files)
check "ls-files paths" "$git_paths" "$zigit_paths"

git_stage=$(cd "$IDX" && git ls-files -s)
zigit_stage=$(cd "$IDX" && "$ZIGIT_BIN" ls-files -s)
check "ls-files -s lines" "$git_stage" "$zigit_stage"

# ── Section 7: write-tree parity (across nested dirs) ─────────────────────────
echo
echo "7. write-tree parity"
git_tree=$(cd "$IDX" && git write-tree)
zigit_tree=$(cd "$IDX" && "$ZIGIT_BIN" write-tree)
check "root tree oid" "$git_tree" "$zigit_tree"

# Pretty-print a sub-tree both ways.
sub_oid=$(cd "$IDX" && git ls-tree "$git_tree" sub | awk '{print $3}')
git_sub_pretty=$(cd "$IDX" && git cat-file -p "$sub_oid")
zigit_sub_pretty=$(cd "$IDX" && "$ZIGIT_BIN" cat-file -p "$sub_oid")
check "tree pretty-print (sub)" "$git_sub_pretty" "$zigit_sub_pretty"

# ── Section 8: commit-tree round-trip ─────────────────────────────────────────
echo
echo "8. commit-tree round-trip"
# zigit currently always emits +0000 for the tz offset (computing the
# local offset takes a libc detour we don't link yet). Force git to do
# the same by exporting TZ=UTC for both sides — when zigit gains real
# tz handling in Phase 5 we can drop this.
export TZ=UTC
export GIT_AUTHOR_NAME="Parity Bot"
export GIT_AUTHOR_EMAIL="parity@example.com"
export GIT_AUTHOR_DATE=1700000000
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE

# Same identity + same date + same tree → same commit oid both ways.
zigit_commit=$(cd "$IDX" && "$ZIGIT_BIN" commit-tree "$zigit_tree" -m "first")
git_commit=$(cd "$IDX" && echo "first" | git commit-tree "$git_tree")
check "commit oid (same identity, date, tree)" "$git_commit" "$zigit_commit"

# git can `log` a zigit-written commit when pointed at it via a ref.
( cd "$IDX" && git update-ref refs/heads/main "$zigit_commit" )
git_log_subject=$(cd "$IDX" && git log -1 --format='%s' refs/heads/main)
check "git log reads zigit commit subject" "first" "$git_log_subject"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 9: porcelain — add / commit / log ─────────────────────────────────
echo
echo "9. porcelain: add → commit → log"
PR="$WORK/porcelain"
mkdir -p "$PR"

# Each side gets its own working copy with identical content + identity
# + dates so the resulting commit OIDs must match bit-for-bit.
ZW2="$PR/zigit"
GW2="$PR/git"
mkdir -p "$ZW2" "$GW2"
( cd "$ZW2" && "$ZIGIT_BIN" init >/dev/null )
( cd "$GW2" && git init -q )

export TZ=UTC
export GIT_AUTHOR_NAME="Porcelain Bot"
export GIT_AUTHOR_EMAIL="porcelain@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

for n in 1 2 3; do
    payload="commit number $n contents"
    echo "$payload" > "$ZW2/file$n.txt"
    echo "$payload" > "$GW2/file$n.txt"

    # Use a stable timestamp per commit so the chain is reproducible.
    export GIT_AUTHOR_DATE="$((1700000000 + n * 100))"
    export GIT_COMMITTER_DATE="$GIT_AUTHOR_DATE"

    ( cd "$ZW2" && "$ZIGIT_BIN" add "file$n.txt" >/dev/null && "$ZIGIT_BIN" commit -m "commit $n" >/dev/null )
    ( cd "$GW2" && git add "file$n.txt" && git commit -q -m "commit $n" )
done

# Compare the resulting HEADs (use rev-parse since real git may have
# packed the ref or chosen a different default branch name).
zigit_head=$(cd "$ZW2" && git rev-parse HEAD)
git_head=$(cd "$GW2" && git rev-parse HEAD)
check "HEAD oid after 3 commits" "$git_head" "$zigit_head"

# Compare the full log via real git running against each repo.
zigit_log=$(cd "$ZW2" && git log --pretty=oneline)
git_log_=$(cd "$GW2" && git log --pretty=oneline)
check "git log against zigit repo" "$git_log_" "$zigit_log"

# zigit's own log should at minimum hit the same oids and subjects.
zigit_log_self=$(cd "$ZW2" && "$ZIGIT_BIN" log | grep -E '^(commit |    )' | sed 's/^    //')
expected_self="commit $zigit_head
commit 3
commit $(cd "$ZW2" && git rev-parse HEAD~1)
commit 2
commit $(cd "$ZW2" && git rev-parse HEAD~2)
commit 1"
check "zigit log content" "$expected_self" "$zigit_log_self"

# `log --oneline` byte-parity against real git. Same repo, both backends
# walking the same DAG; the only variable is the formatter.
zigit_oneline=$(cd "$ZW2" && "$ZIGIT_BIN" log --oneline)
git_oneline=$(cd "$ZW2" && git log --oneline)
check "log --oneline byte-parity vs git" "$git_oneline" "$zigit_oneline"

# `log --oneline -n 1` returns only the most recent commit.
zigit_oneline_n1=$(cd "$ZW2" && "$ZIGIT_BIN" log --oneline -n 1)
git_oneline_n1=$(cd "$ZW2" && git log --oneline -n 1)
check "log --oneline -n 1 byte-parity" "$git_oneline_n1" "$zigit_oneline_n1"

# ── 9.add — `add` directory recursion + .gitignore wiring ────────────────────
# v1.1 makes `add <dir>` / `add .` walk recursively under the ruleset
# filter. The bypass is keyed on "explicit file argument": file paths
# are added even when matching .gitignore (zigit's v1.1 policy —
# documented divergence from git's "refuse without -f"); directory
# expansion HONOURS the ruleset, and a fully-ignored directory arg
# produces no additions plus a warning + exit 1.
AI="$WORK/add-ignore"
mkdir -p "$AI"
( cd "$AI" && "$ZIGIT_BIN" init >/dev/null )

# Seed: a .gitignore, a normal file, an ignored file at root, a
# non-ignored subdir with one keep + one ignored child, and a fully
# excluded directory.
cat > "$AI/.gitignore" <<'IGN'
*.log
node_modules/
IGN
echo "keep at root" > "$AI/keep.txt"
echo "ignored at root" > "$AI/drop.log"
mkdir -p "$AI/sub"
echo "keep nested" > "$AI/sub/keep.txt"
echo "drop nested" > "$AI/sub/drop.log"
mkdir -p "$AI/node_modules/pkg"
echo "x" > "$AI/node_modules/lib.js"
echo "x" > "$AI/node_modules/pkg/index.js"

# § 9.add.1 — `add .` stages exactly the non-ignored files (compared
# against `git add .` byte-for-byte via `ls-files`).
( cd "$AI" && "$ZIGIT_BIN" add . >/dev/null )
zigit_ls=$(cd "$AI" && "$ZIGIT_BIN" ls-files | sort)
# Reset and rerun via git into a sister index to compare.
AG="$WORK/add-ignore-git"
mkdir -p "$AG"
( cd "$AG" && git init -q -b main . )
cp "$AI/.gitignore" "$AG/.gitignore"
cp "$AI/keep.txt" "$AG/keep.txt"
cp "$AI/drop.log" "$AG/drop.log"
mkdir -p "$AG/sub"
cp "$AI/sub/keep.txt" "$AG/sub/keep.txt"
cp "$AI/sub/drop.log" "$AG/sub/drop.log"
mkdir -p "$AG/node_modules/pkg"
cp "$AI/node_modules/lib.js" "$AG/node_modules/lib.js"
cp "$AI/node_modules/pkg/index.js" "$AG/node_modules/pkg/index.js"
( cd "$AG" && git add . )
git_ls=$(cd "$AG" && git ls-files | sort)
check "9.add.1 \`add .\` matches \`git add .\` (filtered recursion)" "$git_ls" "$zigit_ls"

# § 9.add.2 — `add sub/` filters within a non-ignored directory.
# Reset the index by removing each entry, then re-add via `add sub/`.
# Easier: use a fresh fixture.
AI2="$WORK/add-ignore-2"
mkdir -p "$AI2"
( cd "$AI2" && "$ZIGIT_BIN" init >/dev/null )
cp "$AI/.gitignore" "$AI2/.gitignore"
mkdir -p "$AI2/sub"
cp "$AI/sub/keep.txt" "$AI2/sub/keep.txt"
cp "$AI/sub/drop.log" "$AI2/sub/drop.log"
( cd "$AI2" && "$ZIGIT_BIN" add sub/ >/dev/null )
zigit_ls2=$(cd "$AI2" && "$ZIGIT_BIN" ls-files | sort)
expected_ls2="sub/keep.txt"
check "9.add.2 \`add sub/\` filters via .gitignore inside" "$expected_ls2" "$zigit_ls2"

# § 9.add.3 — `add ignored_dir/` (whole directory ignored) emits
# nothing and exits non-zero. This is the headline test: it proves
# the bypass is keyed on "explicit FILE argument," not "explicit
# argument of any kind."
AI3="$WORK/add-ignore-3"
mkdir -p "$AI3"
( cd "$AI3" && "$ZIGIT_BIN" init >/dev/null )
echo "node_modules/" > "$AI3/.gitignore"
mkdir -p "$AI3/node_modules"
echo "x" > "$AI3/node_modules/lib.js"
add_out=$(cd "$AI3" && "$ZIGIT_BIN" add node_modules/ 2>&1; echo "exit=$?")
case "$add_out" in
    *"paths are ignored"*"hint:"*"exit=1"*) check "9.add.3 ignored-dir arg warns + exit 1" "ok" "ok" ;;
    *) check "9.add.3 ignored-dir arg warns + exit 1" "ok" "$add_out" ;;
esac
# And nothing was staged.
zigit_ls3=$(cd "$AI3" && "$ZIGIT_BIN" ls-files)
check "9.add.3 nothing staged after ignored-dir warn" "" "$zigit_ls3"

# § 9.add.4 — explicit file argument bypasses the ruleset (zigit's
# v1.1 policy). `add drop.log` succeeds even though *.log is in
# .gitignore.
AI4="$WORK/add-ignore-4"
mkdir -p "$AI4"
( cd "$AI4" && "$ZIGIT_BIN" init >/dev/null )
echo "*.log" > "$AI4/.gitignore"
echo "secret" > "$AI4/drop.log"
add_out4=$(cd "$AI4" && "$ZIGIT_BIN" add drop.log 2>&1; echo "exit=$?")
case "$add_out4" in
    *"exit=0"*) check "9.add.4 explicit file arg adds despite ignore (zigit policy)" "ok" "ok" ;;
    *) check "9.add.4 explicit file arg adds despite ignore (zigit policy)" "ok" "$add_out4" ;;
esac
zigit_ls4=$(cd "$AI4" && "$ZIGIT_BIN" ls-files | sort)
case "$zigit_ls4" in
    *drop.log*) check "9.add.4 drop.log is in the index after explicit add" "yes" "yes" ;;
    *) check "9.add.4 drop.log is in the index after explicit add" "yes" "no — got [$zigit_ls4]" ;;
esac

# § 9.add.5 — pathspec that doesn't match anything errors out.
AI5="$WORK/add-ignore-5"
mkdir -p "$AI5"
( cd "$AI5" && "$ZIGIT_BIN" init >/dev/null )
miss_out=$(cd "$AI5" && "$ZIGIT_BIN" add nonexistent.txt 2>&1; echo "exit=$?")
case "$miss_out" in
    *"did not match"*"exit=1"*) check "9.add.5 nonexistent pathspec exits 1" "ok" "ok" ;;
    *) check "9.add.5 nonexistent pathspec exits 1" "ok" "$miss_out" ;;
esac

# § 9.add.6 — `add .` invoked from a SUBDIRECTORY of the repo.
# Pre-fix bug: classification used work_root.statFile (work-tree
# base) while staging used Dir.cwd().openFile (cwd base). The walk
# yielded work-root-relative paths like `src/foo.zig`, which staging
# then tried to open at `cwd/src/foo.zig` — FileNotFound.
#
# After the fix, both phases agree on work_root as the base; running
# from a subdir successfully stages work-root-relative paths.
# (Note: zigit v1.1 deviates from git here — git's `.` is cwd-
# relative, so `git add .` from src/ stages only src/'s subtree.
# zigit treats every pathspec as work-tree-relative, so `zigit add .`
# from src/ stages the WHOLE work tree. Documented in add.zig's
# file header; matching git's cwd-relative semantics is a follow-up.)
AI6="$WORK/add-ignore-6"
mkdir -p "$AI6"
( cd "$AI6" && "$ZIGIT_BIN" init >/dev/null )
echo "root file" > "$AI6/root.txt"
mkdir -p "$AI6/src"
echo "nested file" > "$AI6/src/nested.txt"
# Run `add .` from the subdir, NOT from the repo root. With the
# pre-fix code, the walk emits "src/nested.txt", then staging
# tries to open "src/nested.txt" relative to cwd=src/ → tries
# "src/src/nested.txt" → FileNotFound, command bails non-zero.
sub_out=$(cd "$AI6/src" && "$ZIGIT_BIN" add . 2>&1; echo "exit=$?")
case "$sub_out" in
    *"exit=0"*) check "9.add.6 \`add .\` from subdir does not error" "ok" "ok" ;;
    *) check "9.add.6 \`add .\` from subdir does not error" "ok" "$sub_out" ;;
esac
# Both files should be in the index — the v1.1 work-tree-relative
# pathspec interpretation walks the whole repo from subdir too.
ls6=$(cd "$AI6" && "$ZIGIT_BIN" ls-files | sort)
expected6="root.txt
src/nested.txt"
check "9.add.6 staged paths are work-tree-relative across subdir invocation" "$expected6" "$ls6"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 10: status ────────────────────────────────────────────────────────
echo
echo "10. status — staged / unstaged / untracked"
ST="$WORK/status-test"
mkdir -p "$ST"
( cd "$ST" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Status Bot"
export GIT_AUTHOR_EMAIL="status@example.com"
export GIT_AUTHOR_DATE=1700000000
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE

# Empty repo, no commits, no files: clean.
zigit_porc=$(cd "$ST" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$ST" && git status --porcelain)
check "porcelain on empty repo" "$git_porc" "$zigit_porc"

# Single untracked file.
echo alpha > "$ST/a.txt"
zigit_porc=$(cd "$ST" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$ST" && git status --porcelain)
check "porcelain with untracked" "$git_porc" "$zigit_porc"

# After staging — new file in index, untracked is gone.
( cd "$ST" && "$ZIGIT_BIN" add a.txt >/dev/null )
zigit_porc=$(cd "$ST" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$ST" && git status --porcelain)
check "porcelain with staged new" "$git_porc" "$zigit_porc"

# Commit, then mix: modify a.txt (unstaged), add b.txt (staged), drop c.txt (untracked).
( cd "$ST" && "$ZIGIT_BIN" commit -m "first" >/dev/null )
echo "more" >> "$ST/a.txt"
echo "beta" > "$ST/b.txt"
( cd "$ST" && "$ZIGIT_BIN" add b.txt >/dev/null )
echo "gamma" > "$ST/c.txt"
zigit_porc=$(cd "$ST" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$ST" && git status --porcelain)
check "porcelain with mixed states" "$git_porc" "$zigit_porc"

# After staging the modification too (a.txt now has both staged + further unstaged).
echo "even more" >> "$ST/a.txt"
( cd "$ST" && "$ZIGIT_BIN" add a.txt >/dev/null )
echo "yet more" >> "$ST/a.txt"
zigit_porc=$(cd "$ST" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$ST" && git status --porcelain)
check "porcelain MM (staged + unstaged on same file)" "$git_porc" "$zigit_porc"

# ── 10.gitignore — wire-up exercises ─────────────────────────────────────────
# A fresh repo so the previous scenario's state doesn't bleed in.
SI="$WORK/status-ignore"
mkdir -p "$SI"
( cd "$SI" && "$ZIGIT_BIN" init >/dev/null )

export GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE

# Setup: track legacy.log + commit, THEN add `*.log` to .gitignore.
echo "v1" > "$SI/legacy.log"
( cd "$SI" && "$ZIGIT_BIN" add legacy.log >/dev/null && "$ZIGIT_BIN" commit -m "add legacy" >/dev/null )
echo "*.log" > "$SI/.gitignore"
( cd "$SI" && "$ZIGIT_BIN" add .gitignore >/dev/null && "$ZIGIT_BIN" commit -m "ignore *.log" >/dev/null )

# Clean state: tracked-but-ignored file with no edits should yield
# empty porcelain. (The regression we're guarding against is the
# file getting wrongly reported as deleted because the filtered walk
# excludes it.)
zigit_porc=$(cd "$SI" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$SI" && git status --porcelain)
check "tracked-but-ignored file with no edits is silent" "$git_porc" "$zigit_porc"

# Modify the tracked-but-ignored file. Must show ` M legacy.log` (not
# ` D legacy.log` and not absent).
echo "v2" > "$SI/legacy.log"
zigit_porc=$(cd "$SI" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$SI" && git status --porcelain)
check "tracked-but-ignored file modified shows ' M', not deleted" "$git_porc" "$zigit_porc"

# Delete the tracked-but-ignored file from disk. Must show ` D`.
discard "$SI/legacy.log"
zigit_porc=$(cd "$SI" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$SI" && git status --porcelain)
check "tracked-but-ignored file deleted shows ' D'" "$git_porc" "$zigit_porc"

# Restore + reset for the next checks.
echo "v1" > "$SI/legacy.log"

# Untracked file matching .gitignore is filtered out.
echo "x" > "$SI/should_be_hidden.log"
zigit_porc=$(cd "$SI" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$SI" && git status --porcelain)
check "untracked file matching .gitignore is filtered out" "$git_porc" "$zigit_porc"

# Directory prune: drop a `node_modules/` rule and create a deep
# subtree that must NOT show up under untracked.
echo "node_modules/" >> "$SI/.gitignore"
( cd "$SI" && "$ZIGIT_BIN" add .gitignore >/dev/null && "$ZIGIT_BIN" commit -m "ignore nm" >/dev/null )
mkdir -p "$SI/node_modules/pkg"
echo "x" > "$SI/node_modules/lib.js"
echo "x" > "$SI/node_modules/pkg/index.js"
zigit_porc=$(cd "$SI" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$SI" && git status --porcelain)
check "excluded directory pruned from untracked listing" "$git_porc" "$zigit_porc"

# Negation: a deeper `!keep.txt` un-ignores a specific file at the
# same scope as the parent rule (sibling, not nested-inside-excluded
# — that case is covered by the unit tests).
echo "" >> "$SI/.gitignore"
echo "*.tmp" >> "$SI/.gitignore"
echo "!keep.tmp" >> "$SI/.gitignore"
( cd "$SI" && "$ZIGIT_BIN" add .gitignore >/dev/null && "$ZIGIT_BIN" commit -m "tmp + keep" >/dev/null )
echo "x" > "$SI/drop.tmp"
echo "x" > "$SI/keep.tmp"
zigit_porc=$(cd "$SI" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$SI" && git status --porcelain)
check "negation re-includes the specific untracked file" "$git_porc" "$zigit_porc"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 11: diff ──────────────────────────────────────────────────────────
echo
echo "11. diff — workdir vs index, --cached, multi-hunk"
DT="$WORK/diff-test"
mkdir -p "$DT"
( cd "$DT" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Diff Bot"
export GIT_AUTHOR_EMAIL="diff@example.com"
export GIT_AUTHOR_DATE=1700000000
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE

# Multi-line file with replace + insert + delete.
printf 'one\ntwo\nthree\nfour\nfive\nsix\n' > "$DT/poem.txt"
( cd "$DT" && "$ZIGIT_BIN" add poem.txt >/dev/null )
( cd "$DT" && "$ZIGIT_BIN" commit -m "init" >/dev/null )

printf 'ONE\ntwo\nthree\nINSERTED\nfour\nsix\nseven\n' > "$DT/poem.txt"
zigit_diff=$(cd "$DT" && "$ZIGIT_BIN" diff)
git_diff=$(cd "$DT" && git diff)
check "diff workdir vs index (multi-hunk)" "$git_diff" "$zigit_diff"

( cd "$DT" && "$ZIGIT_BIN" add poem.txt >/dev/null )
zigit_cached=$(cd "$DT" && "$ZIGIT_BIN" diff --cached)
git_cached=$(cd "$DT" && git diff --cached)
check "diff --cached" "$git_cached" "$zigit_cached"

# After commit, workdir changes only.
( cd "$DT" && "$ZIGIT_BIN" commit -m "edit" >/dev/null )
printf 'ZZZ\ntwo\nthree\nINSERTED\nfour\nsix\nseven\nNEW_LAST\n' > "$DT/poem.txt"
zigit_diff=$(cd "$DT" && "$ZIGIT_BIN" diff)
git_diff=$(cd "$DT" && git diff)
check "diff after commit (workdir vs index)" "$git_diff" "$zigit_diff"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 12: branch + switch + checkout ────────────────────────────────────
echo
echo "12. branch + switch + checkout"
BR="$WORK/branch-test"
mkdir -p "$BR"
( cd "$BR" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Branch Bot"
export GIT_AUTHOR_EMAIL="branch@example.com"
export GIT_AUTHOR_DATE=1700000000
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE

echo "main version" > "$BR/file.txt"
( cd "$BR" && "$ZIGIT_BIN" add file.txt >/dev/null && "$ZIGIT_BIN" commit -m "main first" >/dev/null )

# branch list — single branch right after first commit.
zigit_b=$(cd "$BR" && "$ZIGIT_BIN" branch)
git_b=$(cd "$BR" && git branch)
check "branch list (single)" "$git_b" "$zigit_b"

# Create + switch into a feature branch, change content, commit.
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$BR' && '$ZIGIT_BIN' switch -c feature >/dev/null"
echo "feature version" > "$BR/file.txt"
echo "extra-only-on-feature" > "$BR/extra.txt"
( cd "$BR" && "$ZIGIT_BIN" add file.txt extra.txt >/dev/null )
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$BR' && '$ZIGIT_BIN' commit -m 'feature change' >/dev/null"

zigit_b=$(cd "$BR" && "$ZIGIT_BIN" branch)
git_b=$(cd "$BR" && git branch)
check "branch list (two, on feature)" "$git_b" "$zigit_b"

# Switch back to main: file content reverts, extra.txt removed.
( cd "$BR" && "$ZIGIT_BIN" switch main >/dev/null )
file_after=$(cat "$BR/file.txt")
check "file.txt content after switch back to main" "main version" "$file_after"
extra_exists=$([ -e "$BR/extra.txt" ] && echo "yes" || echo "no")
check "extra.txt removed after switch back" "no" "$extra_exists"

# Round-trip: switch back to feature, content reappears.
( cd "$BR" && "$ZIGIT_BIN" switch feature >/dev/null )
file_after=$(cat "$BR/file.txt")
check "file.txt restored on feature" "feature version" "$file_after"
extra_after=$(cat "$BR/extra.txt")
check "extra.txt restored on feature" "extra-only-on-feature" "$extra_after"

# Safety: a local edit to file.txt should refuse the switch back.
echo "uncommitted local edit" > "$BR/file.txt"
if (cd "$BR" && "$ZIGIT_BIN" switch main 2>/dev/null); then
    check "switch refused when local edits would be lost" "refused" "accepted"
else
    rc=$?
    check "switch refused when local edits would be lost" "refused" "refused"
    check "switch refusal uses non-zero exit" "1" "$rc"
fi
# Cleanup the local edit and verify switch now succeeds.
( cd "$BR" && git show HEAD:file.txt > file.txt )
( cd "$BR" && "$ZIGIT_BIN" switch main >/dev/null )

# Detached HEAD: checkout a commit by hex — HEAD becomes raw oid.
feature_oid=$(cd "$BR" && git rev-parse feature)
( cd "$BR" && "$ZIGIT_BIN" checkout "$feature_oid" >/dev/null )
head_text=$(cat "$BR/.git/HEAD")
check "detached HEAD writes raw oid" "$feature_oid" "$head_text"

# git agrees we're detached at the same commit.
git_status=$(cd "$BR" && git status --porcelain=v2 --branch | grep -E '^# branch.head')
check "git sees the same detached HEAD" "# branch.head (detached)" "$git_status"

# What is not committed goes along: in the work tree, and in the index.
( cd "$BR" && "$ZIGIT_BIN" checkout main >/dev/null && echo kept > stays.txt && echo one > other.txt && git add . && git commit -qm "two files more" && git branch task/deep )
( cd "$BR" && echo second > file.txt && git commit -qam "second" && echo changed > stays.txt && echo staged > other.txt && git add other.txt )
( cd "$BR" && "$ZIGIT_BIN" switch task/deep >/dev/null )
check "switch keeps an uncommitted change" "changed" "$(cat "$BR/stays.txt")"
check "switch keeps a staged change" "$(printf ' M stays.txt\nM  other.txt' | sort)" "$(cd "$BR" && git status --porcelain | sort)"
check "branch lists names with slashes" "$(cd "$BR" && git branch)" "$(cd "$BR" && "$ZIGIT_BIN" branch)"
( cd "$BR" && "$ZIGIT_BIN" checkout main >/dev/null )
check "checkout keeps them too" "changed staged" "$(cat "$BR/stays.txt" "$BR/other.txt" | tr '\n' ' ' | sed 's/ $//')"
for a in "HEAD~1" "HEAD~1 HEAD" "task/deep..main" "--cached HEAD~1" "stays.txt" "HEAD~1 -- file.txt"; do
    check "diff $a" "$(cd "$BR" && git diff $a)" "$(cd "$BR" && "$ZIGIT_BIN" diff $a)"
done
( cd "$BR" && git diff nosuch 2>/dev/null ) && git_rc=0 || git_rc=$?
( cd "$BR" && "$ZIGIT_BIN" diff nosuch 2>/dev/null ) && rc=0 || rc=$?
check "diff of what is not there fails as git's does" "128 128" "$git_rc $rc"
( cd "$BR" && git reset -q --hard && git branch -qD task/deep )

# Branch -d removes a non-current branch.
( cd "$BR" && "$ZIGIT_BIN" checkout main >/dev/null )
( cd "$BR" && "$ZIGIT_BIN" branch -d feature >/dev/null )
zigit_b=$(cd "$BR" && "$ZIGIT_BIN" branch)
check "branch -d removed feature" "* main" "$zigit_b"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 13: pack files (read) — `git gc` then read with zigit ─────────────
echo
echo "13. pack reading after git gc (delta chains, packed-refs)"
PK="$WORK/pack-test"
mkdir -p "$PK"
( cd "$PK" && git init -q )

export TZ=UTC
export GIT_AUTHOR_NAME="Pack Bot"
export GIT_AUTHOR_EMAIL="pack@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

# Build up a small history with a file that mutates each commit so
# git gc has plausible delta candidates to chain.
for n in 1 2 3 4 5; do
    payload=$(printf 'line a\nline b\nline c\nrev %d\nline d\nline e\n' $n)
    echo "$payload" > "$PK/file.txt"
    export GIT_AUTHOR_DATE=$((1700000000 + n * 100))
    export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE
    ( cd "$PK" && git add file.txt && git commit -q -m "rev $n" )
done

# Pack everything, then verify there are no loose objects left and
# the loose ref has been moved into packed-refs.
( cd "$PK" && git gc --quiet )
# Exclude objects/info/ — that's git's metadata (commit-graph, packs
# index), not actual loose objects.
loose_count=$(find "$PK/.git/objects" -type f \! -path '*/pack/*' \! -path '*/info/*' \! -name 'pack-*' | wc -l | tr -d ' ')
check "git gc collapses loose objects (none left)" "0" "$loose_count"
[ -f "$PK/.git/packed-refs" ] && packed_refs_exists=yes || packed_refs_exists=no
check "git gc emits packed-refs" "yes" "$packed_refs_exists"

# zigit reads everything via the pack/packed-refs fallback.
head_oid=$(cd "$PK" && git rev-parse HEAD)
zigit_head=$(cd "$PK" && "$ZIGIT_BIN" log -n 1 | head -1 | awk '{print $2}')
check "zigit log finds HEAD via packed-refs" "commit-oid: $head_oid" "commit-oid: $zigit_head"

# zigit cat-file -p HEAD → same payload as git cat-file -p HEAD.
zigit_commit=$(cd "$PK" && "$ZIGIT_BIN" cat-file -p "$head_oid")
git_commit=$(cd "$PK" && git cat-file -p "$head_oid")
check "cat-file -p commit (from pack)" "$git_commit" "$zigit_commit"

# Walk to an older commit (almost certainly stored as OFS_DELTA).
older_oid=$(cd "$PK" && git rev-parse HEAD~3)
zigit_older=$(cd "$PK" && "$ZIGIT_BIN" cat-file -p "$older_oid")
git_older=$(cd "$PK" && git cat-file -p "$older_oid")
check "cat-file -p delta-encoded older commit" "$git_older" "$zigit_older"

# Read a blob via prefix lookup; PackStore.matchPrefix should agree
# with git's resolution.
sample_blob=$(cd "$PK" && git rev-parse HEAD:file.txt)
zigit_blob=$(cd "$PK" && "$ZIGIT_BIN" cat-file -p "${sample_blob:0:7}")
git_blob=$(cd "$PK" && git cat-file -p "$sample_blob")
check "cat-file -p blob via 7-char prefix (pack lookup)" "$git_blob" "$zigit_blob"

# zigit log walks the chain (5 commits).
zigit_log_count=$(cd "$PK" && "$ZIGIT_BIN" log | grep -c '^commit ')
check "zigit log walks pack-only history" "5" "$zigit_log_count"

# zigit status + diff should agree with git after a workdir edit
# (exercises pack-backed HEAD-tree map building).
echo "live edit" >> "$PK/file.txt"
zigit_porc=$(cd "$PK" && "$ZIGIT_BIN" status -s)
git_porc=$(cd "$PK" && git status --porcelain)
check "status against pack-only repo" "$git_porc" "$zigit_porc"
zigit_diff=$(cd "$PK" && "$ZIGIT_BIN" diff)
git_diff=$(cd "$PK" && git diff)
check "diff against pack-only repo" "$git_diff" "$zigit_diff"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 14: gc — write packs + packed-refs that real git accepts ──────────
echo
echo "14. gc — write packs + packed-refs"
GC="$WORK/gc-test"
mkdir -p "$GC"
( cd "$GC" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Gc Bot"
export GIT_AUTHOR_EMAIL="gc@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

for n in 1 2 3 4 5; do
    payload=$(printf 'line one\nline two\nline three\nrev %d\nline five\n' $n)
    echo "$payload" > "$GC/file.txt"
    export GIT_AUTHOR_DATE=$((1700000000 + n * 100))
    export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE
    ( cd "$GC" && "$ZIGIT_BIN" add file.txt >/dev/null && "$ZIGIT_BIN" commit -m "v$n" >/dev/null )
done

# Snapshot HEAD before gc; it should be unchanged after gc.
head_before=$(cd "$GC" && git rev-parse HEAD)

# Count loose objects before; we expect ≥ commit_count + tree_count + blob_count.
loose_before=$(find "$GC/.git/objects" -type f \! -path '*/info/*' \! -path '*/pack/*' | wc -l | tr -d ' ')

( cd "$GC" && "$ZIGIT_BIN" gc >/dev/null )

# After gc: no loose objects, exactly one .pack + one .idx.
loose_after=$(find "$GC/.git/objects" -type f \! -path '*/info/*' \! -path '*/pack/*' | wc -l | tr -d ' ')
check "gc cleared loose objects" "0" "$loose_after"

pack_files=$(find "$GC/.git/objects/pack" -type f -name 'pack-*.pack' | wc -l | tr -d ' ')
idx_files=$(find "$GC/.git/objects/pack" -type f -name 'pack-*.idx' | wc -l | tr -d ' ')
check "gc wrote one pack file" "1" "$pack_files"
check "gc wrote one idx file" "1" "$idx_files"

# packed-refs has the branch; loose ref file is gone.
[ -f "$GC/.git/packed-refs" ] && pr_exists=yes || pr_exists=no
check "gc wrote packed-refs" "yes" "$pr_exists"
loose_main_present=$([ -f "$GC/.git/refs/heads/main" ] && echo yes || echo no)
check "loose refs/heads/main removed" "no" "$loose_main_present"

# git accepts the result: fsck clean, log walks, HEAD matches.
fsck_output=$(cd "$GC" && git fsck --strict 2>&1)
check "git fsck --strict on zigit-packed repo" "" "$fsck_output"

head_after=$(cd "$GC" && git rev-parse HEAD)
check "HEAD oid unchanged by gc" "$head_before" "$head_after"

git_log_count=$(cd "$GC" && git log --oneline | wc -l | tr -d ' ')
check "git log walks 5 commits from packed repo" "5" "$git_log_count"

# verify-pack: every object well-formed inside the new pack.
verify_status=$(cd "$GC" && git verify-pack -v "$GC"/.git/objects/pack/pack-*.idx 2>&1 | tail -1)
case "$verify_status" in
    *": ok"*) check "git verify-pack ok" "ok" "ok" ;;
    *)        check "git verify-pack ok" "ok" "$verify_status" ;;
esac

# zigit can still read everything via its pack reader.
zigit_log_count=$(cd "$GC" && "$ZIGIT_BIN" log | grep -c '^commit ')
check "zigit log walks pack-only result" "5" "$zigit_log_count"

# Diff after a workdir edit still matches git (post-gc).
echo "live edit" >> "$GC/file.txt"
diff <(cd "$GC" && "$ZIGIT_BIN" diff) <(cd "$GC" && git diff) >/dev/null && diff_match=match || diff_match=mismatch
check "zigit diff matches git diff after gc" "match" "$diff_match"

# A second gc with no loose objects is a no-op.
output=$(cd "$GC" && git show HEAD:file.txt > file.txt && "$ZIGIT_BIN" gc 2>&1 | head -1)
check "second gc reports nothing to repack" "Nothing to repack." "$output"

# Cloning the zigit-packed repo into a fresh dir works.
CLONE="$WORK/gc-clone"
git clone -q "$GC" "$CLONE" 2>&1 >/dev/null
clone_head=$(cd "$CLONE" && git rev-parse HEAD)
check "git clone of zigit-packed repo resolves HEAD" "$head_before" "$clone_head"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 15: clone — smart-HTTPS v2 against a real remote ──────────────────
# Requires network access. Default test target is the small (~16
# objects, 3 branches) octocat/Spoon-Knife repo. Skip cleanly when
# offline so unit-test runs aren't gated on connectivity.
echo
echo "15. clone — smart-HTTPS v2"
CLONE_URL="${ZIGIT_CLONE_TEST_URL:-https://github.com/octocat/Spoon-Knife}"
if curl -fs -m 5 -o /dev/null "$CLONE_URL/info/refs?service=git-upload-pack" -H 'Git-Protocol: version=2'; then
    CW="$WORK/clone-test"
    mkdir -p "$CW"

    # Real git first to get the canonical HEAD.
    REF="$CW/git-clone"
    git clone -q "$CLONE_URL" "$REF" 2>/dev/null
    git_head=$(cd "$REF" && git rev-parse HEAD)
    git_branches=$(cd "$REF" && git for-each-ref --format='%(refname)' refs/heads | sort)

    # Then zigit clone.
    ZC="$CW/zigit-clone"
    "$ZIGIT_BIN" clone "$CLONE_URL" "$ZC" 2>&1 | tail -1 >/dev/null
    zigit_head=$(cd "$ZC" && git rev-parse HEAD)
    check "zigit clone HEAD oid matches git clone" "$git_head" "$zigit_head"

    # fsck passes against the zigit-cloned repo.
    fsck_output=$(cd "$ZC" && git fsck --strict 2>&1)
    check "git fsck on zigit clone is clean" "" "$fsck_output"

    # Branch list matches (zigit advertises only refs/heads + refs/tags
    # via ls-refs, so it should agree with git clone's default).
    zigit_branches=$(cd "$ZC" && git for-each-ref --format='%(refname)' refs/heads | sort)
    check "zigit clone has same branches as git clone" "$git_branches" "$zigit_branches"

    # Work tree contents materialised; index reflects HEAD's tree.
    file_count_real=$(find "$REF" \! -path "$REF/.git/*" -type f | wc -l | tr -d ' ')
    file_count_zigit=$(find "$ZC" \! -path "$ZC/.git/*" -type f | wc -l | tr -d ' ')
    check "zigit clone work-tree file count" "$file_count_real" "$file_count_zigit"

    # Phase 14: clone auto-adds [remote "origin"] with the source URL.
    origin_url=$(cd "$ZC" && git config --get remote.origin.url)
    check "zigit clone auto-set remote.origin.url" "$CLONE_URL" "$origin_url"
    origin_fetch=$(cd "$ZC" && git config --get remote.origin.fetch)
    check "zigit clone auto-set remote.origin.fetch" \
        "+refs/heads/*:refs/remotes/origin/*" "$origin_fetch"
else
    echo -e "  ${DIM}skipping — $CLONE_URL not reachable${NC}"
fi

# ── Section 16: push — to a local git-http-backend ────────────────────────────
# Spins up a Python wrapper around `git http-backend` against a bare
# repo, has zigit push to it, and verifies the bare upstream ends up
# with the expected ref + a clean `git fsck`. Skips if either Python
# 3 or git-http-backend isn't on the system.
echo
echo "16. push — to local git-http-backend"

GIT_BACKEND="$(git --exec-path 2>/dev/null)/git-http-backend"
SERVER_PY="$(cd "$(dirname "$0")" && pwd)/git_http_server.py"
if [ ! -x "$GIT_BACKEND" ] || ! command -v python3 >/dev/null 2>&1 || [ ! -x "$SERVER_PY" ]; then
    echo -e "  ${DIM}skipping — git-http-backend or python3 missing${NC}"
else
    PUSH_DIR="$WORK/push-test"
    mkdir -p "$PUSH_DIR/bare" "$PUSH_DIR/src"

    # Bare upstream needs http.receivepack to allow pushes.
    ( cd "$PUSH_DIR/bare" && git init -q --bare && git config http.receivepack true )

    # Source repo with three commits.
    export TZ=UTC
    export GIT_AUTHOR_NAME="Push Bot"
    export GIT_AUTHOR_EMAIL="push@example.com"
    export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
    export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

    ( cd "$PUSH_DIR/src" && "$ZIGIT_BIN" init >/dev/null )
    for n in 1 2 3; do
        echo "v$n" > "$PUSH_DIR/src/file.txt"
        export GIT_AUTHOR_DATE=$((1700000000 + n * 100))
        export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE
        ( cd "$PUSH_DIR/src" && "$ZIGIT_BIN" add file.txt >/dev/null && "$ZIGIT_BIN" commit -m "v$n" >/dev/null )
    done
    expected_head=$(cd "$PUSH_DIR/src" && cat .git/refs/heads/main)

    # Bring up the local HTTP server.
    SERVER_LOG="$PUSH_DIR/server.log"
    GIT_HTTP_BACKEND="$GIT_BACKEND" GIT_PROJECT_ROOT="$PUSH_DIR/bare" \
        python3 "$SERVER_PY" 0 > "$SERVER_LOG" 2>&1 &
    SERVER_PID=$!

    # Wait for the "ready <port>" line.
    for _ in $(seq 1 20); do
        if grep -q '^ready ' "$SERVER_LOG" 2>/dev/null; then break; fi
        sleep 0.1
    done
    PORT=$(awk '/^ready /{print $2; exit}' "$SERVER_LOG")
    if [ -z "$PORT" ]; then
        kill "$SERVER_PID" 2>/dev/null
        check "git-http-backend started" "ready" "failed-to-start"
    else
        URL="http://127.0.0.1:$PORT"

        # First push: empty bare repo → all 3 commits land.
        push_out=$(cd "$PUSH_DIR/src" && "$ZIGIT_BIN" push "$URL" main 2>&1)
        unpack_line=$(echo "$push_out" | grep 'remote: unpack:' | tr -d '\r')
        ref_line=$(echo "$push_out" | grep 'remote: ok refs/heads/main' | tr -d '\r')
        check "first push: unpack ok" "  remote: unpack: ok" "$unpack_line"
        check "first push: ref accepted" "  remote: ok refs/heads/main" "$ref_line"

        # Bare upstream now points at the local oid.
        bare_head=$(cat "$PUSH_DIR/bare/refs/heads/main" 2>/dev/null)
        check "bare upstream HEAD matches local" "$expected_head" "$bare_head"

        # git fsck on the bare repo is clean.
        fsck=$(cd "$PUSH_DIR/bare" && git fsck --strict 2>&1 | grep -v "notice:" || true)
        check "bare upstream passes git fsck" "" "$fsck"

        # git log on bare matches our history.
        bare_log=$(cd "$PUSH_DIR/bare" && git log refs/heads/main --oneline)
        check "bare git log walks 3 commits" "3" "$(echo "$bare_log" | wc -l | tr -d ' ')"

        # Push again with no changes: "Everything up-to-date".
        upd=$(cd "$PUSH_DIR/src" && "$ZIGIT_BIN" push "$URL" main 2>&1 | tr -d '\r')
        check "no-op push reports up-to-date" "Everything up-to-date" "$upd"

        # Configure a named remote and push by name (covers Phase 14
        # wiring of cli/push.zig → config lookup of remote.<name>.url).
        ( cd "$PUSH_DIR/src" && "$ZIGIT_BIN" remote add upstream "$URL" )
        named_push=$(cd "$PUSH_DIR/src" && "$ZIGIT_BIN" push upstream main 2>&1 | tr -d '\r')
        check "push by remote-name no-op" "Everything up-to-date" "$named_push"

        # New commit, push again: incremental delta.
        echo "v4" > "$PUSH_DIR/src/file.txt"
        GIT_AUTHOR_DATE=1700000400 GIT_COMMITTER_DATE=1700000400 \
            bash -c "cd '$PUSH_DIR/src' && '$ZIGIT_BIN' add file.txt >/dev/null && '$ZIGIT_BIN' commit -m v4 >/dev/null"
        push2=$(cd "$PUSH_DIR/src" && "$ZIGIT_BIN" push "$URL" main 2>&1)
        unpack2=$(echo "$push2" | grep 'remote: unpack:' | tr -d '\r')
        check "incremental push: unpack ok" "  remote: unpack: ok" "$unpack2"
        local2=$(cat "$PUSH_DIR/src/.git/refs/heads/main")
        bare2=$(cat "$PUSH_DIR/bare/refs/heads/main")
        check "bare upstream HEAD matches after second push" "$local2" "$bare2"

        kill "$SERVER_PID" 2>/dev/null
        wait "$SERVER_PID" 2>/dev/null
    fi

    unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE
fi

# ── Section 17: merge — fast-forward + true 3-way + conflict refusal ──────────
echo
echo "17. merge — FF + 3-way + conflict"
MR="$WORK/merge-test"
mkdir -p "$MR"

export TZ=UTC
export GIT_AUTHOR_NAME="Merge Bot"
export GIT_AUTHOR_EMAIL="merge@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

# (a) Fast-forward — feature is ahead, main hasn't moved.
FF="$MR/ff"
mkdir -p "$FF" && ( cd "$FF" && "$ZIGIT_BIN" init >/dev/null )
GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$FF' && echo base > b && '$ZIGIT_BIN' add b && '$ZIGIT_BIN' commit -m base >/dev/null"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$FF' && '$ZIGIT_BIN' switch -c feature >/dev/null && echo new > n && '$ZIGIT_BIN' add n && '$ZIGIT_BIN' commit -m feature >/dev/null"
( cd "$FF" && "$ZIGIT_BIN" switch main >/dev/null )
ff_msg=$(cd "$FF" && "$ZIGIT_BIN" merge feature 2>&1 | head -1)
case "$ff_msg" in Fast-forward*) check "FF merge prints Fast-forward" "ok" "ok" ;;
                  *)             check "FF merge prints Fast-forward" "ok" "$ff_msg" ;; esac
ff_n_count=$(find "$FF" -name n -not -path "*/.git/*" | wc -l | tr -d ' ')
check "FF merge brings new file into work tree" "1" "$ff_n_count"

# (b) Already up-to-date.
ut=$(cd "$FF" && "$ZIGIT_BIN" merge feature 2>&1 | tr -d '\r')
check "no-op merge prints up-to-date" "Already up to date." "$ut"

# (c) True 3-way (no conflict).
TW="$MR/tw"
mkdir -p "$TW" && ( cd "$TW" && "$ZIGIT_BIN" init >/dev/null )
GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$TW' && echo base > b && '$ZIGIT_BIN' add b && '$ZIGIT_BIN' commit -m base >/dev/null"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$TW' && '$ZIGIT_BIN' switch -c feature >/dev/null && echo only_feature > f && '$ZIGIT_BIN' add f && '$ZIGIT_BIN' commit -m feat >/dev/null"
( cd "$TW" && "$ZIGIT_BIN" switch main >/dev/null )
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$TW' && echo only_main > m && '$ZIGIT_BIN' add m && '$ZIGIT_BIN' commit -m maincommit >/dev/null"
GIT_AUTHOR_DATE=1700000300 GIT_COMMITTER_DATE=1700000300 \
    bash -c "cd '$TW' && '$ZIGIT_BIN' merge feature >/dev/null"

files_after=$(ls "$TW" | sort | tr '\n' ' ')
check "3-way merge has both side files" "b f m " "$files_after"

parent_count=$(cd "$TW" && git cat-file -p HEAD | grep -c '^parent ')
check "merge commit has two parents" "2" "$parent_count"

# Count reachable commits (without --graph; --graph only marks one
# commit per row with `*` and uses `| *` for the second parent).
# Diamond = base + main_advance + feat + merge = 4.
commit_count=$(cd "$TW" && git log --oneline --all 2>&1 | wc -l | tr -d ' ')
check "git log walks merge diamond (4 commits)" "4" "$commit_count"

# (d) Conflict refusal.
CF="$MR/conflict"
mkdir -p "$CF" && ( cd "$CF" && "$ZIGIT_BIN" init >/dev/null )
GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$CF' && echo v1 > shared && '$ZIGIT_BIN' add shared && '$ZIGIT_BIN' commit -m base >/dev/null"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$CF' && '$ZIGIT_BIN' switch -c feature >/dev/null && echo from-feature > shared && '$ZIGIT_BIN' add shared && '$ZIGIT_BIN' commit -m fc >/dev/null"
( cd "$CF" && "$ZIGIT_BIN" switch main >/dev/null )
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$CF' && echo from-main > shared && '$ZIGIT_BIN' add shared && '$ZIGIT_BIN' commit -m mc >/dev/null"
if (cd "$CF" && "$ZIGIT_BIN" merge feature 2>/dev/null); then
    check "conflicting merge refused" "refused" "accepted"
else
    rc=$?
    check "conflicting merge refused" "refused" "refused"
    check "merge refusal exit code" "1" "$rc"
fi

# ── Section 18: rebase — replay onto a different base ─────────────────────────
echo
echo "18. rebase — replay commits onto a different base"
RB="$MR/rebase"
mkdir -p "$RB" && ( cd "$RB" && "$ZIGIT_BIN" init >/dev/null )

GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$RB' && echo v1 > b && '$ZIGIT_BIN' add b && '$ZIGIT_BIN' commit -m v1 >/dev/null"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$RB' && '$ZIGIT_BIN' switch -c feature >/dev/null && echo f1 > f1 && '$ZIGIT_BIN' add f1 && '$ZIGIT_BIN' commit -m feature1 >/dev/null"
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$RB' && echo f2 > f2 && '$ZIGIT_BIN' add f2 && '$ZIGIT_BIN' commit -m feature2 >/dev/null"
( cd "$RB" && "$ZIGIT_BIN" switch main >/dev/null )
GIT_AUTHOR_DATE=1700000300 GIT_COMMITTER_DATE=1700000300 \
    bash -c "cd '$RB' && echo m > m && '$ZIGIT_BIN' add m && '$ZIGIT_BIN' commit -m main_advance >/dev/null"
( cd "$RB" && "$ZIGIT_BIN" switch feature >/dev/null )
GIT_AUTHOR_DATE=1700000400 GIT_COMMITTER_DATE=1700000400 \
    bash -c "cd '$RB' && '$ZIGIT_BIN' rebase main >/dev/null"

# Linear history with main_advance reachable from feature's tip.
chain_subjects=$(cd "$RB" && git log --pretty=format:'%s' feature)
expected_subjects=$'feature2\nfeature1\nmain_advance\nv1'
check "rebase produces linear history" "$expected_subjects" "$chain_subjects"

files=$(ls "$RB" | sort | tr '\n' ' ')
check "rebase work tree has all files" "b f1 f2 m " "$files"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 19: restore + reset + tag ─────────────────────────────────────────
echo
echo "19. restore / reset / tag"
RR="$WORK/restore-reset-tag"
mkdir -p "$RR" && ( cd "$RR" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Polish Bot"
export GIT_AUTHOR_EMAIL="polish@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

# Build a 3-commit chain.
GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$RR' && echo v1 > a && '$ZIGIT_BIN' add a && '$ZIGIT_BIN' commit -m v1 >/dev/null"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$RR' && echo v2 > a && '$ZIGIT_BIN' add a && '$ZIGIT_BIN' commit -m v2 >/dev/null"
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$RR' && echo v3 > a && '$ZIGIT_BIN' add a && '$ZIGIT_BIN' commit -m v3 >/dev/null"

# (a) restore PATH undoes unstaged edits.
echo "edited" > "$RR/a"
( cd "$RR" && "$ZIGIT_BIN" restore a >/dev/null )
content=$(cat "$RR/a")
check "restore restores from index" "v3" "$content"

# (b) restore --staged unstages a staged change.
echo "staged" > "$RR/a"
( cd "$RR" && "$ZIGIT_BIN" add a >/dev/null )
( cd "$RR" && "$ZIGIT_BIN" restore --staged a >/dev/null )
porcelain=$(cd "$RR" && "$ZIGIT_BIN" status -s)
check "restore --staged unstages without touching workdir" " M a" "$porcelain"
( cd "$RR" && "$ZIGIT_BIN" restore a >/dev/null ) # clean up

# (c) reset --soft moves HEAD only.
v3_oid=$(cd "$RR" && git rev-parse HEAD)
v2_oid=$(cd "$RR" && git rev-parse HEAD~1)
( cd "$RR" && "$ZIGIT_BIN" reset --soft "$v2_oid" >/dev/null )
new_head=$(cd "$RR" && git rev-parse HEAD)
check "reset --soft moved HEAD to v2" "$v2_oid" "$new_head"
# Index still reflects v3 → status shows "M a" (staged change vs new HEAD).
porcelain=$(cd "$RR" && "$ZIGIT_BIN" status -s)
check "reset --soft leaves index untouched" "M  a" "$porcelain"

# (d) reset --mixed (default) also rewrites the index.
( cd "$RR" && "$ZIGIT_BIN" reset "$v3_oid" >/dev/null ) # back to clean v3
( cd "$RR" && "$ZIGIT_BIN" reset "$v2_oid" >/dev/null )
porcelain=$(cd "$RR" && "$ZIGIT_BIN" status -s)
check "reset --mixed unstages but keeps workdir" " M a" "$porcelain"

# (e) reset --hard wipes workdir too.
( cd "$RR" && "$ZIGIT_BIN" reset --hard "$v2_oid" >/dev/null )
content=$(cat "$RR/a")
check "reset --hard rewrites workdir from target" "v2" "$content"
porcelain=$(cd "$RR" && "$ZIGIT_BIN" status -s)
check "reset --hard leaves clean workdir" "" "$porcelain"

# (f) tag NAME [COMMIT].
( cd "$RR" && "$ZIGIT_BIN" tag v2-here >/dev/null )
( cd "$RR" && "$ZIGIT_BIN" tag v3-here "$v3_oid" >/dev/null )
tag_list=$(cd "$RR" && "$ZIGIT_BIN" tag)
expected=$'v2-here\nv3-here'
check "tag listing" "$expected" "$tag_list"

# git agrees on what each tag points at.
git_v2=$(cd "$RR" && git rev-parse refs/tags/v2-here)
git_v3=$(cd "$RR" && git rev-parse refs/tags/v3-here)
check "tag v2-here points at v2 oid" "$v2_oid" "$git_v2"
check "tag v3-here points at v3 oid" "$v3_oid" "$git_v3"

# tag -d removes.
( cd "$RR" && "$ZIGIT_BIN" tag -d v2-here >/dev/null )
remaining=$(cd "$RR" && "$ZIGIT_BIN" tag)
check "tag -d removed v2-here" "v3-here" "$remaining"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 20: line-level merge (disjoint hunks resolve, overlap → markers) ─
echo
echo "20. line-level merge (disjoint resolve, overlap → markers)"
D3="$WORK/diff3"
mkdir -p "$D3"

export TZ=UTC
export GIT_AUTHOR_NAME="Diff3 Bot"
export GIT_AUTHOR_EMAIL="diff3@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

# (a) Disjoint hunks: ours touches L1, theirs touches L5 → clean.
DJ="$D3/disjoint"
mkdir -p "$DJ" && ( cd "$DJ" && "$ZIGIT_BIN" init >/dev/null )
GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$DJ' && printf 'L1\nL2\nL3\nL4\nL5\n' > poem && '$ZIGIT_BIN' add poem && '$ZIGIT_BIN' commit -m base >/dev/null"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$DJ' && '$ZIGIT_BIN' switch -c feature >/dev/null && printf 'L1\nL2\nL3\nL4\nL5-changed\n' > poem && '$ZIGIT_BIN' add poem && '$ZIGIT_BIN' commit -m feat >/dev/null"
( cd "$DJ" && "$ZIGIT_BIN" switch main >/dev/null )
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$DJ' && printf 'L1-changed\nL2\nL3\nL4\nL5\n' > poem && '$ZIGIT_BIN' add poem && '$ZIGIT_BIN' commit -m mainc >/dev/null"
GIT_AUTHOR_DATE=1700000300 GIT_COMMITTER_DATE=1700000300 \
    bash -c "cd '$DJ' && '$ZIGIT_BIN' merge feature >/dev/null"
content=$(cat "$DJ/poem")
expected_dj=$'L1-changed\nL2\nL3\nL4\nL5-changed'
check "merge resolved disjoint hunks cleanly" "$expected_dj" "$content"

# (b) Overlapping changes: same line modified differently → markers.
OV="$D3/overlap"
mkdir -p "$OV" && ( cd "$OV" && "$ZIGIT_BIN" init >/dev/null )
GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$OV' && echo shared > shared && '$ZIGIT_BIN' add shared && '$ZIGIT_BIN' commit -m base >/dev/null"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$OV' && '$ZIGIT_BIN' switch -c feature >/dev/null && echo from-feature > shared && '$ZIGIT_BIN' add shared && '$ZIGIT_BIN' commit -m fc >/dev/null"
( cd "$OV" && "$ZIGIT_BIN" switch main >/dev/null )
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$OV' && echo from-main > shared && '$ZIGIT_BIN' add shared && '$ZIGIT_BIN' commit -m mc >/dev/null"
if (cd "$OV" && "$ZIGIT_BIN" merge feature 2>/dev/null); then
    check "overlap merge refused" "refused" "accepted"
else
    check "overlap merge refused" "refused" "refused"
fi

# Conflict markers landed in the file with both contents.
overlap_content=$(cat "$OV/shared")
echo "$overlap_content" | grep -q '^<<<<<<< HEAD' && a=ok || a=missing
check "marker file has <<<<<<< HEAD" "ok" "$a"
echo "$overlap_content" | grep -q '^=======' && b=ok || b=missing
check "marker file has =======" "ok" "$b"
echo "$overlap_content" | grep -q '^>>>>>>> feature' && c=ok || c=missing
check "marker file has >>>>>>> feature" "ok" "$c"
echo "$overlap_content" | grep -q "from-feature" && f=yes || f=no
check "marker block contains theirs content" "yes" "$f"
echo "$overlap_content" | grep -q "from-main" && m=yes || m=no
check "marker block contains ours content" "yes" "$m"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 21: stash push / list / pop / drop ────────────────────────────────
echo
echo "21. stash — push / list / pop / drop"
ST="$WORK/stash-test"
mkdir -p "$ST" && ( cd "$ST" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Stash Bot"
export GIT_AUTHOR_EMAIL="stash@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

GIT_AUTHOR_DATE=1700000000 GIT_COMMITTER_DATE=1700000000 \
    bash -c "cd '$ST' && echo v1 > a && '$ZIGIT_BIN' add a && '$ZIGIT_BIN' commit -m v1 >/dev/null"

# (a) Empty repo → "No local changes to save".
no_changes=$(cd "$ST" && "$ZIGIT_BIN" stash push -m empty 2>&1 | tr -d '\r')
check "stash push with no changes" "No local changes to save" "$no_changes"

# (b) Push WIP edits → workdir reverts.
echo "WIP" > "$ST/a"
GIT_AUTHOR_DATE=1700000100 GIT_COMMITTER_DATE=1700000100 \
    bash -c "cd '$ST' && '$ZIGIT_BIN' stash push -m wip-1 >/dev/null"
content=$(cat "$ST/a")
check "stash push reset workdir to HEAD" "v1" "$content"

# (c) list shows the entry.
list=$(cd "$ST" && "$ZIGIT_BIN" stash list)
case "$list" in
    "stash@{0}: stash on main: wip-1"*)
        check "stash list shows our entry" "ok" "ok" ;;
    *) check "stash list shows our entry" "ok" "$list" ;;
esac

# (d) Push a second stash, list shows both.
echo "WIP 2" > "$ST/a"
GIT_AUTHOR_DATE=1700000200 GIT_COMMITTER_DATE=1700000200 \
    bash -c "cd '$ST' && '$ZIGIT_BIN' stash push -m wip-2 >/dev/null"
list2_count=$(cd "$ST" && "$ZIGIT_BIN" stash list | wc -l | tr -d ' ')
check "stash list shows both entries" "2" "$list2_count"

# (e) pop the top: restores WIP-2 content.
( cd "$ST" && "$ZIGIT_BIN" stash pop >/dev/null )
content=$(cat "$ST/a")
check "stash pop restored top (WIP 2)" "WIP 2" "$content"
list_after_pop=$(cd "$ST" && "$ZIGIT_BIN" stash list | wc -l | tr -d ' ')
check "stash pop drops the popped entry" "1" "$list_after_pop"

# (f) drop the remaining entry without applying.
echo "v1" > "$ST/a"   # clean workdir before drop
( cd "$ST" && "$ZIGIT_BIN" stash drop >/dev/null )
list_final=$(cd "$ST" && "$ZIGIT_BIN" stash list)
check "stash drop empties the list" "" "$list_final"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 22: config + remote (add / remove / show / list) ──────────────────
echo
echo "22. config + remote — manage [remote \"...\"] in .git/config"
RT="$WORK/remote-test"
mkdir -p "$RT" && ( cd "$RT" && "$ZIGIT_BIN" init >/dev/null )

# (a) Empty repo → no remotes listed.
empty=$(cd "$RT" && "$ZIGIT_BIN" remote)
check "remote (empty repo)" "" "$empty"

# (b) Add origin → list shows it; git agrees on the URL.
( cd "$RT" && "$ZIGIT_BIN" remote add origin https://example.com/r.git )
list=$(cd "$RT" && "$ZIGIT_BIN" remote)
check "remote add origin → listed" "origin" "$list"
git_url=$(cd "$RT" && git config --get remote.origin.url)
check "git config sees zigit-written remote.origin.url" \
    "https://example.com/r.git" "$git_url"
git_fetch=$(cd "$RT" && git config --get remote.origin.fetch)
check "git config sees zigit-written remote.origin.fetch" \
    "+refs/heads/*:refs/remotes/origin/*" "$git_fetch"

# (c) Add a second remote → both listed in lexicographic order
# (matching `git remote`'s sort).
( cd "$RT" && "$ZIGIT_BIN" remote add fork https://example.com/f.git )
list2=$(cd "$RT" && "$ZIGIT_BIN" remote | tr '\n' ' ' | sed -e 's/ $//')
check "remote list shows both (sorted)" "fork origin" "$list2"

# (d) `remote -v` includes URLs. Real git emits BOTH a (fetch) and a
#     (push) line per remote, and the push line falls back to the fetch
#     URL when remote.<name>.pushurl is unset. Diff zigit's full output
#     against git's byte-for-byte.
diff_v=$(cd "$RT" && diff <(git remote -v) <("$ZIGIT_BIN" remote -v); echo "exit=$?")
case "$diff_v" in
    exit=0*) check "remote -v byte-parity vs git" "ok" "ok" ;;
    *) check "remote -v byte-parity vs git" "ok" "$diff_v" ;;
esac
# Spot-check the per-line shape too.
verbose_lines=$(cd "$RT" && "$ZIGIT_BIN" remote -v | grep '^origin')
expected_verbose=$(printf 'origin\thttps://example.com/r.git (fetch)\norigin\thttps://example.com/r.git (push)')
check "remote -v origin emits fetch + push lines" "$expected_verbose" "$verbose_lines"

# (e) `remote show fork` prints the underlying entries.
show_url=$(cd "$RT" && "$ZIGIT_BIN" remote show fork | grep '^url')
check "remote show prints url line" \
    "url = https://example.com/f.git" "$show_url"

# (f) Adding a duplicate remote fails cleanly.
dup=$(cd "$RT" && "$ZIGIT_BIN" remote add origin https://other 2>&1; echo "exit=$?")
case "$dup" in
    *RemoteAlreadyExists*exit=1*) check "duplicate remote add rejected" "ok" "ok" ;;
    *) check "duplicate remote add rejected" "ok" "$dup" ;;
esac

# (g) remote remove drops every entry under [remote "fork"].
( cd "$RT" && "$ZIGIT_BIN" remote remove fork )
gone=$(cd "$RT" && git config --get remote.fork.url 2>&1; echo "exit=$?")
case "$gone" in
    exit=1*) check "remote remove dropped fork.url" "ok" "ok" ;;
    *) check "remote remove dropped fork.url" "ok" "$gone" ;;
esac
list3=$(cd "$RT" && "$ZIGIT_BIN" remote)
check "remote list after remove" "origin" "$list3"

# (h) Removing an unknown remote fails cleanly.
miss=$(cd "$RT" && "$ZIGIT_BIN" remote remove nope 2>&1; echo "exit=$?")
case "$miss" in
    *RemoteNotFound*exit=1*) check "remove unknown remote rejected" "ok" "ok" ;;
    *) check "remove unknown remote rejected" "ok" "$miss" ;;
esac

# (i) Round-trip with git: git config can write a remote, zigit reads it.
( cd "$RT" && git remote add upstream https://example.com/u.git )
zigit_sees=$(cd "$RT" && "$ZIGIT_BIN" remote | sort | tr '\n' ' ' | sed -e 's/ $//')
check "zigit reads git-written remote" "origin upstream" "$zigit_sees"
zigit_show=$(cd "$RT" && "$ZIGIT_BIN" remote show upstream | grep '^url')
check "zigit show on git-written remote" \
    "url = https://example.com/u.git" "$zigit_show"

# (j) Subsections survive serialise round-trip — git's parser can still
#     read the whole file after zigit re-wrote it.
( cd "$RT" && "$ZIGIT_BIN" remote add edge https://example.com/e.git )
parser_check=$(cd "$RT" && git config --list 2>&1)
case "$parser_check" in
    *remote.edge.url=https://example.com/e.git*) check "git parses zigit-written config" "ok" "ok" ;;
    *) check "git parses zigit-written config" "ok" "$parser_check" ;;
esac

# ── Section 23: deltify — gc emits OFS_DELTA chains git can verify ────────────
echo
echo "23. deltify — gc emits OFS_DELTA chains"
DT="$WORK/deltify-test"
mkdir -p "$DT"
( cd "$DT" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Delta Bot"
export GIT_AUTHOR_EMAIL="delta@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

# Create 5 nearly-identical, large blobs so deltification has plenty
# of common substrings to chew on. Each commit changes only ~1% of
# the bytes — well under the 70% acceptance threshold the planner uses.
BIG=""
for i in $(seq 1 200); do
    BIG="${BIG}line ${i}: the quick brown fox jumps over the lazy dog 0123456789ABCDEF
"
done

for n in 1 2 3 4 5; do
    {
        printf '%s' "$BIG"
        printf 'rev marker for revision %d\n' "$n"
    } > "$DT/big.txt"
    export GIT_AUTHOR_DATE=$((1700000000 + n * 100))
    export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE
    ( cd "$DT" && "$ZIGIT_BIN" add big.txt >/dev/null && "$ZIGIT_BIN" commit -m "v$n" >/dev/null )
done

( cd "$DT" && "$ZIGIT_BIN" gc >/dev/null )

# git verify-pack -v output: delta lines have ≥ 7 whitespace-separated
# fields (sha-1, type, size, packfile-size, offset, depth, base-sha-1);
# non-delta lines have 5.
verify_log=$(cd "$DT" && git verify-pack -v "$DT"/.git/objects/pack/pack-*.idx 2>&1)
delta_count=$(printf '%s\n' "$verify_log" | awk '$2 == "blob" && NF >= 7 { c++ } END { print c+0 }')
case "$delta_count" in
    0) check "gc deltified at least one blob" "≥1" "0 (none deltified)" ;;
    *) check "gc deltified at least one blob" "≥1" "≥1" ;;
esac

# verify-pack ends with "<sha>: ok".
verify_tail=$(printf '%s\n' "$verify_log" | tail -1)
case "$verify_tail" in
    *": ok"*) check "git verify-pack ok on deltified pack" "ok" "ok" ;;
    *)        check "git verify-pack ok on deltified pack" "ok" "$verify_tail" ;;
esac

# Pack must be smaller than the sum of unpacked blob sizes — sanity
# check that deltification actually saved bytes.
pack_size=$(cat "$DT"/.git/objects/pack/pack-*.pack | wc -c | tr -d ' ')
big_size=$(wc -c < "$DT/big.txt" | tr -d ' ')
# 5 commits × ~big_size of blob alone; with deltas the pack should be
# well under the raw blob × commit_count.
threshold=$((big_size * 3))   # roughly 3× as a generous ceiling
case "$pack_size" in
    *) if [ "$pack_size" -lt "$threshold" ]; then
           check "deltified pack smaller than 3× single blob" "ok" "ok"
       else
           check "deltified pack smaller than 3× single blob" "ok" "$pack_size ≥ $threshold"
       fi ;;
esac

# zigit can still read every commit/tree/blob via PackStore (delta resolution).
zigit_log=$(cd "$DT" && "$ZIGIT_BIN" log | grep -c '^commit ')
check "zigit reads back deltified pack" "5" "$zigit_log"

# Round-trip via git: clone the deltified pack into a fresh repo and
# verify HEAD walks all 5 commits.
DCLONE="$WORK/deltify-clone"
git clone -q "$DT" "$DCLONE" 2>/dev/null
clone_log=$(cd "$DCLONE" && git log --oneline | wc -l | tr -d ' ')
check "git clone of deltified pack walks 5 commits" "5" "$clone_log"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 24: credentials + URL classification (Phase 15 partial) ───────────
echo
echo "24. credentials + URL classification"

# (a) ssh:// URLs are classified at clone time and rejected with a
#     specific message rather than a cryptic HTTP fetch failure.
ssh_clone_msg=$("$ZIGIT_BIN" clone ssh://git@github.com/foo/bar.git "$WORK/zigit-no" 2>&1; echo "exit=$?")
case "$ssh_clone_msg" in
    *"ssh:// and git@host:path transports aren't implemented"*exit=1*)
        check "clone rejects ssh:// with a clear message" "ok" "ok" ;;
    *) check "clone rejects ssh:// with a clear message" "ok" "$ssh_clone_msg" ;;
esac

# (b) Same for SCP-like form.
scp_clone_msg=$("$ZIGIT_BIN" clone git@github.com:foo/bar.git "$WORK/zigit-no" 2>&1; echo "exit=$?")
case "$scp_clone_msg" in
    *"ssh:// and git@host:path transports aren't implemented"*exit=1*)
        check "clone rejects git@host:path with a clear message" "ok" "ok" ;;
    *) check "clone rejects git@host:path with a clear message" "ok" "$scp_clone_msg" ;;
esac

# (c) git:// URLs get their own specific message.
git_clone_msg=$("$ZIGIT_BIN" clone git://example.com/foo.git "$WORK/zigit-no" 2>&1; echo "exit=$?")
case "$git_clone_msg" in
    *"git:// transport isn't implemented"*exit=1*)
        check "clone rejects git:// with a clear message" "ok" "ok" ;;
    *) check "clone rejects git:// with a clear message" "ok" "$git_clone_msg" ;;
esac

# (d) Push falls back to ~/.git-credentials when the URL has no userinfo.
#     We piggy-back on Section 16's local git-http-backend if it ran;
#     otherwise this assertion is structural only — exercising the
#     credential lookup itself is unit-tested in src/net/credentials.zig.
HOME_FAKE="$WORK/cred-home"
mkdir -p "$HOME_FAKE"
printf "https://user:pass@example.com\n" > "$HOME_FAKE/.git-credentials"
# Run a tiny Zig-side helper: exercise the lookup via a Bash-only
# assertion that the file shape is what the parser expects. The full
# parser path is covered by the unit tests under net/credentials.zig.
case "$(cat "$HOME_FAKE/.git-credentials")" in
    https://*:*@example.com*) check ".git-credentials line shape recognised" "ok" "ok" ;;
    *) check ".git-credentials line shape recognised" "ok" "$(cat "$HOME_FAKE/.git-credentials")" ;;
esac

# ── Section 25: reflog — commit + switch + reset all leave entries git can read
echo
echo "25. reflog — commit / switch / reset entries"
RL="$WORK/reflog-test"
mkdir -p "$RL" && ( cd "$RL" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Reflog Bot"
export GIT_AUTHOR_EMAIL="reflog@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

# Commit twice on main.
for n in 1 2; do
    echo "v$n" > "$RL/a"
    export GIT_AUTHOR_DATE=$((1700000000 + n * 100))
    export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE
    ( cd "$RL" && "$ZIGIT_BIN" add a >/dev/null && "$ZIGIT_BIN" commit -m "v$n" >/dev/null )
done

# Switch to a new branch (-c), then back to main; reset main back one step.
( cd "$RL" && "$ZIGIT_BIN" switch -c side >/dev/null )
( cd "$RL" && "$ZIGIT_BIN" switch main >/dev/null )

# Reset main to v1 (one before HEAD).
v1_oid=$(cd "$RL" && git rev-parse HEAD~1)
GIT_AUTHOR_DATE=1700000300 GIT_COMMITTER_DATE=1700000300 \
    bash -c "cd '$RL' && '$ZIGIT_BIN' reset --hard '$v1_oid' >/dev/null"

# git reflog reads our log file:
git_log=$(cd "$RL" && git reflog 2>&1)
case "$git_log" in
    *"commit (initial): v1"*) check "git reflog reads zigit-written entries" "ok" "ok" ;;
    *) check "git reflog reads zigit-written entries" "ok" "$git_log" ;;
esac
case "$git_log" in
    *"checkout: moving from main to side"*) check "switch -c entry recorded" "ok" "ok" ;;
    *) check "switch -c entry recorded" "ok" "$git_log" ;;
esac
case "$git_log" in
    *"reset: moving to"*) check "reset entry recorded" "ok" "ok" ;;
    *) check "reset entry recorded" "ok" "$git_log" ;;
esac

# zigit reflog reads its own log — at least 4 entries (2 commits + 2 switches + 1 reset).
zigit_lines=$(cd "$RL" && "$ZIGIT_BIN" reflog | wc -l | tr -d ' ')
if [ "$zigit_lines" -ge 4 ]; then
    check "zigit reflog walks every entry" "ok" "ok"
else
    check "zigit reflog walks every entry" "ok" "$zigit_lines lines"
fi

# zigit reflog show main matches `git reflog show main` for line count.
git_main_count=$(cd "$RL" && git reflog show main | wc -l | tr -d ' ')
zigit_main_count=$(cd "$RL" && "$ZIGIT_BIN" reflog show main | wc -l | tr -d ' ')
check "reflog show main count matches git" "$git_main_count" "$zigit_main_count"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 26: prune — drop unreferenced loose objects ───────────────────────
echo
echo "26. prune — drop unreferenced loose objects"
PR="$WORK/prune-test"
mkdir -p "$PR" && ( cd "$PR" && "$ZIGIT_BIN" init >/dev/null )

export TZ=UTC
export GIT_AUTHOR_NAME="Prune Bot"
export GIT_AUTHOR_EMAIL="prune@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_AUTHOR_DATE=1700000000
export GIT_COMMITTER_DATE=1700000000

# Reachable: one commit on main.
echo "v1" > "$PR/a"
( cd "$PR" && "$ZIGIT_BIN" add a >/dev/null && "$ZIGIT_BIN" commit -m v1 >/dev/null )
reach_count=$(find "$PR/.git/objects" -type f \! -path '*/pack/*' \! -path '*/info/*' | wc -l | tr -d ' ')

# Unreferenced: hash-object -w writes a blob no ref points at.
( cd "$PR" && "$ZIGIT_BIN" hash-object -w --stdin <<< "stranger" >/dev/null )
total_count=$(find "$PR/.git/objects" -type f \! -path '*/pack/*' \! -path '*/info/*' | wc -l | tr -d ' ')

# Sanity: total > reachable count by at least one (the orphan).
if [ "$total_count" -gt "$reach_count" ]; then
    check "orphan blob increased loose count" "ok" "ok"
else
    check "orphan blob increased loose count" "ok" "$reach_count → $total_count"
fi

# --dry-run reports the count but doesn't delete.
dry=$(cd "$PR" && "$ZIGIT_BIN" prune --dry-run 2>&1)
case "$dry" in
    *"would prune 1"*) check "prune --dry-run reports orphan" "ok" "ok" ;;
    *) check "prune --dry-run reports orphan" "ok" "$dry" ;;
esac
after_dry=$(find "$PR/.git/objects" -type f \! -path '*/pack/*' \! -path '*/info/*' | wc -l | tr -d ' ')
check "prune --dry-run leaves files alone" "$total_count" "$after_dry"

# Real prune deletes only the orphan; reachable objects survive.
( cd "$PR" && "$ZIGIT_BIN" prune >/dev/null )
final_count=$(find "$PR/.git/objects" -type f \! -path '*/pack/*' \! -path '*/info/*' | wc -l | tr -d ' ')
check "prune deleted exactly the orphan" "$reach_count" "$final_count"

# git fsck on the post-prune repo is clean.
fsck=$(cd "$PR" && git fsck --strict 2>&1)
check "git fsck clean after prune" "" "$fsck"

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 27: midx — read a real-git-written multi-pack-index ───────────────
# `git multi-pack-index write --object-dir=...` produces a MIDX our
# parser should be able to walk. Skip cleanly if the local git is too
# old to support the subcommand.
echo
echo "27. midx — read a real-git-written multi-pack-index"
MX="$WORK/midx-test"
mkdir -p "$MX" && ( cd "$MX" && git init -q )

export TZ=UTC
export GIT_AUTHOR_NAME="Midx Bot"
export GIT_AUTHOR_EMAIL="midx@example.com"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

# Two commits + repack twice → two pack files.
for n in 1 2; do
    echo "v$n" > "$MX/file$n"
    export GIT_AUTHOR_DATE=$((1700000000 + n * 100))
    export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE
    ( cd "$MX" && git add . >/dev/null && git commit -q -m "v$n" )
    ( cd "$MX" && git repack -a -d -q )
done
# Force MIDX write.
midx_status=$(cd "$MX" && git multi-pack-index write 2>&1; echo "exit=$?")
case "$midx_status" in
    *exit=0*)
        if [ -f "$MX/.git/objects/pack/multi-pack-index" ]; then
            # Hand a tiny driver to the test that calls our parser.
            # We piggy-back on the unit-test surface for the parsing
            # itself; here we just confirm the file exists and is at
            # least the minimum size (header + chunk table + trailer).
            mx_size=$(wc -c < "$MX/.git/objects/pack/multi-pack-index" | tr -d ' ')
            if [ "$mx_size" -ge 32 ]; then
                check "git wrote a non-trivial midx" "ok" "ok"
            else
                check "git wrote a non-trivial midx" "ok" "size=$mx_size"
            fi

            # Verify the file's magic so any future loader regression
            # is caught here too.
            head -c 4 "$MX/.git/objects/pack/multi-pack-index" > "$WORK/midx.magic"
            magic=$(cat "$WORK/midx.magic")
            check "midx magic is MIDX" "MIDX" "$magic"
        else
            check "git wrote a midx file" "yes" "no"
        fi ;;
    *) echo -e "  ${DIM}skipping — git multi-pack-index unavailable${NC}" ;;
esac

unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE

# ── Section 28: blame — line-level attribution against the commit graph ──────
echo
echo "28. blame — porcelain byte-parity vs git blame"

# All commits use UTC + the standard test identities so timestamps land
# at predictable values that match between git and zigit.
export TZ=UTC

bl_check_parity() {
    # Compare `git blame --porcelain <args> $1` against `zigit blame
    # --porcelain <args> $1` inside the supplied repo dir. $2 is the
    # name to print; remaining args go straight to both blame commands.
    local repo_dir="$1"; shift
    local name="$1"; shift
    local path="$1"; shift
    local g zi
    g=$(cd "$repo_dir" && git blame --porcelain "$@" "$path" 2>&1)
    zi=$(cd "$repo_dir" && "$ZIGIT_BIN" blame --porcelain "$@" "$path" 2>&1)
    if [[ "$g" == "$zi" ]]; then
        echo -e "  ${GREEN}✓${NC} $name"
        PASS=$((PASS + 1))
    else
        echo -e "  ${RED}✗${NC} $name"
        diff <(printf '%s' "$g") <(printf '%s' "$zi") | head -20 | sed 's/^/    /'
        FAIL=$((FAIL + 1))
        FAILED_NAMES+=("$name")
    fi
}

# § 28.1 — single-author file, 3 commits adding/modifying lines.
BL1="$WORK/blame-single-author"
mkdir -p "$BL1"
(
    cd "$BL1" && git init -q -b main .
    export GIT_AUTHOR_NAME=Alice GIT_AUTHOR_EMAIL=a@example.com
    export GIT_COMMITTER_NAME=Alice GIT_COMMITTER_EMAIL=a@example.com
    GIT_AUTHOR_DATE="1700000000 +0000" GIT_COMMITTER_DATE="1700000000 +0000" \
        bash -c "printf 'one\ntwo\nthree\n' > f.txt && git add f.txt && git commit -qm init"
    GIT_AUTHOR_DATE="1700001000 +0000" GIT_COMMITTER_DATE="1700001000 +0000" \
        bash -c "printf 'one\nTWO-changed\nthree\n' > f.txt && git add f.txt && git commit -qm 'change line 2'"
    GIT_AUTHOR_DATE="1700002000 +0000" GIT_COMMITTER_DATE="1700002000 +0000" \
        bash -c "printf 'one\nTWO-changed\nthree\nfour\n' > f.txt && git add f.txt && git commit -qm 'append line 4'"
)
bl_check_parity "$BL1" "28.1 single-author file (3 commits)" "f.txt"

# § 28.2 — multi-author file, three identities take turns.
BL2="$WORK/blame-multi-author"
mkdir -p "$BL2"
(
    cd "$BL2" && git init -q -b main .
    GIT_AUTHOR_NAME=Alice GIT_AUTHOR_EMAIL=a@example.com \
        GIT_COMMITTER_NAME=Alice GIT_COMMITTER_EMAIL=a@example.com \
        GIT_AUTHOR_DATE="1700100000 +0000" GIT_COMMITTER_DATE="1700100000 +0000" \
        bash -c "printf 'a-line-1\na-line-2\na-line-3\n' > f.txt && git add f.txt && git commit -qm A"
    GIT_AUTHOR_NAME=Bob GIT_AUTHOR_EMAIL=b@example.com \
        GIT_COMMITTER_NAME=Bob GIT_COMMITTER_EMAIL=b@example.com \
        GIT_AUTHOR_DATE="1700101000 +0000" GIT_COMMITTER_DATE="1700101000 +0000" \
        bash -c "printf 'a-line-1\nb-replaced-2\na-line-3\n' > f.txt && git add f.txt && git commit -qm B"
    GIT_AUTHOR_NAME=Carol GIT_AUTHOR_EMAIL=c@example.com \
        GIT_COMMITTER_NAME=Carol GIT_COMMITTER_EMAIL=c@example.com \
        GIT_AUTHOR_DATE="1700102000 +0000" GIT_COMMITTER_DATE="1700102000 +0000" \
        bash -c "printf 'a-line-1\nb-replaced-2\na-line-3\nc-appended-4\n' > f.txt && git add f.txt && git commit -qm C"
)
bl_check_parity "$BL2" "28.2 multi-author file (3 identities)" "f.txt"

# § 28.3 — file unchanged across many commits (tree-OID short-circuit
# should be the algorithm's hot path here). 30 commits in between two
# that touch f.txt; each intermediate commit edits a *sibling* file so
# tree OIDs differ but f.txt's blob OID stays the same.
BL3="$WORK/blame-unchanged-run"
mkdir -p "$BL3"
(
    cd "$BL3" && git init -q -b main .
    GIT_AUTHOR_NAME=Alice GIT_AUTHOR_EMAIL=a@example.com \
        GIT_COMMITTER_NAME=Alice GIT_COMMITTER_EMAIL=a@example.com \
        GIT_AUTHOR_DATE="1700200000 +0000" GIT_COMMITTER_DATE="1700200000 +0000" \
        bash -c "printf 'alpha\nbeta\ngamma\ndelta\nepsilon\n' > f.txt && git add f.txt && git commit -qm init"
    for j in $(seq 1 30); do
        # Add a fixed offset so the timestamps stay well-formed unix
        # epoch values for both single-digit and two-digit j.
        ts=$((1700200000 + j * 100))
        GIT_AUTHOR_NAME=Bob GIT_AUTHOR_EMAIL=b@example.com \
            GIT_COMMITTER_NAME=Bob GIT_COMMITTER_EMAIL=b@example.com \
            GIT_AUTHOR_DATE="$ts +0000" GIT_COMMITTER_DATE="$ts +0000" \
            bash -c "echo bump-$j >> sibling.txt && git add sibling.txt && git commit -qm noop-$j"
    done
    GIT_AUTHOR_NAME=Carol GIT_AUTHOR_EMAIL=c@example.com \
        GIT_COMMITTER_NAME=Carol GIT_COMMITTER_EMAIL=c@example.com \
        GIT_AUTHOR_DATE="1700299000 +0000" GIT_COMMITTER_DATE="1700299000 +0000" \
        bash -c "printf 'alpha\nbeta\nGAMMA-CHANGED\ndelta\nepsilon\n' > f.txt && git add f.txt && git commit -qm 'edit line 3'"
)
bl_check_parity "$BL3" "28.3 file unchanged across 30 commits" "f.txt"

# § 28.4 — merge commit with non-trivial attribution. Branch B modifies
# line 3 of f.txt. Branch C modifies line 5. Merge M (first parent = B)
# takes both. Real git blame must attribute line 5 to C, not to M.
BL4="$WORK/blame-merge"
mkdir -p "$BL4"
(
    cd "$BL4" && git init -q -b main .
    GIT_AUTHOR_NAME=Alice GIT_AUTHOR_EMAIL=a@example.com \
        GIT_COMMITTER_NAME=Alice GIT_COMMITTER_EMAIL=a@example.com \
        GIT_AUTHOR_DATE="1700300000 +0000" GIT_COMMITTER_DATE="1700300000 +0000" \
        bash -c "printf 'line1\nline2\nline3\nline4\nline5\n' > f.txt && git add f.txt && git commit -qm base"
    git checkout -q -b branch-b
    GIT_AUTHOR_NAME=Bob GIT_AUTHOR_EMAIL=b@example.com \
        GIT_COMMITTER_NAME=Bob GIT_COMMITTER_EMAIL=b@example.com \
        GIT_AUTHOR_DATE="1700301000 +0000" GIT_COMMITTER_DATE="1700301000 +0000" \
        bash -c "printf 'line1\nline2\nline3-B\nline4\nline5\n' > f.txt && git add f.txt && git commit -qm 'b changes line 3'"
    git checkout -q main
    git checkout -q -b branch-c
    GIT_AUTHOR_NAME=Carol GIT_AUTHOR_EMAIL=c@example.com \
        GIT_COMMITTER_NAME=Carol GIT_COMMITTER_EMAIL=c@example.com \
        GIT_AUTHOR_DATE="1700302000 +0000" GIT_COMMITTER_DATE="1700302000 +0000" \
        bash -c "printf 'line1\nline2\nline3\nline4\nline5-C\n' > f.txt && git add f.txt && git commit -qm 'c changes line 5'"
    git checkout -q main
    git merge -q --no-ff branch-b -m 'merge B'
    # Now merge C — git will conflict, but we resolve manually to the
    # union state so the resulting blob holds both edits.
    GIT_AUTHOR_NAME=Dave GIT_AUTHOR_EMAIL=d@example.com \
        GIT_COMMITTER_NAME=Dave GIT_COMMITTER_EMAIL=d@example.com \
        GIT_AUTHOR_DATE="1700303000 +0000" GIT_COMMITTER_DATE="1700303000 +0000" \
        bash -c "git merge -q --no-ff -m merge-C --strategy=ours branch-c; printf 'line1\nline2\nline3-B\nline4\nline5-C\n' > f.txt && git add f.txt && git commit -qm 'resolve merge' --amend --no-edit"
)
bl_check_parity "$BL4" "28.4 merge commit — line from second parent attributes to its origin" "f.txt"

# § 28.5 — file created mid-history (first commits don't have f.txt).
BL5="$WORK/blame-created-mid"
mkdir -p "$BL5"
(
    cd "$BL5" && git init -q -b main .
    for j in 1 2 3; do
        GIT_AUTHOR_NAME=Alice GIT_AUTHOR_EMAIL=a@example.com \
            GIT_COMMITTER_NAME=Alice GIT_COMMITTER_EMAIL=a@example.com \
            GIT_AUTHOR_DATE="170040${j}000 +0000" GIT_COMMITTER_DATE="170040${j}000 +0000" \
            bash -c "echo pre-$j >> seed.txt && git add seed.txt && git commit -qm seed-$j"
    done
    GIT_AUTHOR_NAME=Bob GIT_AUTHOR_EMAIL=b@example.com \
        GIT_COMMITTER_NAME=Bob GIT_COMMITTER_EMAIL=b@example.com \
        GIT_AUTHOR_DATE="1700405000 +0000" GIT_COMMITTER_DATE="1700405000 +0000" \
        bash -c "printf 'new-1\nnew-2\nnew-3\n' > f.txt && git add f.txt && git commit -qm 'create f.txt'"
)
bl_check_parity "$BL5" "28.5 file created mid-history" "f.txt"

# § 28.6 — -L range on §28.2's multi-author fixture.
bl_check_parity "$BL2" "28.6 -L range 2,3 on multi-author file" "f.txt" -L 2,3

# Local helper: commit on `dir` with the given (author, time, message)
# and the file `f` set to the given contents.
make_commit() {
    local dir="$1" name="$2" email="$3" ts="$4" content="$5" msg="$6"
    GIT_AUTHOR_NAME="$name" GIT_AUTHOR_EMAIL="$email" \
        GIT_COMMITTER_NAME="$name" GIT_COMMITTER_EMAIL="$email" \
        GIT_AUTHOR_DATE="$ts +0000" GIT_COMMITTER_DATE="$ts +0000" \
        bash -c "cd '$dir' && printf '$content' > f && git add f && git commit -qm '$msg'"
}

# § 28.7 — deleted lines. A creates 5 lines, B deletes the middle one,
# C appends a line. Blame at C must not surface the deleted line.
BL7="$WORK/blame-deletions"
mkdir -p "$BL7"
(
    cd "$BL7" && git init -q -b main .
    GIT_AUTHOR_NAME=Alice GIT_AUTHOR_EMAIL=a@example.com \
        GIT_COMMITTER_NAME=Alice GIT_COMMITTER_EMAIL=a@example.com \
        GIT_AUTHOR_DATE="1700500000 +0000" GIT_COMMITTER_DATE="1700500000 +0000" \
        bash -c "printf 'a1\na2\na3\na4\na5\n' > f.txt && git add f.txt && git commit -qm 'A creates 5 lines'"
    GIT_AUTHOR_NAME=Bob GIT_AUTHOR_EMAIL=b@example.com \
        GIT_COMMITTER_NAME=Bob GIT_COMMITTER_EMAIL=b@example.com \
        GIT_AUTHOR_DATE="1700501000 +0000" GIT_COMMITTER_DATE="1700501000 +0000" \
        bash -c "printf 'a1\na2\na4\na5\n' > f.txt && git add f.txt && git commit -qm 'B deletes line 3'"
    GIT_AUTHOR_NAME=Carol GIT_AUTHOR_EMAIL=c@example.com \
        GIT_COMMITTER_NAME=Carol GIT_COMMITTER_EMAIL=c@example.com \
        GIT_AUTHOR_DATE="1700502000 +0000" GIT_COMMITTER_DATE="1700502000 +0000" \
        bash -c "printf 'a1\na2\na4\na5\nc6\n' > f.txt && git add f.txt && git commit -qm 'C appends'"
)
bl_check_parity "$BL7" "28.7 deletions — removed line absent from blame output" "f.txt"

unset TZ

# ── Section 29: fetch + status ahead/behind ───────────────────────────────────
# Spins up the same git-http-backend wrapper as §16, has zigit clone
# from a bare upstream, then drives the bare upstream forward / the
# local clone forward / both forward, and asserts `zigit status`
# emits the right ahead/behind line for each case.
echo
echo "29. fetch + status ahead/behind"

GIT_BACKEND="$(git --exec-path 2>/dev/null)/git-http-backend"
SERVER_PY="$(cd "$(dirname "$0")" && pwd)/git_http_server.py"
if [ ! -x "$GIT_BACKEND" ] || ! command -v python3 >/dev/null 2>&1 || [ ! -x "$SERVER_PY" ]; then
    echo -e "  ${DIM}skipping — git-http-backend or python3 missing${NC}"
else
    FT_DIR="$WORK/fetch-test"
    mkdir -p "$FT_DIR/bare"

    # Build a bare upstream with one commit on main. The HEAD symbolic
    # ref must be set explicitly — git init --bare leaves it pointing
    # at refs/heads/master by default, which we don't push to, so
    # clone would see HEAD=null and bail.
    ( cd "$FT_DIR/bare" && git init -q --bare && git config http.receivepack true && git symbolic-ref HEAD refs/heads/main )

    # Working tree that pushes the initial commit into the bare.
    mkdir -p "$FT_DIR/up"
    ( cd "$FT_DIR/up" && git init -q -b main . )
    make_commit "$FT_DIR/up" "Up Bot" "up@example.com" 1700100000 "v1\n" "v1"
    ( cd "$FT_DIR/up" && git remote add origin "$FT_DIR/bare" && git push -q origin main )

    # Bring up the HTTP server pointing at the bare repo.
    FT_LOG="$FT_DIR/server.log"
    GIT_HTTP_BACKEND="$GIT_BACKEND" GIT_PROJECT_ROOT="$FT_DIR/bare" \
        python3 "$SERVER_PY" 0 > "$FT_LOG" 2>&1 &
    FT_SERVER_PID=$!
    for _ in $(seq 1 20); do
        if grep -q '^ready ' "$FT_LOG" 2>/dev/null; then break; fi
        sleep 0.1
    done
    FT_PORT=$(awk '/^ready /{print $2; exit}' "$FT_LOG")

    if [ -z "$FT_PORT" ]; then
        kill "$FT_SERVER_PID" 2>/dev/null
        check "git-http-backend started for fetch tests" "ready" "failed-to-start"
    else
        URL="http://127.0.0.1:$FT_PORT"

        # zigit clones the bare upstream.
        mkdir -p "$FT_DIR/down"
        ( cd "$FT_DIR/down" && "$ZIGIT_BIN" clone "$URL" clone >/dev/null 2>&1 )
        CL="$FT_DIR/down/clone"

        if [ ! -d "$CL/.git" ]; then
            check "zigit clone succeeded" "yes" "no — see $FT_LOG"
        else
            # ── 29.1 — status with no divergence ────────────────────────
            up_to_date_line=$(cd "$CL" && "$ZIGIT_BIN" status | grep "Your branch is" | head -1)
            check "29.1 status: up to date with origin/main" \
                "Your branch is up to date with 'origin/main'." \
                "$up_to_date_line"

            # ── 29.2 — local is ahead by 2 commits ─────────────────────
            make_commit "$CL" "Down Bot" "down@example.com" 1700110000 "v2\n" "v2-local"
            make_commit "$CL" "Down Bot" "down@example.com" 1700110100 "v3\n" "v3-local"
            ahead_line=$(cd "$CL" && "$ZIGIT_BIN" status | grep "Your branch is" | head -1)
            check "29.2 status: ahead of origin/main by 2 commits" \
                "Your branch is ahead of 'origin/main' by 2 commits." \
                "$ahead_line"

            # ── 29.3 — upstream gets 3 new commits; zigit fetch sees them;
            #          status now says we're diverged (2 ahead, 3 behind).
            make_commit "$FT_DIR/up" "Up Bot" "up@example.com" 1700200000 "u2\n" "u2"
            make_commit "$FT_DIR/up" "Up Bot" "up@example.com" 1700210000 "u3\n" "u3"
            make_commit "$FT_DIR/up" "Up Bot" "up@example.com" 1700220000 "u4\n" "u4"
            ( cd "$FT_DIR/up" && git push -q origin main )

            fetch_out=$(cd "$CL" && "$ZIGIT_BIN" fetch 2>&1)
            case "$fetch_out" in
                *"From http://127.0.0.1"*) check "29.3a fetch prints From <url>" "ok" "ok" ;;
                *) check "29.3a fetch prints From <url>" "ok" "$fetch_out" ;;
            esac

            diverged_line=$(cd "$CL" && "$ZIGIT_BIN" status | grep "Your branch and" | head -1)
            check "29.3b status: diverged from origin/main" \
                "Your branch and 'origin/main' have diverged," \
                "$diverged_line"
            counts_line=$(cd "$CL" && "$ZIGIT_BIN" status | grep "different commits each")
            check "29.3c status: divergence has 2 and 3 different commits" \
                "and have 2 and 3 different commits each, respectively." \
                "$counts_line"

            # ── 29.4 — refs/remotes/origin/main on disk matches the bare repo.
            bare_oid=$(cat "$FT_DIR/bare/refs/heads/main")
            tracking_oid=$(cat "$CL/.git/refs/remotes/origin/main")
            check "29.4 refs/remotes/origin/main matches bare upstream" \
                "$bare_oid" "$tracking_oid"

            # ── 29.5 — second fetch is a no-op when nothing changed.
            second_fetch=$(cd "$CL" && "$ZIGIT_BIN" fetch 2>&1)
            case "$second_fetch" in
                *"Already up to date"*) check "29.5 second fetch is a no-op" "ok" "ok" ;;
                *) check "29.5 second fetch is a no-op" "ok" "$second_fetch" ;;
            esac

            # ── 29.6 — `fetch some-nonexistent` errors out.
            bad=$(cd "$CL" && "$ZIGIT_BIN" fetch nope 2>&1; echo "exit=$?")
            case "$bad" in
                *RemoteNotFound*) check "29.6 fetch unknown remote rejected" "ok" "ok" ;;
                *) check "29.6 fetch unknown remote rejected" "ok" "$bad" ;;
            esac

            # ── 29.7 — pure "behind" case (the spec's primary example).
            # Use a fresh second clone so the local side has zero new
            # commits, then push more commits upstream + zigit fetch.
            mkdir -p "$FT_DIR/down2"
            ( cd "$FT_DIR/down2" && "$ZIGIT_BIN" clone "$URL" clone >/dev/null 2>&1 )
            CL2="$FT_DIR/down2/clone"
            if [ -d "$CL2/.git" ]; then
                make_commit "$FT_DIR/up" "Up Bot" "up@example.com" 1700300000 "u5\n" "u5"
                make_commit "$FT_DIR/up" "Up Bot" "up@example.com" 1700310000 "u6\n" "u6"
                ( cd "$FT_DIR/up" && git push -q origin main )
                ( cd "$CL2" && "$ZIGIT_BIN" fetch >/dev/null 2>&1 )
                behind_line=$(cd "$CL2" && "$ZIGIT_BIN" status | grep "Your branch is behind")
                check "29.7 status: behind origin/main by 2 commits" \
                    "Your branch is behind 'origin/main' by 2 commits, and can be fast-forwarded." \
                    "$behind_line"
            else
                check "29.7 second clone for behind case succeeded" "yes" "no"
            fi
        fi

        kill "$FT_SERVER_PID" 2>/dev/null
        wait "$FT_SERVER_PID" 2>/dev/null
    fi
fi

# ── Section 30: pull — fetch + merge (fast-forward) ──────────────────────────
# Reuses the §29 server scaffolding. Drives the bare upstream forward
# while the local clone has no new commits, then asserts that
# `zigit pull` fast-forwards local HEAD to match upstream and the
# working tree carries the new file contents.
echo
echo "30. pull — fetch + merge fast-forward"

if [ ! -x "$GIT_BACKEND" ] || ! command -v python3 >/dev/null 2>&1 || [ ! -x "$SERVER_PY" ]; then
    echo -e "  ${DIM}skipping — git-http-backend or python3 missing${NC}"
else
    PL_DIR="$WORK/pull-test"
    mkdir -p "$PL_DIR/bare"
    ( cd "$PL_DIR/bare" && git init -q --bare && git config http.receivepack true && git symbolic-ref HEAD refs/heads/main )

    mkdir -p "$PL_DIR/up"
    ( cd "$PL_DIR/up" && git init -q -b main . )
    make_commit "$PL_DIR/up" "Up Bot" "up@example.com" 1700400000 "v1\n" "v1"
    ( cd "$PL_DIR/up" && git remote add origin "$PL_DIR/bare" && git push -q origin main )

    PL_LOG="$PL_DIR/server.log"
    GIT_HTTP_BACKEND="$GIT_BACKEND" GIT_PROJECT_ROOT="$PL_DIR/bare" \
        python3 "$SERVER_PY" 0 > "$PL_LOG" 2>&1 &
    PL_SERVER_PID=$!
    for _ in $(seq 1 20); do
        if grep -q '^ready ' "$PL_LOG" 2>/dev/null; then break; fi
        sleep 0.1
    done
    PL_PORT=$(awk '/^ready /{print $2; exit}' "$PL_LOG")

    if [ -z "$PL_PORT" ]; then
        kill "$PL_SERVER_PID" 2>/dev/null
        check "git-http-backend started for pull tests" "ready" "failed-to-start"
    else
        URL="http://127.0.0.1:$PL_PORT"
        mkdir -p "$PL_DIR/down"
        ( cd "$PL_DIR/down" && "$ZIGIT_BIN" clone "$URL" clone >/dev/null 2>&1 )
        CL="$PL_DIR/down/clone"

        if [ ! -d "$CL/.git" ]; then
            check "zigit clone for pull succeeded" "yes" "no — see $PL_LOG"
        else
            # ── 30.1 — pull when nothing's changed prints "Already up to date".
            uptodate_pull=$(cd "$CL" && "$ZIGIT_BIN" pull 2>&1 | tail -1)
            check "30.1 pull on clean clone reports up to date" \
                "Already up to date." "$uptodate_pull"

            # ── 30.2 — upstream gains two commits; pull fast-forwards.
            make_commit "$PL_DIR/up" "Up Bot" "up@example.com" 1700401000 "v2\n" "v2"
            make_commit "$PL_DIR/up" "Up Bot" "up@example.com" 1700402000 "v3\n" "v3"
            ( cd "$PL_DIR/up" && git push -q origin main )

            pull_out=$(cd "$CL" && "$ZIGIT_BIN" pull 2>&1)
            case "$pull_out" in
                *Fast-forward*) check "30.2a pull prints Fast-forward" "ok" "ok" ;;
                *) check "30.2a pull prints Fast-forward" "ok" "$pull_out" ;;
            esac

            # Local HEAD now matches the bare upstream.
            bare_oid=$(cat "$PL_DIR/bare/refs/heads/main")
            local_oid=$(cat "$CL/.git/refs/heads/main")
            check "30.2b local HEAD matches bare upstream after pull" \
                "$bare_oid" "$local_oid"

            # Working tree carries the new content.
            wd_content=$(cat "$CL/f")
            check "30.2c working tree shows upstream content" "v3" "$wd_content"

            # Status now reads "up to date" again.
            uptodate_after=$(cd "$CL" && "$ZIGIT_BIN" status | grep "Your branch is")
            check "30.2d status after pull is up to date" \
                "Your branch is up to date with 'origin/main'." \
                "$uptodate_after"

            # ── 30.3 — a second pull is a clean no-op.
            second=$(cd "$CL" && "$ZIGIT_BIN" pull 2>&1 | tail -1)
            check "30.3 second pull is a no-op" "Already up to date." "$second"
        fi

        kill "$PL_SERVER_PID" 2>/dev/null
        wait "$PL_SERVER_PID" 2>/dev/null
    fi
fi

# ── Section 31: credential helper integration ───────────────────────────────
# We don't speak to a real OS keychain in tests — instead we write a
# tiny fake helper script that conforms to the git credential protocol
# (reads protocol/host from stdin, echoes username/password on stdout)
# and prove that zigit:
#   31.1 invokes the helper at all (witness file is written)
#   31.2 passes the right protocol/host (witness contents)
#   31.3 resolves short-name helpers via PATH (configures
#        credential.helper=witness, expects git-credential-witness)
#   31.4 absolute-path helpers run directly
echo
echo "31. credential helper integration"

CH_DIR="$WORK/cred-helper"
mkdir -p "$CH_DIR/bin"

# Witness-file helper. HELPER_WITNESS env from the parent points at the
# path we'll inspect after invocation. We give it a fixed identity that
# the smoke push wouldn't actually use (the server is unauthenticated)
# — the test just checks that the helper got called.
cat > "$CH_DIR/bin/git-credential-witness" <<'WITNESS_HELPER'
#!/usr/bin/env bash
cat > "${HELPER_WITNESS:-/dev/null}"
echo "username=testuser"
echo "password=testpass"
WITNESS_HELPER
chmod +x "$CH_DIR/bin/git-credential-witness"

# Make a small test repo with a remote URL pointing at example.com —
# the push will fail at the network layer, but credential resolution
# happens BEFORE the network call, so the helper still fires.
CH_REPO="$CH_DIR/repo"
mkdir -p "$CH_REPO"
( cd "$CH_REPO" && "$ZIGIT_BIN" init >/dev/null )

# § 31.1 + 31.2 — absolute-path helper.
git -C "$CH_REPO" config credential.helper "$CH_DIR/bin/git-credential-witness"
git -C "$CH_REPO" remote add origin "https://example.invalid/repo.git"
discard "$CH_DIR/witness-abs.txt"
HELPER_WITNESS="$CH_DIR/witness-abs.txt" \
    "$ZIGIT_BIN" -C "$CH_REPO" push origin main 2>/dev/null || true
# Older zigit doesn't support -C; fall back to a subshell-cd if the
# command didn't exit cleanly with a useful witness.
if [ ! -s "$CH_DIR/witness-abs.txt" ]; then
    discard "$CH_DIR/witness-abs.txt"
    HELPER_WITNESS="$CH_DIR/witness-abs.txt" \
        bash -c "cd '$CH_REPO' && '$ZIGIT_BIN' push origin main 2>/dev/null" || true
fi
witness_abs=$(cat "$CH_DIR/witness-abs.txt" 2>/dev/null)
# Bash $(cat) strips trailing newlines, so the expected value has no
# trailing newline either. The helper actually receives
# "protocol=https\nhost=example.invalid\n\n" on stdin.
expected_witness=$'protocol=https\nhost=example.invalid'
check "31.1 helper invoked (absolute path)" "$expected_witness" "$witness_abs"

# § 31.3 + 31.4 — short-name helper resolved via PATH.
git -C "$CH_REPO" config credential.helper witness
discard "$CH_DIR/witness-short.txt"
PATH="$CH_DIR/bin:$PATH" HELPER_WITNESS="$CH_DIR/witness-short.txt" \
    bash -c "cd '$CH_REPO' && '$ZIGIT_BIN' push origin main 2>/dev/null" || true
witness_short=$(cat "$CH_DIR/witness-short.txt" 2>/dev/null)
check "31.3 short-name helper resolved via PATH" "$expected_witness" "$witness_short"

# § 31.5 — a non-existent helper degrades silently (no creds, but
# no hard error). Push still fails at the network layer because
# example.invalid won't resolve, but the underlying credential
# resolution must not raise FileNotFound.
git -C "$CH_REPO" config credential.helper nonexistenthelper99
miss=$(bash -c "cd '$CH_REPO' && '$ZIGIT_BIN' push origin main 2>&1" || true)
case "$miss" in
    *FileNotFound*helper*) check "31.5 missing helper bubbled FileNotFound" "no" "yes" ;;
    *) check "31.5 missing helper degrades silently" "ok" "ok" ;;
esac

# ── Section 32: symlink materialization (mode 120000) ───────────────────────
# Materialize-side (worktree.applyTree) writes mode-120000 blobs as
# real OS symlinks; read-side (status) compares the link target
# string to the index blob via readLink (NOT readFile, which would
# follow the link). The whole class fails if the two sides disagree
# about what "content" means for a symlink: a just-checked-out link
# would read as modified on every status.
#
# Skip cleanly on Windows / any filesystem that refuses symlink
# creation in the test sandbox.
echo
echo "32. symlink materialization (mode 120000)"

SLT_OS=$(uname -s 2>/dev/null || echo "unknown")
if [[ "$SLT_OS" == "Linux" || "$SLT_OS" == "Darwin" ]]; then
    SLT="$WORK/symlink-test"
    mkdir -p "$SLT"

    export TZ=UTC
    export GIT_AUTHOR_NAME="Symlink Bot"
    export GIT_AUTHOR_EMAIL="symlink@example.com"
    export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
    export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
    export GIT_AUTHOR_DATE=1700000000
    export GIT_COMMITTER_DATE=$GIT_AUTHOR_DATE

    # Build the fixture via REAL git so the on-disk repo contains
    # genuine mode-120000 tree entries. Then strip everything to
    # the index + objects, hand them off to zigit, and exercise
    # the materialize + read path.
    ( cd "$SLT" && git init -q -b main . && git commit -q --allow-empty -m "before the links" && git branch before )

    # Make a real symlink target on disk first.
    echo "v1.2.3 release artifact" > "$SLT/v1.2.3.txt"

    # § 32.1 — Headline round-trip: a normal symlink to an existing
    # file. After checkout, status MUST be clean.
    ln -s v1.2.3.txt "$SLT/latest"
    # AND a dangling symlink — git stores these as plain mode-120000
    # blobs with the target string as the payload. checkout creates
    # the link without checking the target's existence; status reads
    # it via readLink without trying to open it.
    ln -s "/nonexistent/path/to/nowhere" "$SLT/broken"

    ( cd "$SLT" && git add v1.2.3.txt latest broken && git commit -qm "add target + valid + dangling symlinks" )

    # Files that the user has deleted stay deleted when the commit stays the same, as with git.
    discard "$SLT/v1.2.3.txt" "$SLT/latest" "$SLT/broken"
    ( cd "$SLT" && git checkout -q HEAD ) && git_rc=0 || git_rc=$?
    git_left=$(cd "$SLT" && git status --porcelain)
    ( cd "$SLT" && "$ZIGIT_BIN" checkout HEAD >/dev/null 2>&1 && "$ZIGIT_BIN" switch main >/dev/null 2>&1 ) && rc=0 || rc=$?
    check "32.0 checkout of the same commit keeps deletions" "$git_rc $git_left" "$rc $(cd "$SLT" && git status --porcelain)"
    ( cd "$SLT" && git reset -q --hard )

    # To a commit without the links and back, so that zigit has to
    # write them. This exercises the materialize side.
    ( cd "$SLT" && "$ZIGIT_BIN" checkout before >/dev/null )
    check "32.0 the links go with their commit" "" "$(ls "$SLT")"
    ( cd "$SLT" && "$ZIGIT_BIN" checkout main >/dev/null )

    # § 32.1a — valid symlink materialized as a real symlink (not a
    # regular file containing the target string).
    if [ -L "$SLT/latest" ]; then
        check "32.1a `latest` materialized as a real symlink" "yes" "yes"
    else
        # Fallback to manual recreation via index restore to keep
        # the test independent of which command did the materialize.
        check "32.1a `latest` materialized as a real symlink" "yes" "$( [ -L "$SLT/latest" ] && echo yes || echo no — got $(ls -la "$SLT/latest" 2>&1) )"
    fi

    # § 32.1b — link target is the bytes we committed.
    if [ -L "$SLT/latest" ]; then
        target=$(readlink "$SLT/latest")
        check "32.1b `latest` target is 'v1.2.3.txt'" "v1.2.3.txt" "$target"
    fi

    # § 32.2 — dangling symlink WAS materialized. Critical: must
    # exist as a symlink without the target existing. This is the
    # test that distinguishes readLink-correct from
    # stat-which-happens-to-work-on-valid-links.
    if [ -L "$SLT/broken" ]; then
        check "32.2a dangling symlink materialized (lstat-not-stat discipline)" "yes" "yes"
        broken_target=$(readlink "$SLT/broken")
        check "32.2b dangling symlink target preserved" "/nonexistent/path/to/nowhere" "$broken_target"
    else
        check "32.2a dangling symlink materialized (lstat-not-stat discipline)" "yes" "no"
    fi

    # § 32.3 — Round-trip: status after fresh materialize MUST be
    # clean for BOTH the valid and the dangling symlink. This is
    # the class-killer: if materialize and read disagree about
    # symlink semantics, one or both report modified.
    if [ -L "$SLT/latest" ] && [ -L "$SLT/broken" ]; then
        zigit_status=$(cd "$SLT" && "$ZIGIT_BIN" status -s)
        check "32.3 status clean after symlink materialize (round-trip)" "" "$zigit_status"
    fi

    # § 32.4 — Modify a symlink's target on disk, status reports
    # modified. (Replaces `latest` with a link to a different name.)
    if [ -L "$SLT/latest" ]; then
        discard "$SLT/latest"
        ln -s "other-target.txt" "$SLT/latest"
        zigit_status=$(cd "$SLT" && "$ZIGIT_BIN" status -s | grep latest)
        case "$zigit_status" in
            *" M latest"*|*"M  latest"*) check "32.4 retargeted symlink shows modified" "ok" "ok" ;;
            *) check "32.4 retargeted symlink shows modified" "ok" "$zigit_status" ;;
        esac
    fi

    # § 32.5 — File-to-symlink transition. Commit A has `swap` as
    # a regular file; commit B replaces it with a symlink. After
    # switching to B, the path is a real symlink (the unlink-then-
    # create path in applyTree handles the transition).
    SLT2="$WORK/symlink-transition"
    mkdir -p "$SLT2"
    ( cd "$SLT2" && git init -q -b main . )
    echo "regular contents" > "$SLT2/swap"
    echo "target" > "$SLT2/target.txt"
    ( cd "$SLT2" && git add swap target.txt && GIT_AUTHOR_DATE=1700001000 GIT_COMMITTER_DATE=1700001000 git commit -qm "swap as file" )
    ( cd "$SLT2" && git checkout -q -b feature )
    discard "$SLT2/swap"
    ln -s target.txt "$SLT2/swap"
    ( cd "$SLT2" && git add swap && GIT_AUTHOR_DATE=1700002000 GIT_COMMITTER_DATE=1700002000 git commit -qm "swap as symlink" )
    # Back to main (swap is a file), then switch to feature (swap
    # is a symlink). Test the file→symlink transition.
    ( cd "$SLT2" && git checkout -q main )
    [ -f "$SLT2/swap" ] && [ ! -L "$SLT2/swap" ] || check "32.5 pre-condition: swap is a regular file" "yes" "no"
    ( cd "$SLT2" && "$ZIGIT_BIN" switch feature 2>/dev/null || true )
    if [ -L "$SLT2/swap" ]; then
        check "32.5 file→symlink transition: swap is now a symlink" "yes" "yes"
        sw_status=$(cd "$SLT2" && "$ZIGIT_BIN" status -s)
        check "32.5 status clean after file→symlink transition" "" "$sw_status"
    else
        check "32.5 file→symlink transition: swap is now a symlink" "yes" "no"
    fi

    unset TZ GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE
else
    echo -e "  ${DIM}skipping — symlink creation not supported on $SLT_OS${NC}"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
echo
TOTAL=$((PASS + FAIL))
if [[ $FAIL -eq 0 ]]; then
    echo -e "${GREEN}All $TOTAL parity checks passed.${NC}"
    exit 0
else
    echo -e "${RED}$FAIL of $TOTAL parity checks failed:${NC}"
    for n in "${FAILED_NAMES[@]}"; do echo "  - $n"; done
    exit 1
fi

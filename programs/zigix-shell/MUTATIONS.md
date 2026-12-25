# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the tests, and records which of them
noticed. Repeat it on Linux with:

```sh
python3 -I tools/mutate.py ZIG [--workers N] [id...]
```

Recorded 25 Dec 2026 with Zig 0.17.0 (forge patch 2): 41 mutations, 41 noticed. "script" is a
recorded script of `tests/*.txt` (the numbers are random ones of `goldens.txt`), "pty" a test of
`tools/pty-test.py`, the others are Zig tests.

The first run missed 14, though the Yash suite covers several of them. The scripts at the end of
`tests/cases.txt`, those of `cases-bash.txt` and `cases-own.txt`, and tests for constants and the
memory bound were written for them. Two were no gaps in the tests:

- `glob-dir` broke a check that nothing depended on: `stat("file/")` fails already. The check is
  gone, and the mutation now breaks the `stat`.
- `job-orphan` removed one of two defences that each suffice. It now removes both.

| mutation | file | what is wrong | noticed by |
|---|---|---|---|
| `errexit-tested` | shell.zig | set -e also in the condition of an if | script 100815, script set -e |
| `errexit-off` | shell.zig | set -e does nothing | script 100218, script 100717, script set -e |
| `nounset` | expand.zig | set -u does nothing | script set -u |
| `nounset-arith` | expand.zig | set -u ignored in arithmetic | script set -u in arithmetic |
| `noglob` | expand.zig | set -f does nothing | script 100496, script 101510, script pathname expansion |
| `noclobber` | shell.zig | set -C does nothing | script redirections |
| `pipefail` | jobs.zig | pipefail takes the first failure, not the last | script pipefail |
| `quoted-glob` | expand.zig | quoted text is a pattern | script 100184, script 100580 |
| `ifs-space` | expand.zig | white space and a separator make two fields | script field splitting |
| `ifs-default` | expand.zig | a field ends at every space | script 100007, script 100031, script 100053 and 109 more |
| `glob-dot` | expand.zig | * matches a leading dot | script 100111, script 100154, script 100271 and 15 more |
| `glob-dir` | expand.zig | */ names files too | script directories alone match a pattern with a slash |
| `for-status` | shell.zig | $? is lost at a for loop | script status seen in a for loop |
| `trap-status` | shell.zig | a trap changes $? | script status after a trap |
| `subshell-traps` | shell.zig | a subshell keeps the traps | script traps |
| `exit-trap-subshell` | shell.zig | a subshell runs the outer EXIT trap | script 100073, script 100059, script 100184 and 17 more |
| `bg-stdin` | shell.zig | a background job reads the shell's input | script a background job does not read the shell's input |
| `command-tail` | shell.zig | a command replaces a shell that has a trap to run | script a last command does not cost the traps |
| `dquote-escape` | parser.zig | a backslash in double quotes escapes everything | script 100009, script 100073, script 100247 and 30 more |
| `heredoc-tabs` | parser.zig | <<- keeps the tabs | script 100184, script here-documents |
| `alias-bound` | parser.zig | aliases expand for ever | script alias substitutions are bounded |
| `fd-bound` | parser.zig | a number too large is a descriptor | script a descriptor number too large |
| `stack-guard` | mem.zig | no bound on recursion | fuzz.test.deep nesting is an error, not a crash |
| `memory-bound` | mem.zig | no bound on memory | mem.test.the limit is a failed allocation |
| `arith-octal` | arith.zig | 010 is ten | arith.test.constants, as strtoimax reads them, script 100155, script 100154 and 30 more |
| `arith-saturate` | arith.zig | a constant too large wraps | arith.test.constants, as strtoimax reads them |
| `arith-dead` | arith.zig | 1 || x=2 assigns | script what is not evaluated may be wrong |
| `pattern-negate` | pattern.zig | [^x] is not negated | script a caret negates too |
| `pattern-range` | pattern.zig | a range leaves out its end | script 100308 |
| `pattern-backtrack` | pattern.zig | * does not go back | script a pattern goes back |
| `pattern-escape` | pattern.zig | a quoted * matches anything | script case |
| `edit-wrap` | edit.zig | the cursor hangs at the margin | edit.test.keys, edit.test.random keys at every width |
| `edit-wide` | edit.zig | wide characters take one column | edit.test.keys, edit.test.random keys at every width |
| `edit-clear` | edit.zig | what was drawn before is not cleared | edit.test.keys, edit.test.random keys at every width |
| `job-group` | shell.zig | jobs stay in the shell's process group | pty interrupt, pty suspend, pty pipeline |
| `job-terminal` | shell.zig | a job does not get the terminal | pty interrupt, pty suspend, pty pipeline |
| `job-back` | jobs.zig | the shell does not take the terminal back | pty interrupt, pty suspend |
| `job-modes` | jobs.zig | a killed job's terminal modes stay | pty modes |
| `job-orphan` | jobs.zig | wait for ever for a terminal nobody owns | pty dead_owner |
| `job-exit` | startup.zig | exit leaves stopped jobs without a word | pty exit_stopped |
| `job-interrupt` | jobs.zig | a loop goes on after Ctrl-C | pty interrupt |

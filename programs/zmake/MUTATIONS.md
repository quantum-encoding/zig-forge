# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the tests, and records which of them
noticed. Repeat it on Linux with:

```sh
python3 -I tools/mutate.py ZIG [--workers N] [id...]
```

Recorded 25 Dec 2026 with Zig 0.17.0 (forge patch 2): 31 mutations, 31 noticed. "script" is a recorded
script of `tests/cases.txt`, whose answers are GNU make's; the others are Zig tests.

The first run missed 5. `question`, `newer` and `intermediate-source` got scripts of their own, and `graves`
a test. `stack-guard` showed a fault in the tests: the fuzzer's limit on work ended the deep makefiles before
their depth did. Those run with a larger one, and a chain of prerequisites and one of variables have to end
with status 2.

| mutation | file | what is wrong | noticed by |
|---|---|---|---|
| `stack-guard` | mem.zig | no bound on recursion | test deep nesting is an error, not a crash |
| `memory-bound` | mem.zig | no bound on memory | test the limit is a failed allocation, and freeing gives room again, test deep nesting is an error, not a crash |
| `recursive-variable` | expand.zig | a variable may refer to itself | script recursive variable, script environment made only when needed |
| `graves` | make.zig | a value is freed while it is expanded | test a value replaced while it is expanded stays readable |
| `newer` | update.zig | a prerequisite of the same age makes the target old | script prerequisites of the same age |
| `double-colon-alone` | update.zig | a double-colon rule without prerequisites can be up to date | script double colon without prerequisites |
| `order-only` | update.zig | an order-only prerequisite makes the target old | script out of date, script order-only |
| `always-make` | update.zig | -B does nothing | script secondary and notintermediate, script always make and old new, script trace says nothing of makefiles |
| `circular` | update.zig | a circular prerequisite is not said | script circular |
| `intermediate-kept` | update.zig | intermediate files stay | script chains and intermediates, script an intermediate file that was there before, script an intermediate target that was there before |
| `intermediate-source` | update.zig | a file that was there before is removed as intermediate | script an intermediate target that was there before |
| `precious` | update.zig | .PRECIOUS does not keep an intermediate file | script chains and intermediates |
| `optional-include` | update.zig | an optional makefile that fails stops the others | script include, script include that cannot be made, script environment makefiles and 1 more |
| `optional-message` | update.zig | a missing optional makefile is reported | script an optional include and an ignored failure |
| `pattern-stem` | implicit.zig | the rule with the longest stem wins | script pattern rules, script shortest stem |
| `pattern-replace` | rules.zig | an equal pattern rule stays beside the new one | script pattern rules replaced |
| `override-warning` | rules.zig | no word on two recipes | script override a recipe, script group membership |
| `patsubst-blanks` | text.zig | patsubst without % joins blanks | script blanks in patsubst without a wildcard |
| `patsubst-part` | text.zig | patsubst without % replaces parts of words | script blanks in patsubst without a wildcard |
| `command-line-wins` | vars.zig | a makefile overrides the command line | script undefine and override, script nothing appended leaves the origin |
| `ignore-prefix` | job.zig | - before a line does nothing | script recipe prefixes, script lines of a recipe are counted joined, script an optional include and an ignored failure |
| `dry-run` | job.zig | -n runs recipes | script recursion with -n, script empty recipe under -n, script recipe prefixes and 5 more |
| `dry-run-recursive` | job.zig | -n does not run + lines | script recursion with -n |
| `question` | job.zig | -q runs recipes | script question about lines that are shown |
| `env-lazy` | job.zig | the environment is made for a recipe that runs nothing | script environment made only when needed |
| `delete-on-error` | job.zig | .DELETE_ON_ERROR deletes nothing | script delete on error |
| `listing-spawn` | job.zig | a directory is not read again after a command | script a file that a command made, after many searches |
| `listing-shell` | shell.zig | a directory is not read again after $(shell) | script files that commands make are seen among many names |
| `listing-case` | dirs.zig | the names of a directory are not found in it | script pattern rules, script chains and intermediates, script secondary and notintermediate and 8 more |
| `touch-peers` | job.zig | -t touches one target of a pattern for all | script touch |
| `makefile-trace` | make.zig | --trace tells of makefiles | script trace says nothing of makefiles |

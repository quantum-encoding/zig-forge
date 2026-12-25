# Design

One run of make is a `Make` (`src/make.zig`): the options, the variables, the files and rules, the jobs.
`run.zig` takes it from the arguments to the exit status.

| file | what it holds |
|---|---|
| `sys.zig`, `posix.zig` | the table of what make needs from the system; the table for Linux, Zigix, macOS |
| `mem.zig` | the limit on memory; the guard on the depth of the native stack |
| `text.zig` | words, patterns with `%`, joining of continued lines |
| `options.zig` | the command line and `MAKEFLAGS`, both ways |
| `read.zig`, `rules.zig` | lines of makefiles, conditionals, `define`; what a rule line enters |
| `vars.zig`, `expand.zig`, `functions.zig` | variables and their scopes; `$`; the functions |
| `files.zig`, `dirs.zig`, `archive.zig` | targets and their times; directories, `vpath`; members of archives |
| `implicit.zig`, `builtin.zig` | the search for a pattern rule; the built-in rules and variables |
| `update.zig` | what is out of date, in which order |
| `job.zig`, `shell.zig`, `automatic.zig` | recipes, the job server, held output; commands; `$@` and the others |
| `print.zig` | `-p` |

## Choices

**A table of functions instead of an OS layer.** `Sys` has what make does with the outside: read, spawn,
wait, stat, the clock. The core compiles for a freestanding target, which proves that it calls nothing
else, and the fuzzer runs it in one process on a system that does nothing.

**Walks, not threads.** `update.goals` walks the graph from the goals, starts what can be started and
marks the targets above it as waiting. When a walk starts nothing, it waits for a job to end and walks
again. A target that is done is not looked at twice, so the walks are cheap.

**Depth is bounded by the stack, not by counters.** References nest in values, functions in arguments,
prerequisites in chains, makefiles in includes. Each recursion asks `Guard.check` how much native stack is
gone. One rule covers all of them, and the depth allowed follows `ulimit -s`.

**Values that are replaced while they are expanded.** `$(eval)` in a value can give the same variable a new
one. While any expansion runs, old values go to `Make.graves` and are freed when none does.

**The environment of a recipe is made when its first command starts.** An error in an exported variable
then shows only where something runs, as in GNU make, and recipes that only say `:` cost nothing.

**Directories are read once, until something runs.** The search for a rule asks about hundreds of names
that do not exist. A directory that is asked about often is listed and the listing answers, but only while
no job runs, and it is dropped before every command, `$(file)` and removal. A listing only says that a name
is absent; a name that is there, or differs in case alone, is asked for with `stat`.

**A command without shell syntax is started directly.** `shell.simple` splits the words itself; anything with
a character that means something to a shell, or a word that is a built-in of one, goes to `$(SHELL)`.

**Descriptors are closed on exec**, all of them, and `Spawn.keep` names the exceptions: the job server's
pipe for lines that run make.

**What counts as removable.** Only a file that did not exist when the run first looked, and that a rule of
this run made, is removed as intermediate.

## Sources

POSIX.1-2024 (`make`), the GNU make manual, and what GNU make 4.4.1 prints when asked. Its source was not
read, apart from its test suite.

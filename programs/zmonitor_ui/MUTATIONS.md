# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py <zig> <empty dir>
```

Recorded 25 Dec 2026 with Zig 0.16.0: 28 mutations, 28 red. A mutant that does not compile is
reported as invalid, never as caught. Two survived the first run: the share of a program that has
the number of an earlier one, and that what the system refuses is told.

On 31 Dec 2026 six were written anew, whose text had moved or stood in two places, and one was added for each other place
(`-one`, `-said`). They ran in ReleaseSafe with the sources of 42bc17e0, and those that fit it with 937198d4's. Four survived, and
each got a test: `wait-busy-one` (only the line of all processors was tested), `impatient` (the tests counted in samples of
`patience`, so they agreed with any number), `reserved-as-used-said` and `name-raw-said` (what the window tells was not tested). The
rows from `owner-raw` to `status-owner-raw` are for the other places that show a name, with tests written first.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `name-ends-early` | a name ends at its first parenthesis | a process: name, state, time, memory, though the name plays at being fields; what is cut or no number is not there, wherever it is cut |
| `system-time` | system time is left out | a process: name, state, time, memory, though the name plays at being fields |
| `minus-taken` | what is no number is taken for one | what is cut or no number is not there, wherever it is cut |
| `wait-busy` | waiting for a disk counts as busy | the system: processors, memory, time since boot |
| `wait-busy-one` | waiting for a disk counts as busy for one processor | the system: processors, memory, time since boot |
| `uncounted-idle` | a system that does not count is shown idle | the system: processors, memory, time since boot |
| `free-only` | memory for caches counts as used | the system: processors, memory, time since boot |
| `no-unit` | a size in another unit is taken for kB | what is cut or no number is not there, wherever it is cut |
| `effective-user` | the effective user is taken for the real one | the system: processors, memory, time since boot |
| `share-of-all` | a program's share is of all processors | goldens: busy, not counted, and the questions; shares: of the time between two samples, of one processor; what is not counted is not shown |
| `number-again` | a program is taken for the one that had its number | shares: of the time between two samples, of one processor; what is not counted is not shown |
| `new-unseen` | what a new program did is left out | shares: of the time between two samples, of one processor; what is not counted is not shown |
| `going-back` | counters that went back give a share | hostile: keys, clicks and programs that come and go; no signal without a yes, and every picture is whole; shares: of the time between two samples, of one processor; what is not counted is not shown |
| `selection-number` | the selection goes by number alone | a number that another program got is not the one that was meant |
| `unstable` | equal ones change places | a number that another program got is not the one that was meant; ending one is asked, and only what is one's own is offered; goldens: busy, not counted, and the questions (+4) |
| `least-first` | the busiest come last | goldens: busy, not counted, and the questions; shares: of the time between two samples, of one processor; what is not counted is not shown; sorting by a click on a head, and the selection stays with its program |
| `reserved-as-used` | reserved memory is headed as used | goldens: busy, not counted, and the questions |
| `reserved-as-used-said` | the window says that reserved memory is used | describe: the list is told as it is drawn: a name with what would not show spelled out, and memory that is only reserved |
| `name-raw` | a name is drawn with what is in it | goldens: busy, not counted, and the questions |
| `name-raw-said` | the window says a name with what is in it | describe: the list is told as it is drawn: a name with what would not show spelled out, and memory that is only reserved |
| `owner-raw` | an owner's name is drawn with what is in it | names of programs, owners and devices: what does not show is spelled out, drawn and told |
| `owner-raw-said` | the window says an owner's name with what is in it | names of programs, owners and devices: what does not show is spelled out, drawn and told |
| `busiest-raw` | the busiest programs' names are drawn with what is in them | names of programs, owners and devices: what does not show is spelled out, drawn and told |
| `device-raw` | a device's name is drawn with what is in it | names of programs, owners and devices: what does not show is spelled out, drawn and told |
| `disk-raw-said` | the window says a disk's name with what is in it | names of programs, owners and devices: what does not show is spelled out, drawn and told |
| `card-raw-said` | the window says a network card's name with what is in it | names of programs, owners and devices: what does not show is spelled out, drawn and told |
| `status-raw` | the line below has a program's name as it is | goldens: busy, not counted, and the questions; the line below: a program and an owner by names that are safe |
| `status-owner-raw` | the line below has an owner's name as it is | the line below: a program and an owner by names that are safe |
| `anybodys` | others' programs can be ended | ending one is asked, and only what is one's own is offered; goldens: busy, not counted, and the questions |
| `the-first` | the first program can be ended | root may end anybody's, but not the first |
| `unasked` | a program is ended without a question | a number that another program got is not the one that was meant; ending one is asked, and only what is one's own is offered; goldens: busy, not counted, and the questions (+3) |
| `enter-ends` | Enter is yes | a number that another program got is not the one that was meant; ending one is asked, and only what is one's own is offered; goldens: busy, not counted, and the questions (+1) |
| `cancel-ends` | Cancel ends it, too | ending one is asked, and only what is one's own is offered; hostile: keys, clicks and programs that come and go; no signal without a yes, and every picture is whole; one that does not end is asked about again; force is a question of its own (+1) |
| `force-first` | a program gets no chance to save | ending one is asked, and only what is one's own is offered; one that does not end is asked about again; force is a question of its own |
| `force-unasked` | one that does not end is made to without a question | goldens: busy, not counted, and the questions; hostile: keys, clicks and programs that come and go; no signal without a yes, and every picture is whole; one that does not end is asked about again; force is a question of its own |
| `impatient` | it is asked again at once | a program has time to save before it is asked about again |
| `desktop-unsaid` | that the desktop goes is not said | ending one is asked, and only what is one's own is offered |
| `question-raw` | the question has the name as it is | ending one is asked, and only what is one's own is offered |
| `refusal-silent` | what the system refuses is not told | a number that another program got is not the one that was meant |

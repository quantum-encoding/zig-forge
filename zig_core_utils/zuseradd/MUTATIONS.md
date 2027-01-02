# Mutation tests

Each mutation breaks one rule in a copy of the source and runs one suite; the last column says what
turned red (cut short). One that does not compile would count as a failure of the list, not as caught.
The list is `test/mutations.json`. Again with:

    cd ../zunzip && python3 -I test/mutate.py ~/.local/zig-0.17.0-p2/zig zuseradd

Recorded 25 Dec 2026 to 2 Jan 2027 with Zig 0.17.0 (patched forge toolchain): 47 mutations, 47 red. Those of the suite `whole` on macOS.

| mutation | file | suite | result | red |
|---|---|---|---|---|
| escape: ":" and line breaks get into fields | `src/accounts.zig` | test | red | nothing breaks out of its field; names and paths |
| duplicate: the first of two entries is changed | `src/accounts.zig` | test | red | damaged files |
| malformed: an entry with other fields is changed | `src/accounts.zig` | test | red | damaged files; fuzz |
| member-prefix: "al" is found in "alice" | `src/accounts.zig` | test | red | members |
| no-id: 4294967295 is a number for a user | `src/accounts.zig` | test | red | numbers that are free |
| name-dash: names may start with "-" | `src/accounts.zig` | test | red | names and paths |
| name-digits: names may be numbers | `src/accounts.zig` | test | red | names and paths |
| path-dots: homes may have ".." | `src/accounts.zig` | test | red | names and paths |
| reuse: the first free number is taken, also that of a former user | `src/accounts.zig` | test | red | numbers that are free |
| journal-part: a journal without its end counts | `src/accounts.zig` | test | red | the journal is whole or nothing |
| journal-names: a journal may name any file | `src/accounts.zig` | test | red | the journal is whole or nothing |
| no-journal: files are replaced without a journal | `src/store.zig` | anchors | red |  |
| no-recovery: the journal is not looked at | `src/store.zig` | anchors | red |  |
| recover-blind: recovery replaces files that have changed since | `src/store.zig` | anchors | red |  |
| in-place: files are written in their place | `src/store.zig` | anchors | red |  |
| shadow-mode: shadow gets the usual mode | `src/store.zig` | anchors | red |  |
| no-lock: no locks | `src/store.zig` | anchors | red |  |
| lock-stale: a lock of a program that is gone stays for ever | `src/store.zig` | anchors | red |  |
| lock-steal: a lock is taken from a program that runs | `src/store.zig` | anchors | red |  |
| follow-link: account files are read through links | `src/store.zig` | anchors | red |  |
| chown-others: all files in a home get the new number | `src/common.zig` | anchors | red |  |
| home-link: a home that is a link is filled | `src/common.zig` | anchors | red |  |
| skel-setuid: skel's set-user-ID bits are kept | `src/common.zig` | anchors | red |  |
| unnamed-journal: a journal that was being written stays | `src/store.zig` | whole | red | stopped after 6, then zusermod: nothing is left over; stopped after 6, then zuserdel: nothing is left over; stopped after 6, then zgroupadd: nothing is left ove… |
| unnamed-backup: a copy of shadow that was being written stays | `src/store.zig` | whole | red | stopped after 8, then zusermod: nothing is left over; stopped after 11, then zusermod: nothing is left over; stopped after 8, then zuserdel: nothing is left ove… |
| prepared-unfinished: a new shadow stays when the change cannot be finished | `src/store.zig` | whole | red | zusermod -l stopped after 4, True: nothing is left over; zusermod -l stopped after 5, True: nothing is left over; zusermod -l stopped after 6, True: nothing is … |
| whole-late: the home gets its name before the account is there | `src/main.zig` | whole | red | stopped after 4, then zusermod: whole or not at all; stopped after 5, then zusermod: whole or not at all; stopped after 6, then zusermod: whole or not at all; s… |
| whole-no-note: nothing says whose the new home is | `src/staged.zig` | whole | red | stopped after 2, then zusermod: nothing is left over; stopped after 3, then zusermod: nothing is left over; stopped after 4, then zusermod: nothing is left over… |
| whole-keeps: a home without its account gets its name | `src/staged.zig` | whole | red | stopped after 3, then zusermod: whole or not at all; stopped after 4, then zusermod: whole or not at all; stopped after 5, then zusermod: whole or not at all; s… |
| whole-drops: a home is removed though its account is there | `src/staged.zig` | whole | red | stopped after 7, then zusermod: whole or not at all; stopped after 8, then zusermod: whole or not at all; stopped after 9, then zusermod: whole or not at all; s… |
| whole-no-home: a home that cannot be made does not matter | `src/main.zig` | whole | red | no home, no account; half a home, no account |
| fd-empty: an empty descriptor is an empty password | `src/main.zig` | whole | red | no password in '' |
| prepared-stay: prepared files stay after a crash | `src/store.zig` | whole | red | stopped after 4, then zusermod: nothing is left over; stopped after 5, then zusermod: nothing is left over; stopped after 6, then zusermod: nothing is left over… |
| gone-half: a home whose account went stays after a crash | `src/staged.zig` | whole | red | removal stopped after 7, then zusermod: whole or not at all; removal stopped after 8, then zusermod: whole or not at all; removal stopped after 9, then zusermod… |
| gone-anyway: a home goes though its account is there | `src/staged.zig` | whole | red | removal stopped after 2, then zusermod: whole or not at all; removal stopped after 3, then zusermod: whole or not at all; removal stopped after 4, then zusermod… |
| other-taken: what has the other name of a home is taken for one's own | `src/staged.zig` | whole | red | .ann~new, ann made, stopped after 0: it is there; .ann~new, ann made, after 0 and the next tool: it is there; .ann~new, ann made, stopped after 1: it is there; … |
| other-abandoned: and removed when nothing comes of it | `src/staged.zig` | whole | red | .ann~new, ann made, after 2 and the next tool: it is there; .ann~new, ann made: refused; .ann~new, ann removed: refused |
| other-old: the other name of a home is one that an account can have | `src/staged.zig` | whole | red | .ann.new, ann made: done; .ann.new, ann removed: done; .ann~new, ann made: refused; .ann~new, ann removed: refused; a directory that cannot be removed: its note… |
| note-over: a note about a directory that is still there is written over | `src/staged.zig` | whole | red | a directory that cannot be removed: its note is not written over; and then it can |
| home-open: a new home can be read by everybody | `src/common.zig` | whole | red | the home's mode  |
| name-any: a new account may have a dot in front | `src/accounts.zig` | test | red | names for new accounts |
| name-unasked: names of new accounts are those that may be there | `src/main.zig` | whole | red | no account is called '.ann.new'; no account is called 'Ann'; no account is called 'a.b'; no account is called '9a'; no account is called 'a$' |
| rule-group: a rule for the group of the name does not count | `src/accounts.zig` | test | red | the rule that names a user |
| rule-argument: nor one that has it among the arguments | `src/accounts.zig` | test | red | the rule that names a user |
| rule-set: rules other than zsudo's are not looked at | `src/common.zig` | whole | red | allow ann as root run any: zuserdel ann; without that rule: zuserdel ann; allow ann as root run any: zuserdel -f -r ann; without that rule: zuserdel -f -r ann; … |
| rule-unread: rules that cannot be read name nobody | `src/common.zig` | whole | red | rules that cannot be read |
| mounted: a user goes though something is mounted in the home | `../zuserdel/src/main.zig` | whole | red | mounted inside, |

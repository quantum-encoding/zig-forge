# Mutation tests

Each mutation breaks one rule in a copy of the source and runs one suite; the last column says what
turned red (cut short). One that does not compile would count as a failure of the list, not as caught.
The list is `test/mutations.json`. Again with:

    cd ../zunzip && python3 -I test/mutate.py ~/.local/zig-0.17.0-p2/zig zuseradd

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 23 mutations, 23 red.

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
| journal-names: a journal may name any file | `src/accounts.zig` | test | red |  |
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

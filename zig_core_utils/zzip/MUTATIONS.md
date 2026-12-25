# Mutation tests

Each mutation breaks one rule in a copy of the source and runs one suite; the last column says what
turned red (cut short). One that does not compile would count as a failure of the list, not as caught.
The list is `test/mutations.json`. Again with:

    cd ../zunzip && python3 -I test/mutate.py ~/.local/zig-0.17.0-p2/zig zzip

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 15 mutations, 15 red.

| mutation | file | suite | result | red |
|---|---|---|---|---|
| one-pass: the header is not filled in after the data | `src/main.zig` | anchors | red | -ry: unzip -t; -ry: extracted; -r: unzip -t; -r: extracted; -ry9: unzip -t; -ry9: extracted; -ry1: unzip -t; -ry1: extracted; -ry0: extracted; -ryX: unzip -t; -… |
| zip64-late: large files get the small header | `src/main.zig` | anchors-big | red | stored, 4 GiB - 1: status; deflated, 4 GiB: status; deflated, 5 GiB: status; deflated, 4 GiB - 1: status |
| in-place: the archive is not written to another file first: it is removed before the new one is there | `src/main.zig` | anchors | red | -ry: status; -ry: made; -r: status; -r: made; -ry9: status; -ry9: made; -ry1: status; -ry1: made; -ry0: status; -ry0: made; -ryX: status; -ryX: made; -ryD: stat… |
| leftover: a failure leaves the temporary file | `src/main.zig` | anchors | red | no room: the old archive; a signal: the old archive |
| signal-leftover: a signal leaves the temporary file | `src/main.zig` | anchors | red | a signal: the old archive |
| itself: the archive takes itself in | `src/main.zig` | anchors | red | not itself |
| dotdot: names keep .. | `src/main.zig` | anchors | red | .. |
| same-name: two files of one name: the second is lost in silence | `src/main.zig` | anchors | red | two files of one name |
| encrypted-flag: the descriptor flag of encrypted members is cleared | `src/main.zig` | anchors | red | encrypted, file: contents b''; encrypted, stream: contents b'' |
| stream-stored: stored members of a stream have no length in front | `src/main.zig` | anchors | red | to a pipe, stored: sizes in front  |
| front: what stands before the archive is dropped | `src/main.zig` | anchors | red | something in front: stays  |
| junk-after: bytes after the archive are dropped in silence | `src/main.zig` | anchors | red | junk after it is refused; 66000 members; 66000 members: unzip  |
| store-larger: data that grows stays compressed | `src/main.zig` | anchors | red |  |
| update-older: -u replaces members that are newer | `src/main.zig` | anchors | red |  |
| dos-round: times are rounded down to even seconds | `src/main.zig` | anchors | red |  |

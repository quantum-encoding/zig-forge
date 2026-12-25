# Mutation tests

Each mutation breaks one rule in a copy of the source and runs one suite; the last column says what
turned red (cut short). One that does not compile would count as a failure of the list, not as caught.
The list is `test/mutations.json`. Again with:

    cd ../zunzip && python3 -I test/mutate.py ~/.local/zig-0.17.0-p2/zig zdmesg

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 10 mutations, 10 red.

| mutation | file | suite | result | red |
|---|---|---|---|---|
| no-escape: control characters are shown as they are | `src/kmsg.zig` | test | red | text cannot act on the terminal |
| bidi: characters that turn text around are shown | `src/kmsg.zig` | test | red | text cannot act on the terminal |
| facility-range: a number without facility is believed | `src/kmsg.zig` | test | red | records of /dev/kmsg |
| continued: a line without number is a message of its own | `src/kmsg.zig` | test | red | records of syslog(2) |
| decode: \\x5c is not decoded | `src/kmsg.zig` | anchors | red | -K 5 C.UTF-8 ; -K 5 C.UTF-8 -r; -K 5 C.UTF-8 -x; -K 5 C.UTF-8 -t; -K 5 C.UTF-8 -T; -K 5 C.UTF-8 -d; -K 5 C.UTF-8 -e; -K 5 C.UTF-8 -J; -K 5 C.UTF-8 -J -x; -K 5 C… |
| plus-side: err+ and +err are the wrong way round | `src/kmsg.zig` | test | red | lists of levels |
| indent: lines after the first are not indented | `src/main.zig` | anchors | red | -F 5 C.UTF-8 ; -F 5 C.UTF-8 -x; -F 5 C.UTF-8 -T; -F 5 C.UTF-8 -d; -F 5 C.UTF-8 -e; -F 5 C.UTF-8 -d -T; -F 5 C.UTF-8 -d -t; -F 5 C.UTF-8 -x -d; -F 5 C.UTF-8 -x -… |
| delta-first: the first difference counts from the start | `src/main.zig` | anchors | red | -F 1 C.UTF-8 -d; -F 1 C.UTF-8 -d -T; -F 1 C.UTF-8 -d -t; -F 1 C.UTF-8 -x -d; -F 1 C.UTF-8 --time-format delta; -F 5 C.UTF-8 -d; -F 5 C.UTF-8 -d -T; -F 5 C.UTF-8… |
| filtered-delta: differences are to the message shown before | `src/main.zig` | anchors | red | -F 5 C.UTF-8 -d -l err+; -F 60 C.UTF-8 -d -l err+; -F 60 C -d -l err+; -F 60 C.UTF-8 -e -k; -F 60 C -e -k; -F 400 C.UTF-8 -d -l err+; -F 400 C.UTF-8 -e -k; -K 6… |
| minute: -e never writes the time of day again | `src/main.zig` | anchors | red | -F 5 C.UTF-8 -e; -F 5 C.UTF-8 -x -e; -F 5 C.UTF-8 -e -k; -F 5 C.UTF-8 --time-format reltime; -F 5 C.UTF-8 -H -P; -F 60 C.UTF-8 -e; -F 60 C -e; -F 60 C.UTF-8 -x … |

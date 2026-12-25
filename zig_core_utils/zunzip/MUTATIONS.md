# Mutation tests

Each mutation breaks one rule in a copy of the source and runs one suite; the last column says what
turned red (cut short). One that does not compile would count as a failure of the list, not as caught.
The list is `test/mutations.json`. Again with:

    cd ../zunzip && python3 -I test/mutate.py ~/.local/zig-0.17.0-p2/zig zunzip

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 36 mutations, 36 red.

| mutation | file | suite | result | red |
|---|---|---|---|---|
| overlap-directory: entries may share bytes, as the directory tells it | `src/zip.zig` | test | red | entries that share bytes are refused |
| overlap-local: the local header may push data into the next entry | `src/zip.zig` | test | red | entries that share bytes are refused |
| local-name: the local name is not compared | `src/zip.zig` | test | red | a local header that contradicts the directory is refused |
| local-method: the local method is not compared | `src/zip.zig` | test | red | a local header that contradicts the directory is refused |
| local-sizes: local sizes and CRC are not compared | `src/zip.zig` | test | red | a local header that contradicts the directory is refused; an entry gives neither more nor less than it declared, and its CRC is checked |
| local-encrypted: the local encryption flag is not compared | `src/zip.zig` | test | red | a local header that contradicts the directory is refused |
| crc: the CRC-32 is not checked | `src/zip.zig` | test | red | an entry gives neither more nor less than it declared, and its CRC is checked |
| too-short: fewer bytes than declared are accepted | `src/zip.zig` | test | red | an entry gives neither more nor less than it declared, and its CRC is checked |
| too-long: more bytes than declared are passed on | `src/zip.zig` | test | red | an entry gives neither more nor less than it declared, and its CRC is checked; damaged archives do no harm |
| rest-of-data: bytes after the last deflate block are ignored | `src/zip.zig` | test | red | an entry gives neither more nor less than it declared, and its CRC is checked |
| ambiguous: a second end record is ignored | `src/zip.zig` | test | red | two end records that reach the end of the file |
| cut-comment: a comment that is cut off is accepted | `src/zip.zig` | test | red | archives of others have the entries that CPython and Info-ZIP find |
| count: the number of entries is not checked | `src/zip.zig` | test | red | archives of others have the entries that CPython and Info-ZIP find; a wrong number of entries is refused |
| directory-size: no limit for the directory | `src/zip.zig` | test | red | the directory is bounded |
| zip64-order: the ZIP64 field is read packed size first | `src/zip.zig` | test | red | archives of others have the entries that CPython and Info-ZIP find |
| zip64-all: the ZIP64 field is taken to hold all three numbers | `src/zip.zig` | test | red | archives of others have the entries that CPython and Info-ZIP find; ZIP64 directory entries are those of Info-ZIP; sizes that deflate cannot reach |
| zip64-end: the ZIP64 end record is not looked for | `src/zip.zig` | test | red | archives of others have the entries that CPython and Info-ZIP find; ZIP64 directory entries are those of Info-ZIP; sizes that deflate cannot reach |
| before: bytes in front of the archive are not allowed for | `src/zip.zig` | test | red | archives of others have the entries that CPython and Info-ZIP find; two end records that reach the end of the file |
| climbs: ".." is accepted in names | `src/zip.zig` | test | red | names that may be used |
| nul: NUL is accepted in names | `src/zip.zig` | test | red | names that may be used |
| link-depth: a link may climb one level too far | `src/zip.zig` | test | red | links that stay below the directory |
| link-named: a link may use .. after a name | `src/zip.zig` | test | red | links that stay below the directory |
| link-absolute: an absolute link is accepted | `src/zip.zig` | test | red | links that stay below the directory |
| ratio: impossible sizes are believed | `src/zip.zig` | test | red | sizes that deflate cannot reach |
| cp437: names from MS-DOS are not converted | `src/zip.zig` | test | red | code page 437 and separators of Windows |
| unicode-path: the Unicode Path field is ignored for a name it does not match | `src/zip.zig` | test | red | the Unicode Path field counts only for the name it was made from |
| write-descriptor: the descriptor has the sizes the other way round | `src/zip.zig` | test | red | the descriptor is that of the program that made dd.zip |
| write-central-zip64: written ZIP64 fields are packed size first | `src/zip.zig` | test | red | the order of ZIP64 numbers |
| nofollow: directories are opened through links | `src/main.zig` | anchors | red | links of two archives: nothing outside; links of two archives: status |
| links-last: links are made at once | `src/main.zig` | anchors | red | info-zip: messages; info-zip -9: messages; info-zip -0: messages; info-zip -X: messages; info-zip -D: messages; info-zip zip64: messages; patterns: messages; -x… |
| link-check: where links lead is not checked | `src/main.zig` | anchors | red | link to b'..': status; link to b'../secret': status; link to b'/etc/passwd': status; link to b'a/../..': status; link to b'./../x': status; link to b'': status;… |
| set-id: set-id bits are kept | `src/main.zig` | anchors | red | info-zip: tree; info-zip -9: tree; info-zip -0: tree; info-zip -X: tree; info-zip -D: tree; info-zip zip64: tree; info-zip stream: tree; comment: tree; cpython:… |
| bomb: a high ratio is accepted | `src/main.zig` | anchors | red | bomb, high ratio: status; bomb, high ratio: nothing made |
| max-size: --max-size is off by one | `src/main.zig` | anchors | red | info-zip -D: tree; -d: tree; --max-size, enough: status |
| in-place: a damaged member replaces the old file | `src/main.zig` | anchors | red | lies about its size: the rest; bad CRC: the old file stays; local name differs: the rest |
| terminal: control characters reach the terminal | `src/main.zig` | anchors | red | control characters: not on the terminal |

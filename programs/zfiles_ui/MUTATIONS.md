# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned
red (at most three tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py <zig> <empty dir>
```

Recorded 25 Dec 2026 with Zig 0.16.0: 64 mutations, 64 red. A mutant that does not compile is
reported as invalid, never as caught. Twelve survived the first run and each got a test: among them
that a copy is flushed before it has its name, that what was to be replaced comes back, that `cp`,
`mv` and `rm` get the options the rules rest on, and that a record goes after its file.

All were run again on 31 Dec 2026 with Zig 0.17.0: 83 of 83 red. `address-stays` survived at first: a
line it took away did nothing, and is gone.

`name-raw` was written anew, for its text had come to stand in two places: what is drawn and what the window tells of
itself (`name-told-raw`). The address and a text that is read have a mutant each for both, too (`address-raw`,
`address-told-raw`, `address-typed-raw`, `text-told-raw`), with a test written for them first. All 6 are red, in ReleaseSafe with
the sources of 42bc17e0.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `escape-shown` | control characters in a name are not spelled out | goldens: a folder, its menu, the questions, a text and the trash; names: a new folder, another name, and names that will not do; names: a new one is refused if it cannot be, or would not show (+4) |
| `bidi-shown` | direction overrides are shown as they are | names: a new one is refused if it cannot be, or would not show; names: what does not show is spelled out, and no two names look the same |
| `two-alike` | a name with the letters \x1B looks like one with the character | names: what does not show is spelled out, and no two names look the same; the address, copied and pasted: hostile names come back as they are |
| `spelled-nul` | a path that is typed may have a NUL | an address: what is typed means, and what is too long; names: one that is typed spells what does not show; what spells nothing is no name |
| `spelled-loose` | a backslash that spells nothing is taken | names: one that is typed spells what does not show; what spells nothing is no name |
| `address-to-wrong` | a folder of the address goes to the whole of it | the address: each folder is a button, and what does not fit is in the first; the address: of a text that is open, too; its folder closes it |
| `address-slides` | letting go on another folder goes there | the address: each folder is a button, and what does not fit is in the first |
| `address-no-fold` | folders that have no room are not folded | goldens: a folder, its menu, the questions, a text and the trash; the address: each folder is a button, and what does not fit is in the first |
| `address-trash-path` | the trash is shown as the folders it is kept in | goldens: a folder, its menu, the questions, a text and the trash; the address: each folder is a button, and what does not fit is in the first |
| `address-climbs` | ".." is taken for a name | an address: what is typed means, and what is too long; the address, typed: Enter goes there, Escape leaves, and what is wrong stays to be put right |
| `address-one-over` | a path may be one byte too long | an address: what is typed means, and what is too long |
| `address-trims` | a blank that is of the name is dropped | an address: what is typed means, and what is too long; the address, copied and pasted: hostile names come back as they are |
| `address-raw-paste` | what does not show in a pasted path is dropped | the address, copied and pasted: hostile names come back as they are |
| `address-leaks` | keys in the address get to the files | the address, typed: Enter goes there, Escape leaves, and what is wrong stays to be put right |
| `address-stays` | the field stays when one is there | the address, typed: Enter goes there, Escape leaves, and what is wrong stays to be put right |
| `address-copies-files` | Ctrl+C in the address copies files | the address, copied and pasted: hostile names come back as they are |
| `dots-ok` | ".." will do as a name | names: a new one is refused if it cannot be, or would not show |
| `slash-ok` | a name may have a slash | names: a new folder, another name, and names that will not do; names: a new one is refused if it cannot be, or would not show |
| `hidden-ok` | a new name may have what does not show | names: a new folder, another name, and names that will not do; names: a new one is refused if it cannot be, or would not show |
| `cut-letter` | a long name is cut in the middle of a character | names: another for one that is taken; paths |
| `within-prefix` | /home/ab counts as inside /home/a | names: another for one that is taken; paths; trash: names that are taken, from another disk, and back again |
| `folders-mixed` | folders do not come first | a click on a button leaves the keys with the files, and what goes leaves the next in its place; a file is looked at if it is text, and what is in it does nothing; a hidden name is taken too, and the trash hides nothing (+11) |
| `record-raw` | a record's path is not escaped | trash: records as the specification's own example, and as other programs write them |
| `record-climbs` | a record may lead out of where it says | trash: records as the specification's own example, and as other programs write them |
| `record-relative` | a record of a relative path is followed | trash: records as the specification's own example, and as other programs write them |
| `record-nul` | a NUL in a record's path is taken | trash: records as the specification's own example, and as other programs write them |
| `into-itself` | a folder is copied into itself | a folder cannot go into itself, by copying or moving |
| `no-flush` | a copy gets its name before it is on the disk | copy, move, rename, make a folder: here and across disks; nothing is replaced: a name that is taken is said to be, though it was free when it was asked; replace: the old one is in the trash, with where it was (+1) |
| `part-stays` | a copy that failed stays | whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `part-untold` | what has to go when stopped is not told | whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `cp-follows` | cp may replace what has the name | copy, move, rename, make a folder: here and across disks; nothing is replaced: a name that is taken is said to be, though it was free when it was asked; replace: the old one is in the trash, with where it was (+1) |
| `mv-replaces` | mv may replace what has the name | copy, move, rename, make a folder: here and across disks; moved across disks, and the original could not go: both are there, and the record; nothing is replaced: a name that is taken is said to be, though it was free when it was asked (+4) |
| `old-lost` | what was to be replaced does not come back | whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `replace-early` | another is replaced though that was not asked for | nothing is replaced: a name that is taken is said to be, though it was free when it was asked; whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `trash-in-itself` | the trash can be put in the trash | trash: names that are taken, from another disk, and back again |
| `trash-open` | others can read the trash | for good: what could not go keeps its record; moved across disks, and the original could not go: both are there, and the record; replace: the old one is in the trash, with where it was (+3) |
| `record-gone` | a file that arrived in the trash loses its record | moved across disks, and the original could not go: both are there, and the record |
| `record-litter` | a file that stayed leaves a record | whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `full-no-trash` | a full disk is told as there being no trash | whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `erase-any` | what is not in the trash can go for good | trash: names that are taken, from another disk, and back again |
| `erase-mounts` | removing goes on into other file systems | for good: what could not go keeps its record; trash: names that are taken, from another disk, and back again |
| `stop-goes-on` | after a stop the next item is begun | whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `stop-fails` | a stop is told as a failure | whatever fails, and wherever it is stopped: nothing is lost, replaced or left half done |
| `record-first` | a record goes before its file | for good: what could not go keeps its record |
| `one-stops-all` | an item that fails keeps the next from being done | a folder cannot go into itself, by copying or moving; trash: names that are taken, from another disk, and back again |
| `said-raw` | a program's words are shown with what is in them | what a program says of a failure is said plainly, by the words it ends with |
| `fault-anywhere` | a file's name can look like a fault | what a program says of a failure is said plainly, by the words it ends with |
| `shift-anchor` | a range with Shift forgets where it began | selecting: with Shift, with Control, all, and the other button |
| `menu-one` | the menu on a selected row is for that row alone | a terminal: in the folder it was asked for on, else in the one that is shown; goldens: a folder, its menu, the questions, a text and the trash; selecting: with Shift, with Control, all, and the other button |
| `slow-double` | two slow clicks open | selecting: with Shift, with Control, all, and the other button |
| `other-double` | clicks on two rows open | selecting: with Shift, with Control, all, and the other button |
| `size-round` | 999 999 bytes are 1000 kB | sizes, and names cut to fit |
| `name-raw` | a name is drawn with what is in it | goldens: a folder, its menu, the questions, a text and the trash |
| `name-told-raw` | a name is told with what is in it | describe: a name is told as it is drawn, with what would not show spelled out |
| `address-raw` | a folder's name is drawn in the address with what is in it | the address: a folder's name is drawn and told with what would not show spelled out |
| `address-told-raw` | a folder's name is told in the address with what is in it | the address: a folder's name is drawn and told with what would not show spelled out |
| `address-typed-raw` | the address to change has the path as it is | the address, copied and pasted: hostile names come back as they are |
| `text-told-raw` | a text is told with what is in it | a file is looked at if it is text, and what is in it does nothing |
| `text-raw` | a text is drawn with what is in it | goldens: a folder, its menu, the questions, a text and the trash |
| `binary-shown` | a file with NULs is shown as text | a file is looked at if it is text, and what is in it does nothing |
| `device-read` | a device is read | a file is looked at if it is text, and what is in it does nothing |
| `erase-unasked` | what is in the trash goes for good without a question | deleting goes to the trash; for good only from there, and only after a yes; goldens: a folder, its menu, the questions, a text and the trash; hostile: keys, clicks and names at random; nothing is done for good unasked, and every picture is whole |
| `erase-default` | Enter is yes to deleting for good | a hidden name is taken too, and the trash hides nothing; deleting goes to the trash; for good only from there, and only after a yes; goldens: a folder, its menu, the questions, a text and the trash |
| `erase-any-answer` | Cancel deletes too | deleting goes to the trash; for good only from there, and only after a yes; hostile: keys, clicks and names at random; nothing is done for good unasked, and every picture is whole |
| `replace-default` | Enter is yes to replacing | goldens: a folder, its menu, the questions, a text and the trash; pasting: a name that is taken is asked about, one by one, and nothing begins before the last answer |
| `folder-replaced` | a folder can be replaced | pasting: a name that is taken is asked about, one by one, and nothing begins before the last answer |
| `skip-copies` | what is skipped is copied | a hidden name is taken too, and the trash hides nothing; pasting: a name that is taken is asked about, one by one, and nothing begins before the last answer |
| `hidden-untold` | a hidden name that is taken is not asked about | a hidden name is taken too, and the trash hides nothing |
| `trash-hides` | emptying the trash leaves hidden files, unsaid | a hidden name is taken too, and the trash hides nothing |
| `two-jobs` | a second job begins while one runs | deleting goes to the trash; for good only from there, and only after a yes |
| `deep-trash` | what is deeper in the trash can be changed | deleting goes to the trash; for good only from there, and only after a yes |
| `name-elsewhere` | a name being typed stays for another folder | a name being typed is given up when something else is done: it is never for another folder |
| `terminal-here` | a terminal opens in the folder shown, not in the one it was asked for on | a terminal gets the folder's name as it is, whatever is in it; the trash has none; a terminal: in the folder it was asked for on, else in the one that is shown |
| `terminal-trash` | a terminal opens in the trash | a terminal gets the folder's name as it is, whatever is in it; the trash has none |
| `terminal-safe` | a terminal gets a folder's name as it is shown | a terminal gets the folder's name as it is, whatever is in it; the trash has none |
| `terminal-silent` | a terminal that does not open is not told of | a terminal: in the folder it was asked for on, else in the one that is shown |
| `terminal-file` | a file's menu offers a terminal | a terminal: in the folder it was asked for on, else in the one that is shown |
| `menu-keeps` | what is selected stays so for a menu on the empty part | a terminal: in the folder it was asked for on, else in the one that is shown; hostile: keys, clicks and names at random; nothing is done for good unasked, and every picture is whole |
| `bad-name` | a name that will not do is used | names: a new folder, another name, and names that will not do |
| `bad-offered` | a name that cannot be typed is offered | names: a new folder, another name, and names that will not do |
| `close-leaves` | closing the window leaves the job alone | what goes wrong is told, with the name made safe; Stop stops |
| `moved-twice` | what was cut can be pasted again | pasting: a name that is taken is asked about, one by one, and nothing begins before the last answer |
| `failure-silent` | what went wrong is not told | what goes wrong is told, with the name made safe; Stop stops |
| `failure-raw` | the name in a failure is not made safe | what goes wrong is told, with the name made safe; Stop stops |
| `stale-reader` | scrolling a text repaints nothing | hostile: keys, clicks and names at random; nothing is done for good unasked, and every picture is whole |
| `button-keeps` | a button that was clicked keeps the keys | a click on a button leaves the keys with the files, and what goes leaves the next in its place |
| `jumps-up` | what goes leaves the first selected | a click on a button leaves the keys with the files, and what goes leaves the next in its place |
| `stays-reading` | keys change files while a text is shown | a file is looked at if it is text, and what is in it does nothing |

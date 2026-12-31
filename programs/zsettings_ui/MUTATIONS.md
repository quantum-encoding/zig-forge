# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned red (at most three
tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <empty dir>
```

Recorded 31 Dec 2026 with Zig 0.17.0: 16 mutations, 16 red.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `mount-twice` | a disk mounted in two places is two disks | mounts: disks alone, each once, with the folder's name as it is |
| `mount-all` | what is no disk is shown as one | mounts: disks alone, each once, with the folder's name as it is |
| `mount-spelled` | a folder's name stays spelled | goldens: each page, and a setting that was not saved; mounts: disks alone, each once, with the folder's name as it is; pages: by keys and by clicks, and what each says |
| `version-any` | any text is taken for a version | version: number and machine, and nothing from another text |
| `prefs-lost` | what else is in the file is lost | a settings file that could not be read, or would be too long to be read again, stays as it is; device sounds: on unless the file says otherwise, and the clock's line stays; settings: read, and set without touching what else is there (+1) |
| `prefs-twice` | a setting is added, not replaced | a settings file that could not be read, or would be too long to be read again, stays as it is; device sounds: on unless the file says otherwise, and the clock's line stays; settings: read, and set without touching what else is there (+1) |
| `noon-am` | noon is in the morning | the time of day, in 24 hours and in 12 |
| `midnight-0` | midnight is 0:00 AM | the time of day, in 24 hours and in 12 |
| `full-calm` | a full disk looks as any | goldens: each page, and a setting that was not saved |
| `choice-again` | what is set can be chosen again | the clock's format: kept in the user's file, beside what else is there, and shown at once |
| `saved-stale` | a setting is changed in the file as it was | a settings file that could not be read, or would be too long to be read again, stays as it is; the clock's format: kept in the user's file, beside what else is there, and shown at once |
| `unsaved-silent` | a setting that was not saved is not told of | a settings file that could not be read, or would be too long to be read again, stays as it is; goldens: each page, and a setting that was not saved; the clock's format: kept in the user's file, beside what else is there, and shown at once |
| `unread-lost` | one setting is written over a file that could not be read | a settings file that could not be read, or would be too long to be read again, stays as it is |
| `too-long` | the file grows until it cannot be read | a settings file that could not be read, or would be too long to be read again, stays as it is |
| `zone-west` | west of Greenwich is east | time: another day by the zone, west of Greenwich, and a clock that was never set |
| `used-free` | the bar shows what is free | goldens: each page, and a setting that was not saved; pages: by keys and by clicks, and what each says |

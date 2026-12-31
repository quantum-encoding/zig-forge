# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the suite and records what turned red (at most three
tests are named). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <empty dir>
```

Recorded 31 Dec 2026 with Zig 0.17.0: 27 mutations, 27 red. The `ask-`, `answer-` and `pick-` rows, `new-stale` and
`low-window` are of the same day, ReleaseSafe: 9 mutations, 9 red. The two `describe-` rows were added and run that day.

| mutation | what breaks | tests that turned red |
|---|---|---|
| `mount-twice` | a disk mounted in two places is two disks | mounts: disks alone, each once, with the folder's name as it is |
| `mount-all` | what is no disk is shown as one | mounts: disks alone, each once, with the folder's name as it is |
| `mount-spelled` | a folder's name stays spelled | goldens: each page, and a setting that was not saved; mounts: disks alone, each once, with the folder's name as it is; pages: by keys and by clicks, and what each says |
| `version-any` | any text is taken for a version | version: number and machine, and nothing from another text |
| `prefs-lost` | what else is in the file is lost | a settings file that could not be read, or would be too long to be read again, stays as it is; device sounds: on unless the file says otherwise, and the clock's line stays; settings: read, and set without touching what else is there (+1) |
| `prefs-twice` | a setting is added, not replaced | a settings file that could not be read, or would be too long to be read again, stays as it is; device sounds: on unless the file says otherwise, and the clock's line stays; display scale: in the user's file, and by the file (+2) |
| `noon-am` | noon is in the morning | the time of day, in 24 hours and in 12 |
| `midnight-0` | midnight is 0:00 AM | the time of day, in 24 hours and in 12 |
| `full-calm` | a full disk looks as any | goldens: each page, and a setting that was not saved |
| `choice-again` | what is set can be chosen again | the clock's format: kept in the user's file, beside what else is there, and shown at once |
| `saved-stale` | a setting is changed in the file as it was | a settings file that could not be read, or would be too long to be read again, stays as it is; the clock's format: kept in the user's file, beside what else is there, and shown at once |
| `unsaved-silent` | a setting that was not saved is not told of | a settings file that could not be read, or would be too long to be read again, stays as it is; goldens: each page, and a setting that was not saved; the clock's format: kept in the user's file, beside what else is there, and shown at once |
| `unread-lost` | one setting is written over a file that could not be read | a settings file that could not be read, or would be too long to be read again, stays as it is |
| `too-long` | the file grows until it cannot be read | a settings file that could not be read, or would be too long to be read again, stays as it is |
| `gate-down` | a route that is not in use is the gateway | network: the gateway, the name server and the mask, as Linux writes them |
| `gate-net` | a network's own route is the gateway | network: the gateway, the name server and the mask, as Linux writes them |
| `gate-turned` | the gateway's numbers are the other way round | goldens: each page, and a setting that was not saved; network: the gateway, the name server and the mask, as Linux writes them; pages: by keys and by clicks, and what each says |
| `mask-holes` | any mask is a length | network: the gateway, the name server and the mask, as Linux writes them; network: what is not known is said, or left out |
| `cable-out` | a card with no cable looks connected | goldens: each page, and a setting that was not saved; network: what is not known is said, or left out; pages: by keys and by clicks, and what each says |
| `sound-none` | a switch for sounds that nothing makes | device sounds: no control where nothing makes them |
| `scale-silent` | nothing says that a scale is too large | display scale: one that is too large for the display is said to be |
| `other-screen` | the console's size is taken for another display's | display scale: one that is too large for the display is said to be; the display's size, only where the desktop is on the console's display |
| `scale-any` | any number is a scale | display scale: in the user's file, and by the file |
| `scale-narrow` | a scale leaves no room across | a scale leaves room on the screen, whatever is asked for |
| `scale-low` | a scale leaves no room from top to bottom | a scale leaves room on the screen, whatever is asked for |
| `zone-west` | west of Greenwich is east | time: another day by the zone, west of Greenwich, and a clock that was never set |
| `used-free` | the bar shows what is free | goldens: each page, and a setting that was not saved; pages: by keys and by clicks, and what each says |
| `describe-below` | a line is said to be where the first one is | describe: the open page as it is shown, and what is set |
| `describe-set` | all of a few are said to be set | describe: the open page as it is shown, and what is set |
| `ask-set` | what is set already is asked for | time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them |
| `ask-twice` | it is asked for again before there is an answer | time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them |
| `ask-other` | the page of one asks for the other | time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them; time zone and keyboard: why there was no change |
| `answer-stray` | an answer that nobody waits for is shown | hostile: keys, clicks and odd facts at random; every picture is whole; time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them |
| `answer-ends` | after an answer nothing can be asked for | hostile: keys, clicks and odd facts at random; every picture is whole; time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them; time zone and keyboard: why there was no change |
| `pick-lost` | after a no the one that was wanted is not selected any more | time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them |
| `pick-hidden` | what is selected is out of sight, or the first are | goldens: each page, and a setting that was not saved; time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them; time zone and keyboard: one that is in no list, or not known, is no other; the button stays in a low window |
| `new-stale` | the page says another one is the new one | goldens: each page, and a setting that was not saved; time zone and keyboard: asked for once by the button, never by the list, and shown as the machine has them |
| `low-window` | the button is out of a low window | goldens: each page, and a setting that was not saved; hostile: keys, clicks and odd facts at random; every picture is whole |

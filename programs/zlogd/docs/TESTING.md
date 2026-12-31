# How zlogd is tested

- Messages: the examples of RFC 5424 and RFC 3164, the kernel's `/dev/kmsg` example, and
  datagrams captured from util-linux `logger` and glibc `syslog(3)` ([vectors](../vectors/README.md)).
- Crashes, simulated: the log cut at every byte of every write; at every operation with
  rotation; with every unsynced sector kept, lost, zeroed or garbled at random; and cut again
  during recovery.
- Crashes, real: QEMU killed while messages pour in, then booted again on the same ext4 disk. All
  synced entries were there and the log verified. No cut in these runs happened to leave a torn
  write; those are covered by the simulation and by a torn tail made by hand in the live test.
- Giving up root, the kernel's credentials, and `/dev/kmsg` compared record by record with
  another reader, in the same VM.
- Fuzzing: random and mutated input for every parser and for whole segment files.
- Hostile senders, damaged files and a disk that fills up, against the running programs, checked by
  readers that share no code with them (`tools/fuzz_senders.py`, `tools/fuzz_damage.py`).
- The order of the two logs: pairs written by a program that shares no code with zlogd, with several
  boots and wrong clocks (`tools/fuzz_merge.py`).
- 129 deliberate defects ([MUTATIONS.md](../MUTATIONS.md)). [AUDIT.md](../AUDIT.md) is a second look by someone else.

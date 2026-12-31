# zig_fs_image after a power cut

Neither FAT nor exFAT has a journal, but the order of the writes decides what a power cut can do. Here nothing
on the disk ever refers to a cluster that is not written and allocated, and no cluster is let
go before what referred to it is gone; the device is flushed between those steps. This takes for
granted that the device writes a sector of 512 bytes whole or not at all, and that a flush
means what it says. Everything else may be lost or reordered.

After a power cut at any moment:

- Files and directories that were not being changed are whole.
- `writeFile` leaves the old contents or the new ones, so there has to be room for both.
  `makeDir` and `remove` happen or do not. `rename` too, except that a file that had to be copied can
  be there under both names, each with all its contents.
- `write` and `resize` work in place: the file itself may be a mixture of old and new.
- What can be left over is clusters that belong to nothing, a chain longer than its file,
  parts of a long name without a file, a wrong count of free clusters, copies of the FAT that
  differ, and the mark "not cleanly unmounted". `fsck.fat -a` and `zfsimg check -y` clean
  that up. With exFAT it is clusters that belong to nothing, a chain longer than its file, entries
  of a set whose first one is gone, and the mark. `zfsimg check -y` cleans that up; `fsck.exfat`
  accepts it, but does not give the clusters back.

FAT cannot change two sectors at once, so a directory can only be renamed if the new entry
fits into the sector of the old one, and cannot be moved to another parent. That is
`error.NotAtomic`, unless the caller asks for it with `.unordered = true`. exFAT is the same.

FAT12 packs an entry into 12 bits, and one in 512 lies in two sectors. Such an entry is never
changed while a file depends on it: the file is copied instead.

An exFAT file is a set of 3 to 19 entries under one checksum. This library puts each set where one
sector has all of it, or for names of more than 210 characters at least the first two entries, so
that one write changes it. Other drivers put them anywhere. If the first two entries lie in
two sectors, a change is made by giving both states the same checksum, with reserved bytes.
For about two changes in nine that is impossible: `error.NotAtomic`, and nothing is
changed. `Options.unordered` (`--unordered`) makes them anyway.

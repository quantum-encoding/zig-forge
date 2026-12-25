# How zpkg and zigit could use zig_delta

Nothing of this is built. It is a proposal to those who own the two programs.

## zpkg: smaller downloads

A `.zpk` is an uncompressed ustar archive, and TUF's signed targets metadata has its length and
SHA-256. Two rules of zpkg shall stay as they are:

1. What is unpacked is exactly the package that was signed.
2. No decompressor sees bytes that nobody signed.

### Repository

`zpkg-repo publish` makes patches from the last few versions of a package to the new one, and
publishes each as a target of its own, with length and SHA-256 like any target. A patch that is
not clearly smaller than the package is left out. The signed entry of the new package says
which patches there are, in its `custom` part:

    "deltas": [{"from": "<SHA-256 of the old .zpk>", "target": "hello-1.0.0-1.1.0-x86_64.zdelta"}]

A client that does not know `deltas` does not look at it.

### Machine

1. Resolve the new package as today. Its length L and hash H come from signed metadata.
2. Look for a patch from a version that is installed. The old package need not be kept: packages
   are reproducible, so packing its directory in the store again gives the same bytes. The
   applier hashes them before it uses them, and refuses if a file was changed.
3. Fetch the patch as any target: length and hash are checked against the signed metadata
   **before** the applier sees a byte. That keeps rule 2.
4. Apply with `expected = {L, H}` and `result_max = L` into the file that a download would go
   to. It counts only once `apply` says `done`, which is after its hash was found to be H.
   That keeps rule 1: the signature is over the result, and the patch is only a way to get it.
5. If anything fails, fetch the whole package. A patch can never be the reason that an update
   is not possible, and a repository can drop patches at any time.

After a power cut there is no more to do than after a cut download: the file has no use until
its hash was checked.

Costs: the old package has to be readable at any place, so it is packed into a temporary file
or read through a map of its members. The applier needs about 17 MiB. zpkg allows packages of
2 GiB; a patch can be made only for files that fit the memory of the publisher's machine
(README.md has the figures).

What it does not change: rollback protection, expiry and thresholds are TUF's and are over
before step 2. The hashes inside the patch are not a proof of anything and are not used as one.

Whether the applier may be among the code that zpkg trusts is for its owner to decide. It
adds the decoders of zig_zstd and zig_delta. A smaller step is to keep them in a process
without rights that only writes the result, since the result is checked by its hash anyway.

## zigit

**Merge.** `text.merge` can take the place of `src/diff/diff3.zig`. It gives the text and the
number of conflicts, knows git's three styles, favors, marker sizes and labels, takes files
without a newline at the end and with CR LF as they are, and refuses binary files. Labels are
the names of the branches. `merge.conflictStyle` and the attributes `merge` and
`conflict-marker-size` map onto its options.

**Packs.** Git's own deltas (copy and insert, in OFS_DELTA and REF_DELTA objects) are another
format, which the protocol and all other programs require. zdelta cannot stand in for them. The
suffix array of `src/suffix.zig` could find better matches for them than a table of blocks;
nobody measured that.

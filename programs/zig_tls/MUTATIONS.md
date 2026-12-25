# Mutation tests

Each mutation breaks one rule in a private copy of the source and runs the whole suite there;
the table says which tests turned red. A mutation that does not compile counts as a failure of
the tool, not as caught. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work-dir>      # from programs/zig_tls
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0: 61 mutations, 61 red. The run was
made in two parts (the machine was shared), with the same sources.

The first complete run found gaps, since closed:

- Five rules had no test: answering with an extension the client did not offer, dropping queued
  events after a failure, wiping secrets after a failure, bytes after the supported_versions
  list, and an X25519 share one byte too long. Each now has a case.
- `early-data-grace` was an equivalent mutant, because two conditions ended the tolerance for
  early data. One was removed and the other is tested.
- Three snippets left a parameter unused and did not compile; they now keep it alive.


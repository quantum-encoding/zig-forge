# variable_tester

Tries many inputs against one test function, on all cores of a machine or on several machines.

On one machine, `forge` goes through a range of numbers or the lines of a file:

```sh
zig build -Doptimize=ReleaseFast
zig-out/bin/forge --test prime --range 1 1000000
zig-out/bin/forge --test compression --file benchmark_data/simple_formulas.txt --verbose
```

Tests: `numeric` (the default), `compression`, `prime`. `--threads N` sets the threads, `--stop-on-find` ends at the
first hit.

On several machines, `queen` hands out the numbers and `worker` tries them with a test library:

```sh
zig-out/bin/queen --lib ./zig-out/lib/libtest_compression.so --start 0 --end 10000000
zig-out/bin/worker --queen 192.0.2.10
```

The library must be at the same path on each worker. On macOS its name ends in `.dylib`. Queen and workers talk over TCP
port 7777 without a login, and a worker loads the library that the queen names: use them only on a network that you
trust.

A test of your own is a shared library with the functions in `src/test_interface.zig`. `zig build run` shows a demo,
`zig build test` runs the tests, `zig build bench` measures.

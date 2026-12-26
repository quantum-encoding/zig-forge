#!/usr/bin/env python3
"""How long a guest can work for its fuel: slow.py WASM WAT2WASM [FUEL]
One guest for each kind of instruction that does more than others."""
import os, subprocess, sys, tempfile, time
wasm, wat2wasm = sys.argv[1:3]
fuel = sys.argv[3] if len(sys.argv) > 3 else "200000000"
I = '(import "wasi_snapshot_preview1" '
W = I + '"fd_write" (func $w (param i32 i32 i32 i32) (result i32)))'
wide = "(type $w (func (param " + "i64 " * 1000 + ") (result " + "i64 " * 1000 + ")))"
k = "(i64.const 1)" * 1000
loops = {
    "br": ("", ""),
    "arithmetic": ("", "(i64.store (i32.const 8) (i64.div_u (i64.load (i32.const 0)) (i64.const 3)))"),
    "f64.nearest": ("", "(drop (f64.nearest (f64.const 2.5)))"),
    "memory.fill": ("", "(memory.fill (i32.const 0) (i32.const 1) (i32.const 16777216))"),
    "memory.fill 63": ("", "(memory.fill (i32.const 0) (i32.const 1) (i32.const 63))"),
    "memory.copy": ("", "(memory.copy (i32.const 1) (i32.const 0) (i32.const 16777215))"),
    "memory.copy 63": ("", "(memory.copy (i32.const 1) (i32.const 0) (i32.const 63))"),
    "memory.grow 0": ("", "(drop (memory.grow (i32.const 0)))"),
    "memory.grow 1": ("", "(drop (memory.grow (i32.const 1)))"),
    "table.grow 1": ("(table 1 funcref)", "(drop (table.grow (ref.null func) (i32.const 1)))"),
    "table.copy": ("(table 900000 funcref)", "(table.copy (i32.const 1) (i32.const 0) (i32.const 899999))"),
    "call": ("(func $f)", "(call $f)"),
    "call with 50,000 locals": ("(func $f (local " + "i64 " * 50000 + "))", "(call $f)"),
    "call of 1000 values": (wide + f"(func $f (type $w) {''.join(f'(local.get {i})' for i in range(1000))})", f"{k} (loop (type $w) (call $f) (br 0)) unreachable"),
    "call_indirect of 1000 values": (wide + f"(table funcref (elem $f)) (func $f (type $w) {''.join(f'(local.get {i})' for i in range(1000))})", f"{k} (loop (type $w) (call_indirect (type $w) (i32.const 0)) (br 0)) unreachable"),
    "br of 1000 values": (wide, f"{k} (loop (type $w) (br 0)) unreachable"),
    "fd_write of nothing": (W, "(drop (call $w (i32.const 1) (i32.const 0) (i32.const 0) (i32.const 64)))"),
    "fd_write of 1024 nothings": (W, "(drop (call $w (i32.const 1) (i32.const 1024) (i32.const 1024) (i32.const 64)))"),
    "fd_write of 1 byte": (W + '(data (i32.const 1028) "\\01")', "(drop (call $w (i32.const 1) (i32.const 1024) (i32.const 1) (i32.const 64)))"),
    "random_get": (I + '"random_get" (func $r (param i32 i32) (result i32)))', "(drop (call $r (i32.const 0) (i32.const 1048576)))"),
    "clock_time_get": (I + '"clock_time_get" (func $c (param i32 i64 i32) (result i32)))', "(drop (call $c (i32.const 0) (i64.const 0) (i32.const 0)))"),
}
with tempfile.TemporaryDirectory() as d:
    for name, (top, body) in loops.items():
        wat = f'(module {top if "import" in top else ""} (memory 256 4096) {"" if "import" in top else top} (func (export "_start") (loop {body} (br 0))))'
        open(d + "/a.wat", "w").write(wat)
        subprocess.run([wat2wasm, d + "/a.wat", "-o", d + "/a.wasm"], check=True)
        t = time.time()
        p = subprocess.run([wasm, "run", "--fuel", fuel, d + "/a.wasm"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        t = time.time() - t
        print(f"{name:30} {t:6.2f} s  {t / int(fuel) * 1e9:6.1f} ns a unit  {p.stderr.decode().strip().splitlines()[-1][-60:]}", flush=True)

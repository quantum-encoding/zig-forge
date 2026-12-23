#!/usr/bin/env python3
"""What libxkbcommon gives for every key of the evdev "us" layout: the anchor for keymap.zig.

    python3 -I tools/xkb_anchor.py <libxkbcommon.dylib|.so> <xkb config root> > src/testdata/xkb-us.txt

Each line: evdev key code, modifier mask (1 Shift, 2 Lock, 4 Control, 8 NumLock), keysym in
hex, and the UTF-8 bytes in hex ("-" for none). Keys with no symbol are left out.
"""
import ctypes
import sys


class Names(ctypes.Structure):
    _fields_ = [(n, ctypes.c_char_p) for n in ("rules", "model", "layout", "variant", "options")]


def main():
    lib = ctypes.CDLL(sys.argv[1])
    for name in ("xkb_context_new", "xkb_keymap_new_from_names", "xkb_state_new"):
        getattr(lib, name).restype = ctypes.c_void_p
    ctx = ctypes.c_void_p(lib.xkb_context_new(1))  # XKB_CONTEXT_NO_DEFAULT_INCLUDES
    if not lib.xkb_context_include_path_append(ctx, sys.argv[2].encode()):
        sys.exit("cannot use the config root")
    names = Names(b"evdev", b"pc105", b"us", b"", b"")
    keymap = ctypes.c_void_p(lib.xkb_keymap_new_from_names(ctx, ctypes.byref(names), 0))
    if not keymap:
        sys.exit("no keymap")
    lib.xkb_keymap_mod_get_index.restype = ctypes.c_uint32
    idx = [lib.xkb_keymap_mod_get_index(keymap, n) for n in (b"Shift", b"Lock", b"Control", b"Mod2")]
    lib.xkb_state_key_get_one_sym.restype = ctypes.c_uint32
    buf = ctypes.create_string_buffer(64)
    print("# libxkbcommon, rules evdev, model pc105, layout us; made by tools/xkb_anchor.py")
    print("# code mods keysym utf8")
    for code in range(1, 128):
        for m in range(16):
            state = ctypes.c_void_p(lib.xkb_state_new(keymap))
            pressed = sum(1 << idx[i] for i in (0, 2) if m >> i & 1)
            locked = sum(1 << idx[i] for i in (1, 3) if m >> i & 1)
            lib.xkb_state_update_mask(state, pressed, 0, locked, 0, 0, 0)
            sym = lib.xkb_state_key_get_one_sym(state, code + 8)
            n = lib.xkb_state_key_get_utf8(state, code + 8, buf, 64)
            lib.xkb_state_unref(state)
            if sym:
                print("%d %d %x %s" % (code, m, sym, buf.raw[:n].hex() or "-"))


main()

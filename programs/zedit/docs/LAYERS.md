# Layers of zedit

`src/core.zig` (module `zedit_core`) is the text buffer, undo, Unicode, regular expressions,
search, and the save and recovery protocols. It makes no OS calls: the caller passes allocators,
a file system (`src/fs.zig`) and random numbers; `zig build freestanding` compiles it for
`x86_64-freestanding` and `aarch64-freestanding`. `src/editor.zig` and `src/view.zig` turn events
into edits and cells; `src/os.zig` is the one file with system calls (libSystem on macOS).

The buffer is a piece tree over blocks that never change. An edit, "which line is this" and
"where does line N start" take logarithmic time plus a scan of at most 64 KiB; undoing a large
deletion moves descriptors, not text.

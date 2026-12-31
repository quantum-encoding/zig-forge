# claude-shepherd

Watches the Claude Code sessions on a Linux machine and lists them, in the terminal and in a GNOME panel.

```sh
zig build
zig-out/bin/claude-shepherd -f       # in the foreground; -d in the background
zig-out/bin/shepherd status
zig-out/bin/shepherd logs -f
```

The daemon reads the log that Chronos writes (`CHRONOS_LOG_PATH`). `claude-shepherd-ebpf` finds sessions with an eBPF
program in place of that, and needs root; `zig build bpf` compiles that program. `gnome-extension/install.sh` installs
the panel.

**It watches and does not control.** `shepherd queue`, `approve`, `deny`, `approve-all`, `policy add`, `response`
and `kill` are not finished: the daemon does not receive them, though the command prints a tick. The policy only
marks requests in the list; it stops no command. Use Claude Code's own permission settings for that.

`zig build test` runs the tests. The eBPF program is under GPL-2.0.

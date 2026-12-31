# chronos-installer

Installs Chronos, which records the work of AI agents in Git: one small commit for each tool call, folded into one
clean commit when you push.

```sh
./install.sh          # Linux and macOS; into ~/.local/bin
```

It builds the tools with Zig and adds a hook to `~/.claude/settings.json`, after a backup. `--no-wire-hook` leaves
the settings alone. Nothing is recorded until you turn it on in a repository. `./uninstall.sh` takes it out again.

`./install-daemon.sh` adds an optional background service, on Linux only.

Requirements, options and how to turn it on: [INSTALL.md](INSTALL.md).

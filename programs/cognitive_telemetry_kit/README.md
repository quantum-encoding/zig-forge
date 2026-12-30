# cognitive_telemetry_kit

Records what a coding agent does in a repository: a small git commit after each tool call, and a signed log of all
calls in which a later change shows. It knows Claude, Grok, Codex and Gemini.

```sh
zig build            # everything that fits this system, into ../../zig-out/bin
zig build test
```

## Parts

| Part | |
|---|---|
| [chronos-hook](chronos-hook) | Runs after each tool call: commits the changes and reports the call to the log |
| [chronos-ledger](chronos-ledger) | The library of the log: hash chain, ML-DSA-65 signatures, C header, Rust and Swift packages |
| `ledger-daemon` | Receives the calls and writes the log. It alone holds the signing key |
| `ledger-verify` | Checks a log and reports suspicious sequences; exit code 2 for a serious one |
| [cognitive-tools](cognitive-tools) | Search, statistics and CSV export of the recorded states (Linux) |
| `cognitive-ingest` | Copies the states into SurrealDB |
| `libcognitive-capture`, `get-cognitive-state` | Read the agent's status line on macOS |
| `src/`, `cognitive-state-server`, `sentinel-cockpit-extension` | The older way on Linux, with eBPF and GNOME. Not maintained; see [src/LEGACY.md](src/LEGACY.md) |

## Commits after each tool call

The hook commits only in a repository that has asked for it, and only if that has a `.gitignore`: it runs
`git add .`, so everything else in the folder goes in.

```sh
git config chronos.enabled true      # in the repository
git config chronos.enabled false     # to stop
```

`chronos-hook/chronos-push -m "message"` folds these commits into yours and pushes the result.
[chronos-hook/README.md](chronos-hook/README.md) shows how to connect the hook to an agent.

## The log

```sh
export CHRONOS_LEDGER_OUT=$HOME/ledger/ledger.ndjson CHRONOS_LEDGER_KEY=$HOME/ledger/key
mkdir -p $HOME/ledger && ledger-daemon      # makes the key on the first start
ledger-verify                               # in another terminal, with the same CHRONOS_LEDGER_OUT
```

Without these variables the log goes to `/tmp/chronos-ledger.ndjson`. Calls made while the daemon is not running
are not recorded. [chronos-ledger/DESIGN.md](chronos-ledger/DESIGN.md) has the format and what it protects against.

## License

GNU General Public License v3.0 or later ([LICENSE-GPL](LICENSE-GPL)) or, for commercial use, integration into proprietary
systems and use by Anthropic PBC, a commercial license ([LICENSE-COMMERCIAL](LICENSE-COMMERCIAL)).

Richard Tune / Quantum Encoding Ltd, info@quantumencoding.io

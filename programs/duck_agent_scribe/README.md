# duck_agent_scribe

`duckagent-scribe` keeps a record of coding agents that you start: one folder for each agent, with a manifest in
JSON and a text log for each turn, under `~/eternal-logs/agents-crucible/`. It starts no agents itself; your
script calls it.

| Command | Effect |
|---|---|
| `init` | Create an agent log directory + `manifest.json` (status `RUNNING`) and `init.log`. Supports retries via `--retry-number`. |
| `log` | Append a turn message to `turn-NNN.log` for an existing agent. |
| `complete` | Write `result.log` and update the agent's `manifest.json` `execution.status` to `SUCCESS`/`FAILED` with a `completed_at` timestamp. |
| `batch-complete` | Write a batch-level `manifest.json` with total/succeeded/failed counts and a computed success rate. |
| `query` | Scan all (or one) batch, filter by agent id / status, and print a table of matching manifests. |
| `lineage` | Print the retry chain (Initial, Retry-1, …) for one agent, sorted by retry number. |
| `version` | Print the tool version. |

Times are UTC. The files are plain text that anybody can change who can write to the folder.

## Example

```sh
duckagent-scribe init --agent-id 001 --batch-id batch-20251024-140812 \
  --task "Write blog post" --provider grok --max-turns 50 \
  --retry-number 0 --pid 12345

duckagent-scribe log --agent-id 001 --batch-id batch-20251024-140812 \
  --turn 1 --message "Started task"

duckagent-scribe complete --agent-id 001 --batch-id batch-20251024-140812 \
  --status SUCCESS --turns-taken 1 --tokens-used 3986

duckagent-scribe query --batch-id batch-20251024-140812 --status FAILED
duckagent-scribe lineage --agent-id 001 --batch-id batch-20251024-140812
```

`zig build` makes `zig-out/bin/duckagent-scribe`; `zig build test` runs the tests.

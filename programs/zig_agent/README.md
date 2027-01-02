# zig_agent

zig_agent is a pure-Zig agent runtime: it sends a conversation to a model endpoint (Anthropic
Messages, OpenAI Responses or chat completions, Gemini Interactions or `generateContent`, or the
Quantum gateway; the base URL says which), streams the reply, runs the tools the
model calls under the operator's permissions, and reports every step to its host as JSON events.

It is a library first (`src/root.zig`, module `zig_agent`), with a C ABI (`libzig_agent.a` +
`include/zig_agent.h`), a thin headless CLI (`zig-agent`), and a self-test (`zig-agent-selftest`).
What it does is fixed by `spec/` (00–12) and held to the 37 recorded scenarios in `conformance/`.
No C source, no `@cImport`; HTTP is `http_sentinel`'s promoted `HttpClient`.

## Build

```sh
zig build                       # zig-agent, zig-agent-selftest, the replayer, libzig_agent.a
zig build test                  # unit tests
python3 tools/wires_e2e.py zig-out/bin/zig-agent   # the three newer wires over loopback; 12/12
zig build conformance           # replay all 37 scenarios on 127.0.0.1:0; prints 37/37
zig build -Dtarget=x86_64-linux-none -Doptimize=ReleaseSafe    # static, no libc
zig build -Dtarget=aarch64-linux-none -Doptimize=ReleaseSafe   # static, no libc
zig build -Dtarget=aarch64-macos.26.0 -Doptimize=ReleaseSafe   # links libSystem
```

Builds with the forge's patched Zig 0.17.0 (`scripts/patch-zig-0.17.sh`), which `http_sentinel` needs.
`zig-agent-selftest` takes no arguments, touches nothing beyond loopback and `$TMPDIR` (else
`/tmp`), replays six embedded scenarios and prints `SELFTEST PASS` (exit 0) or `SELFTEST FAIL`.

## CLI

```sh
zig-agent --base-url URL --model M [--api-key-env VAR] [--effort LEVEL] \
          [--api-format openai|responses|anthropic|interactions|gemini|quantum] \
          [--tools none|ro|rw|yolo] [--approvals reject|park] [--allow RULE]... [--deny RULE]... \
          [--db DIR|none] [--session ID] [--events FILE] [--json] [--cwd DIR] PROMPT
zig-agent ... --session ID --confirm-action ACTION --decision approve|deny   # resume a parked card
```

The URL picks the provider, its wire and its key variable:

```sh
zig-agent --base-url https://api.anthropic.com --model claude-opus-5-6 "…"                  # Messages
zig-agent --base-url https://api.openai.com --model gpt-6.3-astra "…"                       # Responses
zig-agent --base-url https://generativelanguage.googleapis.com --model gemini-3.8-flash "…" # Interactions
zig-agent --base-url https://api.quantumencoding.ai --model gemini-helium "…"               # Quantum
zig-agent --base-url http://127.0.0.1:11434/v1 --model llama "…"                            # chat completions
```

The whole table is `spec/05-dialects.md` §8.

Exit 0 on a finished turn, 1 on an error or an unfinished turn, 2 on a usage error, 3 when a card is
parked (`--approvals park`). `--events` writes one JSON event per line (spec 01); `--json` prints the
result object. `--db DIR` keeps one append-only log per session, `DIR/<id>.jsonl`.
A rule is `TOOL` or `TOOL: ARGUMENT`, with `*` and `?`; deny wins. `--tools ro --allow 'web_page: https://ziglang.org/*'`
lets a read-only run read that site. A rule that can name no tool ends the run with exit 2.

The tools: `read_file`, `write_file`, `edit_file`, `glob`, `grep`, `list_dir`, `run_command`, `outline` (what source
code declares, by `zig_lens`), `todo_write` (the visible task list), `web_page` (one page of the public web as text, by
`zbrowse`'s HTML parser; never an address of this computer or its network) and, in the command line
program with `--base-url`, `helper` (up to four read-only agents at once; their cost counts towards `--max-cost`).
`--deny helper` turns helpers off.
`run_command` takes `{"argv": [...]}` or `{"pipeline": [[...], [...]]}`, never a string, and runs no
shell.

## Host interface (Zig)

The runtime reads no environment, no home directory and no clock of its own; a host passes all of
it in. Everything below is in `src/host.zig` and `src/agent.zig`.

```zig
const za = @import("zig_agent");

var transport: za.transport.Transport = undefined;      // must not move after init
transport.init(gpa, za.host.native_clock);              // HTTP over http_sentinel, poll + wake pipe
var logs: za.host.DirLogs = .{ .gpa = gpa, .dir = "/path/to/sessions" };

const host: za.host.Host = .{
    .clock = za.host.native_clock,          // wall + monotonic ns
    .random = za.host.native_random,        // ids, nonces
    .http = transport.http(),               // or your own za.host.Http
    .events = .{ .ctx = me, .deliver = onEvent },  // fn (ctx, *const Event, json_line) void
    .session_log = logs.log(),              // or null: the session lives in memory
};
const agent = try za.Agent.create(gpa, host, .{
    // ep = try za.endpoint.resolve(arena, "https://api.anthropic.com", null)
    .endpoint = .{ .dialect = ep.dialect, .base_url = ep.base_url, .key = key },
    .model = "…",
    .system_prompt = null,                  // za.context.section() builds the context-file section
});
defer agent.destroy();
agent.tier = .ro;                           // none | ro | rw | yolo
agent.rules = rules;                        // za.permissions.Rules (deny / allow)
try agent.addTool(client_tool);             // za.tools.Tool with .class = .client
// builtins: za.builtins.register(&registry, arena, &ctx) with a za.workspace.Workspace

const out = try agent.send(null, "Summarise notes.txt");   // blocks until `done`
// a `action_staged` or `client_tool` event leaves the turn awaiting_confirmation:
_ = try agent.confirm(agent.sessionId().?, action_id, .{ .confirm = .{} });
```

| Call | Thread | What it does |
|---|---|---|
| `Agent.create(gpa, host, Options)` / `destroy()` | any | One agent per conversation; no global state, many per process |
| `addTool(Tool)` | before `send` | Client tool (host-executed) or a builtin |
| `send(session_id?, text) !Outcome` | the host's turn thread | Runs a turn to `done`; `error.Busy` while one runs |
| `confirm(session_id, action_id, Decision) !ConfirmOutcome` | the turn thread | Answers a card / client tool and resumes |
| `steer(text)` | any thread | Queued; folded in before the next model call |
| `cancel()` | any thread | Closes the stream, kills a running command; the turn ends `error` / `Cancelled.` |
| `takePendingSteer(gpa)` | any thread | Steers not yet folded, queue emptied |
| `abandonPending()` | the turn thread | Resolves every waiting card as abandoned |

Events reach `host.events.deliver` on the turn thread, each with its exact JSON line (spec 01 §2).
One thread is enough: every read polls its socket together with the agent's wake pipe, so a
`cancel` from another thread, or from a signal handler (it is an atomic store and a pipe write),
ends a blocked read at once; signals are not relied on to interrupt `poll` or `read`. A host owns
its session logs: exactly one writer per log, by construction; no file locks.

## C ABI

`include/zig_agent.h` documents it: `agent_create(config_json, cb, user_data)`, `agent_send`,
`agent_confirm`, `agent_steer`, `agent_cancel`, `agent_take_pending_steer`,
`agent_abandon_pending`, `agent_destroy`, `agent_last_error`, `agent_free_string`. Return codes 0
ok, 1 bad request, 2 busy, 3 refused, 4 cancelled. The six `ffi_*` scenarios drive it through
`conformance/ffi_driver.zig`, a Zig port of `conformance/harness/ffi_driver.c`.

## Layout

| Path | What |
|---|---|
| `src/os.zig` | Every syscall: `std.c` on Apple, raw `std.os.linux` syscalls on Linux |
| `src/transport.zig` | `HttpClient` driven through a poll-before-every-read `std.Io` |
| `src/dialects.zig`, `src/stream.zig`, `src/xml.zig` | Wire encodings, SSE / line decoding, XML tool-call recovery |
| `src/agent.zig` | The loop: retries, tool rounds, approvals, guards, compaction orchestration |
| `src/guard.zig`, `src/permissions.zig` | Command guard, deny/allow rules, tier matrix, consent cards |
| `src/compaction.zig`, `src/session.zig` | Windows, tiers 1–2, handoff; the append-only session log |
| `src/builtins.zig`, `src/exec.zig`, `src/workspace.zig` | File tools, `run_command`, path policy |
| `src/pricing.zig`, `src/adk.zig`, `src/events.zig` | Cost, the ADK translator, event serialisation |
| `src/ffi.zig` | The C ABI |
| `conformance/replay.zig` | Scripted provider + comparator (`zig build conformance`) |
| `DECISIONS.md`, `MUTATIONS.md` | Choices where the spec left room; mutation evidence for the anchors |

# Decisions

Where the spec or the brief left a choice open: the question, the choice, why. One line each.

| Question | Choice | Why |
|---|---|---|
| `postSseStream` or the client underneath it? | Drive `HttpClient.initWithIo`'s public `std.http.Client` and frame with `http_sentinel.sse.Parser` | `postSseStream` reports neither the status before the body, `Retry-After` nor `X-QAI-Request-Id`, and reads without the wake pipe; the promoted surface is still the one used |
| How does one thread see `cancel` during a blocked read? | `std.Io.Threaded.init_single_threaded` wrapped by an Io whose net read polls the socket and the agent's wake pipe (≤ 200 ms ticks) before every read | Zigix: signals do not interrupt `poll`/`read`, `O_NONBLOCK` is not relied on |
| HTTPS trust anchors | `--ca-bundle FILE` (CLI) / `ca_bundle_pem` (C ABI) through `http_sentinel.ca`; no trust-store scan | Zigix has no trust store; the promoted `ca` module loads PEM only |
| Session store shape for `--db P` | `P` is a directory of `<id>.jsonl` logs (dir 0700, files 0600); `--db none` keeps the session in memory | Spec decision: one log per session, one writer per log; no SQLite |
| Default session dir | `$XDG_DATA_HOME/zig-agent/sessions`, else `$HOME/.local/share/zig-agent/sessions` | Spec 12 marks the name `[open]`; not the Rust's `rust-agent/agent.db` |
| `--api-format gemini` | Public `generateContent` with `x-goog-api-key` (spec 05 §3.1); `GEMINI_API_KEY` by default | The brief's lane; Vertex is left out |
| Gemini goldens say `"backend":"vertex","provider":"vertex"` | The comparator reads them as `gemini`/`gemini` in `result.json` only | The goldens were recorded on Vertex and the README sanctions replacing that lane |
| ADK goldens come from the launcher's HTTP routes | `zig-agent --adk APP:USER --adk-sse F --adk-trace F --adk-session F` writes the three bodies; the replayer maps the profile (model, `[tools] builtin`, tier) to flags and gives the splash lane a key | A v1 runtime has no HTTP host; the artifacts are byte-compared as served |
| Exit code in ADK mode | 0 once the ADK files are written | An ADK host reports a failed run in band (`errorCode`); the launcher golden exits 0 |
| System prompt of embedding hosts | The C ABI and ADK hosts append the page-context rule (`za.context.page_context_rule`); the CLI sends none unless context files exist | The rule appears verbatim in every `ffi_*` and `adk_*` request golden and in no CLI golden |
| `run_command` primary value for permission rules | The consent-form display of the argv stages (`python3 -c 'print(1)'`) | Rules are written against what the operator reads on the card |
| `--json` usage on a `--confirm-action` resume | Counted from the turn's operator message (the parked turn's start); a new prompt on `--session` counts from the run's start | Both shapes are in the goldens (`approval_*`, `tier_change_mid_turn` vs `session_resume`) |
| Child environment allowlist | The names the spec text gives, the language toolchains', proxy and CA variables, `LC_*`/`XDG_*`/`BATON_*`; secret-shaped names always dropped; `PATH` absolute entries only; `PYTHONUNBUFFERED=1` | The 121-name list sits in the spec's reviewer-only sources |
| Atomic writes without `O_EXCL` | 128-bit random temp name, `O_NOFOLLOW`, fsync, `renameat`; unlink on failure | Zigix: no `O_EXCL` as a correctness mechanism |
| Background jobs, `RUST_AGENT_COMMAND` tagging, `/proc` sweeps | None; a command's every stage runs in its own process group, killed at the deadline or on cancel | Brief: no background jobs in v1 |
| Fork-bomb rule | Structural: any `N(){ N\|N& };N`, whitespace ignored | Catches every name, not one spelling; the repo's leak scanner refuses the literal pattern |
| JSON Schema `pattern` | Not checked | No regex engine in `std`; spec 06 §1.4: without one, a pattern checks nothing |
| `todo_write` (SHOULD) and its end-of-turn guard | The tool is built, the guard is not | Models call it by habit and it shows where a long job stands; no run so far ended with open items |
| `--approvals auto` / `judge` | Refused with exit 2 and a pointer to `reject`/`park` | Spec 07 leaves the judge out |
| Verify-on-stop | Not built; `verification` reports code edits as `not verified` | Spec 03 leaves it out of the runtime and `[open]` for the CLI host; the goldens need only the no-edit and doc-only shapes |
| Rate card | The models spec 09 names, with their schedules; any other model is `unpriced` | The full card lives in the reviewer-only sources |
| Replayer dependencies | `src/os.zig` (std-only syscalls) and the promoted `zig_toml` for launcher profiles, not `std.Io` processes/sockets | `std.Io`'s process and socket APIs differ between 0.16 and 0.17; both builds must replay |
| Self-test without exec | The runtime runs in a forked copy of `zig-agent-selftest` through the CLI's own `run`; the scripted provider runs in the parent; six scenarios embedded | One thread per process; Zigix has `fork`; nothing to install beside the binary |
| Known divergences in the goldens | Applied to the golden side only: quantum reasoning tokens (+4 output tokens), the allowlist refusal text cut at its first ` — ` | `conformance/README.md` documents both |

## The base URL picks the wire (1 Jan 2027)

- The wires of spec 05 §9 to §11 are written from public documentation. Live on
  1 Jan 2027, tool round trips: Anthropic on `messages`; OpenAI, xAI and Ollama cloud on `responses`;
  Gemini on `interactions`; the Quantum gateway on `quantum`; Ollama cloud on `openai_chat`. Anthropic,
  OpenAI and xAI took their own signed or encrypted reasoning back with the tool result. Of DeepSeek
  only the refusal of a bad key has been seen.
- Everything is stateless (`store: false`, full history each call): sessions live in the host's log,
  work the same on every provider, and can move between providers.
- Server-side extras are left out: Anthropic's `fallbacks`, hosted tools, `previous_response_id` and
  `previous_interaction_id`.
- A price row may carry `long` rates: OpenAI above 272,000 and Claude Haiku 5.5 above 100,000 prompt
  tokens, cached ones counted, bill the whole request at them (both vendors' price pages, 1 Jan 2027).
  The pre-flight estimate uses the short rates.
- The C ABI reads no environment. A host that wants key lookup, the built-in tools' `PATH` or the
  home directory passes `env` in the config.

## Zigix's programs, and search by pattern (1 Jan 2027)

- `grep` takes `regex`, by `zig_regex`: linear time, so a model's pattern cannot hang the turn. Text stays the default.
  The recordings are not edited: `conformance/replay.zig` lists the option as this runtime's own and compares the rest.
- `zig`, `zmake` and `zigit` are on the allowlist. They are confirm-class like `cargo` and `make`: a build runs the
  project's code.
- A program with two names has one set of rules, or `zrm` and `zigit push --force` would be ways around those of `rm`
  and `git`. Allow rules are not widened.
- Seen on Zigix (x86_64, QEMU with KVM, 1 Jan 2027): all seven tools, and an edit, `zig build test`, commit round trip.
  Zigix has no `file`.

## Git (1 Jan 2027)

- There is no git tool: `run_command` has git, and the guard knows what each subcommand does. Status, log and diff run
  without a question at every tier that runs commands.
- `commit`, `merge`, `pull`, `rebase`, `cherry-pick`, `revert`, `am` and `push` wait for a person at `ro` and `rw`, and
  are refused where there is none. An operator's allow rule (`run_command: git commit *`) or the tier `yolo` lets them
  through. The rule is the builtin `git-history`, which is not in the floor: a host that sets its own list drops it.
- `git config KEY VALUE` is held to the same list of harmless settings as `git -c KEY=VALUE`: others, such as
  `core.hooksPath` or an alias, can make a later git start a program.
- This is a question to the operator, not a wall: a build script or a program that the agent runs can call git itself.

## Outline, task list, web pages (2 Jan 2027)

- Tried with a real model (`claude-opus-5-6`) on real jobs, which is what found most of the points below.
- `outline` saves little on questions that `grep` and a partial read answer well: two questions about this repository cost
  $0.20 and $0.20 without it, $0.23 and $0.20 with it. It is for "where is X declared" in one call and for a new tree.
- `web_page` is confirm-class: an address can carry out what the model has read. `ro` refuses it, `rw` and `yolo` run it,
  and `--allow 'web_page: https://host/*'` opens one site to `ro`. The address is made canonical before a rule sees it.
  It has its own HTTP client: no key, no cookie, only public addresses at every hop.
- A page's text comes from its `main` element where there is one. What the page marks as hidden is left out.
- `run_command` runs a program of the working directory by its relative path. `zig run` and `make` could do so all along.
  It is never read-only, whatever its name.
- A rule in a form that can match no tool (`web_page(https://…)`) is refused at the start: it protected nothing, silently.

## Helper agents (2 Jan 2027)

- `helper` runs one to four tasks at once, each in a `zig-agent` process of its own: the runtime is one thread per agent, and
  a process can be stopped with everything it started. Only the final reply comes back.
- A helper reads: tier `ro`, no session log, no `helper` tool, 40 turns, 15 minutes. It gets every deny rule of its caller and
  no allow rule except those for `web_page`, which it may use wherever its caller's tier runs it.
- What is left of the cost ceiling is shared out equally, and what the helpers spent is booked on the caller's session. The
  ceiling is checked before a call, so each agent can pass its share by one call.
- The caller holds the helper's standard input open. When that closes, the helper stops: cancelling and a killed caller both
  end it (tried with `kill -9`).
- The key goes to the helper in its environment, never on its command line.
- Tried with `claude-opus-5-6`: three libraries compared by three helpers, $1.39 and 85 s. It found a real defect in
  `zig_csv2json`. Helpers cost as much as doing the work; they save time and the caller's context.
- A host of the C interface names the program (`helper.program`); `zigix_agent` uses the `zig-agent` in `PATH` or `--helper`.
  Its helpers open no web pages: the tier is the host's, and nobody could be asked while they run.

## On Zigix (2 Jan 2027)

- `outline`, `todo_write`, `web_page` and four helpers at once work on Zigix x86_64 (QEMU, scripted model), helpers from
  `zigix_agent` too; a helper's
  write is refused there too. HTTPS pages need trusted certificates: the system's own, or `--ca-bundle`.

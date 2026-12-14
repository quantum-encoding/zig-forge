# 12 Host interface and environment

The Rust agent reads its environment, its home directory, a dozen config files and the clock from
wherever it runs. The Zig runtime does none of that: it runs on Zigix, which has no `$HOME`
convention, and inside hosts (a CLI, AI Conductor through the FFI) that decide those things
themselves. This file lists every input the Rust takes from outside itself, with precedence, and
then defines the capabilities a host gives v1 in their place.

## 1. Behaviour

### 1.1 Rule

The v1 runtime MUST NOT read environment variables, resolve a home directory, open a path it was not
handed, or read a clock directly. Every such input arrives through a host capability (1.8). The v1
CLI host is where `$HOME`, `$BATON_HOME` and friends are read, and only the ones this file keeps.

### 1.2 Environment variables

Runtime reads only (non-test code reachable from `rust-agent`'s run path, its subcommands excluded
unless noted). "v1" says what replaces the read. A blank value (empty or whitespace) counts as unset
everywhere unless noted.

**Homes and data paths**

| Name | Read by | Default / effect | Precedence | v1 |
|---|---|---|---|---|
| `HOME` | config homes, data dir, the global context file `$HOME/.baton/BATON.md`, file-tool and exec fences, Seatbelt profile, gcloud files, chronos clock | none; data dir fails without it and without `XDG_DATA_HOME` | after the explicit variables below | CLI host only: derives the session-log dir and optional global context file; never passed to the runtime |
| `USERPROFILE` | copied into `HOME` at start when `HOME` is unset [OS: Windows] | — | — | Left out |
| `BATON_HOME` | fleet home: `config.toml`, `agent/` legacy dir, `config/registry.json`, `trust/` records (when not the operator's own home), `var/chronos/tick` | `$HOME/.baton` | over `HOME` | Left out (no config.toml in v1) [open] |
| `AGENT_CONFIG_HOME` | first legacy config dir; exclusive pin for `registry.json`; pin for `trust/` records | unset | over `BATON_HOME` | Left out |
| `AGENT_BYO_CONFIG` | explicit `providers.toml` | unset | over the legacy search | Left out |
| `XDG_DATA_HOME` | default session store `rust-agent/agent.db`, logs `rust-agent/logs`, sign-in cache `rust-agent/qai-auth.json`; also a fenced path for file tools | `$HOME/.local/share` | over `HOME` | CLI host: default session-log dir `$XDG_DATA_HOME/zig-agent/sessions` [open] name |
| `RUST_AGENT_LOG_DIR` | rolling log file dir | see 1.4 | first | CLI host: log sink |
| `CHRONOS_CLOCK_PATH` | Chronos tick counter file | see 1.4 | after an embedder override | Left out (Chronos) |
| `PATH` | `run_command` allowlist lookup, gcloud and harness lookup; passed to children (absolute entries only) | — | — | host `spawn` resolves programs |
| `PATHEXT` | program lookup [OS: Windows] | `.EXE;.CMD;.BAT;.COM` | — | Left out |

**Lane, model and endpoint selection** (the lane order is 1.4)

| Name | Read by | Default / effect | v1 |
|---|---|---|---|
| `AGENT_DRIVER` | lane pick | unset | CLI host SHOULD keep, as a config value |
| `AI_PROVIDER` | lane pick; BYO lookup; BYO default model | unset | CLI host SHOULD keep for the lanes v1 builds |
| `AGENT_MODEL` | model when `--model` absent; also routes `name:tag` to ollama | unset | CLI host MUST keep (goldens run with it or `--model`) |
| `OPENAI_BASE_URL` | endpoint lane base URL, only when no `--base-url`, `--driver`, `--route`, `AGENT_DRIVER` or `AI_PROVIDER` picks a lane | unset | CLI host MUST keep |
| `OLLAMA_HOST` | ollama lane daemon address | `http://127.0.0.1:11434/v1` (registry `ollama-local`) | CLI host SHOULD keep |
| `OLLAMA_API_KEY` | ollama.com direct when no `OLLAMA_HOST`; bearer for an `OLLAMA_HOST` daemon | unset | `secret` |
| `GCP_PROJECT` | selects Vertex in the env fallback; project | unset | Left out (Vertex) |
| `GCP_REGION`, `GOOGLE_CLOUD_REGION`, `CLOUDSDK_COMPUTE_REGION` | Vertex region | `global` | Left out |
| `GOOGLE_CLOUD_PROJECT`, `CLOUDSDK_CORE_PROJECT` | Vertex project after `GCP_PROJECT` | — | Left out |
| `CLOUDSDK_CONFIG`, `CLOUDSDK_ACTIVE_CONFIG_NAME`, `CLOUDSDK_ROOT_DIR` | gcloud config dir, active config, gcloud binary | `~/.config/gcloud` | Left out |
| `GOOGLE_APPLICATION_CREDENTIALS` | ADC / service-account key file | `~/.config/gcloud/application_default_credentials.json` | Left out |
| `K_SERVICE`, `GCE_METADATA_HOST` | "running on GCP": use the metadata server for tokens | — | Left out |
| `QUANTUM_API_KEY`, then `QAI_API_KEY` | managed gateway key; selects the `qai` lane in the fallback (managed builds) | unset | Keep as a key name the host resolves (decided 15 Dec 2026: the gateway is a provider like any other, a base URL plus a key); the lane-selection fallback is left out |
| `QUANTUM_BASE_URL` | gateway address override | `https://api.quantumencoding.ai` | Keep, as the quantum lane's base URL from the host's config |
| `QAI_BUS_URL`, `QAI_BUS_CA_FILE` | gateway over the bus (bus builds); the CA file is read | unset | Not in v1's first cut; the service is migrating to the bus, so a NATS transport comes next (`05-dialects.md` §2.4) |
| `QAI_LOGIN_SITE`, `QAI_PASSWORD`, `SSH_CONNECTION`, `SSH_TTY`, `SSH_CLIENT`, `DISPLAY`, `WAYLAND_DISPLAY` | gateway sign-in flow and how it opens a browser | — | Left out |
| `CF_ACCOUNT_ID`, then `CLOUDFLARE_ACCOUNT_ID` | Cloudflare account slot in a base URL | — | Left out |

**Credentials, by variable name.** A lane names the variable(s) its key is read from: a registry
route's `env_key` then its fallbacks, a catalog entry's key variable, a providers.toml `key_env`,
`--api-key-env VAR`, or the endpoint default by format. The built-in names: `ANTHROPIC_API_KEY`,
`OPENAI_API_KEY`, `GEMINI_API_KEY`, `XAI_API_KEY`, `ZAI_API_KEY`, `KIMI_API_KEY` (fallback
`MOONSHOT_API_KEY`), `DEEPSEEK_API_KEY`, `DASHSCOPE_API_KEY` (and `DASHSCOPE_API_KEY_CREDITS`),
`BAILIAN_TOKEN_PLAN_API_KEY`, `BAILIAN_CODING_PLAN_API_KEY`, `CF_WORKERS_AI_TOKEN`,
`OLLAMA_API_KEY`, `QUANTUM_API_KEY` (fallback `QAI_API_KEY`). The first set, non-blank variable wins.
The CLI binary never asks a vault for a key (only the TUI installs one; `BATON_SECRETS_NO_TAP`
governs it). v1: the `secret` capability, looked up by the same variable name. MUST.

**Run limits and safety switches**

| Name | Read by | Default / effect | Precedence | v1 |
|---|---|---|---|---|
| `AGENT_MAX_COST_USD` | session-cumulative spend ceiling | none; trimmed, a leading `$` dropped, must parse as a finite number > 0 or it means none | `--max-cost` wins | CLI host MUST keep |
| `AGENT_EXEC_SANDBOX` | `off` or `0` disables the Seatbelt wrap of every command [OS: macOS] | wrap on when `/usr/bin/sandbox-exec` works | — | host `spawn` concern; Left out of the runtime |
| `RUST_AGENT_UNGUARDED_ANYWHERE` | `1` allows `--unguarded` outside a container | — | container detection: `/.dockerenv`, `/run/.containerenv`, `container`, `KUBERNETES_SERVICE_HOST` | Left out |
| `RUST_LOG` | log filter; when set, log lines also go to stderr | `info,hyper=warn,hyper_util=warn,reqwest=warn,rustls=warn,h2=warn` | — | host `log` |

**Tools, judges, publishing, Chronos** (only with the feature in use)

| Name | Read by | v1 |
|---|---|---|
| `BRAVE_SEARCH_API_KEY` | `research_web` on Brave | Left out |
| `GEMINI_API_KEY`, `VERTEX_API_KEY`, `RESEARCH_BACKEND`, `RESEARCH_MODEL` | grounded research tool | Left out |
| `TYPESAFE_API_KEY`, `TYPESAFE_BASE_URL`, `JEV_API_KEY`, `SYSTEMONE_API_KEY`, `CF_ACCOUNT_ID`, `CF_WORKERS_AI_TOKEN`, `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_AUTH_TOKEN`, `OLLAMA_HOST` | `--judge-decision` endpoints | Left out |
| `AGENT_DASHBOARD_URL` + `AGENT_DASHBOARD_TOKEN` | both set: the session transcript is POSTed to a dashboard after the run and when a turn parks; a notice is printed first | Left out |
| `CHRONOS_AGENT`, `CHRONOS_MODEL`, `CHRONOS_LANE`, `CHRONOS_SESSION`, `BATON_NODE`, `COMPUTERNAME`, `HOSTNAME` | Chronos commit identity | Left out |
| every variable whose NAME looks secret (contains `API_KEY`, `SECRET`, `TOKEN`, `PASSWORD`, `PASSWD`, `CREDENTIAL`, or ends `_PASS`, `_KEY`, `_PAT`, plus a fixed list) | the secret firewall learns their VALUES (≥ 8 chars) to mask in tool results | host `secret_values` SHOULD |
| an allowlist of about 120 exact names (`PATH` with relative entries dropped, `HOME`, `USER`, `LANG`, `TERM`, `TMPDIR`, toolchain homes, proxies, git identity…) and the prefixes `LC_`, `XDG_`, `BATON_`, minus secret-looking names, plus `[agent.exec] env_passthrough` | the environment handed to every child (commands, hooks, MCP servers) | host `child_env` (the tools file owns the list) |

Build-time, not runtime: `CARGO_PKG_VERSION`, `RUST_AGENT_VERSION_SUFFIX`, `RUST_AGENT_GIT_COMMIT`
(compiled into `--version`).

The CLI reads `AGENT_MODEL`, `OPENAI_BASE_URL`, the endpoint lane's key variable,
`RUST_AGENT_UNGUARDED_ANYWHERE`, `container`, `KUBERNETES_SERVICE_HOST` and `CHRONOS_*` through a
seam an in-process host can override (`run_in_process(args, prompt, env)`); every other read goes
straight to the process environment. `AGENT_DRIVER` and `AI_PROVIDER` are read through the seam
when deciding whether `OPENAI_BASE_URL` applies, and straight from the process when the lane is
then resolved, so an in-process host's values for them are half honoured. [accretion] That seam is
the precedent for v1's host interface, which closes it fully.

### 1.3 Files and directories

Read:

| Path | When | What | v1 |
|---|---|---|---|
| `$BATON_HOME/config.toml` (else `$HOME/.baton/config.toml`) | every run start; a parse error or a known key of the wrong type refuses the run | `[agent.*]`, `[mcp]`, `[routes.*]` | Left out [open] |
| legacy `settings.toml`, `hooks.toml`, `mcp.toml`, `providers.toml`, `worker.toml`: per file the first that exists in `$AGENT_CONFIG_HOME`, `$BATON_HOME/agent` (else `$HOME/.baton/agent`), `$HOME/.config/rust-agent` | every run start, filling what config.toml leaves unset, with a warning | as above | Left out |
| `$AGENT_BYO_CONFIG` | when set | providers | Left out |
| `<workdir>/.baton/config.toml`, `.baton/settings.toml`, `hooks.toml`, `mcp.toml` | every run start; hooks and MCP servers only when the project is trusted | lane, model, deny rules (project may only narrow) | Left out |
| `trusted-projects` (config-home search) | every run start | hashes of trusted project files | Left out |
| `registry.json`: `$AGENT_CONFIG_HOME/registry.json` only, when set; else `$BATON_HOME/config/registry.json` only, when set; else `$HOME/.baton/config/registry.json` then `$HOME/.config/rust-agent/registry.json` | each lane resolution | route overrides | Left out |
| `route-trust.json`, `exec-deny.json`: `<pin>/trust/` where pin = `$AGENT_CONFIG_HOME`, else `$BATON_HOME`, when that pin is not inside `$HOME/.baton`; otherwise `/Library/Application Support/Baton/` [OS: macOS] or `/etc/baton/` [OS: Linux] | every run start | approved route hosts; recorded command denials (root-owned files trusted only if every folder above is root's) | Left out |
| `$HOME/.baton/BATON.md` (HOME, not BATON_HOME), then `BATON.md`, `AGENTS.md`, `CLAUDE.md`, `QWEN.md` in every directory from `/` down to the canonical workdir | once at start | context files (1.6) | MUST, through `fs` |
| `--role-file P`, `--output-schema F` | when given | system prompt role; result contract | CLI host |
| `$XDG_DATA_HOME/rust-agent/qai-auth.json` | managed builds, lane fallback | gateway sign-in | Left out |
| gcloud config dir, ADC file, service-account key | Vertex lane | tokens | Left out |
| `/usr/local/bin/metatron` | `--tools` other than `none`: checked root-owned, then run `jail request --check --json` (5 s) [OS: macOS] | workspace jail | Left out |
| `/usr/bin/sandbox-exec` | first command run [OS: macOS] | probe | host `spawn` |

Written:

| Path | When | v1 |
|---|---|---|
| session store: `--db P`; default `$XDG_DATA_HOME/rust-agent/agent.db`, else `$HOME/.local/share/rust-agent/agent.db` (plus `-wal`, `-shm`); missing dirs 0700, file 0600, existing files narrowed to 0600 [OS: POSIX]; `--db none` keeps it in memory | every run | `session_log` (10-session.md) |
| rolling log `rust-agent.log.YYYY-MM-DD` in the log dir | every run | host `log` |
| `--events P` (append, one event per line, flushed per event) | when given | CLI host |
| `<pin>/trust/exec-deny.json` | a pinned home whose config.toml has deny entries the record lacks | Left out |
| Chronos tick counter | only when a file tool or command stamps a commit in a repo with `chronos.enabled` | Left out |
| `trusted-projects`, `config.toml`, `var/config-changes.jsonl`, `qai-auth.json` | the `trust` and `setup` subcommands, sign-in | Left out |

### 1.4 Precedence rules

- **Lane** (first match wins): `--base-url` (or `OPENAI_BASE_URL` when nothing below the next line
  picks a lane) → the endpoint lane; else `--driver` / `--route` / a model's `@route` suffix (must
  agree) → `AGENT_DRIVER` → `AI_PROVIDER` → a `name:tag` model → ollama → config
  `agent.driver.active` (the project file wins over the global one) → `GCP_PROJECT` (Vertex) →
  `ANTHROPIC_API_KEY` (Anthropic) → in a managed build a gateway key or saved sign-in or a
  providers.toml `kind = "qai"` section → the zero-config ollama lane (`OLLAMA_HOST` daemon, else
  ollama.com when `OLLAMA_API_KEY`, else the local daemon). A lane that was named and fails to
  configure is an error, never a silent fallback.
- **Endpoint lane key**: `--api-key-env VAR` (must be set, else error); else `OPENAI_API_KEY`
  (formats `openai`, `openai-responses`), `ANTHROPIC_API_KEY` (`anthropic`), `GEMINI_API_KEY`
  (`gemini`). Only `openai` runs without a key.
- **Model**: `--model` > `AGENT_MODEL` > the driver's configured model > the provider catalog's
  default for the backend > the BYO provider's default. A `@route` suffix is stripped before
  sending. A resumed session sends its STORED model (10-session.md 1.2).
- **Cost ceiling**: `--max-cost` > `AGENT_MAX_COST_USD` > none.
- **Legacy config file**: first that exists of `$AGENT_CONFIG_HOME/F`, `$BATON_HOME/agent/F` (else
  `$HOME/.baton/agent/F`), `$HOME/.config/rust-agent/F`. Writes go to the first of those that is not
  the last.
- **Log dir**: `$RUST_AGENT_LOG_DIR` > `$XDG_DATA_HOME/rust-agent/logs` >
  `$HOME/.local/share/rust-agent/logs` > none (log lines go to stderr).
- **Data dir** (store default): `$XDG_DATA_HOME/rust-agent` > `$HOME/.local/share/rust-agent` >
  error.
- **Chronos clock**: embedder option > `$CHRONOS_CLOCK_PATH` > `$BATON_HOME/var/chronos/tick` >
  `$HOME/.baton/var/chronos/tick` > `./.baton/var/chronos/tick`.

### 1.5 Network traffic a run causes besides the model call

On an OpenAI-chat lane (the endpoint lane with `--api-format openai`, ollama, local servers):

- Before the first request for a model in a process, when the base URL's path is exactly `/v1` with
  no query: `POST {origin}/api/show` `{"model":"<model>"}` (3 s timeout), to learn how Ollama wants
  reasoning replayed. A non-2xx answer means "not Ollama". Skipped for `https://ollama.com`.
- The served-window probe, up to 3 times per (endpoint, model) per process, until a server reports a
  loaded allocation: once before the first call when the host is loopback, private, link-local,
  CGNAT `100.64/10`, or a single-label or `.local`/`.lan`/`.internal`/`.ts.net`/`.localhost` name;
  and after EVERY response regardless of the host (the probe's own comment says it skips
  non-self-hosted servers; the code does not). Each probe is, in order, stopping at the first that
  answers for the model: `GET {origin}/api/ps`, `GET {base}/models` (`data[].max_model_len`),
  `GET {origin}/props`, `POST {origin}/api/show`; 3 s timeout each. `origin` is the base URL with a
  trailing `/v1` removed.

Whether v1 reproduces these belongs to the provider files; a fake provider must answer them (404 is
enough) or the recording waits on timeouts.

### 1.6 System prompt inputs

The commit message of `98613fb1` claims rust-agent sends no system message of its own. Verified,
with conditions: the CLI (a terminal host, so no page-context rule) sends NO system field at all
when every one of these holds:

1. no context file is found (none in `$HOME/.baton/BATON.md`, none in `/` … workdir);
2. the store holds no skills for the scope and no offered tool registers one;
3. no offered tool carries a prompt section (the typed `memory` tool does, on wires that take it);
4. the advisor is not offered;
5. no result contract (`--output-schema`);
6. no `--role-file`.

A prompt that trims to empty is not sent, rather than sent empty. With context files only, the
system text is exactly the context section, which begins with a newline:

```
\n## Project context files\nThe following project context files were loaded at startup; they carry standing instructions for this directory — read and follow them.\n
```

then per file `\n### {canonical path}\n{content}\n`. A file cut by a cap ends
`\n[truncated — {N} more bytes on disk]` where N = bytes on disk − bytes kept. Caps: 8,192 bytes
per file, 24,576 bytes across all files (the per-file read is `min(8,192, remaining)`; the marker
does not count against the total). Files are deduplicated by canonical path; empty files are skipped;
a file whose first byte is not valid UTF-8 is skipped, and one with invalid bytes later keeps its
valid prefix (the module comment says non-UTF-8 is skipped; the code keeps the prefix — the code
wins). Discovery runs once per process and never again mid-session (the prompt is a cache prefix).

The `--role-file` section, when given, follows: `\n## Your role\nYou are running as a named
subagent. The role instructions below define who you are and how you work on this task — follow them
alongside the project context files above.\n\n{role trimmed}\n`. `--no-system-prompt` sends only a
result contract's section, or nothing.

`AgentOptions::route` claims the loop tells the model its route through an identity section; no
such section exists in the code (comment stale). `app_name` does not reach the default prompt.

v1 MUST reproduce 1.6 byte for byte (goldens compare request bodies), with context-file discovery
done through the host `fs` capability and the global file path supplied by the host (`null` on
Zigix).

### 1.7 Hermetic run of the Rust binary (for recording goldens)

To record `rust-agent` against a fake provider without it touching the operator's state:

- Start from an empty environment (`env -i`) and set only: `PATH=/usr/bin:/bin`,
  `HOME=<iso>/home`, `BATON_HOME=<iso>/baton` (NOT `<iso>/home/.baton`: a fleet home inside `$HOME`
  counts as the operator's own and the trust records are then read from
  `/Library/Application Support/Baton/`), `AGENT_CONFIG_HOME=<iso>/agentcfg`,
  `XDG_DATA_HOME=<iso>/data`, `RUST_AGENT_LOG_DIR=<iso>/logs`,
  `CHRONOS_CLOCK_PATH=<iso>/chronos-tick`, and a dummy key variable such as `FAKE_KEY=sk-fake`.
  All directories empty.
- Flags: `--db <iso>/agent.db --cwd <iso>/work --tools none --base-url http://127.0.0.1:<port>/v1
  --api-format openai --api-key-env FAKE_KEY --model <id>`, no `--mcp`. `<iso>/work` and every
  ancestor must hold no `BATON.md`, `AGENTS.md`, `CLAUDE.md`, `QWEN.md`, and `<iso>/work/.baton/`
  must not exist.
- A model id the registry does not know keeps the request free of a registry default effort.
- Resume: run again with the same `--db` plus `--session <session_id from run 1>` and a new prompt;
  the request replays the whole current epoch from the store (10-session.md 1.8) and carries the
  stored model.

### 1.8 The host capabilities v1 needs

A capability list, not an API. Each is MUST unless marked.

1. **`config`** — the run's resolved settings, as values: scope, model, lane (wire format, base URL,
   key variable name), effort, limits (max cost, max iterations, max output tokens, context window),
   tools tier, system-prompt role text, result contract, whether a system prompt is sent. The CLI host
   computes these from argv and the environment rows kept above; the runtime never sees a variable.
2. **`secret(name)`** — the value of a credential by its variable name, or none; blank is none. The
   host chooses the source (process environment, a keychain, a vault, an FFI caller's table). The
   runtime asks only for names its lane names. Values never reach the session log.
3. **`secret_values()`** — SHOULD: (name, value) pairs the tool firewall masks; the CLI host returns
   its secret-named environment.
4. **`session_log`** — per session id: does it exist; create it (refusing an id that exists, for
   forks and fresh ids; the host may check existence first, no `O_EXCL` needed); read all bytes;
   append one record (one write, whole line); make the log durable (called once per turn, `10`).
   Exclusivity is the host's by construction: one writer per log, no OS lock (`10` §1.12).
   SHOULD: list ids (a resume picker). The runtime decides the bytes (10-session.md); the host decides
   where they live (a file under the data dir, a database row, an FFI buffer).
5. **`clock`** — wall time in ms since the Unix epoch (record times, ids where time matters, usage
   timing) and a monotonic clock in ns (timeouts, durations, stream idle limits, time to first
   token). Wall time is never used for an expiry decision.
6. **`random(n)`** — n bytes from a CSPRNG: UUID v4 session ids, per-turn holder tokens.
7. **`http`** — a request (method, URL, headers, body) with a connect/first-byte/idle timeout,
   returning status, headers and a streamed body; TLS certificates verified (no opt-out). Provider
   calls, the probes in 1.5.
   In zig-forge, `programs/http_sentinel` (promoted: HTTP/1.1 client, streamed bodies, SSE, PEM
   trust anchors) is the natural implementation; on Zigix the image must carry a CA bundle (§1.9).
8. **`events`** — the sink for the `AgentEvent` stream (`session`, `text`, `usage`, `done`, …); the
   CLI host writes them to stdout or `--events`.
9. **`log(level, text)`** — diagnostics. The CLI host keeps the Rust's daily file name.
10. **`workdir`** — the absolute, canonical working directory for tools and context discovery.
11. **`fs`** — read (with a byte limit, and the on-disk length), stat, canonicalize, list, write;
    scoped by the runtime's own fences. Context-file discovery needs read/stat/canonicalize and the
    parent chain. SHOULD beyond discovery (file tools).
12. **`global_context_file`** — optional path the host names in place of `$HOME/.baton/BATON.md`.
13. **`spawn`** — SHOULD (needed only with command tools): start argv (never a shell string) with
    an explicit environment, working directory, pipes, a kill, and exit status; an optional wrapper
    the host applies (Seatbelt [OS: macOS]).
14. **`child_env()`** — SHOULD: the environment children get, built by the host from its allowlist.

Not capabilities, because v1 does not do them: reading config.toml or the legacy files, a vault,
gcloud, the metatron jail, Chronos, dashboard publishing.

### 1.9 Zigix platform notes (from the Zigix session, 15 Dec 2026)

Facts about the target OS the builder needs; each says how it was established.

| fact | consequence for v1 |
|---|---|
| no guaranteed `/bin/sh` | `run_command` never needs a shell (`11` §1.11) |
| `fcntl` file locks on x86 are stubs that report success; `O_EXCL` does not appear in the kernel source (grep, not tested) | the session log is designed for **one writer per log**; `session_log`'s "create exclusively" and "hold for a turn" are host promises a Zigix host keeps by construction (one process owns a session), not by OS locks |
| signals are thin; SIGKILL waking a blocked x86 process is a fix not yet committed | cancel is a flag the loop polls (`03` §1.13); a timed-out command is killed at its deadline rather than moved to a background pool (recommended for v1, `11` §1.12) |
| HTTPS by host name works on both architectures, only when the image carries a CA bundle (`ZIGIX_CA_BUNDLE` at image build) | the `http` capability needs a CA bundle path from the host; TLS verification stays on |
| no IPv6, no `/etc/hosts` | provider base URLs resolve through DNS over IPv4; loopback test servers are addressed as `127.0.0.1` |
| `O_NONBLOCK` is not honoured on socket or pipe reads (only `MSG_DONTWAIT` on sockets) | every read with a deadline (stream idle limits, the 2 s `generating` beat, cancel polling, child output) polls the descriptor first and reads only when it is ready |
| a stock `std.http.Client` resolves host names and fetches HTTP and HTTPS on both architectures (zigix-os `33408c8`) | the `http` capability can be the standard client on Zigix |
| fsync recommended per turn | the log's durability point is the end of a turn (and before a parked turn exits), not every record (`10`) |

## 2. Wire examples

The CLI host's resolved `config` for the recording run of 1.7 (illustrative; field names are v1's
to fix, the values are the Rust's for those flags):

```json
{"scope":"cli","workdir":"/private/tmp/iso/work","model":"fake-model","lane":{"format":"openai","base_url":"http://127.0.0.1:8411/v1","key_var":"FAKE_KEY"},"effort":null,"tools":"none","max_cost_usd":null,"max_iterations":null,"max_output_tokens":128000,"context_window":200000,"system_prompt":true,"role":null,"result_contract":null}
```

The stderr lines the CLI prints around a session, for a non-`--json` run:

```
[session <SESSION_ID> — resume with --session]
[forked <SESSION_ID> (full copy) → new session <SESSION_ID>]
```

## 3. Invariants

- No v1 code path calls an environment, home-directory, or clock API of the OS; a grep of the
  runtime source for them is empty. Only the CLI host does.
- A credential value enters the process only through `secret` and leaves it only in the request
  header the lane needs; it is never written to the session log or the log sink.
- The same `config`, `fs` contents and `secret` answers give byte-identical requests (no time, no
  randomness, no host name in a prompt or body).
- Context discovery happens once per process.
- `--db none` (or a host with no `session_log`) still runs a turn; it just cannot be resumed.

## 4. Numbers

| What | Value |
|---|---|
| Context file cap, per file | 8,192 bytes |
| Context file cap, total | 24,576 bytes |
| Context candidates per directory, in order | `BATON.md`, `AGENTS.md`, `CLAUDE.md`, `QWEN.md` |
| `/api/show` and window-probe timeouts | 3 s each |
| Window-probe asks per (endpoint, model) per process | 3 |
| Metatron jail check | 5 s |
| Secret value minimum length to mask | 8 chars |
| Default max output tokens | 128,000 |
| Default context window (unknown model) | 200,000 |
| Store file / dir modes [OS: POSIX] | 0600 / 0700 |
| Default log filter | `info,hyper=warn,hyper_util=warn,reqwest=warn,rustls=warn,h2=warn` |

## 5. Errors

| Condition | Text (Rust) |
|---|---|
| No data dir for the default store | `storage setup failed: neither XDG_DATA_HOME nor HOME is set` (exit 2) |
| `--api-key-env` variable unset | `--api-key-env VAR: VAR is not set` |
| Keyed endpoint format without a key | `the <OpenAI Responses\|Anthropic\|Gemini> endpoint at <url> needs a key, and <VAR> is not set` |
| Endpoint without a model | `an endpoint named by --base-url (or OPENAI_BASE_URL) needs --model (or AGENT_MODEL): it has no default model` |
| `--api-format` / `--api-key-env` without a URL | `--api-format and --api-key-env describe an endpoint: name it with --base-url (or OPENAI_BASE_URL)` |
| Base URL not http(s) | `endpoint base URL '<url>' is not an http:// or https:// address` |
| Unknown format | `api format '<f>' is not one of openai, openai-responses, anthropic, gemini` |
| Config file broken | `error: refusing to start: <load error naming file and key>` then `fix the file (or move it aside) and run again` (exit 2) |
| No prompt on a terminal | `no prompt.` plus usage hints (exit 2) |

v1 keeps the texts for the rows it builds; the host owns the wording of its own failures
(`session_log` unavailable, `secret` source unreachable).

## 6. Left out of v1

- **Every config file** (`config.toml`, legacy files, project `.baton/`, `trusted-projects`,
  `registry.json`, trust records). The CLI host takes argv and a few variables. [open] whether any
  config file comes back.
- **Lanes beyond the endpoint lane and the lanes the provider files keep** (Vertex and gcloud,
  the managed gateway, its bus and sign-in, Cloudflare account slots, BYO providers.toml).
- **The vault** (`secrets` program, `BATON_SECRETS_NO_TAP`). `secret` is the host's.
- **Chronos stamping** and its identity variables and clock file.
- **Dashboard publishing** (`AGENT_DASHBOARD_URL`/`_TOKEN`).
- **Judges** (`--approvals auto`, `--judge-decision` endpoints and their keys).
- **Research tools** and their keys.
- **The metatron jail** and `request_access` [OS: macOS].
- **`--unguarded`** and container detection.
- **Windows `USERPROFILE`/`PATHEXT` handling.**
- **The rolling log file's location rules**; the host's `log` decides.
- **Per-process hook/MCP spawning from config** (the hooks and MCP files own whether any of it
  returns).

## 7. Sources (reviewer only)

- Config homes: `crates/agent-core/src/config_home.rs:1-200` (search, write, `ensure_home_env`
  `:45-53`); `crates/agent-config/src/homes.rs:30-110`; load order
  `crates/agent-config/src/load.rs:205-282`, legacy names `crates/agent-config/src/legacy.rs:24-39`;
  `crates/agent-core/src/settings.rs:1-120`.
- Registry and trust: `crates/agent-core/src/routes.rs:51-103` (registry.json search, pins
  exclusive), `:127-145`; `crates/agent-registry/src/trust.rs:446-556` (pin vs operator home,
  `/Library/Application Support/Baton`, `/etc/baton`); `crates/agent-core/src/deny_record.rs:1-40`,
  `:137-150`, `:280-302`.
- Lane selection: `crates/agent-core/src/driver.rs:1-100` (order), `:601-660`, `:695-779`
  (`resolve`), `:1169-1260` (`ApiFormat`, `endpoint_backend`); `crates/agent-core/src/backend.rs:1490-1582`
  (`backend_from_env`), `:1883-1891` (`env_key` blank = unset), `:2045-2088` (ollama matrix),
  `:802-820` (ADC); `crates/agent-cli/src/lib.rs:1692-1838` (`endpoint_lane`, `resolve_lane`),
  `:839-850` (model precedence); `crates/agent-core/src/vertex.rs:22-46`.
- Keys: `crates/agent-core/src/route_keys.rs:1-60` (order; vault only when installed), installs only
  in `crates/agent-tui/src/setup.rs:559`; `crates/agent-registry/src/lib.rs:340-363`;
  `crates/provider-catalog/src/lib.rs:371-1040`.
- Limits and switches: `crates/agent-core/src/options.rs:180-240` (defaults, `AGENT_MAX_COST_USD`);
  `crates/agent-core/src/sandbox.rs:26-40`, `:115-128`; `crates/agent-cli/src/lib.rs:689-703`
  (`--unguarded`).
- Logging: `crates/agent-log/src/lib.rs:45-140`.
- Data paths: `crates/agent-cli/src/lib.rs:793-828`; `crates/agent-store-sqlite/src/lib.rs:195-260`
  (modes); `crates/agent-core/src/qai_auth.rs:36-50`.
- Chronos: `crates/agent-core/src/chronos.rs:29-64`, `:540-560`; qe-git
  `chronos/clock.rs:63-73` (outside this repo, `~/work/baton_group/qe-git`).
- Publishing: `crates/agent-publish/src/lib.rs:45-46`; `crates/agent-cli/src/lib.rs:1428-1431`,
  `:2888-2898`.
- Secret firewall and child env: `crates/agent-core/src/redact.rs:335-365`, `:515-563`;
  `crates/agent-core/src/builtins/exec.rs:1424-1560`.
- Context files and prompt: `crates/agent-core/src/context_files.rs:37-226` (caps `:42`, `:46`,
  discovery `:72`, UTF-8 prefix `:155-170`, marker `:139`); `crates/agent-core/src/system.rs:85-113`;
  `crates/agent-core/src/agent_loop.rs:284-327` (empty prompt omitted); `crates/agent-cli/src/lib.rs:2164-2209`
  (HOME for the global file, TERMINAL host), `:971-997` (role section); stale `identity_section`
  reference `crates/agent-core/src/options.rs:139-145`.
- Probes: `crates/agent-core/src/dialects/openai_chat.rs:78-130`, `:177-219`;
  `crates/agent-core/src/served_window.rs:137-210` (`probe`, comment vs code), `:214-255`
  (`self_hosted_url`); `crates/agent-core/src/agent_loop.rs:1210-1212` (3 asks), `:1526-1532`,
  `:2426-2427`.
- Metatron: `crates/agent-core/src/access.rs:312-352`; `crates/agent-cli/src/lib.rs:2120-2123`.
- In-process env seam: `crates/agent-cli/src/sink.rs:108-145`; `crates/agent-cli/src/lib.rs:1225-1298`.
- SDK headless: `crates/agent-sdk/src/sdk.rs:140-170` (`BRAVE_SEARCH_API_KEY`, grounded keys,
  `current_dir` workdir, `operator_config` off by default), `:1005-1025` (credential by env var).

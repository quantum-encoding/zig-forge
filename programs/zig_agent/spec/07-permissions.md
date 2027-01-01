# 07 Permissions, approvals and the command guard

Scope: which tool calls run without a person and which wait; the staged-action ledger and the
`action_staged` / `action_resolved` / `done{awaiting_confirmation}` cycle; the `--tools` tier
matrix and `--approvals` modes; the operator's allow/deny rules; the command guard's
Deny / NeedsApproval / Allow tiers and its read-only ("auto-safe") classifier; the `run_command`
allowlist and protected paths as far as they refuse a call. Tokenising and running a command line,
output caps, timeouts and background tasks belong to the tools spec; hooks (PreToolUse
block/ask/allow) to the hooks spec. Both are referenced here only where they change a decision.

## 1. Behaviour

### 1.1 Who decides what

| Piece | Lives in | v1 |
|---|---|---|
| Tool class (auto / confirm / client-executed) | runtime, per tool | MUST |
| Staging a confirm-class call, pausing the turn, resuming on confirm | runtime | MUST |
| Command guard verdict (Deny / NeedsApproval / Allow) and auto-safe classifier | runtime, pure | MUST |
| Operator permission rules (allow/deny) | runtime, pure; lists supplied by the host | MUST |
| Tier matrix (`none`/`ro`/`rw`/`yolo` × reject/park) | runtime, pure; called by the host's decider | MUST |
| Answering a staged card (CLI drain, FFI app, console) | host | MUST for the CLI host |
| Approval judge (`--approvals auto`) | host | Left out |

The engine itself never answers a card except in two fast paths (operator `allow` rule, tier
`yolo`, 1.3). Everything else is staged, and the host decides it through the confirm door (1.6).

### 1.2 Tool classes (MUST)

A tool is **auto-class** (runs inline, no card), **confirm-class** (staged behind a card), or
**client-executed** (the host's app runs it; staged so the loop pauses). The class is a property of
the tool; `memory` is the one builtin whose class depends on the call.

| Tool | Class | Primary argument (1.11) | Parallel-safe |
|---|---|---|---|
| `read_file` | auto | `path` | yes |
| `list_dir`, `grep`, `glob` | auto | `path` | yes |
| `write_file`, `edit_file` | confirm | `path` | no |
| `run_command` | confirm, shell tool | `command` | no |
| `run_in_background` | confirm, shell tool | `command` | no |
| `task_output` | auto | none | yes |
| `task_stop` | auto | none | no |
| `memory` (CLI) | auto at every tier; below `rw` the run is offered a variant that answers `view` only (1.8) [accretion: the tier is applied by swapping the tool, not by the matrix] | none | no |
| `memory` (confirmed variant, SDK hosts) | confirm unless `command` is `view` | none | no |
| `read_skill` | auto | none | yes |
| `write_skill` | confirm | none | no |
| `todo_write`, `context_status`, `render_chart` | auto | none | `context_status`, `render_chart` yes |
| web research tools (offered only when the host supplies a key) | auto | none | yes |
| `request_access` | confirm + client-executed + human-only | `path` | no — Left out |
| host client tools (`ask_user`, `exit_plan_mode`, `spawn_agent`, …) | client-executed | declared by host (1.11.6) | no |
| MCP tools | confirm unless the operator's global config lists the tool under the server's `auto` (a `confirm` list overrides `auto`); Rust's proxy doc comment says the default is auto, the code says confirm, code wins | none | no |
| `submit_result` (result contract) | intercepted before classes; never staged | — | — |

"Shell tool" means `run_command` and `run_in_background`. They are decided **identically** by every
tier, rule and matrix: a second door with a looser rule would be the hole.

### 1.3 The per-call pipeline in the engine (MUST)

For each tool call of one assistant message, in message order (a classification pass; nothing
runs during it):

1. **Loop guard** refusal of a byte-identical repeat (loop spec).
2. **`submit_result`** handled by the contract (contract spec).
3. **PreToolUse hook block** → refused with the hook's reason (hooks spec).
4. **Schema check, then the tool's own pre-stage vet.** A failure refuses the call before any
   card: ledger row `rejected` with the message as plain text, a `tool_result` event whose `data`
   is `{"error":"<message>"}`. `run_command`'s vet is the guard's Deny tier, the output controls,
   and the full plan (allowlist, operator exec deny list, protected and posture operands), 1.13.
5. **Class resolution.**
   - `client` = the tool is client-executed.
   - `fast` = not client-executed, no hook `ask`, not human-only, and not a network command, AND
     one of: a hook said `allow`; an operator **allow** rule matched (1.11); or the run's
     auto-approve tier is `yolo` **and no rule matched at all**.
   - A client-executed call is staged as a card when it is confirm-class or a hook asked;
     otherwise it is emitted as `client_tool` and the loop pauses for its result.
   - A confirm-class call is staged unless `fast`.
   - An auto-class call is staged only when a hook asked.
6. **Card-less deny.** A call about to run with no card (auto-class, or fast-pathed) is checked
   against the operator **deny** rules; a match refuses it: ledger row `rejected`, result text
   `User rejected this action.`, `tool_result` event with
   `data = {"denied_by_rule":"<rule as written>","reason":"User rejected this action."}`.
7. Staged calls get a ledger row `pending` and an `action_staged` event **now**, in message order.
   Auto and fast-pathed calls are collected and run **after** the pass: consecutive
   parallel-safe calls together, every other call alone, in message order; each emits
   `tool_executing` then `tool_result`, and is recorded `auto`.
8. If anything was staged (or a client tool is pending): `done{reason:"awaiting_confirmation"}`
   and the turn returns. Otherwise the results are paired and the loop continues.

The audit actor for an inline confirm-class call is `hook-allow`, `rule-allow` or `yolo`; for an
auto-class call `agent`.

### 1.4 Staged actions: what is stored (MUST)

One ledger row per tool call, keyed by the provider's tool-call id (the action id **is** the
tool_use id):

| Field | Value |
|---|---|
| `id` | the tool call id |
| `session_id`, `scope` | the turn's session and tenant scope (CLI default scope `cli`) |
| `tool` | tool name |
| `input` | the input **after** schema coercion and vet (what will run, what the card shows) |
| `status` | `pending` → `confirmed` / `rejected`; `auto` for inline calls; `abandoned` (1.6.1) |
| `result` | the text the model will read |
| `result_client` | the JSON the host/app sees |
| `created_at` | ms since epoch (host clock), used only to order pending rows |

The `description` shown on the card is **not** stored; it rides only on `action_staged`.

**Description text (MUST, the goldens compare it):**

| Tool | `description` |
|---|---|
| `run_command` | `<label>` + the consent form of the command (below) |
| `run_in_background` | as `run_command` with prefix `background`; with `keep_running: true` the whole is prefixed `⏳ KEEPS RUNNING AFTER THIS RUN — ` |
| `write_file` | `write <path> (<N> bytes)`, N = UTF-8 byte length of `content` (0 if absent); `?` for a missing path |
| `edit_file` | `edit <path> (replace <A> chars with <B>)` — A, B are **byte** lengths of `old_string`, `new_string` despite the word "chars" (code wins) [accretion] |
| `write_skill` | `Save skill "<name>" — <first 80 chars of description>` |
| any other | the tool name |
| hook `ask` | `<description> (hook: <reason>)` |

Shell label, from the guard verdict of the command (1.12):

- Deny: `⛔ BLOCKED — <why>: <consent>`
- NeedsApproval: `⚠️ DESTRUCTIVE — <why>: <consent>` (the emoji is U+26A0 U+FE0F)
- NeedsApproval by `git-history` (1.12.5, this runtime's own): `✋ ASKS FIRST — <why>: <consent>`
- Allow, a named script on the line (an interpreter with a script path, 1.12.7):
  `Run (executes the code in `<s1>`, `<s2>` — not shown on this line): <consent>`
- Allow otherwise: `Run: <consent>` (`background: <consent>` for `run_in_background`)
- `network: true`: whole card prefixed `🌐 NETWORK ACCESS — ` (network commands are Left out, section 6)
- non-empty `output_file` (trimmed): `\n→ writes its output to <file> (created or overwritten)`
  appended

The **consent form**: the line split into stages exactly as `run_command` splits it; stages joined
by ` ; `, ` | `, ` && `, ` || `; each argument shown bare when it is non-empty and every character is
alphanumeric or one of `-_./:=@%+,~^#`, else in single quotes with `'` written `'\''`; a lifted
`2>/dev/null` / `2>&1` re-appended at the end; `\n`, `\t`, `\r` written as those escapes and every
other control or invisible character (U+200B–200F, U+202A–202E, U+2060–2069, U+FEFF, U+00AD) as
`\u{XXXX}` (lowercase hex, at least 4 digits). Never truncated. A line that does not split is shown
raw, escaped.

### 1.5 Event sequence (MUST)

Wire names from the event stream: `action_staged {id, tool, input, description}`,
`action_resolved {id, decision, result}`, `client_tool {id, tool, input}`, `done {reason}`.
`decision` is the verb `confirm` or `reject` (not the ledger's `confirmed`/`rejected`, and not the
CLI `actions[]` log's `confirmed`/`rejected`) [accretion: three spellings of one decision].

Turn that stages: `… action_staged × k … (tool_executing, tool_result) × auto calls …
done{awaiting_confirmation}`. Then per confirm call: `action_resolved`; when it was the **last**
pending action of the turn: `session {id, model}`, then the resumed loop's events, ending in its own
`done`. A confirm that leaves others pending emits only `action_resolved`.

A confirmed call emits **no** `tool_executing` / `tool_result`: its result rides on
`action_resolved.result` (the tool's client JSON).

### 1.6 The confirm door (MUST)

Request: `{session_id, action_id, decision}` with decision either
`confirm {edited_input?, client_result? {for_model, for_client}}` or `reject {reason?}`.

1. The action must exist, belong to `session_id` and to this scope, else `Unknown action` (same
   text for all three, so a cross-scope probe learns nothing). It must be `pending`, else
   `Action already <status>`.
2. Take the session lock (TTL 300 s); busy → refused, session busy. Re-read the row under the lock and
   proceed only if still `pending` (an action runs at most once).
3. **Confirm**: the operator **deny** rules are re-checked against the input that will run (the
   edited input if any, schema-coerced). A match resolves the action as a rejection: ledger
   `rejected`, result text `User rejected this action.`, client
   `{"denied_by_rule":"<rule>","reason":"User rejected this action."}`, event decision `reject`.
   Otherwise: a client-executed tool takes `client_result` verbatim (secret-redacted like any
   result); with none, `{"error":"no client result"}` is both texts. Any other tool is executed with
   the (edited) input; execution re-runs schema + vet, so the guard's Deny tier still refuses. Ledger
   `confirmed`, event decision `confirm`, event `result` = client JSON. PostToolUse hooks annotate the
   model text (hooks spec).
4. **Reject**: reason = trimmed `reason`, or `User rejected this action.` when absent/blank.
   Ledger `rejected`, result text = `{"rejected":true,"reason":"<reason>"}` (compact JSON, this key
   order), client JSON the same object, event decision `reject`.
5. Emit `action_resolved`. If other actions of the turn are still pending, stop (the host is told how many
   remain). Otherwise append one user message carrying a tool result for **every**
   tool call of the last assistant message, taken from the ledger by id in message order, with
   `is_error` true exactly for `rejected` and `abandoned` rows (and for a missing row, whose text is
   the history spec's missing-result text); emit `session`; run the loop.

#### 1.6.1 Actions nobody answered (MUST)

- **New message on a session with pending actions**: every pending action is resolved `rejected`
  with `{"rejected":true,"reason":"User continued the conversation without confirming this action."}`
  and paired off before the new message is stored. No `action_resolved` is emitted.
- **Host abandons** (crash, teardown): resolved `abandoned` with
  `{"error":"This action was never decided: the host stopped, or the turn was torn down, before anyone answered the approval. It was NOT run. Call it again if it is still needed.","abandoned":true,"not_run":true}`.
  The host chooses which of the two applies. SHOULD.

### 1.7 What the model reads as the tool result

| Case | Tool result text | `is_error` |
|---|---|---|
| Card rejected (tier, rule, `--decision deny`, person) | `{"rejected":true,"reason":"<reason>"}` | true |
| Card confirmed but a deny rule matches at confirm | `User rejected this action.` | true |
| Card-less call refused by a deny rule | `User rejected this action.` | true |
| Pre-stage refusal (schema, vet) | the message, plain text [accretion: four shapes for "did not run" across the rows of this table; the goldens pin them, so v1 MUST keep them] | true |
| Confirmed or inline call that errs | the tool's own text (tools spec; e.g. `{"error":"…"}`) | false |
| Continued without confirming | `{"rejected":true,"reason":"User continued the conversation without confirming this action."}` | true |

`User rejected this action.` is the **one** text for every decider that is not the action's own
merits (a person, a deny rule, a judge): the model cannot tell a rule from a person and learns
nothing about which rules exist. Operator-facing channels (stderr, `data.denied_by_rule`) name the
rule. MUST.

### 1.8 The tier matrix (MUST)

Inputs: tier, `park` flag, operator rules, a read fence (workdir + read roots; 1.14), tool, input.
Pure. Evaluated by the host for each **staged** card. Auto-class calls never reach it.

Order:

1. (`request_access` — Left out.)
2. **Rules**: deny → `Reject("User rejected this action.")` (never parks); allow → `Confirm`.
   A shell call with an `output_file` gets no allow (1.11.5).
3. **Base matrix** (table below).
4. **Park conversion** when `park` is on and the base is a Reject:
   - `rw`, shell tool: NeedsApproval → `Park(<guard why>)`; anything else keeps the Reject.
   - `ro`: an `output_file` → `Park("writes its output to <file> — a file write; approve or deny it")`;
     shell tool: Deny → keep Reject; NeedsApproval → `Park(<why>)`; Allow →
     `Park("not on the read-only auto-safe list — operator approval")`; any other tool →
     `Park("'<tool>' is write-class — approve or deny it")`.
   - other tiers: keep the Reject.
5. (Network commands — Left out.)

Base matrix (`R:` = Reject with this exact reason; `<why>` = the guard's reason):

| Staged call | `none` | `ro` | `rw` | `yolo` |
|---|---|---|---|---|
| confirm-class non-shell (`write_file`, `edit_file`, `write_skill`, client tools) | R: `auto-rejected: '<tool>' is a write-class tool and this is a --tools none run` | R: `auto-rejected: '<tool>' is a write-class tool and this is a --tools ro run` | Confirm | Confirm |
| shell, `output_file` set | R: `auto-rejected: no tool grants on this run` | R: `auto-rejected: read-only run — output_file writes a file (rerun with --tools rw for writes)` | by command, rows below | Confirm |
| shell, command auto-safe (1.14) | R: no tool grants (as above) | Confirm | Confirm | Confirm |
| shell, guard Allow, not auto-safe | R: no tool grants | R: `auto-rejected: read-only run — command is not classified read-only (rerun with --tools rw or yolo for writes)` | Confirm | Confirm |
| shell, guard NeedsApproval | R: no tool grants | R: read-only (as above) | R: `auto-rejected: destructive tier needs a fresh human approval (<why>) — run it interactively` | Confirm |
| shell, guard Deny | R: no tool grants | R: read-only (as above) | R: `auto-rejected: catastrophic tier (<why>)` | Confirm (the tool refuses at execute) |

What a run actually sees, given the engine fast paths (1.3) and the CLI's tool set:

| Tier | Tools offered | Confirm-class calls |
|---|---|---|
| `none` (CLI default) | no builtins (MCP tools still, with `--mcp`) | — |
| `ro` | all builtins; `memory` answers `view` only | staged; matrix decides |
| `rw` | all builtins | staged; matrix decides |
| `yolo` | all builtins | run inline, never staged (unless a rule matched, a hook asked, or the tool is client-executed) |

A `deny` rule that matches a confirm-class call under `yolo` disables the fast path (it needs "no
rule matched"), so the call is staged and the matrix rejects it with the unattributed text.

The read-only `memory` refusal text, for any command but `view`:
`{"error":"memory is read-only in this run: `view` is the one command it answers, so `<command>` is refused and /memories is unchanged. Put what you meant to save in your reply instead."}`.

`--tools` values (case-insensitive): `none`; `ro` | `read` | `readonly`; `rw` | `write`;
`yolo` | `all`. Anything else: `unknown --tools mode '<value>' — pick one of: none, ro, rw, yolo`
(exit 2).

### 1.9 Approvals modes and the CLI drain (MUST for the CLI host)

`--approvals` (case-insensitive): `reject` | `off` (default; no one to ask, the matrix's Reject
stands); `park` | `human` (a Reject the matrix converts to Park leaves the card staged and exits);
`auto` | `judge` (Left out). Other: `unknown --approvals mode '<value>' — pick one of: reject, park, auto`.

The CLI drain, after the send returns:

1. Queue = the staged actions from the event stream, FIFO in the order staged.
2. For each: a `--confirm-action` verdict for this exact id wins (`approve` → Confirm,
   `deny` → `Reject("User rejected this action.")`); otherwise, if a deny rule matches, write
   `[denied <tool> by permission rule "<rule>"]` to stderr (always, also with `--json`), then the
   matrix (1.8) with the read fence = the canonical `--cwd`.
3. **Park**: stop draining. Print the parked object (2.4) on stdout (with `--json` merged with
   `text`, `actions`, `ticks`, `chronos_warnings`; without `--json` also a stderr line
   `[parked <tool> — <description> — resume with --confirm-action <id> --session <sid>]`), exit
   **3**. Already-decided earlier cards stay decided (they ran); later cards stay pending,
   undecided. `destructive` = the command's guard verdict is NeedsApproval.
4. Otherwise call the confirm door. Log
   `{"tool","description","decision":"confirmed"|"rejected","reason":<text>|null}` into
   `actions`; without `--json` write `[auto-confirm <tool> — <description>]` or
   `[auto-reject <tool> — <description>]` to stderr. When the confirm resumed the loop, append the
   newly staged actions to the queue.
5. Inline-run confirm-class calls (yolo, allow rule) are logged into `actions` as `confirmed` with
   reason `null`.

**Resume** (`--confirm-action A --decision approve|deny|reject --session S`): the queue is every
pending action of S read from the store, ordered by `created_at` (ms) then `id` — calls staged in the
same millisecond come back in **lexical id order**, not the model's order [accretion]; v1 SHOULD store
the call's index in its message and order by it; the verdict is spent on
A only, every other pending card goes through the matrix again (and may park again, exit 3). Its
description is recomputed: the consent form for a call with a `command`, else the tool name (no
guard label, no `Run:`) [accretion: the store does not keep the card text]. Checks, each `error: <text>` on stderr and exit 2:
`--confirm-action needs --session <id>`; `--confirm-action needs --decision approve|deny`;
`a resume continues a turn; it takes no prompt`; `--fork-from starts a fresh branch; it cannot
resume a parked turn (--confirm-action)`. A bad `--decision` value:
`--decision <v>: expected approve or deny` (exit 2). A non-pending A: run fails, exit 1, message
`no staged action '<A>' in session <S> — it may have expired or been decided already`. A resume
reads no stdin. It rebuilds its tools from its own `--tools`, so the caller MUST repeat `--tools`,
`--cwd`, `--db`, `--scope` and the model flags.

Exit codes: 0 done, no errors; 1 run failed or ended with errors; 2 usage, policy or startup
refusal; 3 parked.

### 1.10 Mid-turn tier changes

Rust:

- **Engine**: the allow/deny rules and the yolo fast path are fixed when the agent is built. A
  turn cannot change them.
- **CLI**: the tier is fixed per process. The only "mid-turn" change is a resume run with a
  different `--tools`: the resumed turn's remaining cards, all later calls, and the **tool list sent
  to the model** (the `memory` variant; `none` drops every builtin) follow the resuming process.
- **TUI**: the permission mode (Normal → AcceptEdits → Plan → Bypass → Auto, Shift+Tab) changes at
  any time and applies at the next decision point (a newly staged card, or the next card after a
  confirm completes). Cycling **into Bypass** re-decides the front card at once and the queue
  cascades one card at a time; other modes wait for their next edge.
- **FFI**: the engine has no tier; the app answers cards with its own policy whenever it likes.
- An already-staged action stays `pending`, decided by whoever answers it, under the policy in
  force **when it is answered**. The engine re-applies only the deny rules at confirm (1.6); it
  never re-applies a tier.

v1: the tier, park flag and rules are **inputs to each decision**, read from the host at the moment
of the decision (the fast-path check at staging time, the matrix when a card is answered). A tier
change therefore affects the next staged call and every still-pending card answered after it, and
never an action already resolved. The tool list sent to the model is fixed for a turn (prompt-cache
prefix) and rebuilt only at the next turn: [open] whether a resume may change it, as Rust does.

### 1.11 Operator permission rules (MUST)

#### 1.11.1 Grammar

A rule is a string: `tool_glob` or `tool_glob: arg_glob`, split at the **first** `:`, both sides
trimmed (the arg glob may contain more colons). Blank entries are skipped. Globs: `*` = any run of
characters (including `/`), `?` = exactly one character, everything else literal, case-sensitive,
whole-string match.

Primary argument per tool: `command` for the shell tools; `path` for `read_file`, `write_file`,
`edit_file`, `request_access`, `list_dir`, `grep`, `glob`. A missing key reads as the empty string.
Other tools have none.

A rule with an arg glob covers a tool **without** a primary argument only when the arg glob matches
every argument (it matches the empty string, e.g. `*`), or when it is a **deny** whose tool glob is
exactly that tool's name (fails closed: it refuses every call). Such a rule that cannot act as
written is kept and named on stderr:
`permissions: "<raw>" (<source>): <tool_glob> has no built-in argument a rule can narrow to — unless it declares one, the rule <approves no call|denies every call> of it`
(source = `global`, `project` or `argv`). SHOULD.

#### 1.11.2 Precedence

All deny rules are evaluated first; the first matching deny wins. Then allow rules; within a list
the first match wins, in load order (global, then project, then argv). No match = no decision, the
caller falls through to its matrix. Empty rule set: never a decision, nothing resolved.

#### 1.11.3 Shell lines are judged stage by stage

The command (after lifting `2>/dev/null` / `2>&1`) is split into stages as `run_command` splits it.
For each stage two spellings are tried: the argv joined with single spaces, and the same with every
argument that is empty or contains whitespace, `'` or `"` wrapped in single quotes; for deny only,
also the argv with argv[0] cut to its basename.

- Deny: matches the whole line as written, OR any stage in any of its spellings.
- Allow: applies only when **every** stage is matched by some allow rule (as-written spellings
  only, never the basename form); the decision names the first stage's rule. A line that does not
  split gets **no** allow.

So `allow run_command: git *` does not approve `git status ; curl …`, and
`deny run_command: curl *` catches `ls && /usr/bin/curl -T …`.

#### 1.11.4 Paths are judged as places

For a path tool, the argument is normalised by text (`.` and empty components dropped, `..` pops a
component; a relative path that climbs above its start keeps its leading `..`; an absolute one stops
at `/`; the empty path is `.`), made absolute against the workdir, and — when it lies inside the
workdir — also resolved on disk (`fs.resolve`, 1.15) to catch symlinks. Spellings judged: for each
candidate inside the workdir, its workdir-relative form (`.` for the workdir) and that form under
every workdir name (as named, and canonical); for one outside, its absolute form.

- Deny matches the argument as written, or any spelling; for `grep`/`glob` also when the walk root
  is at or below the literal directory prefix of a deny glob anchored at a directory (`secrets/*`
  refuses a grep rooted at `secrets` or `secrets/x`). A walk rooted above it is not refused here; the
  file tools filter denied entries during the walk (tools spec).
- Allow matches resolved spellings only: `allow src/*` approves nothing `src/../.env` names.
- A path-less `list_dir` / `grep` / `glob` is judged as `.`.

#### 1.11.5 `output_file` is a second action

A shell call with a non-empty (trimmed) `output_file` is also judged as `write_file` of that path:
a deny of either refuses the call; an allow is withheld (the call gets no allow, only a possible
write deny). The tier matrix treats it as a file write in `ro`.

#### 1.11.6 Declared primary arguments for host client tools (SHOULD)

A host may declare, per client tool outside the table, the input key that is its primary argument.
Then a deny's arg glob applies to that value, as written and stage by stage like a command line
(never resolved as a path); an allow still judges the tool by its name alone (nothing here knows
the client's grammar). A value that is not a string, or an input that is not an object, reads as no
argument; a missing key reads as `""`. Declaring a key for a builtin is an error unless it is the
builtin's own key: `<tool>: the permission rules judge <tool> by its built-in argument `<builtin>`, not `<key>``;
an empty key: `<tool>: the primary argument must name an input key`.

#### 1.11.7 Where rules come from (host input)

The runtime takes two lists (allow, deny) with a source label per rule. The CLI host builds them:

| Source | Contributes | Key |
|---|---|---|
| operator config `$BATON_HOME/config.toml` (default `~/.baton/config.toml`) | allow and deny | `[agent.permissions] allow`, `deny` |
| legacy config-home `settings.toml` | fills keys `config.toml` does not set [accretion] | `[permissions] allow`, `deny` |
| project `<cwd>/.baton/config.toml` (legacy `<cwd>/.baton/settings.toml`) | **deny only**; an `allow` there is dropped with a warning | same keys |
| argv `--deny RULE` (repeatable) | deny only, appended last; there is no `--allow` | — |

Each key must be an array of strings; anything else makes the file malformed. A malformed or
unreadable policy file **refuses the run** (exit 2, `refusing to start: an operator policy file
could not be loaded, and running without it would drop the deny rules or blocking hooks it holds:`
then one line per file, then `fix the file (or move it aside) and run again`). Rust also pins the
allow list at the process's first load so a mid-session rewrite can only tighten; in v1 that
pinning is the host's job.

#### 1.11.8 A tool denied on every call is not offered

Before the tool list is sent, a tool is removed when some deny rule covers every call of it: a rule
naming it with no arg glob, or with an arg glob matching every argument (`*`), or (for a tool with
no primary argument) any rule that covers it. A pattern that singles out arguments keeps the tool
(`read_file:` with an empty glob refuses only a path-less read). `--deny write_skill` removes
`write_skill`; `--deny 'run_command: git push*'` keeps `run_command`.

### 1.12 The command guard (MUST)

Pure function: command line + home directory + deny-rule set → `Allow`, `Deny(why)` or
`NeedsApproval(why)`. Defense in depth over a command line, not a sandbox.

- **Deny**: catastrophic or irreversible. Refused in every tier and mode; never parked.
- **NeedsApproval**: recoverable but risky. Needs a fresh human approval each time: `rw` rejects
  or parks it, `yolo` runs it, a person may approve it.
- **Allow**: falls through to the tier and the allowlist.

#### 1.12.1 Tokenising

The guard has its own tokenizer (it must agree with `run_command`'s on every word, since flag tests
compare bare words):

- Quotes `'`, `"` and backtick open a quoted region; inside `'` and backtick everything is literal;
  inside `"` a backslash escapes the next character. Quotes are removed; an empty quoted word is
  still a word. Outside quotes a backslash escapes the next character.
- Unquoted `;`, newline, `|`, `&` end a segment (`&&` and `||` are one separator), and so does
  `$(` (the `)` stays in its word). Whitespace separates words. `<` and `>` are ordinary characters.

Two checks run on the **whole line with all whitespace removed** first:
`:(){:|:&};:` → `Deny("fork bomb")`; any of `>/dev/disk`, `>/dev/rdisk`, `>/dev/sd`, `>/dev/nvme` →
`Deny("redirect onto a raw disk device")`.

Every check in the guard is string computation and runs identically on every OS, Zigix included.
Some of its vocabulary is OS-flavoured — device names `/dev/disk*`, `/dev/rdisk*` and binaries
`diskutil`, `hdiutil`, `newfs`, `caffeinate`, `osascript`, roots `/System /Library /Applications
/Users` [OS: macOS]; `/dev/sd*`, `/dev/nvme*`, `wipefs`, `mkswap`, `ionice`, `setsid`, `/home`
[OS: Linux] — but none of it is conditional. Command names are compared by basename, ASCII-lowercased
(macOS volumes ignore case, so `GIT` runs git).

#### 1.12.2 Readings of a segment

Words containing `=` and not starting with `-` are environment assignments and are skipped
wherever a command is expected. A command's name is its last `/` component, ASCII-lowercased. If it
is a **wrapper**, its own options are skipped and the next command is read, repeatedly. Every
command named on the way (wrappers included) is a **reading**; the last non-wrapper is the
**effective command**. A segment of only wrappers has no effective command.

| Wrapper | Options that take the next word as value |
|---|---|
| `sudo` | `-u -g -h -p -C -D -r -t -T -U --user --group --host --prompt --close-from --chdir --role --type --command-timeout --other-user` |
| `doas` | `-u -C` |
| `nohup`, `command`, `setsid` | none |
| `time` | `-f -o --format --output` |
| `nice` | `-n --adjustment` |
| `exec` | `-a` |
| `xargs` | `-I -L -n -P -s -d -E -a --arg-file --delimiter --max-lines --max-args --max-procs --max-chars --process-slot-var` |
| `caffeinate` | `-t -w` |
| `stdbuf` | `-i -o -e --input --output --error` |
| `ionice` | `-c -n -p -P -u --class --classdata --pid --pgid --uid` |
| `env` | `-u -C -P --unset --chdir`; also skips `NAME=value` words and a lone `-`; `-S LINE`, `-SLINE`, `--split-string LINE`, `--split-string=LINE` replace themselves with LINE's whitespace-split words, read as the command |
| `timeout`, `gtimeout` | `-s -k --signal --kill-after`; then one more word (the duration) |

Option skipping: `--` ends options; a word not starting with `-` (or a lone `-`) is the command. A
long option takes the next word when listed. A short cluster `-abc` takes the next word when its
first listed value letter is the cluster's **last** character; earlier, the value is attached.

#### 1.12.3 Rules per segment, in order (first verdict that applies)

0. Nesting deeper than **8** (a shell's or launcher's command inside another):
   `Deny("commands nested more than 8 deep (a shell or launcher running another) cannot be screened")`.
1. **Blocked binary** — any reading is in the binaries list, or (builtin `format-families`) starts
   with `mkfs.` or `newfs_`:
   `Deny("`<name>` is a destructive/irreversible command (use `trash` for recoverable deletion)")`.
2. **Operator prefix** — any reading matches a prefix entry (1.12.6):
   `Deny("`<entry words>` is on the operator's list of refused commands")`.
3. No effective command → Allow.
4. `raw-disk-write`: `tee`, `cp` or `mv` with any argument starting `/dev/disk`, `/dev/rdisk`,
   `/dev/sd`, `/dev/nvme`: `Deny("`<cmd>` writing to a raw disk device destroys the volume")`.
5. `find-destructive`: `find` with an argument `-delete`:
   `Deny("`find … -delete` bulk-deletes every matched path")`.
6. **Launched commands** (`find` `-exec`/`-execdir`/`-ok`/`-okdir` up to `;` or a `+` right after
   `{}`; `fd` `-x`/`-X`/`--exec`/`--exec-batch` up to `;` or end, also `--exec=cmd`, attached `-xcmd`
   and `-x` closing a cluster, where `CEScdejot` are value letters that end a cluster; `rg --pre CMD` /
   `--pre=CMD`). Each launched argv is judged as a segment one level deeper. Its Deny →
   `Deny("`<cmd> … <flag> <launched basename>` runs a refused command over every match: <why>")`.
   Otherwise the segment is **NeedsApproval**: the launched command's own NeedsApproval reason, or
   `` `<cmd> … <flag> <x>` runs `<x>` over every match, on paths produced while it runs — they are not on this line to screen ``.
7. `recursive-perm-structural`: `chmod`/`chown` with `-R`, `--recursive`, or a single-dash
   all-letter cluster containing `R`, and any argument that is a structural target:
   `Deny("recursive <cmd> targeting a structural path (home / a home child / root / .git)")`.
   Structural target (one trailing `/` dropped): `/`, `~`, `/*`, `~/*`; `~/x` expanded with home;
   home itself; a direct child of home; `.git` or anything ending `/.git`; `/Users`, `/home`,
   `/etc`, `/var`, `/usr`, `/bin`, `/sbin`, `/System`, `/Library`, `/Applications`.
8. `system-power`: `shutdown`, `reboot`, `halt`, `poweroff`: `Deny("system shutdown/reboot")`.
9. **Shell inline line**: for `bash sh zsh dash ksh fish`, each inline program (below) is judged as
   a whole command line one level deeper; its Deny → `Deny("`<cmd> <flag>` runs a refused command: <why>")`.
10. **Inline program** (any interpreter in 1.12.4 with an eval flag): with builtin
    `inline-destructive`, split the program text on whitespace and ``; | & ( ) ` " ' , [ ] { } =``:
    a piece whose basename (lowercased) is a blocked binary →
    `Deny("`<cmd>` runs an inline program that invokes `<bin>` — a destructive command")`; a prefix
    entry found in the pieces (head by basename, rest in order after it) →
    `Deny("`<cmd>` runs an inline program that names `<entry>` — on the operator's list of refused commands")`.
    Otherwise `NeedsApproval("inline code via `<cmd>` can't be statically screened — run it only behind a fresh approval")`.
11. **awk/gawk** programs (the `-e`/`--source` texts, else the first non-flag argument when there
    is no `-f`/`-e`/`--source`) that call `system(` or contain an unquoted single `|`: same two Deny
    peeks with texts `` `<cmd>` runs a program that invokes `<bin>` — a destructive command `` /
    `` `<cmd>` runs a program that names `<entry>` — on the operator's list of refused commands ``,
    else `NeedsApproval("`<cmd>` program invokes a shell command (`system` or `|`) — run it only behind a fresh approval")`.
12. **git** (1.12.5).
13. Allow.

Across segments: the first Deny wins; otherwise the first NeedsApproval. Between segment i and i+1
(the splitter does not tell `|` from `;`):

- `download-to-shell`: effective `curl`/`wget` followed by `sh`/`bash`/`zsh`/`dash` →
  `Deny("piping a download straight into a shell")`.
- Next segment's effective command is an interpreter of 1.12.4 that names no program (no eval
  program, every argument a flag or `-`) →
  `NeedsApproval("`<next>` runs a program piped in from `<this cmd>` — it is built while the command runs, is nowhere on this line, and cannot be screened at all")`.

**v1 MUST** evaluate every segment before deciding: any Deny in any segment wins, and the stdin
rule only contributes a NeedsApproval reason.

#### 1.12.4 Inline programs

| Interpreter | Eval flags | Value letters that end a cluster |
|---|---|---|
| `python`, `python3` | `-c` | `WXm` |
| `python2` | `-c` | `QWXm` |
| `node` | `-e --eval -p --print -pe` | `Cr` |
| `deno` | subcommand `eval` | — |
| `bun` | `-e --eval` | `r` |
| `ruby` | `-e` | `CEFIKr` |
| `perl` | `-e -E` | `FIMm` |
| `php` | `-r -B -R -E` | `FScdftz` |
| `bash sh zsh dash ksh fish` | `-c` | `Oo` (none for `fish`) |
| `osascript` | `-e` | `ls` |

An eval flag is found as its own word (program = next word), as `--flag=prog`, as `-cprog`
(attached), or closing a cluster (`-Ic prog`); the cluster search stops at a value letter. Every
argument is scanned, repeated flags give several programs (joined with a space for the peek); one
layer of matching surrounding quotes is stripped from each.

#### 1.12.5 git

Global options before the subcommand: `-c KEY=V` (or `-cKEY=V`, `-c=KEY=V`) with a key outside the
inert set → `NeedsApproval("`git -c <kv>` sets config that can make git launch a program — run it only behind a fresh approval")`;
any `--config-env…` → `NeedsApproval("`git <word>` sets config from the environment — run it only behind a fresh approval")`.
Inert keys (lowercased): `user.name user.email core.quotepath core.autocrlf core.safecrlf
core.filemode core.ignorecase core.abbrev init.defaultbranch pull.rebase pull.ff merge.ff
push.default fetch.prune column.ui`, and prefixes `color.`, `advice.`, `i18n.`. Options taking the
next word: `-C -c --git-dir --work-tree --namespace --exec-path --super-prefix` (a word with `=`
takes none).

| Subcommand | NeedsApproval when | Reason |
|---|---|---|
| `push` | `--force`, `--force-with-lease`, `--force-if-includes`, `--mirror`, `-f`, a single-dash cluster containing `f`, a refspec `+x`; or `--delete`, `-d` | `git push force/delete rewrites published history` |
| `reset` | `--hard`, `--merge`, `--keep` | `git reset --hard/--merge/--keep discards working-tree changes` |
| `checkout` | no `-b`, or `-f`/`--force` | `git checkout moves/overwrites working-tree state (branch creation via -b is the allowed form)` |
| `switch` | neither `-c` nor `--create`, or `-f`/`--force`/`--discard-changes` | `git switch changes working-tree state (branch creation via -c is the allowed form)` |
| `restore` | no `--staged`, or `--worktree` | `git restore discards working-tree changes` |
| `clean` | `--force` or a single-dash cluster containing `f` | `git clean deletes untracked files` |
| `branch` | `-D`, or `-d` with `--force` | `git branch -D force-deletes a branch (may drop unmerged commits)` |
| `stash` | first argument not `list`/`show` | `git stash rewrites the working tree (and sweeps up other writers' edits in a shared checkout) — commit, or use a worktree` |
| `filter-branch` | always | `git filter-branch rewrites history` |

Flags are matched as whole words, and in addition any `push` word starting `--force` (with or
without `=…`) and any refspec starting `:` count as force/delete (v1 MUST). No golden exercises
these forms.

#### 1.12.6 The deny-rule set

`{binaries: [...], builtins: [...], prefixes: [[word, ...], ...]}`.

- **Defaults** — binaries: `rm rmdir shred srm unlink dd mkfs newfs hdiutil diskutil fdisk gpt
  parted wipefs mkswap gparted format` (17); builtins: `format-families raw-disk-write
  find-destructive recursive-perm-structural system-power fork-bomb download-to-shell
  inline-destructive` (all 8), and this runtime's own `git-history`; prefixes: none.
- **Floor** (no host list can remove it) — binaries `rm rmdir shred srm dd mkfs newfs fdisk gpt
  parted wipefs mkswap` (12); builtins `format-families raw-disk-write fork-bomb find-destructive
  download-to-shell`.
- A host may install its own set (SHOULD): it **replaces** the defaults and is then unioned with
  the floor. Unknown builtin names are ignored. Unparseable or absent → the defaults.
- **Operator exec deny list** (`[agent.exec] deny`; SHOULD): Rust installs the **operator's**
  entries (global config, plus the deny record, Left out) into the guard as prefixes; the
  **project's** entries reach only the `run_command` planner (1.13), with the planner's message.
  [accretion: one list, two matchers, two refusal texts.] v1: one list, operator + project
  entries, judged by the guard only, so every refusal reads
  `blocked (destructive): `<entry>` is on the operator's list of refused commands. Hard-blocked …`.
  Each entry's
  whitespace-split words become a prefix. **Matching**: the entry's first word,
  basename-lowercased, equals the command; each later word must appear, whole and in order, among
  the arguments (a subsequence, not only at the start: `git push` refuses `git -C . push`, and also
  `git commit -m push` — the safe mistake). Checked against every reading (`sudo git push`), the
  inline line of a shell, every `find -exec` / `fd -x` command, and inside inline programs.
- `[agent.exec] unblock_defaults` (operator only) removes named defaults above the floor;
  a floor name or unknown name lifts nothing, with a notice. [open]

v1: the rule set is a value passed to the guard (no process global). `$HOME` for the structural
check comes from the host (`env.home`).

#### 1.12.7 Named scripts (for the card only)

Per segment whose effective command is an interpreter of 1.12.4 without an inline program: its
first argument that is not `-` and does not start with `-` (quotes stripped) is a named script.
Allow-tier; used only for the card label (1.4).

### 1.13 `run_command` screening that refuses a call (MUST)

Order inside the vet (pre-stage) and again at execute: empty command →
`run_command: 'command' is required`; guard Deny →
`blocked (destructive): <why>. Hard-blocked by the command guard — if genuinely intended, the operator must run it manually.`;
output controls (tools spec); then per stage, in order: exec deny list, allowlist, binary
resolution (tools spec), launched-command screen, protected operand, posture operand. Every plan
message is prefixed `run_command: `.

**Rust does** check the guard at the vet only for `run_command`; `run_in_background` has no vet, so a
Deny-tier background command is staged (card `⛔ BLOCKED …`), rejected by `ro`/`rw`, and under
`yolo` refused at execute with `{"error":"blocked (destructive): …"}` [accretion]. **v1 does** run
the same pre-stage vet for both shell tools.

**Allowlist** (argv[0] basename; default 51 entries): `ls cat head tail wc file stat du df echo
pwd uname grep rg find fd mkdir cp mv trash touch chmod sed awk diff patch sort uniq tr cut paste
tee curl jq git make cmake cargo rustc go swift xcodebuild xcrun npm npx yarn pnpm python3 python
node brew`. No shell, no `rm` (use `trash`). The operator's `[agent.exec] extra_allow` (operator
config only, never a project's) adds basenames, or absolute paths that admit exactly that file.
Refusal:
`run_command: command not in allowlist: <basename> — an operator extends the list with `extra_allow` under `[agent.exec]` in their own config.toml ($BATON_HOME/config.toml); a project's copy does not grant it, and is not yours to write. This is direct exec, not a shell, so a wrapper or builtin (`env VAR=x cmd`, `which`, `for`, `xargs`) is not a way round it`.
A launched command (`find -exec X`) is held to the list:
`` run_command: `<launcher> <flag>` launches `<X>`, which is not in the allowlist — a command started by `<launcher>` is held to the list exactly as one on the line is ``.

**Exec deny list** in the planner (operator + project entries; in the Rust CLI an operator entry is
refused first by the guard, so this text shows for a project-only entry, or in an embedder that never
installed the prefixes; Rust only, v1 refuses through the guard, 1.12.6):
`run_command: denied by the operator's deny list ([exec] deny = "<entry>") — not available to agents on this machine in any mode`.

**Protected operands.** Every argument of every stage, in every spelling a binary might read it:
the word; the value of `--flag=value`; for a single-dash word, the rest after the first letter and
after each further letter of the leading alphanumeric run; each of those with a leading `@`
removed; a `file://` or `file://localhost` URL as its percent-decoded path. Each is made absolute
(`~` / `~/…` against home; relative against the workdir) and resolved (`fs.resolve`). It is refused
when it falls under a protected root (component-wise, ASCII-case-insensitive everywhere, because
macOS volumes ignore case: case only ever widens a refusal), unless the workdir
itself is inside that root and the path is inside the workdir. Refusal:
`run_command: <arg>: refused — a protected location (credentials, messages, mail, keychains, browser profiles, the fleet's own state). No agent tool reads or writes it, in any mode; if the task genuinely needs something from it, ask the operator to copy it into the working directory`.

Protected roots (each as spelled and canonical):

| Root | OS |
|---|---|
| `~/.ssh ~/.aws ~/.baton ~/.gnupg ~/.netrc ~/.git-credentials ~/.docker/config.json ~/.kube ~/.azure ~/.config/gcloud ~/.config/gh ~/.config/secrets ~/.config/rust-agent ~/.local/share/rust-agent` | all |
| `~/Library/Keychains ~/Library/Cookies /Library/Keychains /private/var/db/dslocal` | [OS: macOS] |
| `~/Library/Messages ~/Library/Mail ~/Library/Safari`, `~/Library/Application Support/{Google/Chrome, BraveSoftware, Firefox, Microsoft Edge, Arc, Chromium}` | [OS: macOS] |
| `~/.config/google-chrome ~/.config/chromium ~/.config/BraveSoftware ~/.config/microsoft-edge ~/.mozilla` | [OS: Linux] |
| `$AGENT_CONFIG_HOME`, `$BATON_HOME`, `$XDG_DATA_HOME/rust-agent` when set | all |

The list is checked on every OS (a missing root never matches); on Zigix only the "all" rows and
the pinned homes are meaningful. [open] whether Zigix adds roots of its own.

**Posture operands** (SHOULD): an operand naming the agent's own configuration (`config.toml`,
`config.toml.lock`, `settings.toml`, `hooks.toml`, `mcp.toml`, the project trust file,
`providers.toml`, `qai-auth.json`, `registry.json`, the route trust file, `settings.json`,
`settings.local.json` inside a `.baton/` or `.claude/` directory, the config homes or `~/.claude`) is
refused: `run_command: <arg>: not available to the agent — it is the operator's configuration, managed from outside this session`.
The exact posture-directory rules belong to the file-tools spec.

### 1.14 The auto-safe classifier (the `ro` tier) (MUST)

True only when the guard says Allow, the line has no backtick, splits into at least one segment, and
**every** segment passes:

- No word contains `<(`, `>(` or `<`.
- A word containing `>`: the operator words `>`, `>>`, `1>`, `2>`, `&>`, `1>>`, `2>>` are allowed only
  when the next word is `/dev/null` (both skipped); otherwise only `2>&1`, `1>&2` or a word ending
  `>/dev/null`.
- No word whose basename is `sudo` or `doas`.
- There is an effective command and it is the segment's **first** word (no wrapper, no `VAR=x`;
  basename compared ignoring ASCII case). A segment of only assignments is not safe.
- Every other remaining word is `/dev/null` or inside the **read fence**: every operand spelling
  (as for protected operands) resolves inside the workdir or a read root and not under a protected
  root. Without a workdir the fence is lexical: relative, no `..` component, not starting `~`.
- The command is safe by the table:

| Command | Safe when |
|---|---|
| `cat head tail wc stat md5 shasum sha256sum strings cksum ls du df pwd basename dirname realpath readlink grep egrep fgrep whoami uname uptime which type id groups last w who vm_stat sw_vers system_profiler lsof printenv netstat echo printf cut tr comm paste column diff cmp jq zipinfo true false` (50) | always |
| `node python python3 ruby swift go cargo zig rustc gcc clang npm yarn pnpm pip pip3 brew docker kubectl java xcodebuild git` (22) | exactly one argument: `--version`, `-V` or `version` |
| `npm yarn pnpm pip pip3 cargo brew` | first argument `list ls info show outdated doctor`; every flag (text before `=`) in `--json --long -l --all -a --global -g --parseable --prod --dev -v --verbose --outdated --versions --installed --depth`; every other argument has no `://` and only `[A-Za-z0-9@._/+\-:]` |
| `find` | none of `-delete -exec -execdir -ok -okdir -fls`, nothing starting `-fprint` |
| `sort` | nothing starting `--output` or `--compress-program`, no `o` in any single-dash cluster |
| `uniq` | at most one non-flag argument |
| `xxd` | at most one non-flag argument, no `r` in a single-dash cluster |
| `tree` | no `o` in a single-dash cluster, no `--output` |
| `file` | no `C` in a single-dash cluster, no `--compile` |
| `ps` | no argument containing `e` or `E` |
| `date` | every argument starts `+` or is `-u` / `-R` |
| `hostname`, `ifconfig` | every argument starts `-` |
| `rg` | nothing starting `--pre` |
| `sysctl` | no `-w`, no argument containing `=` |
| `tar` | lists (`--list`, or a single-dash cluster containing `t`) and every argument is `--list --verbose --gzip --bzip2 --xz`, `--file=<x>` without `:`, a single-dash cluster of `tvzjJf`, or a word without `:` |
| `unzip` | has `-l` and every flag is `-l` |
| `git` | 1.14.1 |
| anything else | never |

#### 1.14.1 Auto-safe git

Global options allowed: `--no-pager -P --no-optional-locks --literal-pathspecs --glob-pathspecs
--noglob-pathspecs --icase-pathspecs --no-replace-objects`, and `-C`, `--git-dir`, `--work-tree`
with a value (judged by the fence). Any other global option (notably `-c`, `--config-env`,
`--exec-path`, `-p`) → not safe. No argument may be (text before `=`) `--upload-pack
--receive-pack --exec --output --ext-diff --open-files-in-pager --config-env --textconv --filters`
or start with `-O`. Safe subcommands: `status log diff show shortlog describe rev-parse ls-files
ls-tree blame grep cat-file count-objects cherry whatchanged`; `branch` when every argument is in
`-a -r -v -vv --list --all --merged --no-merged --show-current`; `tag` with no arguments or only
`-l`, `--list`, `-n…`; `remote` with no arguments, exactly `-v`, or `get-url …`; `stash list|show`;
`reflog` bare or `show`; `config` with `--get`/`--list`/`-l` and none of `--file…`, `-f`, `--blob…`.
`ls-remote` is not safe (it dials any URL).

### 1.15 Host inputs (none read directly)

| Input | Used for | Host interface name (see `12-host-interface.md`) |
|---|---|---|
| tier, park flag | matrix, yolo fast path | `policy.tier`, `policy.park` |
| allow / deny rule lists with source labels | 1.11 | `policy.rules` |
| declared primary arguments of client tools | 1.11.6 | `policy.declared_args` |
| guard deny-rule set (or "defaults") | 1.12.6 | `policy.guard_rules` |
| exec `extra_allow`, exec `deny` | 1.13 | `policy.exec_lists` |
| workdir as named and canonical; read roots | path spellings, read fence | `fs.workdir`, `policy.read_roots` |
| home directory | structural targets, `~` expansion, protected roots | `env.home` |
| `AGENT_CONFIG_HOME`, `BATON_HOME`, `XDG_DATA_HOME` values | pinned protected roots | `env.pinned_homes` |
| path resolution [OS: POSIX]: canonicalize an existing path; else the nearest existing ancestor canonicalized, the rest applied in order (`..` pops, `.` skips, a name that is a dangling symlink replaced by its target resolved from the link's directory, at most 40 hops, a longer chain = unresolvable) | 1.11.4, 1.13, 1.14 | `fs.resolve`, `fs.readlink` |
| wall clock, ms | ledger `created_at` (pending order) | `clock.wall_ms` |
| a session lock with TTL | confirm door | `store.acquire_lock` |

The CLI host reads `$BATON_HOME/config.toml` (else `~/.baton/config.toml`), the legacy config-home
`settings.toml` (`$AGENT_CONFIG_HOME`, else `~/.config/rust-agent` / `~/.baton/agent`), and
`<cwd>/.baton/config.toml|settings.toml` to build the lists, and argv for `--tools`, `--approvals`,
`--deny`, `--confirm-action`, `--decision`, `--session`.

## 2. Wire examples

Events of other areas (`tool_start`, `text`, `usage`, …) are omitted. Placeholders:
`<SESSION_ID>`, `<MODEL>`, `<OUTPUT>` (a command's output), `<PREVIEW>` and `<READ_FILE_DATA>`
(the read_file result, tools spec), `<TEXT>` (assistant text so far).

### 2.1 `--tools rw`: one auto call and one card in the same round

Model's tool calls, in this order: `call_1` `read_file {"path":"a.txt"}`, `call_2`
`run_command {"command":"git status"}`.

```
{"type":"action_staged","id":"call_2","tool":"run_command","input":{"command":"git status"},"description":"Run: git status"}
{"type":"tool_executing","id":"call_1","name":"read_file","input":{"path":"a.txt"}}
{"type":"tool_result","id":"call_1","name":"read_file","preview":"<PREVIEW>","data":<READ_FILE_DATA>}
{"type":"done","reason":"awaiting_confirmation"}
{"type":"action_resolved","id":"call_2","decision":"confirm","result":{"command":"git status","status":0,"output":"<OUTPUT>","timed_out":false}}
{"type":"session","id":"<SESSION_ID>","model":"<MODEL>"}
{"type":"done","reason":"end_turn"}
```

`action_staged` precedes the earlier auto call's `tool_executing`. The resumed request carries one
user message with two tool results, `call_1` then `call_2`, both `is_error` absent.
`--json` `actions`: `[{"tool":"run_command","description":"Run: git status","decision":"confirmed","reason":null}]`.
Stderr without `--json`: `[auto-confirm run_command — Run: git status]`.

### 2.2 `--tools ro`: a write is rejected

```
{"type":"action_staged","id":"call_1","tool":"write_file","input":{"path":"a.txt","content":"hello"},"description":"write a.txt (5 bytes)"}
{"type":"done","reason":"awaiting_confirmation"}
{"type":"action_resolved","id":"call_1","decision":"reject","result":{"rejected":true,"reason":"auto-rejected: 'write_file' is a write-class tool and this is a --tools ro run"}}
{"type":"session","id":"<SESSION_ID>","model":"<MODEL>"}
```

The model's tool result: text `{"rejected":true,"reason":"auto-rejected: 'write_file' is a write-class tool and this is a --tools ro run"}`, `is_error` true.

### 2.3 `rw`, NeedsApproval command, default `--approvals reject`

Input `{"command":"python3 -c 'print(1)'"}`; description
`⚠️ DESTRUCTIVE — inline code via `python3` can't be statically screened — run it only behind a fresh approval: python3 -c 'print(1)'`;
resolved with
`{"rejected":true,"reason":"auto-rejected: destructive tier needs a fresh human approval (inline code via `python3` can't be statically screened — run it only behind a fresh approval) — run it interactively"}`.

### 2.4 `rw --approvals park`: park, exit 3, resume

Events: `action_staged` (description
`⚠️ DESTRUCTIVE — git push force/delete rewrites published history: git push --force origin main`),
`done{awaiting_confirmation}`; no `action_resolved`. Stdout with `--json`, exit 3:

```
{"parked":{"action_id":"call_1","session_id":"<SESSION_ID>","tool":"run_command","description":"⚠️ DESTRUCTIVE — git push force/delete rewrites published history: git push --force origin main","reason":"git push force/delete rewrites published history","destructive":true},"text":"<TEXT>","actions":[],"ticks":[],"chronos_warnings":[]}
```

Without `--json`, stdout is the `{"parked":{…}}` object alone and stderr has
`[parked run_command — <description> — resume with --confirm-action call_1 --session <SESSION_ID>]`.

Resume `--session <SESSION_ID> --confirm-action call_1 --decision deny` (same `--tools`, `--db`,
model flags):

```
{"type":"action_resolved","id":"call_1","decision":"reject","result":{"rejected":true,"reason":"User rejected this action."}}
{"type":"session","id":"<SESSION_ID>","model":"<MODEL>"}
…
{"type":"done","reason":"end_turn"}
```

`actions`: `[{"tool":"run_command","description":"git push --force origin main","decision":"rejected","reason":"User rejected this action."}]`
(recomputed description, 1.9). With `--decision approve` the command runs and
`action_resolved.decision` is `confirm`.

### 2.5 Deny rules

`--deny 'run_command: git push*'`, model calls `git push origin main` under `rw`: staged as usual,
stderr `[denied run_command by permission rule "run_command: git push*"]`, resolved
`{"rejected":true,"reason":"User rejected this action."}`.

`--deny 'read_file: secret*'`, model calls `read_file {"path":"secret.txt"}`: no card, no
`tool_executing`:

```
{"type":"tool_result","id":"call_1","name":"read_file","preview":"User rejected this action.","data":{"denied_by_rule":"read_file: secret*","reason":"User rejected this action."}}
```

The model reads `User rejected this action.` (plain), `is_error` true.

`--deny write_file`: `write_file` is absent from the request's tool list.

### 2.6 Guard Deny before any card

`run_command {"command":"rm -rf build"}` in any tier:

```
{"type":"tool_result","id":"call_1","name":"run_command","preview":"blocked (destructive): `rm` is a destructive/irreversible command (use `trash` for recoverable deletion). Hard-blocked by the command guard — if genuinely intended, the operator must run it manually.","data":{"error":"blocked (destructive): `rm` is a destructive/irreversible command (use `trash` for recoverable deletion). Hard-blocked by the command guard — if genuinely intended, the operator must run it manually."}}
```

The model reads that sentence as plain text, `is_error` true. `preview` is the first 400
characters.

### 2.7 `--tools yolo`

`write_file` runs inline: `tool_executing` then `tool_result`, no `action_staged`, no
`awaiting_confirmation`; `actions` logs it as `confirmed`.

### 2.8 Host guard surface (SHOULD)

Verdict: `{"verdict":"allow"}`, `{"verdict":"deny","reason":"<why>"}`,
`{"verdict":"needs_approval","reason":"<why>"}`. Rule set:
`{"binaries":["rm",…],"builtins":["format-families",…],"prefixes":[["git","push"]]}`.

## 3. Invariants

1. A confirm-class call never executes without one of: an explicit confirm through the door, an
   operator allow rule, a PreToolUse allow, or the `yolo` tier — and never when a deny rule matches.
2. A guard Deny command never runs, in any tier, under any confirm, rule or judge.
3. A deny rule's refusal text to the model is exactly `User rejected this action.`; the rule is
   named only to the operator.
4. Deny beats allow; argv deny rules cannot be re-opened by any file.
5. A project file never widens (no project allow, no project `extra_allow`).
6. Only a Reject the matrix gave for want of a person may park; a deny rule's rejection and the
   guard's Deny tier never park. No standing mode or rule approves a NeedsApproval command on its
   own behalf except `yolo` and an explicit operator allow rule.
7. An action executes at most once (status re-read under the session lock).
8. Every tool call of an assistant message gets exactly one tool result before the next request.
9. Shell tools are decided identically by every decider (`run_command` ≡ `run_in_background`).
10. The card shows the exact command that runs (never truncated, invisibles escaped).

## 4. Numbers

| What | Value |
|---|---|
| Guard nesting limit | deeper than 8 → Deny |
| Symlink hops in path resolution | 40 |
| Session lock TTL (confirm) | 300 s |
| `tool_result.preview` | first 400 characters |
| `write_skill` description excerpt | 80 characters |
| Default exec allowlist | 51 basenames |
| Auto-safe plain commands / version-probe binaries | 50 / 22 |
| Default blocked binaries / floor binaries | 17 / 12 |
| Guard builtins (default / floor) | 8 / 5 |
| CLI exit codes | 0 ok, 1 failed, 2 usage/startup, 3 parked |
| Ledger `created_at` | ms since epoch |

## 5. Errors

| Where | Text |
|---|---|
| confirm, unknown/foreign action | `Unknown action` |
| confirm, already resolved | `Action already <confirmed\|rejected\|abandoned\|auto>` |
| confirm, turn running | session busy |
| `--tools` | `unknown --tools mode '<v>' — pick one of: none, ro, rw, yolo` |
| `--approvals` | `unknown --approvals mode '<v>' — pick one of: reject, park, auto` |
| `--decision` | `--decision <v>: expected approve or deny` |
| resume preconditions | the four texts in 1.9, exit 2 |
| resume, action not pending | `no staged action '<A>' in session <S> — it may have expired or been decided already`, exit 1 |
| policy file broken | 1.11.7, exit 2 |
| matrix reasons | table in 1.8 and the park reasons in 1.8 step 4 |
| guard reasons | 1.12.3, 1.12.5 |
| run_command refusals | 1.13 |
| read-only memory | 1.8 |

With `--json`, a failed run prints `{"ok":false,"outcome":<last done reason or null>,"text":"…","error":"<message>"}`.

### 5.1 Exact texts (one per line; `<…>` are substitutions, every backtick is literal)

Inline code spans above that contain backticks are hard to read; this block is authoritative.

Guard reasons (the `<why>` of Deny / NeedsApproval):

```
fork bomb
redirect onto a raw disk device
piping a download straight into a shell
`<next cmd>` runs a program piped in from `<this cmd, or: the previous command>` — it is built while the command runs, is nowhere on this line, and cannot be screened at all
commands nested more than 8 deep (a shell or launcher running another) cannot be screened
`<reading>` is a destructive/irreversible command (use `trash` for recoverable deletion)
`<entry words joined by one space>` is on the operator's list of refused commands
`<cmd>` writing to a raw disk device destroys the volume
`find … -delete` bulk-deletes every matched path
`<cmd> … <flag> <launched argv[0] basename, case kept>` runs a refused command over every match: <why>
`<cmd> … <flag> <x>` runs `<x>` over every match, on paths produced while it runs — they are not on this line to screen
recursive <cmd> targeting a structural path (home / a home child / root / .git)
system shutdown/reboot
`<cmd> <eval flag as written>` runs a refused command: <why>
`<cmd>` runs an inline program that invokes `<bin>` — a destructive command
`<cmd>` runs an inline program that names `<entry>` — on the operator's list of refused commands
inline code via `<cmd>` can't be statically screened — run it only behind a fresh approval
`<cmd>` runs a program that invokes `<bin>` — a destructive command
`<cmd>` runs a program that names `<entry>` — on the operator's list of refused commands
`<cmd>` program invokes a shell command (`system` or `|`) — run it only behind a fresh approval
`git -c <key=value as written>` sets config that can make git launch a program — run it only behind a fresh approval
`git <word>` sets config from the environment — run it only behind a fresh approval
git push force/delete rewrites published history
git reset --hard/--merge/--keep discards working-tree changes
git checkout moves/overwrites working-tree state (branch creation via -b is the allowed form)
git switch changes working-tree state (branch creation via -c is the allowed form)
git restore discards working-tree changes
git clean deletes untracked files
git branch -D force-deletes a branch (may drop unmerged commits)
git stash rewrites the working tree (and sweeps up other writers' edits in a shared checkout) — commit, or use a worktree
git filter-branch rewrites history
```

Matrix and park reasons:

```
User rejected this action.
auto-rejected: '<tool>' is a write-class tool and this is a --tools <none|ro> run
auto-rejected: read-only run — output_file writes a file (rerun with --tools rw for writes)
auto-rejected: read-only run — command is not classified read-only (rerun with --tools rw or yolo for writes)
auto-rejected: destructive tier needs a fresh human approval (<why>) — run it interactively
auto-rejected: catastrophic tier (<why>)
auto-rejected: no tool grants on this run
writes its output to <file> — a file write; approve or deny it
not on the read-only auto-safe list — operator approval
'<tool>' is write-class — approve or deny it
User continued the conversation without confirming this action.
```

`run_command` refusals (model-facing, plain text):

```
run_command: 'command' is required
blocked (destructive): <why>. Hard-blocked by the command guard — if genuinely intended, the operator must run it manually.
run_command: command not in allowlist: <basename> — an operator extends the list with `extra_allow` under `[agent.exec]` in their own config.toml ($BATON_HOME/config.toml); a project's copy does not grant it, and is not yours to write. This is direct exec, not a shell, so a wrapper or builtin (`env VAR=x cmd`, `which`, `for`, `xargs`) is not a way round it
run_command: `<launcher> <flag>` launches `<x>`, which is not in the allowlist — a command started by `<launcher>` is held to the list exactly as one on the line is
run_command: <arg>: refused — a protected location (credentials, messages, mail, keychains, browser profiles, the fleet's own state). No agent tool reads or writes it, in any mode; if the task genuinely needs something from it, ask the operator to copy it into the working directory
run_command: <arg>: not available to the agent — it is the operator's configuration, managed from outside this session
```

Read-only `memory` (the tool result's client JSON; the model text is the same object serialised):

```
{"error":"memory is read-only in this run: `view` is the one command it answers, so `<command, or empty>` is refused and /memories is unchanged. Put what you meant to save in your reply instead."}
```

CLI operator lines (stderr; Rust wraps each in `ESC[2m` … `ESC[0m` **always**, terminal or not;
error lines start `ESC[31merror:ESC[0m `; goldens should strip ANSI):

```
[denied <tool> by permission rule "<rule>"]
[auto-confirm <tool> — <description>]
[auto-reject <tool> — <description>]
[parked <tool> — <description> — resume with --confirm-action <id> --session <session>]
```

## 6. Left out of v1

- **Approval judge** (`--approvals auto`, `--judge-model`, `--judge-decision`, `--judge-floor`,
  `[agent.approvals.judge]`, the TUI Auto mode): a second model answering cards; v1 has reject and
  park only. [open] whether `auto` is refused (exit 2) or read as `park`.
- **Deny record** (`/Library/Application Support/Baton/exec-deny.json` [OS: macOS],
  `/etc/baton/exec-deny.json` [OS: Linux], written through `sudo`; `rust-agent deny record|forget`):
  persistence of exec deny entries across file edits; v1 takes the lists the host passes.
- **Seatbelt / kernel sandbox profile** (`sandbox_rules`) [OS: macOS]: OS enforcement, not screening.
- **`request_access`, read grants, the Metatron workspace jail** [OS: macOS] and the human-only
  card class.
- **Network commands** (`network: true`, the network launcher): host-set only; the CLI never offers it.
- **Job parking** of a confirmed command (`awaiting_job`): jobs spec.
- **TUI permission modes** (Normal, AcceptEdits, Plan, Bypass, Auto): a frontend's decider; a v1
  console may build one from the matrix.
- **Settings pinning and legacy-file fallbacks**: the host builds the lists.
- **Notification hook and dashboard publish on park**: host side effects.
- **`--shell` / `--unguarded`** (real shell; no guard at all, container-only): [open].
- **Redacted-secret rehydration** (`secret_consumers`): redaction spec.

## 7. Sources (reviewer only)

Rust at `3ff2cfd4`, `rust_agent`.

- 1.1–1.3: `crates/agent-core/src/agent_loop.rs:2794-3238` (classification pass; `stage_card`
  3112-3118; card-less deny 3125-3163; `ActionStaged` 3194; auto run 3240-3442; `Done` 3445-3457);
  `tools.rs:166-207` (`confirm`, `confirm_call`, `client_executed`, `parallel_safe`, `vet`),
  `tools.rs:347-362` (`prepare_input`); `options.rs:101-105` (`auto_approve_tier`).
- 1.2: `builtins/mod.rs:199-295` (`builtin_tools`); `files.rs:1160,1325,1715`; `exec.rs:2135`;
  `background.rs:197,331`; `skills.rs:37,118`; `memory.rs:316-420` (`MemoryTool::for_tier`,
  `ReadOnlyMemoryTool`, `ConfirmedMemoryTool`); `access.rs:53`; `mcp.rs:74-83,1198,1299-1306` (proxy class: code at 1305 makes confirm the default; the doc comment at 1131-1135 and `agent-cli/src/lib.rs:2158` say auto, stale).
- 1.4: `storage.rs:95-115` (`ActionStatus`); `agent-store-sqlite/src/lib.rs:84-96,574,1671`;
  descriptions `files.rs:1329-1339,1719-1734`, `skills.rs:122-126`, `background.rs:201-208`,
  `exec.rs:2681-2785` (`shell_card`, `command_card`, `consent_command`, `quote_for_card`,
  `escape_invisible`).
- 1.5: `events.rs:224-271,424`; `agent.rs:1161,1233`.
- 1.6: `agent.rs:131,640-690,820-882,884-1240` (`confirm`, `confirm_locked`, `resume_locked`,
  `abandon_pending`); `agent_loop.rs:3553-3593` (`append_tool_results`).
- 1.7: `tiers.rs:26` (`UNATTRIBUTED_REJECTION`); `tools.rs:44-67` (`ToolOutput::error`).
- 1.8: `tiers.rs:90-287` (`decide_with_park_in`, `matrix_choice`, `decide_in`);
  `agent-cli/src/lib.rs:758-781` (`offered_tools`); `memory.rs:346-352,400-412`.
- 1.9: `agent-cli/src/lib.rs:156-206` (help), `356-389,520-623` (args), `1002-1023`
  (`describe_action`), `1839-1863` (resume checks), `2246-2335` (queue), `2337-2760` (drain,
  park, exit 3), `2997-3037` (`build_run_json`), `3104-3118` (`fail`), `3128-3170` (`Journal`);
  `approval_judge.rs:40-75` (`Approvals`).
- 1.10: `agent-tui/src/app.rs:14-70` (`PermissionMode`), `agent-tui/src/update.rs:1405-1520`
  (`auto_decision`), `1803-1845` (`auto_decide`), `agent-tui/src/keymap.rs:2265-2274`;
  `agent-sdk/src/headless.rs:83,362`; `agent-ffi/src/lib.rs:1062-1094`.
- 1.11: `permissions.rs:1-944` (`Rule::parse`, `Rule::matches`, `decide`, `decide_input`,
  `spellings`, `lexical`, `stage_texts`, `primary_key`, `output_file`, `denies_every_call`,
  `with_primary_arg`, `with_argv_deny`, `from_settings`, `extend`); `hooks.rs:905-939`
  (`glob_match`); `settings.rs:1-80` (`WIDENING`, `DENY_LISTS`); `agent-cli/src/lib.rs:874-923`
  (`load_policy`, `broken_policy_message`).
- 1.12: `guard.rs:54-1535` (`DenyRules`, `builtin`, `floor_rules`, `set_rules`, `evaluate_line`,
  `split_segments`, `WRAPPERS`, `command_views`, `skip_wrapper_options`, `entry_matches`,
  `HARD_DENY_BINARIES`, `INLINE_CODE_EVAL`, `VALUED_SHORT_FLAGS`, `inline_programs`,
  `launched_commands`, `awk_shell_programs`, `script_programs`, `reads_program_from_stdin`,
  `program_invokes_hard_deny`, `program_invokes_prefix`, `is_structural_target`,
  `evaluate_segment`, `GIT_INERT_CONFIG`, `evaluate_git`); early return at `guard.rs:265-272`;
  `deny_record.rs:1-337` (`install_with`, `rules_for`, `reconcile`).
- 1.13: `builtins/exec.rs:58-118` (`DEFAULT_ALLOWLIST`), `123-271` (`ExecConfig`,
  `apply_settings`), `499-800` (`allowed`, `denied`, `screen_launched`, `plan`,
  `protected_operand`, `posture_operand`), `2148-2203` (`vet`, `execute`);
  `background.rs:226-242`; `protected.rs:43-260,490-663` (`CREDENTIAL_STORES`, `HOME_RELATIVE`,
  `pinned_stores`, `Protected::root_of`, `refusal`, `operand_candidates`, `file_url_path`,
  `operand_path`, `resolve_path`, `MAX_LINK_HOPS`, `starts_with_ci`); `files.rs:450-477`
  (`POSTURE_FILES`, `POSTURE_DIRS`).
- 1.14: `guard.rs:1537-2015` (`ReadFence`, `is_auto_safe`, `is_auto_safe_in`, `auto_safe_with`,
  `segment_auto_safe`, `AUTO_SAFE_PLAIN`, `VERSION_PROBE_BINARIES`, `PKG_QUERY_*`,
  `auto_safe_command`, `GIT_SAFE_GLOBAL_OPTS`, `git_arg_unsafe`, `git_auto_safe`).
- 2.8: `agent-ffi/src/lib.rs:166-290` (`agent_guard_verdict`, `agent_guard_set_rules`,
  `agent_guard_default_rules`, `agent_guard_floor_rules`, `agent_guard_autosafe`).
- Left out: `approval_judge.rs`, `decision_judge.rs`, `judge_transport.rs`, `deny_record.rs`,
  `sandbox.rs`, `access.rs`, `jobs.rs`, `tiers.rs:113-140` (network).

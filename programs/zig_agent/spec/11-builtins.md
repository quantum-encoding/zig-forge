# 11 Builtin tools (behind a build option)

What `rust_agent` at `3ff2cfd4` offers the model as built-in tools, and which of them the Zig v1
builds. The whole builtin set sits behind one build option: built without it, the runtime offers no
builtin tool (the Rust `--tools none`), and a host registers its own tools through the host
interface (`12-host-interface.md`).

v1 scope in one line: the six file tools (`read_file`, `write_file`, `edit_file`, `glob`, `grep`,
`list_dir`) and a direct-exec `run_command` MUST be built; the background trio and `todo_write`
SHOULD be; everything else is Left out.

## 1. Behaviour

### 1.1 Registration and the `--tools` tier

- `--tools none` (the CLI default) offers no builtin at all.
- `--tools ro`, `rw` and `yolo` all offer the **same tool set**. The tier does not add or remove
  tools. It decides what happens to a confirm-class call: run it, refuse it, or park it (the
  matrix is the approvals area's). The one exception: under `ro` the `memory` tool is swapped for
  a read-only variant that answers only `view`.
- Tool order in the request (insertion order, byte-stable for prompt caching), as the CLI builds
  it with no research keys in the environment and no workspace jail:

| # | name | class | parallel-safe | v1 |
|---|---|---|---|---|
| 1 | `memory` (typed `memory_20250818`, no schema) | auto | no | Left out |
| 2 | `read_skill` | auto | yes | Left out |
| 3 | `write_skill` | confirm | no | Left out |
| 4 | `render_chart` | auto | yes | Left out |
| 5 | `todo_write` | auto | no | SHOULD |
| 6 | `context_status` | auto | yes | Left out |
| (7) | `research_web`, only when `GEMINI_API_KEY`/`VERTEX_API_KEY` or `BRAVE_SEARCH_API_KEY` is set | auto | – | Left out |
| 8 | `run_command` | confirm | no | MUST |
| 9 | `read_file` | auto | yes | MUST |
| 10 | `write_file` | confirm | no | MUST |
| 11 | `edit_file` | confirm | no | MUST |
| 12 | `glob` | auto | yes | MUST |
| 13 | `grep` | auto | yes | MUST |
| 14 | `list_dir` | auto | yes | MUST |
| (15) | `request_access`, only inside a Touch ID jail | confirm + client-executed | – | Left out |
| 16 | `run_in_background` | confirm | no | SHOULD |
| 17 | `task_output` | auto | yes | SHOULD |
| 18 | `task_stop` | auto | no | SHOULD |

  MCP tools (`--mcp`) follow. A tool that an operator deny rule refuses for every call is dropped
  from the list. On the OpenAI wire a typed tool has no schema, so `memory` is **omitted** from the
  `tools` array there (its `## Memory` usage note belongs to the system-prompt area).
- **Auto** tools run inline: `tool_executing` then `tool_result`. **Confirm** tools are staged
  (`action_staged`, the turn pauses, `action_resolved` later) unless the run is `--tools yolo`, an
  operator allow rule matches, or a hook allows the call. In those cases they run inline like auto
  tools. Consecutive parallel-safe calls from one assistant message may run concurrently. Every
  other call runs alone, in the order the model issued it.
- Before any card is staged, every call is checked: the input is coerced to its schema and
  validated, then the tool's own **vet** runs. Of the v1 tools only `run_command` has a vet (§1.10.9; `request_access` has the other one). A refusal at
  this point is a tool result (`{"error":…}`), and no card is shown. This holds at every tier.

### 1.2 What the model sees

- Every tool returns two views. The text the model sees is `for_model`. The payload in the
  `tool_result` event's `data` (and in the ledger) is `for_client`.
- **Errors** are JSON objects: `for_client` is `{"error":"<message>"}`, and `for_model` is that
  same object serialised compactly (no spaces; non-ASCII such as `—` and `«` left raw; `"` and `\`
  escaped). A result counts as an error exactly when `for_client` is an object with an `error`
  key. One exception: `run_command`'s kill-at-deadline result has plain text in `for_model` and
  still carries `error` in `for_client`.
- Successful results are plain text unless stated otherwise (`write_file` returns compact JSON).
- Before the result reaches the model or the event, the secret firewall (redaction area) rewrites
  `for_model`. The `tool_result` event's `preview` is the first 400 chars of the redacted
  `for_model`, with no ellipsis.
- A call the confirm path rejects comes back to the model as
  `{"rejected":true,"reason":"<reason>"}`. Under `--tools ro`, the reason for a write is
  `auto-rejected: '<tool>' is a write-class tool and this is a --tools ro run`.

### 1.3 Path resolution: the workdir fence

One root: the workdir (`--cwd`, default `.`). The host supplies it. Each call canonicalises it
again, and the canonical form is what messages show (on macOS `/tmp/x` appears as
`/private/tmp/x`).

**Reads** (`read_file`, `glob`/`grep`/`list_dir` `path`):
1. A relative path is joined to the canonical root. An absolute path is taken as written.
2. Canonicalise the result. All symlinks and `..` are resolved, and the path must exist; otherwise
   the error is `<path>: <OS error>`.
3. The real path must lie under the root or under an operator-granted root. The comparison is
   component-wise, so `/a/bc` is not under `/a/b`. Otherwise:
   `<path>: outside the working directory — every path resolves under <ROOT> (the operator has granted no other folder)`.
4. Protected locations are refused, even inside a grant (the protected-paths area: credential
   stores such as `~/.ssh`, `~/.aws`, `~/.baton`, keychains, and personal data such as Mail,
   Messages and browser profiles). Text: `<path>: refused — a protected location (…)`.
5. **Posture** files are refused for reading (SHOULD). These are the files that say which actions
   run without a human: `config.toml`, `settings.toml`, `hooks.toml`, `mcp.toml`,
   `settings.json`, `settings.local.json` and a few others, inside a `.baton/` or `.claude/`
   directory or the config home. Names are matched case-insensitively, including backup and swap
   copies. Text: `<path>: not available to the agent — it is the operator's configuration, managed from outside this session`.
6. Open without following links. Walk from `/` one component at a time with
   `openat(O_NOFOLLOW|O_CLOEXEC)`; directories are opened with the search flag, and the file
   itself `O_RDONLY|O_NONBLOCK|O_NOFOLLOW`. Anything that is not a regular file is refused
   (`not a regular file`). This defends against a link swapped in after the check. [OS: POSIX];
   the search flag is `O_PATH` [OS: Linux] / `O_SEARCH` [OS: macOS], with a fallback to
   `O_RDONLY|O_DIRECTORY` on `EINVAL`.

**Writes** (`write_file`, `run_command`'s `output_file`):
1. Any `..` component anywhere is refused: `<path>: parent traversal ('..') is not a path`.
2. Walk up to the nearest existing ancestor, canonicalise it, and require it inside the root or a
   write grant (same "outside" text as above). Append the missing tail as plain names. A dangling
   link in the tail is kept as a name and never followed.
3. Protected locations are refused.
4. **Governance**: anything under a `.baton` path component below the root (case-insensitive), or
   under the config-home directories, is refused (SHOULD):
   `<path>: refused — .baton/ and the agent's config home hold the rules that decide what this agent may do (…)`.
   Posture files are refused for writing too.

`edit_file` resolves like a read (the file must exist) but against the write fence and the write
grants, so it also gets the governance refusal.

Grants (operator root grants, and `request_access` grants) are host features: Left out of v1 except as a host-supplied
list of extra read/write roots [open].

### 1.4 `read_file`

Input: `path` (required), `offset` (integer, minimum 1, 1-based first line), `limit` (integer,
minimum 1, default 1500).

1. Resolve as a read (§1.3). A directory returns
   `<path> is a directory, not a file — use list_dir to see what is in it`.
2. Load bound: a file over 4,194,304 bytes (checked by fstat on the open handle) is refused before
   it is read.
3. Binary means **not valid UTF-8**, and nothing else: a NUL byte in valid UTF-8 is text. Text:
   `` <path> is not valid UTF-8 (a binary?) — use run_command's `file` to identify it ``.
4. Split into lines at `\n` and `\r\n`, without terminators. A trailing terminator does not start
   an extra line: `""` has 0 lines, `"a\n"` has 1, `"a\nb"` has 2. CRLF files therefore lose their
   `\r` in the output.
5. The window is lines `offset … offset+limit-1`. Lines are added while the running total of
   (chars + 1) stays within 48,000; the first line is always added.
6. The body is the window lines joined with `\n`. **There are no line numbers and no trailing
   newline.**
7. Notes, joined with `; ` and appended as `\n[<notes>]`:
   - the first line alone is over 48,000 chars: the body is cut to 48,000 chars and the note is
     `line <offset> cut at 48000 chars`;
   - otherwise, if fewer than the window's lines fit: `stopped at 48000 chars — narrow with offset/limit`;
   - then, if lines remain past the shown ones:
     `showing lines <offset>-<end> of <total> — continue with offset <end+1>`.
8. An empty file, or an offset past the end, returns `""` with no note.
9. `for_client`: `{"path":<as given>,"lines":<total>,"offset":<1-based>,"shown":<n>}`.

### 1.5 `write_file`

Input: `path`, `content` (both required). Confirm-class.

1. Content over 1,048,576 **bytes** (UTF-8) is refused whole:
   `<path>: <n> bytes exceeds the 1048576-byte cap — refused whole (half a file is worse than none); write it in parts to separate files or reduce the content`.
2. Resolve as a write (§1.3). Create the parent directories (`mkdir -p`).
3. Write atomically [OS: POSIX]: open the parent with no-follow, as for reads. Create the sibling
   temp `<name>.agent-tmp-<32 hex>` with `O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC`, mode
   `0666` (minus umask). If the target exists as a regular file, the temp takes the target's mode
   (`& 07777`). Write, fsync, then `renameat` over the target. On failure, unlink the temp.
   Content is written byte for byte; no newline is added.
4. Result, for both views: `{"wrote":"<path>","bytes":<utf8 len>}`.
5. The approval-card line is `write <path> (<n> bytes)`.

### 1.6 `edit_file`

Input: `path`, `old_string`, `new_string` (required), `replace_all` (boolean, default false).
Confirm-class.

1. Refused when `old_string` is empty (`old_string must not be empty`) or equals `new_string`
   (`old_string and new_string are identical — nothing to do`).
2. Resolve: the file must exist, under the write fence (§1.3). Apply the directory refusal and the
   load bound. Not UTF-8 gives the text `<path>: stream did not contain valid UTF-8`, which differs
   from `read_file`'s wording [accretion].
3. Count the non-overlapping exact occurrences, N.
   - **N = 1**, or **N ≥ 1 with `replace_all`**: replace the first occurrence, or all of them.
   - **N > 1 without `replace_all`**: error
     `<path>: old_string matches N places (starting on lines L1, L2, …) — add surrounding lines until it is unique, or set replace_all`.
     At most 10 line numbers are listed.
   - **N = 0 with `replace_all`**: the not-found error (step 5).
   - **N = 0 without `replace_all`**: try a tolerant match (SHOULD; [accretion]), whole lines only.
     Split `old_string` into lines (trailing `\n` dropped, `\r` stripped). Skip this step when
     every line is blank.
     a. Ignore line endings and trailing whitespace. If exactly one window of lines matches, it
        wins. If more than one matches, stop: report not-found.
     b. Otherwise try a consistent indentation shift: every non-blank line differs only by the
        same leading-whitespace delta. Exactly one window must match. `new_string` is re-indented
        by the same delta.

     In both passes, when the file contains `\r\n`, the replacement's line endings become `\r\n`.
     The replaced span runs from the window's first line start to the last line's content end, or
     through its line ending when `old_string` ends with `\n`.
4. Write atomically (§1.5).
5. Not found: `<path>: old_string not found — it must match the file EXACTLY, including whitespace. <diagnosis>`.
   The diagnosis is the first of these that applies:
   - CRLF: `the file uses CRLF line endings and your old_string uses LF — the same text, but not the same bytes`;
   - trailing whitespace: `it matches once trailing whitespace is ignored — your old_string and the file disagree about spaces or tabs at the end of a line`;
   - nothing matches: `nothing in the file matches even the first line of your old_string («<first line, 60 chars>»)`;
   - otherwise, the longest prefix of `old_string` found at an occurrence of its first line, with
     at most 32 occurrences tried:
     `it matched for <bytes> chars — through line <k> of your old_string — then diverged: the file has «<60 chars>» where you wrote «<60 chars>»`.
     A snippet longer than 60 chars ends `…»`.
6. Success `for_model`: `<head> <where>:\n<view>`.
   - `<head>` is one of:
     - `Edited <path>.`
     - `Edited <path>: <N> replacements.` (N > 1)
     - `Edited <path>: old_string did not match exactly, but matched one place <how>.`, where
       `<how>` is `ignoring line endings and trailing whitespace` or
       `with the indentation adjusted to the file's`.
   - `<where>` is `First change` when N > 1, otherwise `Now`.
   - `<view>` shows the lines around the first change in the updated file, numbered
     right-aligned to width 6, then TAB, then the line (`     2\tBETA`). It covers 3 lines of
     context before the first changed line and 3 after the last line the replacement touches, at
     most 40 lines, followed by `   ... (<n> more lines; read_file to see them)` when longer.
   - `for_client`: `{"edited":<path>,"replacements":<N≥1>,"matched":"exact"|<how>}`.
7. The approval-card line is `edit <path> (replace <bytes> chars with <bytes>)`. It counts bytes but
   says chars [accretion].

### 1.7 `glob`

Input: `pattern` (required, non-blank), `path` (optional directory, default the root). Auto.

- The pattern is matched against the **workdir-relative** slash path, even when `path` scopes the
  walk: `{"pattern":"*.rs","path":"src"}` matches nothing. Use `src/*.rs` or `**/*.rs`. Keep this
  for parity [open].
- Both sides are split at `/`, and empty segments are dropped. `**` matches any number of whole
  segments, zero included (`a/**/b` matches `a/b`; `a/**` matches `a` itself). `*` matches any run
  of characters within one segment, a leading `.` included (so `*` matches `.env`). `?` matches
  exactly one character. Everything else is literal, including `[ab]`. Matching is case-sensitive.
- Walk: depth-first, entries sorted by name. Symlinks are listed by name and never followed.
  Unreadable directories are skipped silently. Directories are candidates too. Sockets and FIFOs
  are ignored.
- Skipped directories: `.git`, `target`, `node_modules` and any name starting with `.`. Such a
  directory is entered (and offered as a candidate) only when a non-`**` segment of the pattern
  matches its name.
- Hidden from results: protected locations, and files an operator deny rule covers for
  `read_file`. Posture files are **not** hidden from glob.
- Output: matched paths sorted byte-wise, one per line, at most 500, then
  `…[<n> more — narrow the pattern or path]`. No match: `No paths matched <pattern>`.
- `for_client`: `{"pattern","path":<given or ".">,"matches":<total>,"returned":<n>}`.

### 1.8 `grep`

Input: `pattern` (required, non-empty), `path` (optional file or directory), `ignore_case`
(boolean, default false). Auto.

- The search is for a **literal substring**; with `regex` true it is for a regular expression in RE2's syntax, line by
  line, and a pattern that does not compile is an error. The recorded runtime has no `regex`.
  For text, with `ignore_case`, both sides are
  Unicode-lowercased.
- An explicit file `path` is resolved as a read (§1.3), so posture files are refused there. Over
  the load bound, or not UTF-8, is an **error** for an explicit file
  (`<rel>: <n> bytes exceeds the 4194304-byte load bound — use run_command (grep) to search it`,
  `` <rel> is not valid UTF-8 (a binary?) — use run_command's `file` to identify it ``). A path that is
  neither a file nor a directory gives `<path>: not a file or a directory`.
- A directory walk uses the glob walk and skip rules. The only way to search inside a skipped
  directory is to root `path` there. Only regular files are scanned; symlinks are never followed.
  Posture files and deny-rule files are skipped silently. Over-bound, binary and unreadable files
  are skipped and **counted**.
- Lines are split as in `read_file`, numbered from 1, and each line is clipped at 500 chars with
  `…` appended.
- Output: `<rel>:<line>: <text>` (note the space after the second colon), sorted by (path
  byte-wise, line). At most 200 lines, then `…[<n> more matches — narrow the pattern or path]`.
- No match: `No matches for "<pattern>"`, plus two optional additions, appended in this order
  (each begins with the space shown):
  - when files were skipped (A below);
  - when the pattern contains one of `|`, `\s`, `\d`, `\w`, `.*`, `.+`, `^`, `(?`, the first one
    in that list found becomes `<m>` in B below [accretion].

  ```text
  A: " — but <n> file(s) were SKIPPED and never searched (binary, unreadable, or over the 4194304-byte load bound), so this is not proof of absence. Use run_command (`grep -rn <pattern>`) to search them."
  B: " Note: this search was LITERAL, so `<m>` was searched for as ordinary text. Set regex to true to search by regular expression."
  ```
- `for_client`: `{"pattern","path","matches","returned"}`; the no-match case also carries
  `"skipped"`.

### 1.9 `list_dir`

Input: `path` (optional, default root), `offset` (integer, minimum 0). Auto.

- Lists one directory, hidden entries included and no skip list. Protected entries are hidden.
  Each entry is described by its own lstat: a symlink shows as a file with the link's size.
- Directories come first, then files, each group sorted by name byte-wise. A directory is shown as
  `name/`, a file as `name (<size> bytes)`.
- At most 300 entries from `offset`, then
  `…[<rem> more entries — call list_dir again with offset <next> for the next <min(300,rem)>]`.
- Other results:
  - an empty directory: `<path>: (empty)`;
  - an offset at or past the end: `<path>: offset <o> is past the end — the directory has <n> entries`;
  - a file: `<path>: list_dir needs a directory (that path is a file)`.
- `<path>` above is the input, or `.` when none was given.

### 1.10 `run_command`

Confirm-class. **Input is one string `command`, never an argv array**, plus:
- `stderr`: `"merge"` (default) or `"discard"`;
- `max_output_chars`: integer ≥ 0, default 30,000; 0 means the hard cap;
- `output_file`: a path under the workdir;
- `timeout`: integer ≥ 1, in seconds;
- `network`: only when the host configured a network launcher. Left out.

Two modes exist. **Direct exec** is the default and MUST be built. **Shell mode**
(`--shell`, `[agent.exec] sandboxed_shell = true` in the operator's own config, or `--unguarded`)
is [open], see §1.11.

#### 1.10.1 Tokenising (direct mode)

Read the line one character at a time:
- Outside quotes, whitespace ends a word. **Newline is whitespace**, so a two-line command becomes
  one stage with the second line as extra arguments [open].
- `'…'`: everything inside is literal; there is no escape.
- `"…"`: a backslash escapes the **next character, whatever it is**, and the backslash is dropped:
  `"a\nb"` gives `anb`. This differs from POSIX, where `\n` keeps its backslash.
- Outside quotes, `\x` gives `x`.
- An explicitly empty quoted word (`""`) is kept as an argument. Empty unquoted words are dropped.
- Operators outside quotes:
  - `|` is a pipe;
  - `||` is "or";
  - `&&` is "and";
  - `;` starts a new list;
  - `&` right after `>` is refused (the `>&` text);
  - any other single `&` is refused (the background text).
- These are **literal argument text**, never operators: `>`, `<`, `>>`, `2>`, `$VAR`, `$(…)`,
  backticks, `*`, `?`, `[…]`, `~`, `{a,b}`, `#`, `(`, `)`.
- Errors: `unterminated quote`, ``nothing to run before `<op>` ``,
  `the command line ends with an operator` (so a trailing `;` is refused), `empty command`.

#### 1.10.2 Stderr redirects lifted before tokenising (SHOULD; [accretion])

An unquoted whole word `2>&1`, `2>/dev/null`, or the pair `2>` `/dev/null` is removed from the
line, along with the whitespace before it. It becomes `stderr` `merge` or `discard`. The same
applies when the word is glued to trailing operator characters (`2>&1|`, `2>/dev/null&&`, `2>&1;`):
the redirect characters go and the operator stays. The last one in the line wins and overrides the
`stderr` field. Any other redirect stays as literal text.

#### 1.10.3 Stages, groups and status

- A *group* is one stage plus every following stage joined to it by `|`. The groups run left to
  right.
- A group whose operator is `&&` is skipped when the previous status is ≠ 0. One whose operator is
  `||` is skipped when it is 0. After `;` the group always runs. This matches POSIX left-associative
  and-or lists.
- A group's status is its **last** stage's exit code (no pipefail). A death by signal gives
  **−1**. The reported status is that of the last group that ran. Skipped groups leave it
  unchanged.

#### 1.10.4 Allowlist and binary resolution (direct mode)

Every stage is checked, not only the first. The basename of argv[0] must be on the default list
below or on the operator's `[agent.exec] extra_allow`. That list is read from the operator's own
config only, never a project's. Its entries are basenames, or absolute paths that admit exactly
that file.

Besides the names below, a program of the working directory by its relative path, `zig`, `zmake` and `zigit` are allowed. `git` and `make` are looked up as `zigit` and `zmake`
where PATH has neither under its usual name (Zigix). The guard and deny rules treat a Zigix program's two names as one
(`rm` and `zrm`, `git` and `zigit`); an allow rule is for the name it gives.

Default allowlist of the recorded runtime, verbatim (51 names):
`ls cat head tail wc file stat du df echo pwd uname grep rg find fd mkdir cp mv trash touch chmod sed awk diff patch sort uniq tr cut paste tee curl jq git make cmake cargo rustc go swift xcodebuild xcrun npm npx yarn pnpm python3 python node brew`

Not on it: `rm`, `sh`, `bash`, `env`, `sleep`, `true`, `false`, `seq`, `xargs`, `which`, `cd`,
`printf`, `test`. A conformance script can only use names on the list.

Resolution [OS: POSIX]:
- A bare name is searched for along PATH, absolute entries only. The first match that is a
  regular file with any `x` bit set wins. Not found: `executable not found on PATH: <name>`.
- A relative path containing `/` runs the program of the working directory that it names (not so in the recorded
  runtime). Where it names none it is refused:
  `` <argv0>: a relative path names a file in the working directory, not an installed program — run `<base>` by name and it is found on PATH ``.
- An absolute path must canonicalise to the same file as one of the same-named binaries on PATH.
  Otherwise the text is
  `` <argv0> is not the installed `<base>` (none of the `<base>` binaries on PATH is that file) — run `<base>` by name ``.
- What is executed is the PATH entry's path, which is not canonicalised further, so a busybox-style
  link keeps its name. The child's argv[0] is that full path.
- `find -exec`/`-execdir`/`-ok` and `fd -x`/`-X` launch commands of their own. Those commands are
  held to the same deny list, allowlist and resolution, recursively (SHOULD).

#### 1.10.5 Screening order (direct mode)

The checks run in this order; the first failure wins:
1. A redacted-secret placeholder in the line is refused unless its stage's binary is a listed
   `secret_consumer` (Left out with the redaction firewall).
2. The command guard runs on the whole line (the approvals/guard area). A **Deny** verdict gives
   `blocked (destructive): <reason>. Hard-blocked by the command guard — if genuinely intended, the operator must run it manually.`
3. The output controls are validated.
4. The stderr redirects are lifted (§1.10.2).
5. Then, for each stage:
   - the operator deny list (`[agent.exec] deny`);
   - the allowlist;
   - binary resolution;
   - launched commands;
   - protected-path operands (every operand spelling: bare, `--flag=value`, curl `@file`, a short
     option's attached value);
   - posture and governance operands (SHOULD; [accretion], with `git show/diff/log/add/status`
     special cases).

**Operands are not fenced to the workdir**: `cat /etc/hosts` runs. Only protected, posture and
governance paths are refused. All plan errors are prefixed `run_command: `.

#### 1.10.6 Spawn [OS: POSIX]

- **cwd**: the workdir, for every stage. There is no `cd` (it is not a binary); each call starts
  fresh in the workdir. `git -C`, `make -C` and the like are the way to work elsewhere.
- **stdin**: the first stage reads `/dev/null`. Later stages read the previous stage's stdout
  through a pipe. Each parent-side read end is closed once it has been handed on.
- **stdout**: piped from the last stage only.
- **stderr**: piped from every stage (`merge`), or `/dev/null` (`discard`).
- **Environment**: **cleared**, then rebuilt from the host's environment (the runtime has none of
  its own; host input) in this order:
  1. Keep a variable when its name is on the operator's `env_passthrough` list. Otherwise keep it
     only when **both** of these hold:
     - its name, upper-cased, is on the allowlist below or starts with `LC_`, `XDG_` or `BATON_`;
     - it is not secret-named: it is not one of a fixed list of key names; it does not contain
       `API_KEY`, `SECRET`, `TOKEN`, `PASSWORD`, `PASSWD` or `CREDENTIAL`; it does not end in
       `_PASS`, `_KEY`, `_PAT` or `_DSN`; and it is not `DATABASE_URL` or `SSH_AUTH_SOCK`.
  2. PATH keeps only its absolute entries. With none left, PATH is unset (never empty).
  3. Add `PYTHONUNBUFFERED=1` unless it is already present.
  4. Add `RUST_AGENT_COMMAND=<tag>` in foreground and pool runs, where the tag is
     `<pid>-<counter>-<subsec nanos hex>` and unique per command line (host inputs: pid, clock).
  5. Apply the host's `env_set` pairs last; they override.

  The name allowlist is 121 exact names plus the three prefixes: process basics (`PATH HOME USER LOGNAME SHELL LANG
  LANGUAGE TERM COLORTERM TERM_PROGRAM NO_COLOR CLICOLOR FORCE_COLOR TMPDIR TMP TEMP TZ CI`),
  toolchain homes and flags for Rust, Go, JVM/Android, JS, Python, Ruby and Apple/C (`CARGO_HOME`,
  `GOPATH`, `JAVA_HOME`, `NVM_DIR`, `VIRTUAL_ENV`, `CC`, `CFLAGS`, `ZIG_GLOBAL_CACHE_DIR`,
  `HOMEBREW_PREFIX`, …), proxies and CA bundles, git author/committer identity,
  `AGENT_CONFIG_HOME`, and the Windows set. The verbatim list is in Sources; v1 MUST carry it
  verbatim.
- **Process groups**: each stage is placed in **its own** process group (`setpgid(0,0)`), not one
  group per pipeline. When the call is abandoned (timeout, cancel, early return), every stage's
  group gets SIGKILL, plus the tagged leftovers (Linux), and the children are reaped. On a normal
  exit nothing is killed, so a daemon a build left behind survives.
- [OS: macOS] Each child is wrapped as `/usr/bin/sandbox-exec -p <profile> <program> <args…>`,
  where the profile denies reads and writes under the personal-data roots. The wrap is used when
  a probe succeeds and is turned off with `AGENT_EXEC_SANDBOX=off|0`. Left out of v1: a host that
  wants it supplies a **launcher** (an argv prefix put before every program), which v1 SHOULD
  support as the one generic hook.

#### 1.10.7 Output and the 15-second idle rule

- Each group's pipes are drained concurrently into buffers while the children are waited on.
- When every child of the group has exited, wait for every pipe to reach EOF. A process the
  command started can keep a pipe open (a daemon, a backgrounded child). Once **no new byte has
  arrived for 15 s**, or the deadline passes, the call stops waiting. The pipes are polled every
  200 ms.
  - [OS: Linux] Find the processes carrying this command's tag (by scanning `/proc/*/environ`)
    whose fd 1 or 2 is one of this group's pipe inodes (`/proc/<pid>/fd/{1,2}` →
    `pipe:[<ino>]`). SIGKILL them, give the readers 2 s, then append
    `[stopped <n> leftover process(es) (<sorted unique comm names>) that held the output open after the command exited; to keep a server running, send its output to a file (> log 2>&1 &)]`.
    The advice in that note is shell syntax that direct mode refuses [accretion].
  - Elsewhere, or when none are found, abandon the readers and append
    `[the output was still held open by a process the command started; the call stopped waiting for it and left it running]`.
  - For Zigix: wait on `poll()` with timeouts over non-blocking pipe fds and on
    `waitpid(WNOHANG)`. A signal must never be what wakes a blocked read. Whether Zigix offers a
    `/proc` with `environ` and `fd` links is [open]. Without it, take the non-Linux branch.
- **Rendering** of one group:
  - for each stage in order whose stderr is non-blank: `[stderr]\n` followed by that stderr;
  - then the last stage's stdout.

  Each block starts on a new line. **Stderr comes first, not interleaved**; the code says
  otherwise in comments and in the shell spec's "(stdout, then stderr)" [accretion]. Groups are
  joined with a newline when the previous text lacks one. Bytes are decoded as lossy UTF-8.
- **Cap**: when the combined text exceeds the cap (chars), keep the first `cap*2/5` chars and the
  last `cap - cap*2/5`, with
  `\n…[truncated: <cut> of <total> characters cut from the middle; set output_file to keep all of it, or narrow the command]…\n`
  between them. The default cap is 30,000. `max_output_chars: 0`, or any value above 200,000,
  means 200,000.
- [OS: Linux] Left out: a note about cgroup-v2 OOM kills, read from `memory.events` and
  `memory.max` (`[out of memory: the kernel killed …]`).
- **output_file**: resolved by the write fence (§1.3); a directory is refused
  (`output_file <p>: is a directory`). Parent directories are created. The final component is
  opened `O_NOFOLLOW`, truncate/create. It receives the full uncapped combined text, redacted, and
  the body gets `\n[full output: <real path> (<chars> chars)]`. A write failure gives
  `\n[output_file <p>: <err>]` instead.
- `for_model` = `exit <status>\n<body>`. Example: `echo hi` gives `exit 0\nhi\n`.
- `for_client` = `{"command":<as given>,"status":<int>,"output":<body>,"timed_out":false}`.

#### 1.10.8 Timeout

- The default is 60 s. The `timeout` field is clamped to 1..600. A value above 3600 is read as
  milliseconds (÷1000, then clamped) [accretion].
- One deadline covers the whole chain.
- At the deadline:
  - **With a background pool** (the CLI always has one): the running group, its readers and the
    rest of the chain are adopted as task `bg-N`. `for_model` is:
    `still running after <s>s — moved to the background as bg-N instead of being killed. Wait for it with task_output {"id": "bg-N", "wait_secs": 300} (it returns as soon as the command finishes), stop it with task_stop.[ The full output keeps going to <path>.] Output so far:\n<capped text>`.
    `for_client` is `{"command","timed_out":true,"background_id","output"}`, which is **not** an
    error. A one-shot CLI process drains the pool at exit (§1.12).
  - **Without a pool**: every group gets SIGKILL, plus the tagged leftovers. Readers get 1 s.
    `for_model` is `timed_out after <s>s and was stopped, with every process it started\n<capped text>`
    as plain text, and `for_client` carries `error`.
- [open] Whether v1 ships the pool. Without it, v1 MUST implement the kill path, and CLI goldens
  for long commands will differ.

#### 1.10.9 Vet and the approval card

`run_command` runs steps 1–5 of §1.10.5 on the line **before** any card. A line that could never
run is refused at every tier with `{"error":"run_command: …"}`, and no card is staged.
`run_in_background` has no vet: its allowlist refusal comes only after approval [accretion].

The card line is `Run: <canonical command>`:
- each argument is shown as the binary will receive it. It is single-quoted unless every
  character is alphanumeric or one of `-_./:=@%+,~^#`;
- control and invisible characters are escaped (`\n`, `\t`, `\r`, `\u{xxxx}`);
- stages are joined with ` | `, ` && `, ` || ` or ` ; `;
- a lifted redirect is shown at the end.

The guard's verdict prefixes the line with `⛔ BLOCKED — <why>: ` or `⚠️ DESTRUCTIVE — <why>: ` (`✋ ASKS FIRST — <why>: ` for git's history). An
interpreter running a script gives `` Run (executes the code in `<f>` — not shown on this line): … ``.
An `output_file` adds a second line, `→ writes its output to <f> (created or overwritten)`. The
background tool uses the prefix `background`.

### 1.11 The shell question

Today the Rust `run_command` takes **one string**. Default mode is direct exec with the tokenizer
and operators above. Shell mode spawns, as a single stage, `bash -c '<line>'` (or `sh -c` when no
`bash` is on PATH). That shell is non-login and non-interactive, with the same scrubbed
environment, cwd and `/dev/null` stdin, and with the stderr redirects not lifted. When neither
shell exists the error is `no shell found on PATH (bash or sh)`. Shell mode skips the allowlist,
binary resolution **and the posture/governance operand check**. It keeps three checks:
- the guard;
- the operator deny list, matched inside the `-c` script;
- the protected-path check over the line's words (split at whitespace and `;|&<>()` and
  backticks, quotes removed, a leading `$HOME`/`${HOME}` read as `~`).

`--unguarded` is shell mode with no checks at all; the CLI allows it only inside a container
(`/.dockerenv`, `/run/.containerenv`, `$container`, `$KUBERNETES_SERVICE_HOST`) or with
`RUST_AGENT_UNGUARDED_ANYWHERE=1`.

| Shell feature | Direct mode (v1 default) | Shell mode |
|---|---|---|
| `a \| b` pipes | **yes**, native, every stage allowlisted | yes |
| `&&`, `\|\|`, `;` | **yes**, native, POSIX semantics | yes |
| Newline as a command separator | **no**: joins the lines as arguments [open] | yes |
| `2>&1`, `2>/dev/null` | **yes**, lifted to `stderr` | yes |
| `>`, `>>`, `<`, `1>&2`, `>&2` | no. `>`/`<` become literal args (`echo hi > f` prints `hi > f`); `>&` is refused with its text; `output_file` replaces `>` | yes |
| Heredoc `<<EOF` | no (literal args) | yes |
| Globs `*.rs`, `?`, `[…]`, `{a,b}` | no (literal; `ls *.rs` reports no such file) | yes |
| `~` expansion | no (literal `~`; the protected check expands it only for screening) | yes |
| `$VAR`, `${VAR}`, `$(…)`, backticks | no (literal) | yes |
| `VAR=x cmd` prefix | no (`VAR=x` is not allowlisted; refused) | yes |
| `cd x && …` | no (`cd` is not a binary; use `git -C`, `make -C`) | yes, within one call only |
| `cmd &` backgrounding | refused; `run_in_background` instead | runs, but the 15 s idle rule (Linux) or a leftover note applies |
| Subshells `( … )`, `{ …; }` | no (literal args, usually "not in allowlist") | yes |
| Any installed program | no: allowlist plus `extra_allow` | yes |
| Arbitrary interpreter code (`python3 -c`) | yes when the interpreter is allowlisted (`python3`, `node`) | yes |

**Decided (operator, 15 Dec 2026): v1 `run_command` takes an argv, never a command string.** This
follows zig-forge's rule that a tool surfaced to an LLM takes `argv: string[]`; it removes the
tokenizer whose segment parsing is where command-guard bugs live; and Zigix has no `/bin/sh`.
Everything above about the Rust's string form (tokenizing, `&&`/`||`/`;`, the `2>` lifting, shell
mode) is context for reading the goldens, not v1 behaviour.

**v1 `run_command` (MUST).** Input schema, keys in this order:

```json
{"type":"object","properties":{
  "argv":{"type":"array","items":{"type":"string"},"minItems":1,
          "description":"the program and each argument as separate items, e.g. [\"git\", \"log\", \"--oneline\", \"-5\"]"},
  "pipeline":{"type":"array","items":{"type":"array","items":{"type":"string"},"minItems":1},"minItems":2,
          "description":"two or more argv arrays joined by pipes: [[\"git\", \"status\", \"--short\"], [\"head\", \"-20\"]]"},
  "stderr":{"type":"string","enum":["merge","discard"],
          "description":"What to do with stderr: merge it into the output (default) or discard it"},
  "max_output_chars":{"type":"integer","minimum":0,
          "description":"Cap on the characters returned to you (default 30000); longer output keeps its start and its end. 0 removes the cap — pair it with output_file for very long output."},
  "output_file":{"type":"string",
          "description":"Also write the FULL, uncapped output to this file (a path under the working directory), so a capped reply can be followed by read_file"},
  "timeout":{"type":"integer","minimum":1,"maximum":600,
          "description":"Seconds to wait before the command is stopped (default 60, at most 600)"}},
 "additionalProperties":false}
```

Description (the builder may reword; the conformance comparison does not check descriptions):
`Run one program, or a pipeline of programs, in the working directory and return its exit status
and output. Give the program and each argument as separate items: {"argv": ["git", "log",
"--oneline", "-5"]}. For a pipe: {"pipeline": [["git", "status", "--short"], ["head", "-20"]]}.
No shell runs: globs, $VAR, ~, redirection, && and ; are not available, so make one call per step.
Every program must be on the allowlist (ls, cat, grep, rg, find, git, sed, awk, diff, curl, jq,
make, cargo, npm, python3, node, …).`

Rules, checked in this order before anything runs (each refusal is a tool error, no card):

1. Exactly one of `argv` and `pipeline` (the schema subset cannot say this):
   `run_command needs exactly one of argv or pipeline`.
2. Any stage whose first item contains whitespace:
   `run_command: "<item>" is not a program name — pass the program and each argument as separate items, e.g. ["cargo", "test"], not one string`.
   (Models trained on shell strings put `"cargo test"` in `argv[0]`; this saves a wasted turn.)
3. The allowlist, binary resolution, protected paths and the command guard (`07` §1.12) apply per
   stage to exactly the argv that will run; across stages any Deny wins.

Running and output are as §1.10.3-1.10.8 for one pipe group: every stage in its own process group,
stdin `/dev/null` for the first stage, stdout piped to the next, status = the last stage's exit code,
the `exit <N>\n` + `[stderr]` output layout, truncation, the 15 s idle rule. The timeout **kills**
the whole pipeline at the deadline (no background pool, §1.12) and the result says
`timed out after <N>s and was stopped, with every process it started` after the output so far.

**Display string.** Wherever the Rust shows the command line (the approval card `description`, the
guard's reasons, `for_client.command`), v1 renders the argv: stages joined by ` | `, items in a stage
joined by one space, an item written inside single quotes when it is empty or contains any
character outside `A-Z a-z 0-9 _ @ % + = : , . / -` (an embedded `'` written as `'\''`). So
`["python3","-c","print(1)"]` displays as `python3 -c 'print(1)'` and
`[["echo","hello"],["tr","a-z","A-Z"]]` as `echo hello | tr a-z A-Z`, the same text the goldens
recorded from the Rust's string input.

The goldens recorded with the Rust's string input map one-to-one onto this form; the mapping and
how the replayer applies it are in `../conformance/README.md`, "Input-shape adapter".

### 1.12 Background pool and the trio (Left out of v1)

**Decided (operator, 15 Dec 2026): no background pool in v1.** A foreground command that reaches its
timeout is killed (§1.11), not handed to a pool; `run_in_background`, `task_output` and `task_stop`
are not offered. Reason: on Zigix signals are still thin, and the pool's reaper depends on them. The
Rust behaviour below is kept for a later version.

There is one pool per process, shared with `run_command` (same workdir, allowlist and environment
scrub). Ids are `bg-1`, `bg-2`, …, counted per pool; adopted foreground commands share the counter.

- **`run_in_background`** (confirm-class; tier-decided exactly like `run_command`). Input:
  `command` (required), `timeout_secs` (1..3600, no default: no watchdog), `stderr`,
  `output_file`. No `max_output_chars`. The command is planned as in direct mode, the stderr
  redirects are lifted, the groups are driven in order with the chain operators, and the result is
  `started background task bg-N`. All of the task's output goes into **one 65,536-byte ring**, in
  arrival order: the last stage's stdout and every stage's stderr, interleaved by arrival, with no
  `[stderr]` label. When the ring is full, the oldest bytes drop. An `output_file` receives
  everything, redacted in line-safe chunks [accretion].
- **Reaper**: every 20 ms it checks for a kill request, then the watchdog, then whether each child
  has exited (`waitpid WNOHANG`). When all children of a group have exited, it gives the pipe
  readers 250 ms and then aborts them; trailing output after that is dropped. This is a different
  policy from the foreground's 15 s [accretion]. A kill or watchdog SIGKILLs each stage's process
  group plus the tagged leftovers.
- A task ends in one of these states:
  - `exit_code` set to the last stage's code (−1 for death by signal);
  - `killed`;
  - `timed_out`;
  - exit code absent after a spawn failure inside a chain, which also writes
    `[spawn failed: <e>]\n` into the ring.
- **`task_output`** (auto, parallel-safe). Input: `id` (required), `max_output_chars` (≥0, default
  8,192, **bytes** despite the name; 0 = the whole ring), `wait_secs` (0..600, default 0; returns
  as soon as the task finishes). The result is `task bg-N — <status>`, then
  `\n[output truncated — showing the most recent bytes]` when the ring dropped bytes or the cap
  clipped them, then `\n<tail>`, or `\n(no output)` when the tail is empty. `<status>` is one of:
  - `running`
  - `finished (exit <c>)`
  - `finished (killed)`
  - `finished (timed out — killed by its watchdog)`
  - `finished (terminated by signal)`

  The tail is the last N bytes, decoded as lossy UTF-8. `for_client` is
  `{"id","running","exit_code","timed_out","killed","truncated","log","output"}`.
- **`task_stop`** (auto). Input: `id`. Sends the kill, then waits up to 5 s for the reaper. The
  result is one of:
  - `killed background task bg-N`
  - `stopping background task bg-N: it has not ended yet`
  - `task bg-N already finished (exit <c>)`
  - `task bg-N already finished (terminated by signal)`

  The tool is idempotent.
- An unknown id gives the error
  `unknown task id: <id> — ids look like bg-1; <roster>`, where `<roster>` is
  `no background tasks exist in this process` or `live ids: bg-1 (running), bg-2 (finished)`.
- With no pool installed, each of the three tools returns an error naming the misconfiguration.
- **Drain**: at the end of a one-shot run the host kills every live task and waits up to 2 s.
  Tasks die with the process.

Left out: `keep_running` (each stage under `setsid`, a log file, surviving the process), job
parking (`job_parked`, `done: awaiting_job`, a host that outlives its turns), `network`, and the
launcher.

### 1.13 Other builtins

| Tool | What it does | v1 |
|---|---|---|
| `todo_write` | Replaces the whole visible task list. Input `todos[]` of `{content (≤500 chars, trimmed, non-empty), status: pending\|in_progress\|completed}`, at most 50 items. Returns `Updated todo list: <n> item(s) (<c> completed, <p> in progress)` and is stateless (the last call is the state). The end-of-turn todo guard (loop area) reads it. | **SHOULD**: about 60 lines, stateless, offered by every CLI tier, and models trained on Claude Code call it by habit. Without it those calls cost an "Unknown tool" round-trip. |
| `memory` | Anthropic typed `memory_20250818` (view/create/str_replace/insert/delete/rename under `/memories`, ≤32 files, ≤8 KiB each) over the session **store**, not the filesystem. The module header says filesystem; the code wins. Read-only below `rw`. | Left out: needs the store and is omitted on the OpenAI wire anyway. |
| `read_skill` / `write_skill` | Progressive-disclosure playbooks in the store (≤20 skills, ≤24 KiB, kebab-case names); `write_skill` is confirm-class. | Left out: store plus system-prompt skill list. |
| `render_chart` | Validates a chart spec (pie, bar, line, area, gauge, progress, sparkline, scatter, heatmap), draws it as text, and passes it to the client. | Left out: UI feature. |
| `context_status` | Reports the engine's context and budget gauge. | Left out: needs loop metering. |
| `research_web` | Grounded Google Search/Maps, else Gemini grounding, else Brave snippets; offered only when keys are in the environment. | Left out: network and keys. |
| `generate_image` | OpenAI-compatible Images endpoint. | Left out. |
| `web_fetch` | SSRF-guarded HTTP GET with text rendering. | Left out: network. |
| `ask_user` | Asks the operator one question with 2–4 options (client-executed). | Left out: needs a client. |
| `exit_plan_mode` | Plan-mode exit card (client-executed). | Left out. |
| `spawn_agent` / `check_subagent` | Delegate to a subprocess subagent (client-executed). | Left out; `helper` (DECISIONS) does this job another way. |
| `report_to_parent` | Report to the launching session through `baton report`. | Left out: fleet-specific. |
| multiplex `send_message`, `list_agents`, `open_agent`, `create_team`, `assign_agent` | Pane messaging (client-executed, host-registered). | Left out. |
| `request_access` | Asks a person, through a Touch ID jail, for read access to one outside path. | Left out. |
| `read_local_file`, `write_local_file`, `run_local_command` | The local-bridge trio, confirm-class and client-executed. | Left out. |
| `grounded` | The `research_web` backend (see above). | Left out. |

### 1.14 Host inputs (the runtime reads none of these itself)

- The workdir path, and the process cwd for resolving a relative workdir.
- The child environment snapshot, which includes PATH for binary lookup.
- HOME, BATON_HOME, AGENT_CONFIG_HOME and XDG_DATA_HOME, which locate the protected roots, the
  config home and the posture directories.
- The operator's `[agent.exec]` lists: `extra_allow`, `deny`, `env_passthrough`,
  `secret_consumers`, `sandboxed_shell`, `keep_running`.
- Operator read-deny rules, which hide files from glob and grep.
- Granted roots.
- Launcher and `env_set`.
- pid and the clock, for command tags.
- A random source, for the 32-hex atomic-write temp names.
- TMPDIR, used only by `keep_running` (Left out).
- `AGENT_EXEC_SANDBOX` [OS: macOS] (Left out).

## 2. Wire examples

### 2.1 Tool specs (the Anthropic-shaped spec; each dialect re-wraps it, see the provider area)

The specs below are exact. Keys appear in the order shown (the Rust preserves insertion order).
Description lengths in Unicode scalars:

| Tool | Description length |
|---|---|
| `read_file` | 302 |
| `write_file` | 179 |
| `edit_file` | 305 |
| `glob` | 485 |
| `grep` | 398 |
| `list_dir` | 280 |
| `run_command`, direct mode | 901 |
| `run_command`, shell mode | 675 |
| `run_in_background` | 445 |
| `task_output` | 354 |
| `task_stop` | 132 |
| `todo_write` | 220 |
| `context_status` | 426 |
| `read_skill` | 191 |
| `write_skill` | 405 |
| `render_chart` | 479 |

```json
{"name":"read_file","description":"Read a text file inside the working directory. Returns up to 1500 lines (or your offset/limit window); output past the cap is truncated with a marker saying how to page. Binary files are refused by name rather than dumped, and a directory is refused with list_dir named — this reads files, not folders.","input_schema":{"type":"object","properties":{"path":{"type":"string","description":"file path, relative to the working directory"},"offset":{"type":"integer","minimum":1,"description":"1-based first line"},"limit":{"type":"integer","minimum":1,"description":"line count (default 1500)"}},"required":["path"],"additionalProperties":false}}
{"name":"write_file","description":"Write (create or fully replace) a text file inside the working directory. Parent directories are created. For a partial change use edit_file — it proves exactly one place changed.","input_schema":{"type":"object","properties":{"path":{"type":"string","description":"file path, relative to the working directory"},"content":{"type":"string"}},"required":["path","content"],"additionalProperties":false}}
{"name":"edit_file","description":"Replace an exact string in a file inside the working directory. old_string must match EXACTLY ONCE (including whitespace) unless replace_all is set — zero matches is an error, several without replace_all is an error naming the count. This is the precise alternative to sed: it proves exactly what changed.","input_schema":{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean","default":false}},"required":["path","old_string","new_string"],"additionalProperties":false}}
{"name":"glob","description":"Find paths in the working directory matching a glob pattern. Wildcards: * (any chars WITHIN one path segment), ** (any number of path segments, zero included — a/**/b matches a/b), ? (exactly one char). Bracket classes like [ab] are not supported and match literally; matching is case-sensitive. Returns SORTED workdir-relative paths, capped at 500 with a marker when more remain. .git, target, node_modules, and hidden directories are skipped unless the pattern explicitly names them.","input_schema":{"type":"object","properties":{"pattern":{"type":"string","description":"glob pattern, e.g. src/**/*.rs"},"path":{"type":"string","description":"optional directory to search under (default: the working directory root)"}},"required":["pattern"],"additionalProperties":false}}
{"name":"grep","description":"Search file CONTENTS in the working directory for a literal substring (v1: no regex). Returns path:line: text, capped at 200 matches with a marker when more remain; lines over 500 chars are clipped. Binary files and files over the load bound are skipped; .git, target, node_modules, and hidden directories are skipped unless the path input is rooted there. Case-sensitive unless ignore_case is set.","input_schema":{"type":"object","properties":{"pattern":{"type":"string","description":"literal substring to find"},"path":{"type":"string","description":"optional file or directory to search (default: the working directory root)"},"ignore_case":{"type":"boolean","default":false}},"required":["pattern"],"additionalProperties":false}}
{"name":"list_dir","description":"List one directory of the working directory: directories first (name/), then files (name (N bytes)), sorted by name, capped at 300 entries per call. When more remain the marker says how many and gives the offset to pass for the next page. Use glob to search deeper than one level.","input_schema":{"type":"object","properties":{"path":{"type":"string","description":"directory to list (default: the working directory root)"},"offset":{"type":"integer","minimum":0,"description":"how many entries to skip — page 2 of a capped listing is offset 300"}},"additionalProperties":false}}
{"name":"run_command","description":"Run ONE command line (not an argv array) in the working directory and return its output. `|`, `&&`, `||` and `;` are real operators, and the first token of EVERY stage must be an allowlisted binary (ls, cat, grep, rg, find, git, sed, awk, diff, curl, jq, make, cargo, npm, python3, node, …; no `sh`/`bash`, and no `rm`: use `trash`). There is no shell: `>`, globs (`*.rs`), `$VAR` and `$(…)` stay literal text, so nothing is injected. Quotes and backslash escapes are honored (a quoted `|` is an argument). `2>&1` and `2>/dev/null` are understood, as the `stderr` field's merge and discard. Output past `max_output_chars` is truncated with a visible marker; `output_file` keeps all of it. A trailing `&` is refused: use run_in_background. A command still running at the timeout moves to a background task (the result names its bg-N id for task_output and task_stop), or is killed where there are none.","input_schema":{"type":"object","properties":{"command":{"type":"string","description":"A command line, e.g. 'git log --oneline -5', 'git status --short | head -20' or 'cargo build && cargo test'. Pipes and chains work; redirection and globbing do not."},"stderr":{"type":"string","enum":["merge","discard"],"description":"What to do with stderr: merge it into the output (default) or discard it (as 2>/dev/null does)"},"max_output_chars":{"type":"integer","minimum":0,"description":"Cap on the characters returned to you (default 30000); longer output keeps its start and its end. 0 removes the cap — pair it with output_file for very long output."},"output_file":{"type":"string","description":"Also write the FULL, uncapped output to this file (a path under the working directory), so a capped reply can be followed by read_file"},"timeout":{"type":"integer","minimum":1,"description":"Seconds to wait for the command before it moves to a background task (default 60, at most 600)"}},"required":["command"],"additionalProperties":false}}
{"name":"run_in_background","description":"Start a command line as a background task and return its id (bg-N), for work you should not block on: builds, test suites, dev servers. The command line follows run_command's rules. Its output (stdout and stderr) is kept in a ~64KB ring that drops the OLDEST bytes when full: poll with task_output before then, or set output_file to keep everything. Stop it with task_stop; timeout_secs (1-3600) kills it. Background tasks die with this process.","input_schema":{"type":"object","properties":{"command":{"type":"string","description":"The command line to run, e.g. 'cargo test' or 'make build && make check'"},"timeout_secs":{"type":"integer","minimum":1,"maximum":3600,"description":"Optional watchdog: kill the task after this many seconds (1-3600)"},"stderr":{"type":"string","enum":["merge","discard"],"description":"Merge stderr into the task output (default) or discard it"},"output_file":{"type":"string","description":"Also write the FULL output to this file (a path under the working directory) — the ring buffer only keeps the tail"}},"required":["command"],"additionalProperties":false}}
{"name":"task_output","description":"Read a run_in_background task: its latest output (an ~8KB tail by default; max_output_chars sizes it, 0 = the whole ~64KB ring), whether it is still running, and its exit code once finished. To wait for a build or test run instead of polling, set wait_secs: the call returns as soon as the task finishes, or after that many seconds with it still running.","input_schema":{"type":"object","properties":{"id":{"type":"string","description":"The task id returned by run_in_background, e.g. bg-1"},"max_output_chars":{"type":"integer","minimum":0,"description":"How much of the tail to return (default 8192). 0 returns the whole ring (up to ~64KB)."},"wait_secs":{"type":"integer","minimum":0,"maximum":600,"description":"Wait up to this many seconds (0-600) for the task to finish before answering; 0 (the default) answers at once."}},"required":["id"],"additionalProperties":false}}
{"name":"task_stop","description":"Kill a run_in_background task (SIGKILL); its output stays readable with task_output. Stopping a finished task just reports its exit.","input_schema":{"type":"object","properties":{"id":{"type":"string","description":"The task id returned by run_in_background, e.g. bg-1"}},"required":["id"],"additionalProperties":false}}
{"name":"todo_write","description":"Create or REPLACE the visible task list for multi-step work; update it as steps finish so the user sees where things stand. Every call carries the ENTIRE list, unchanged items included. Keep exactly one task in_progress.","input_schema":{"type":"object","properties":{"todos":{"type":"array","description":"The complete todo list — this call replaces the whole list.","items":{"type":"object","properties":{"content":{"type":"string","description":"One task, phrased as a short actionable step"},"status":{"type":"string","enum":["pending","in_progress","completed"],"description":"pending | in_progress | completed"}},"required":["content","status"],"additionalProperties":false}}},"required":["todos"],"additionalProperties":false}}
```

The shell-mode `run_command` spec has the same properties and order. Three strings differ; they
are given here as the JSON values sent, so `\n` is an escaped newline:

```json
{"description":"Run a command line with bash in the working directory and return its output (stdout, then stderr). It is a real shell: pipes, redirection, globs, $VAR, $(…), heredocs and cd all work, and any installed program can run. Each call starts a fresh shell in the working directory, so chain steps that need the same directory or variables with && in one call. Output past `max_output_chars` keeps its start and its end with a visible marker; `output_file` keeps all of it. A command still running at the timeout moves to a background task (the result names its bg-N id for task_output and task_stop); for a server or anything long, use run_in_background rather than a trailing `&`.",
 "command.description":"A shell command line, e.g. 'cd src && grep -rn TODO . | head -20' or 'python3 - <<EOF\nprint(1)\nEOF'",
 "stderr.description":"What to do with the shell's stderr: merge it into the output (default) or discard it"}
```

### 2.2 Calls and what comes back

Each call runs alone against a fresh fixture: a workdir `<WORKDIR>` (the canonical path) holding
`notes.txt` = `alpha\nbeta\ngamma\n` and an empty directory `sub/`. The `run_command` and
background rows assume `--tools yolo` (inline) and no operator `extra_allow`.

```json
{"call":{"name":"read_file","arguments":{"path":"notes.txt"}},
 "for_model":"alpha\nbeta\ngamma",
 "event":{"type":"tool_result","id":"<ID>","name":"read_file","preview":"alpha\nbeta\ngamma","data":{"path":"notes.txt","lines":3,"offset":1,"shown":3}}}
{"call":{"name":"read_file","arguments":{"path":"notes.txt","offset":2,"limit":1}},
 "for_model":"beta\n[showing lines 2-2 of 3 — continue with offset 3]"}
{"call":{"name":"read_file","arguments":{"path":"missing.txt"}},
 "for_model":"{\"error\":\"missing.txt: No such file or directory (os error 2)\"}",
 "event":{"type":"tool_result","id":"<ID>","name":"read_file","preview":"{\"error\":\"missing.txt: No such file or directory (os error 2)\"}","data":{"error":"missing.txt: No such file or directory (os error 2)"}}}
{"call":{"name":"read_file","arguments":{"path":"sub"}},
 "for_model":"{\"error\":\"sub is a directory, not a file — use list_dir to see what is in it\"}"}
{"call":{"name":"read_file","arguments":{"path":"/etc/hosts"}},
 "for_model":"{\"error\":\"/etc/hosts: outside the working directory — every path resolves under <WORKDIR> (the operator has granted no other folder)\"}"}
{"call":{"name":"write_file","arguments":{"path":"out.txt","content":"hi\n"}},
 "for_model":"{\"wrote\":\"out.txt\",\"bytes\":3}"}
{"call":{"name":"edit_file","arguments":{"path":"notes.txt","old_string":"beta","new_string":"BETA"}},
 "for_model":"Edited notes.txt. Now:\n     1\talpha\n     2\tBETA\n     3\tgamma"}
{"call":{"name":"edit_file","arguments":{"path":"notes.txt","old_string":"delta","new_string":"x"}},
 "for_model":"{\"error\":\"notes.txt: old_string not found — it must match the file EXACTLY, including whitespace. nothing in the file matches even the first line of your old_string («delta»)\"}"}
{"call":{"name":"glob","arguments":{"pattern":"**/*.txt"}}, "for_model":"notes.txt"}
{"call":{"name":"glob","arguments":{"pattern":"*.md"}}, "for_model":"No paths matched *.md"}
{"call":{"name":"grep","arguments":{"pattern":"beta"}}, "for_model":"notes.txt:2: beta"}
{"call":{"name":"grep","arguments":{"pattern":"alpha|beta"}},
 "for_model":"No matches for \"alpha|beta\" Note: this grep is LITERAL — it has no regex, so `|` was searched for as ordinary text and the whole pattern was matched as one string. Search one term at a time."}
{"call":{"name":"list_dir","arguments":{}}, "for_model":"sub/\nnotes.txt (17 bytes)"}
{"call":{"name":"run_command","arguments":{"command":"echo hello | tr a-z A-Z"}},
 "for_model":"exit 0\nHELLO\n",
 "event":{"type":"tool_result","id":"<ID>","name":"run_command","preview":"exit 0\nHELLO\n","data":{"command":"echo hello | tr a-z A-Z","status":0,"output":"HELLO\n","timed_out":false}}}
{"call":{"name":"run_command","arguments":{"command":"cat missing.txt"}},
 "for_model":"exit 1\n[stderr]\ncat: missing.txt: No such file or directory\n"}
{"call":{"name":"run_command","arguments":{"command":"sleep 1"}},
 "for_model":"{\"error\":\"run_command: command not in allowlist: sleep — an operator extends the list with `extra_allow` under `[agent.exec]` in their own config.toml ($BATON_HOME/config.toml); a project's copy does not grant it, and is not yours to write. This is direct exec, not a shell, so a wrapper or builtin (`env VAR=x cmd`, `which`, `for`, `xargs`) is not a way round it\"}"}
{"call":{"name":"run_command","arguments":{"command":"echo a &"}},
 "for_model":"{\"error\":\"run_command: `&` (background) is not supported — a command here runs to completion and returns its output. To start one that outlives the call, use run_in_background, then task_output to read what it printed\"}"}
{"call":{"name":"run_in_background","arguments":{"command":"echo bg"}}, "for_model":"started background task bg-1"}
{"call":{"name":"task_output","arguments":{"id":"bg-1","wait_secs":5}}, "for_model":"task bg-1 — finished (exit 0)\nbg\n"}
{"call":{"name":"task_stop","arguments":{"id":"bg-9"}},
 "for_model":"{\"error\":\"unknown task id: bg-9 — ids look like bg-1; live ids: bg-1 (finished)\"}"}
```

The `tool_executing` event that precedes an inline run:
`{"type":"tool_executing","id":"<ID>","name":"read_file","input":{"path":"notes.txt"}}`.

## 3. Invariants

- No tool ever reads, writes or lists through a symlink that was not there when the fence checked
  the path. Every final open is `O_NOFOLLOW` from a canonical, component-walked parent.
- A write never leaves a half-written file: it is temp plus rename, or nothing. A write over the
  cap is refused, never clipped. A read over the cap is clipped with a marker that says how to
  page, never silently.
- Every cap leaves a visible marker naming what was cut and how to get the rest.
- `run_command` direct mode never invokes a shell and never execs a binary that is not on the
  allowlist, in any stage, including commands launched by `find -exec`. What is exec'd is the PATH
  entry that the allowlisted name resolved to.
- Children never see the agent's credentials: the environment is cleared and rebuilt from an
  allowlist minus secret names.
- Every child gets `/dev/null` (or the previous pipe) on stdin. None inherits the agent's terminal.
- An abandoned command (timeout, cancel) leaves no process group of its own running. A command
  that exited normally keeps whatever daemons it spawned, except pipe holders past the 15 s idle
  rule [OS: Linux].
- Tool errors are values (`{"error":…}`), never a crash or a loop failure.
- Read, search and list results are deterministic: every list is sorted byte-wise.

## 4. Numbers

| What | Value | Unit |
|---|---|---|
| read_file default line window | 1,500 | lines |
| read_file output cap | 48,000 | chars (line length + 1 per line) |
| load bound (read, edit, grep) | 4,194,304 | bytes |
| write_file cap | 1,048,576 | bytes |
| edit miss snippet | 60 | chars |
| edit diagnosis first-line occurrences tried | 32 | – |
| edit multi-match line numbers listed | 10 | – |
| edit view context / max lines / number width | 3 / 40 / 6 | lines / lines / columns |
| glob max paths | 500 | – |
| grep max matches | 200 | – |
| grep line clip | 500 | chars (+ `…`) |
| list_dir page | 300 | entries |
| run_command default output cap | 30,000 | chars; head 2/5, tail 3/5 |
| run_command hard inline cap | 200,000 | chars |
| run_command default timeout | 60 | s |
| run_command max `timeout` | 600 | s; input > 3,600 is read as ms |
| held-output idle rule | 15 | s |
| settle poll | 200 | ms |
| reader wait after leftover kill / after timeout kill | 2 / 1 | s |
| background ring | 65,536 | bytes |
| task_output default tail | 8,192 | bytes |
| task_output max `wait_secs` | 600 | s |
| run_in_background `timeout_secs` | 1..3,600, default none | s |
| reaper poll | 20 | ms |
| post-exit pipe grace (background) | 250 | ms |
| drain wait | 2 | s |
| task_stop wait for the reaper | 5 | s |
| pipe read chunk | 8,192 | bytes |
| default allowlist | 51 | names |
| todo items / content | 50 / 500 | items / chars |
| `tool_result` preview | 400 | chars |

## 5. Errors

Every text below is the `error` string, so the model sees `{"error":"<text>"}`. `<path>` is the
input as given.

| Situation | Text |
|---|---|
| missing input | `read_file needs a path` · `write_file needs path and content` · `edit_file needs path, old_string, new_string` · `glob needs a pattern` / `glob needs a non-empty pattern` · `grep needs a pattern` / `grep needs a non-empty pattern` · `run_command: 'command' is required` · `<tool>: 'id' is required` (task tools). Most of these are reached only when schema validation is bypassed; the schema refusal comes first. |
| does not exist (read) | `<path>: <OS error text> (os error <n>)`, e.g. `No such file or directory (os error 2)` [open: v1 must reproduce the Rust I/O error rendering] |
| workdir unusable | `workdir <dir>: <OS error>` |
| outside the fence | `<path>: outside the working directory — every path resolves under <ROOT> (the operator has granted no other folder)`. With grants: `… under <ROOT> or a folder the operator has granted: <g1>, <g2>` |
| `..` in a write | `<path>: parent traversal ('..') is not a path` |
| write with no ancestor | `<path>: no resolvable ancestor` |
| directory where a file is expected | `<path> is a directory, not a file — use list_dir to see what is in it` |
| over the load bound | `<path>: <n> bytes exceeds the 4194304-byte load bound — use run_command (sed/head/tail) to slice it` |
| binary | read: `` <path> is not valid UTF-8 (a binary?) — use run_command's `file` to identify it ``; edit: `<path>: stream did not contain valid UTF-8` |
| parent creation failed | `creating <dir>: <OS error>` |
| write or rename failed | `<path>: <OS error>` |
| run_command plan | `run_command: ` + one of: `empty command`, `unterminated quote`, ``nothing to run before `<op>` ``, `the command line ends with an operator`, the `&` text, the `>&` text (`` `>&` redirection is not supported — there is no shell. stderr is already merged into the output (set stderr to "discard" to drop it), and output_file keeps all of it ``), `command not in allowlist: <base> — …`, `executable not found on PATH: <base>`, the relative-path and not-installed texts (§1.10.4), `denied by the operator's deny list ([exec] deny = "<entry>") — not available to agents on this machine in any mode`, the protected refusal, the posture refusal, `no shell found on PATH (bash or sh)` |
| output controls | `stderr must be "merge" or "discard", got <v>` · `max_output_chars must be a non-negative integer (0 = no cap), got <v>` · `output_file must be a path string, got <v>` · `output_file <write-fence error>` · `output_file <p>: is a directory` |
| guard Deny | `blocked (destructive): <reason>. Hard-blocked by the command guard — if genuinely intended, the operator must run it manually.` |
| spawn | `exec failed: <OS error>` · `wait failed: <e>` · `could not capture stdout for the pipe` |
| background | `run_in_background: timeout_secs must be between 1 and 3600` · `run_in_background: timeout_secs must be an integer number of seconds` · `task_output: max_output_chars must be a non-negative integer` · `task_output: wait_secs must be a non-negative integer (0-600)` · the unknown-id text (§1.12) · the no-pool text, which begins `<tool> is unavailable in this session: background tasks are not set up here, and retrying will not change that — run the command in the foreground with run_command instead.` |

## 6. Left out of v1

- `memory`, `read_skill`, `write_skill`, `render_chart`, `context_status`, `research_web`,
  `generate_image`, `web_fetch`, `ask_user`, `exit_plan_mode`, `spawn_agent`, `check_subagent`,
  `report_to_parent`, the multiplex tools, `request_access` and the local-bridge trio: each needs a
  store, a client, network access or fleet plumbing that v1 does not have (§1.13).
- Read grants and `request_access` reach: a host feature. v1 takes an optional host-supplied list
  of extra roots [open].
- The Seatbelt wrap [OS: macOS]: a host supplies it through the launcher.
- The cgroup OOM note [OS: Linux]: diagnostics only.
- Secret-placeholder rehydration (`secret_consumers`) and the placeholder-write refusal: they ride
  with the redaction firewall, which is another area's.
- `keep_running`, `network` / `network_launcher`, and job parking (`job_parked`,
  `done: awaiting_job`): host lifecycle features.
- Chronos tick stamps after writes and commands: fleet-specific.
- The `git`-specific posture operand rules: [accretion]. v1 SHOULD use the plain operand rule only.
- `--unguarded`: a container-only benchmark mode.
- The CLI's verify-on-stop bounce (loop/CLI area, noted here because it fires after `write_file`
  or `edit_file` on a code path).

## 7. Sources (reviewer only)

- Registration: `crates/agent-core/src/builtins/mod.rs:125-295` (`BuiltinConfig`,
  `builtin_tools`); `crates/agent-cli/src/lib.rs:2117-2160` (`--shell`/`--unguarded`, the CLI's
  `BuiltinConfig`), `:765-781` (`offered_tools`, `MemoryTool::for_tier`), `:156-160` (usage
  `--cwd`/`--tools`, default none), `:652-659`, `:689-706` (`unguarded_allowed`), `:2213`,
  `:2885-2887` (pool and `drain`), `:2825` (verify-on-stop); `crates/agent-core/src/tiers.rs:31-33`,
  `:219-287` (the ro write rejection text); `crates/agent-core/src/dialects/mod.rs:74-98` (typed
  tools omitted from OpenAI requests).
- Tool plumbing: `crates/agent-core/src/tools.rs:27-67` (`ToolOutput`, `error`, `is_error`),
  `:165-207` (`confirm`, `parallel_safe`, `vet`), `:264-275` (`specs_for` order), `:347-362`
  (`prepare_input`), `:484-495` (`redact_for_model`); `crates/agent-core/src/agent_loop.rs:819-821`
  (`truncate_chars`), `:2960-3100` (schema refusal and staging), `:3287-3291` (`ToolExecuting`),
  `:3411-3416` (`ToolResult` preview); `crates/agent-core/src/agent.rs:1129-1155` (reject payload);
  `crates/agent-core/src/events.rs:183-266`; `crates/agent-core/Cargo.toml:53-56`
  (`preserve_order`).
- File tools: `crates/agent-core/src/builtins/files.rs:72-86` (constants), `:254-283`
  (`grantable`), `:286-680` (governance, `Posture`, `POSTURE_FILES`, `is_posture_name`),
  `:702-752` (`resolve_existing_in`), `:765-801` (`resolve_for_write`), `:839-896`
  (`refuse_protected`, `inside`), `:905-975` (`atomic_write`), `:1003-1027` (`bounded`, `load`),
  `:1040-1125` (`open_resolved_parent`, `open_resolved`), `:1139-1146` (`refuse_dir`),
  `:1150-1267` (`ReadFileTool`), `:1271-1377` (`WriteFileTool`, `refuse_placeholder_write`),
  `:1382-1680` (`diagnose_miss`, `tolerant_match`, `match_lines`, `edited_view`), `:1683-1838`
  (`EditFileTool`); `crates/agent-core/src/protected.rs:44-246` (roots, `refusal`).
- Search tools: `crates/agent-core/src/builtins/search.rs:52-65` (caps, `SKIP_DIRS`), `:75-90`
  (`walk_root`), `:110-178` (`Fences`), `:182-227` (`walk`), `:252-340` (glob matcher,
  `may_descend`, `clip_line`), `:343-447` (`GlobTool`), `:450-685` (`GrepTool`, `REGEX_SHAPED`,
  `literal_only_hint`), `:688-820` (`ListDirTool`); test `glob_path_scopes_and_errors`
  `:1033-1061`.
- Exec: `crates/agent-core/src/builtins/exec.rs:47` (30,000), `:58-118` (`DEFAULT_ALLOWLIST`),
  `:123-225` (`ExecConfig`, timeout 60), `:287-335` (`rehydrate_for_spawn`), `:506-573`
  (`allowed_on`, `allowed_exact_path`), `:579-625` (`denied`, `screen_launched`), `:628-660`
  (`plan_with`, `lift_redirects`), `:664-711` (`shell_plan`), `:713-775` (`plan`), `:789-887`
  (`protected_operand`, `posture_operand`), `:1044-1093` (`Op`, `shell_words`), `:1106-1203`
  (`take_stderr_redirects`), `:1220-1341` (`split_stages`), `:1348-1371` (`group_bounds`,
  `skip_group`), `:1437-1617` (`child_env`, `env_name_allowed`, the verbatim list), `:1627-1733`
  (`find_on_path`, `path_candidates_in`, `resolve_binary`, `is_executable`), `:1764-1862`
  (`spawn_stages`: PYTHONUNBUFFERED, tag, `process_group(0)`, `setsid`), `:1865-1923`
  (`kill_group`, `GroupKill`), `:1926-2078` (`StderrMode`, `OutputControls`, 200,000,
  `resolve_output_file`, `open_output_file`, `truncate_output`), `:2090-2140` (spec), `:2148-2176`
  (`vet`), `:2178-2341` (`execute`), `:2344-2357` (`call_timeout_secs`), `:2373-2439`
  (`HELD_IDLE`, `settle_output`), `:2442-2473` (`render_group`, `append`), `:2478-2520`
  (`shell_spec`), `:2527-2660` (`run_stages`), `:2681-2785` (`shell_card`, `command_card`,
  `consent_command`, `quote_for_card`, `escape_invisible`).
- Leftovers: `crates/agent-core/src/builtins/leftovers.rs:11-25` (`TAG_VAR`, `new_tag`), `:65-101`
  (`oom_note`, `stopped_note`), `:103-184` (the Linux `/proc` and cgroup reads).
- Background: `crates/agent-core/src/background.rs:69-83` (`RING_CAP`, `TAIL_CAP`, poll, drain,
  `PIPE_GRACE`), `:172-271` (`OutputFile` chunked redaction), `:366-404` (`spawn`, ids),
  `:407-470` (`spawn_kept`), `:475-512` (`adopt`), `:517-570` (`output`, `wait`, `wait_up_to`),
  `:649-743` (`stop`, `drain`), `:920-1027` (`drive_from`), `:1030-1104` (`reap_group`),
  `:1183-1234` (`log_tail`, `open_kept_log`), `:1352-1388` (`Ring`);
  `crates/agent-core/src/builtins/background.rs:39-42` (3,600 / 600), `:47-107` (`pool_or_error`,
  `unknown_id`), `:139-321` (`RunInBackgroundTool`), `:333-460` (`TaskOutputTool`), `:464-531`
  (`TaskStopTool`).
- Parking: `crates/agent-core/src/jobs.rs:1-269`. Sandbox: `crates/agent-core/src/sandbox.rs:1-134`.
- Other builtins: `todo.rs:14-133`, `memory.rs:1-16`, `:313-414`, `skills.rs:11-130`,
  `chart.rs:80-133` (with `crates/agent-core/src/chart.rs:54-64`), `context_status.rs:113-140`,
  module headers of `access.rs`, `ask.rs`, `bridge.rs`, `grounded.rs`, `image.rs`,
  `multiplex.rs`, `plan.rs`, `report.rs`, `research.rs`, `research_gemini.rs`, `subagents.rs`,
  `webfetch.rs`; `crates/agent-core/src/verify.rs:100-157` (`is_code_path`, the nudge);
  `crates/agent-core/src/redact.rs:335-364` (`is_secret_env_name`).
- Stale comments, where the code wins:
  - `mod.rs:4-7` says memory storage is the filesystem; it is the `AgentStorage` store.
  - `exec.rs:1928-1931` says stderr is "Interleaved"; `render_group` puts stderr first.
  - The shell spec says "(stdout, then stderr)"; it is the same `render_group` order.
  - `exec.rs:18` says "kill_on_drop" on timeout; with a pool, the command is adopted instead.

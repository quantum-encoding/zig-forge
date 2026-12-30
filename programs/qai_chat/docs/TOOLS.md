# Tools and approvals of qai

Six tools, three read-only (no prompt) and three writable (gated):

| Tool         | Approval | What it does                                            |
|--------------|----------|---------------------------------------------------------|
| `read_file`  | auto     | Read a file (capped at 16 KB)                           |
| `ls`         | auto     | List a directory (capped at 200 entries)                |
| `grep`       | auto     | Recursive substring search with optional file glob       |
| `write_file` | y/a/N    | Create or overwrite a file (1 MB cap)                   |
| `edit_file`  | y/a/N    | Exact-string replacement; refuses non-unique matches    |
| `exec`       | y/a/r/N  | Run a program by `argv` (no shell); cwd + danger badge  |

`exec` takes a structured `argv: string[]` (e.g. `["git","status"]`) and
runs it directly via `execvp` — there is **no** `/bin/sh -c`, so argv
entries are never word-split, glob-expanded, or interpreted. The read tools
(`read_file`, `grep`, `ls`) refuse well-known credential paths (SSH keys,
`.env`, token stores) so a prompt-injected model can't exfiltrate secrets.

## Approval flow

When the model invokes a writable tool, qai prints a preview and prompts:

```
[exec] $ rm -rf /tmp/foo    (cwd: /Users/u/work/my-project)
[!DANGER] recursive force-delete
Proceed? [y]es / [a]lways exact / [r]ule "rm *" / [N]o:
```

- `y` — allow this one call.
- `a` — allow + remember this exact call (argv-boundary-precise) for the session.
- `r` (exec only) — install a rule on `argv[0]`, e.g. `r` on `["git","status","-s"]`
  auto-approves any future `git ...` call but not `github`. Shell interpreters
  (`sh`, `bash`, …) are refused as rules — they'd re-open the shell-escape hole —
  and fall back to exact-only.
- `N` (or empty / EOF) — deny. The model gets a "user declined" tool result
  and adapts.

Approvals persist between runs at `.qai/approvals` (project-local). Use
`/forget` to clear. Because the file is read from the *current directory*,
qai asks you to confirm any command-execution approvals it loads at startup
before honoring them (a repo can't silently grant itself `exec` rights).

`--yes / -y` auto-approves all writable tool calls — use only for trusted
scripted runs. Each auto-approved call still prints an `[auto-approve]` trace.

The danger badge flags shell escapes (`sh -c`, `env bash -c`), `rm -rf`,
`sudo`, `git push --force`, `chmod -R 777`, `dd`, `kill -9`, raw block-device
writes, and similar foot-guns.

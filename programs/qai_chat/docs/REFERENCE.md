# qai reference

## Slash commands

Inside the REPL:

| Command                | Effect                                                          |
|------------------------|-----------------------------------------------------------------|
| `/help`                | List slash commands                                             |
| `/quit`, `/exit`       | Exit (auto-save fires)                                          |
| `/clear`, `/reset`     | Start a new conversation (history + usage reset)                |
| `/history`             | Show turn count + last 6 message previews                       |
| `/tools`               | List all available tools with descriptions                      |
| `/model [ID]`          | Show current model, or switch to ID                             |
| `/provider [NAME]`     | Show or switch provider; default model swaps too                |
| `/approvals`           | List session approvals (paths, exact commands, prefix rules)    |
| `/forget`              | Clear all approvals (in-memory and on-disk)                     |
| `/save [PATH]`         | Save transcript; default path is the auto-save location         |
| `/load PATH`           | Replace history with the transcript at PATH (`~/` expanded)     |
| `/sessions`            | List past transcripts for this project, newest first            |
| `/usage`               | Show running tokens + cost; per-provider breakdown if mixed     |

## `qai usage`

Aggregates `~/.qai/usage/*.csv` into a cost table. Skips chat mode
entirely — works without any API keys configured.

```
$ qai usage
PROJECT                                    TURNS   IN_TOKENS  OUT_TOKENS         COST
─────────────────────────────────────────  ─────  ──────────  ──────────   ──────────
-Users-u-work-my-project                       87        12450         3024  $   1.2400
-tmp-qai_layout                                 3          196            5  $   0.0001
─────────────────────────────────────────  ─────  ──────────  ──────────   ──────────
TOTAL                                          90        12646         3029  $   1.2401

$ qai usage --by-provider
PROVIDER/MODEL                    TURNS   IN_TOKENS  OUT_TOKENS         COST
────────────────────────────────  ─────  ──────────  ──────────   ──────────
anthropic/claude-sonnet-5-6           70         9800         2200  $   1.1200
openai/gpt-6.2-sol                    15         2200          700  $   0.1100
grok/grok-4.7                          5          646          129  $   0.0101
────────────────────────────────  ─────  ──────────  ──────────   ──────────
TOTAL                                 90        12646         3029  $   1.2401
```

`--since=YYYYMMDD` filters by the session timestamp prefix. `--project=PATH`
narrows to one project — accepts either an absolute path (sanitized for
you) or the raw key as it appears under `~/.qai/usage/`.

## On-disk layout

```
$PROJECT/
  .qai/
    approvals               # per-project tool approvals (writable-tool y/a/r records)

~/.qai/
  projects/
    -Users-u-work-my-project/
      20260501-103418-anthropic.md
      20260501-103552-grok.md
      ...
  usage/
    -Users-u-work-my-project.csv
    ...
```

`.qai/approvals` is project-local because the trust decisions are
per-repo. Conversations and cost logs go in `~/.qai/` keyed by the
sanitized cwd path (mirrors the `~/.claude/projects/` layout — `/`
becomes `-`, the macOS `/private` prefix is stripped).

The usage CSV is grep / awk friendly:

```sh
# total $ spent in this repo, ever
awk -F, 'NR>1 {sum+=$7} END {printf "$%.4f\n", sum}' \
  ~/.qai/usage/-Users-u-work-my-project.csv

# sessions per provider this month
awk -F, 'NR>1 && $1 ~ /^202605/ {p[$2]++} END {for(k in p) print k, p[k]}' \
  ~/.qai/usage/*.csv
```

One row is appended per `(provider, model)` bucket per session, so a
`/provider`-switch mid-session attributes spend correctly.

## Config

See [`qai.example.toml`](../qai.example.toml) for the full annotated
template. Every field is optional — the defaults match what you'd get
without a config file. Common tweaks:

```toml
provider = "openai"
reasoning_effort = "medium"

[deepseek]
# DeepSeek mirrors input language; force English here if you want it
# even when prompts arrive in another language.
system_prompt = "Always respond in English. Be concise."

# Route Anthropic traffic through your own backend without changing
# anything else. The backend must speak Anthropic's v1 wire format.
# [anthropic]
# base_url = "https://api.quantumencoding.ai/qai/v1/proxy/anthropic"
# api_key_env = "QAI_TOKEN"
```

Resolution order for a per-turn `system_prompt`:
per-provider override → global → default agent prompt (only when `--tools`).

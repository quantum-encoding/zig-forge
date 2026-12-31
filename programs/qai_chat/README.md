# qai

Chat with a language model in the terminal, or let it work on your files. It speaks to Anthropic, OpenAI, Grok,
Gemini, DeepSeek and Cloudflare Workers AI with your own API key.

## Use

```sh
zig build -Doptimize=ReleaseSafe
export ANTHROPIC_API_KEY=your-key        # or OPENAI_API_KEY, XAI_API_KEY, GEMINI_API_KEY, DEEPSEEK_API_KEY
zig-out/bin/qai "What is Zig in one sentence?"
zig-out/bin/qai                          # a conversation; /help lists its commands
zig-out/bin/qai --tools "List the files in src/ and tell me what they do"
```

Your messages go to the provider that you choose, and it bills you. After each turn `qai` shows the tokens and an
estimate of the cost; `qai usage` adds them up.

## Tools

With `--tools` the model can read files, list folders and search without asking. Before it writes a file or runs a
program, `qai` shows what it wants to do and asks you.

**`--yes` answers yes to everything**, so use it only where nothing can be lost. The reading tools refuse well-known places of
passwords and keys, but not every one: don't start `qai` in a folder with secrets.
[docs/TOOLS.md](docs/TOOLS.md) explains the approvals.

## Providers

| Name         | Default model                  | Default endpoint                                   |
|--------------|--------------------------------|----------------------------------------------------|
| `anthropic`  | `claude-sonnet-5-6`            | `https://api.anthropic.com`                        |
| `openai`     | `gpt-6.2-sol`                  | `https://api.openai.com/v1`                        |
| `grok`       | `grok-4.7`                     | `https://api.grok.com/v1                             |
| `gemini`     | `gemini-helium`                | `https://generativelanguage.googleapis.com/v1beta` |
| `deepseek`   | `deepseek-flash`               | `https://api.deepseek.com/anthropic`               |
| `cloudflare` | `@cf/google/gemma-4-26b-a4b-it`| `https://api.cloudflare.com/client/v4`             |

Cloudflare needs `CF_API_TOKEN` and `CF_ACCOUNT_ID`.

## Options

| Flag              | Effect                                                         |
|-------------------|----------------------------------------------------------------|
| `--config=PATH`   | Use the given config file (default `./qai.toml`, then `~/.config/qai/config.toml`) |
| `--provider=NAME` | Override provider (also swaps default model unless `--model` set) |
| `--model=ID`      | Override model id                                              |
| `--max-tokens=N`  | Override max output tokens                                     |
| `--reasoning=LVL` | OpenAI/Grok reasoning effort: `minimal` / `low` / `medium` / `high` / `xhigh` |
| `--tools`         | Enable tool calling                                            |
| `--yes`, `-y`     | Auto-approve all writable tool calls                           |

Conversations are kept as Markdown in `~/.qai/projects/`, the tokens in `~/.qai/usage/`. The commands, files and settings are
in [docs/REFERENCE.md](docs/REFERENCE.md), and [qai.example.toml](qai.example.toml) is a sample of the settings.

`zig build test` runs the tests.

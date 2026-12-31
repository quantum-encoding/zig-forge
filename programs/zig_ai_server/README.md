# zig_ai_server

`zig-ai-server` is an HTTP gateway to several AI providers (chat, embeddings, images, audio, search) with
accounts, API keys, balances and rate limits. It is experimental: unaudited, and not for production.

```sh
zig build
QAI_BOOTSTRAP_KEY=$(openssl rand -hex 32) ./zig-out/bin/zig-ai-server --host 127.0.0.1 --port 8080
curl http://127.0.0.1:8080/health
```

On the first start `QAI_BOOTSTRAP_KEY` (32 characters or more) becomes the key of an administrator account
that has no spending limit: keep it secret. `--host` takes an IP address or `localhost`;
without it the server listens on all addresses.

| Option | Default |
|---|---|
| `-p`, `--port` | 8080 |
| `-h`, `--host` | 0.0.0.0 |
| `-w`, `--workers` | 64 |

Requests go to `/qai/v1/…` with `Authorization: Bearer <key>`; `/llms.txt` lists the groups of endpoints.
The keys of the providers are read from the environment (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`,
`GEMINI_API_KEY`, …).

With `GOOGLE_CLOUD_PROJECT` set, accounts are also kept in Firestore and an audit log goes to BigQuery.
Without it they are kept in `data/` in the current directory.

`zig build test` runs the tests. The rules for changes are in [docs/HARDENING_RULES.md](docs/HARDENING_RULES.md).

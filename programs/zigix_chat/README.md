# zigix_chat

A small web server with a chat page that passes messages on to Claude. It was made as a demo for Zigix and
builds for Linux too.

```sh
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe
```

It listens on port 8080, on every address. It reads its settings when it starts:

| Setting | From |
|---|---|
| API key | `ANTHROPIC_API_KEY`, or `/etc/anthropic_key` |
| Access token for the page | `/etc/chat_token`. Without it, no message is accepted |
| Metrics server (optional) | an IPv4 address in `/etc/tsdb_host` |

The page is plain HTTP, so the access token and the messages can be read on the way. Put a server with HTTPS in
front of it. It serves one client at a time.

`zig build test` runs the tests.

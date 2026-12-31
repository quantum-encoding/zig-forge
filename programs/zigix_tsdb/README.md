# zigix_tsdb

`zigix-tsdb` keeps the last 10,000 chat measurements in memory (model, latency, tokens, success) and shows
them as a web page and as JSON. It was written for `zigix_chat`.

```sh
zig build
./zig-out/bin/zigix-tsdb          # http://127.0.0.1:8081
curl -d '{"model":"m","latency_ms":120,"tokens_in":50,"tokens_out":200,"status":"ok"}' \
  http://127.0.0.1:8081/api/ingest
```

| Request | Answer |
|---|---|
| `POST /api/ingest` | Stores one measurement; the current time is used when `ts` is missing |
| `GET /api/stats` | Totals and the average latency, as JSON |
| `GET /api/recent` | The newest measurements, as JSON |
| `GET /` | The same as a web page |

## Limits

- It listens on 127.0.0.1 only and has no login.
- Nothing is written to disk: a restart begins empty.
- One connection is served at a time.
- Unaudited.

`zig build test` runs the tests.

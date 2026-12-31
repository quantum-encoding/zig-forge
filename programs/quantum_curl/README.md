# quantum_curl

`quantum-curl` sends many HTTP requests at once. It reads them from a file, one request a line, and writes one
line of JSON for each answer: for test suites, health checks, batches and load tests of your own services.

```sh
zig build
echo '{"id":"1","method":"GET","url":"https://example.com/"}' | ./zig-out/bin/quantum-curl
./zig-out/bin/quantum-curl --file requests.jsonl --concurrency 10 > results.jsonl
jq -c 'select(.status == 0 or .status >= 400)' results.jsonl
```

## Requests

The format follows from the file name or the content: JSON Lines, a JSON array, CSV or TSV with a header row.

| Field | |
|---|---|
| `url` | Required |
| `id` | Repeated in the answer; required in JSON Lines, else `row-1`, `row-2`, … |
| `method` | `GET`, `POST`, `PUT`, `PATCH` or `DELETE`, in capitals; `HEAD` and `OPTIONS` fail with `MethodNotSupported` |
| `headers`, `body` | An object, a string |
| `timeout_ms`, `max_retries` | For this request only |

## Answers

`{"id":"1","status":200,"latency_ms":45,"retry_count":0,"body":"…"}`. A status of 0 means that no answer came;
`error` then says why. With `--output-dir`, `body_path` and `body_bytes` stand in place of `body`.

## Options

| Option | |
|---|---|
| `-f`, `--file` | File of requests; without it, standard input |
| `-c`, `--concurrency` | Requests at the same time (50) |
| `-t`, `--timeout` | Milliseconds for each request (300000; 0 for none) |
| `-r`, `--retries` | Attempts after a failure (1) |
| `-o`, `--output-dir` | Saves each body as `DIR/ID.EXT`; the id must be a plain file name |
| `-e`, `--output-ext` | Extension of those files (`md`) |
| `-b`, `--base64-field` | Saves a base64 field of a JSON answer, decoded, such as `predictions.0.bytesBase64Encoded` |
| `-l`, `--failed-log` | Writes the failed requests to a file that can be run again, and the reasons next to it |

A request is tried again only when no answer came, after 100 ms, 200 ms, 400 ms and so on. This holds for `POST`
too: set `max_retries` to 0 where a second attempt could do harm.

For long runs a token can be renewed on the way: `--gcp-auth` for Google Cloud, or
`--refresh-auth-header-command "gcloud auth print-access-token"`, which runs without a shell. `--help` has the rest.

## Limits

- A CSV field cannot contain a line break, and doubled quotes in a field stay doubled.
- Unaudited.

`examples/` has sample files. `zig build test` runs the tests; `zig build echo-server`, `bench` and `sustained`
are for measuring.

## License

MIT. Copyright 2025 QUANTUM ENCODING LTD, info@quantumencoding.io

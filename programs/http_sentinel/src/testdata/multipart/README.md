# curl multipart goldens

Request bodies written by curl 8.7.1 (libcurl/8.7.1, macOS 27.2), captured
2026-12-14 off a loopback listener (`nc -l 127.0.0.1 <port> > req.bin`). Only
the body (after the request head's blank line) is stored; its length equals the
`Content-Length` curl sent. `audio.bin` was `printf 'RIFF\x00\x01\x02--not-a-boundary\r\n'`.

| File | curl command | Boundary |
|---|---|---|
| `curl-8.7.1-quoted-filename.body` | `curl -F 'model=whisper-1' -F 'file=@audio.bin;filename="a\"b.wav";type=application/octet-stream' http://127.0.0.1:39931/v1/audio/transcriptions` | `------------------------NqRF9tvscJ72kGTCUoMCuo` |
| `curl-8.7.1-crlf-name.body` | `curl -F $'fi"eld=v' -F $'file=@audio.bin;filename="x\r\ny\\".wav";type=application/octet-stream' http://127.0.0.1:39932/u` | `------------------------OldK66fzoeRT9at2tYITAk` |

`src/multipart.zig` must reproduce these bytes exactly when given the same
fields and boundary.

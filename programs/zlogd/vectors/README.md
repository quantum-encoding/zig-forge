# Test vectors

None of the expected results here or in `src/syslog_test.zig` come from zlogd's own output.

| what | from | sha256 |
|---|---|---|
| RFC 5424 examples (§6.2.3.1, §6.3.5, §6.5), quoted in `src/syslog_test.zig` | <https://www.rfc-editor.org/rfc/rfc5424.txt> | `24d91f90a05d2536730ada929c296f45ae9cd72226e22b6775ad8c04cae37a53` |
| RFC 3164 examples (§5.4), quoted there | <https://www.rfc-editor.org/rfc/rfc3164.txt> | `cbb277a5ceb723d07a4791f3b4fd892424516c76945eb17a7431ac4d024977b2` |
| the `/dev/kmsg` example, quoted there | <https://www.kernel.org/doc/Documentation/ABI/testing/dev-kmsg> | `5c18bb39f1f107e3291da56586f9110a848177c8f6e17eb31140d45f2c3b48b7` |
| `senders/logger-*.bin`: datagrams from `logger(1)`, util-linux 2.42.4 | `tools/capture_senders.py` | below |
| `senders/glibc-*.bin`: datagrams from `syslog(3)`, glibc 2.44, called by CPython 3.14.10 | `tools/capture_senders.py` | below |
| `times.txt`: 511 instants as nanoseconds and as text | CPython 3.14.10 `datetime` | below |

The checksums of the documents are of the copies fetched on 25 Dec 2026. The RFC excerpts are
short quotations under the IETF Trust's terms. In the captured datagrams the machine's and the
user's names were replaced by `h`s and `u`s of the same length; nothing else was changed.

```
ed88a5bcce4e8ca89099301d78bb10e6bd79dd69f139c08b2b4bef161b372430  senders/glibc-kern.bin
f8224bb6f3c8a14c15299196f7f889892ce5961e3ff78b186d94c5e7020843ba  senders/glibc-newline.bin
940c05d0dc217653e6c2251f000d900c1cb8a7fcab48415f458546d10fc5179c  senders/glibc-nopid.bin
9ef85f07cb58c7dcf4b423abafd7d2c2fe9358181bc1f9919d27f6f848809be3  senders/glibc-pid.bin
603f9282433019d715b46a91de1de1d34e5fd3c09ab3377ad3da5e0a069182f6  senders/logger-3164.bin
c569111ebbe1ae26bb3b4e53d7f24b2d403a6ab66b4fe2c709d18e704da0c939  senders/logger-5424.bin
b56ce2d4bca1e92cbf55692fa239e1f464f56b41eace2e837415137c31a5df13  senders/logger-5424-notime.bin
c8497b1ec6054d6bf634237e63c3596fce3e6dfcdf6e1d3dab55cf2577e6657f  senders/logger-5424-sd.bin
50de32a6390cddbebaedc24541b63ac93ced25d963e31222d82da0666ae89a47  senders/logger-default.bin
46da0644a1f9d4bb08eee898c7d1d938b3702f76f470df5c2f9c415d2d9e109f  senders/logger-tag-id.bin
52dc461c598d6bd82f401b9f269a4c1ed1abb3f24596d511e91dd89c3d947e6d  times.txt
```

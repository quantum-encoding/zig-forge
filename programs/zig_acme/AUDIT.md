# Audit of zig_acme

26 Dec 2026, by an agent that did not write the code. Audited: the code as of commit 27285435. The
mends are in the commits before the one that adds this file; every result is for the code with them.
Zig 0.17.0 with the forge's patches, x86_64 Linux.

**Verdict: sound.** A hostile server cannot get a key, a file outside the store, a certificate
accepted for other names or another key, or the certificate in use removed. What was found let a
broken or hostile server, or a crash, keep renewal from happening.

## Read

All of `src/` and `tools/`, against RFC 8555, RFC 8737 and RFC 9773. README's first sentence agrees with
the code.

## Run

| What | How | Result |
|---|---|---|
| A hostile server | written for this: 70 behaviours against `zacme force --webroot` with a store that has a certificate: at the directory, order, authorization, finalize and certificate, redirects, resets, a byte a second, endless and compressed bodies, nested and cut JSON, false lengths, 5 MB of headers, control characters in errors, absurd `Retry-After`, orders that never end, certificates for another key | each ends with an error and a time for the next attempt; the certificate in the store and the webroot are as before; at most 14 MiB of memory; at most 309 s |
| The certificate request | what that server got for 1 and 100 names | OpenSSL verifies it and lists the names |
| `kill -9` | 78 times at a random moment of a renewal from Pebble, which gave the same authorizations again | the store always had a whole certificate with its key, mode 0600; each of 8 runs in between succeeded |
| A full disk | tmpfs, filled before a renewal | an error before anything is ordered, the old certificate stays, and with room again it renews |
| Pebble v2.9.0 | `tools/pebble.py` | 60 checks, none failed |
| Damaged answers | the test of that name in ReleaseSafe, six other seeds, 90 s each | no crash |
<<<<<<< origin/main
| Tests, mutations, `zig-lens --strict` | | all pass; 75 of 75 red; clean |

## Mended

Read in the code, each with a test:
=======
| Tests, mutations, `zig-lens --strict` | | all pass; 76 of 76 red; clean |

## Mended

Read in the code, but for the last, each with a test:
>>>>>>> 9684a672

- The limits were for one request or one wait. With 100 names, a server that answers slowly could hold
  an order for many hours, and fill memory with its answers, while other certificates waited for their
  turn. An order now has half an hour (`Options.max_total_s`) and 8 MiB of answers.
- A token file that a crash left in the webroot made every later attempt fail for as long as the server
  offered the same token.
- A `Retry-After` of up to seven days was followed even if the certificate ended sooner. The pause is at
  most half of what is left of its life, and a day without a certificate.
- A server that always suggests renewal (RFC 9773) was asked for a new certificate every minute.
  Its suggestion is not followed in a certificate's first hour here.
<<<<<<< origin/main

## Left as it is

- The store refuses a directory that its group or others can write to, but does not look at who owns it.
  README asks that it belong to the user zacme runs as.
=======
- The store took a directory that belongs to another user, who could have replaced the keys in it.
  It is refused, as one that others can write to was before.
- A store directly under `/`, such as `/certs`, could not be opened. Shown.

## Left as it is

>>>>>>> 9684a672
- A new certificate replaces the old one even if it ends sooner. The server decides that.
- `max_total_s` goes by the system's clock. If that is set forward during an order, the order ends early
  and is tried again after the pause.

## Not looked at

- A real authority; IPv6; macOS.
- `zerve`, `zig_tls` and `http_sentinel`, beyond what the runs above went through.
- Constant time, and copies of keys that the compiler leaves on the stack.

# zsss

Splits a secret into shares (Shamir's Secret Sharing, also as SLIP-39 words), and hides
shares or other data in PNG pictures. `zsss --help` lists the commands; event tickets are
described in [EVENT_TICKETS.md](EVENT_TICKETS.md).

## Data from older versions

- SLIP-39 words, pictures, and binary shares made since 19 October 2026 can still be read.
- Binary shares made before then are refused as an old format. Recover the secret with the
  version that made them, and split it again.
- In old pictures the password was protected weakly: whoever had the picture could try
  tens of thousands of passwords a second. Hide such data again, in a new picture and with
  a new password. Copies of the old picture stay as weak as they were.
- Pictures made now with a password can't be read by older versions.
- Tickets of the old format are not read: anyone could have written one.
- Scripts may stop where they used to go on: unknown options are errors, and a file that
  exists is never replaced.

## Not tested

- **Windows:** it compiles, but nobody has run it there yet. That includes typing a
  password, stopping halfway, and who may read the files it writes.
- **A real power cut:** files are flushed to the drive, but nobody has pulled the plug.

# Event tickets

One picture carries up to 256 tickets. Each is signed by the organizer and hidden in a layer of its own, under a password of its own. The picture can be public; a ticket is the picture and its password.

## What it does and does not do

- **Nobody else can issue tickets.** A ticket carries an Ed25519 signature over every field. Checking one takes the organizer's public key.
- **Nobody without the password can read a ticket.** It is encrypted, and each guess at a password costs an Argon2id run over 64 MiB. One guess tries every ticket in the picture, so use the generated passwords, or random ones of at least 12 letters and digits.
- **It does not stop a ticket from being passed on.** A password can be copied. The door must keep a list of the ticket IDs it has let in, and share it between doors.
- **It cannot vouch for the public key.** Whoever swaps the `.pub` file at the door can let their own tickets in. Hand it over in person, or compare it over a channel you trust.
- **It cannot take a ticket back.** Keep a list of cancelled ticket IDs at the door.

## Command line

```bash
# Once: the organizer's key. organizer.key signs and is sealed with the password;
# organizer.pub checks.
zsss ticket keygen -o organizer --ask-password

# 100 tickets, valid until a Unix time
zsss ticket create --image poster.png --event CONCERT-2026 -c 100 \
  --tier VIP --seat-prefix A- --expires 1798761600 \
  --key organizer.key --ask-password -o tickets
#   tickets.png             the picture with the tickets
#   tickets_passwords.txt   ticket IDs, passwords and seats

# At the door
zsss ticket verify --image tickets.png --event CONCERT-2026 \
  --organizer organizer.pub --ask-password

# What a ticket says, unchecked
zsss ticket info --image tickets.png --ask-password

# How much a picture holds
zsss ticket capacity --image poster.png
```

`ticket verify` exits with 0 for a valid ticket only. Give it `--event`: without it, a ticket for any event of the same organizer is valid.

`tickets_passwords.txt` is as good as all the tickets. Send each person only their own line.

## C API

Declared in `include/zsss.h`, which describes every argument and error code.

| Function | |
|---|---|
| `zsss_ticket_keygen` | a key pair of 32 secret and 32 public bytes |
| `zsss_ticket_public_key` | the public key of a secret key |
| `zsss_ticket_issue` | sign one ticket and hide it in a layer |
| `zsss_ticket_verify` | find the ticket a password opens and check signature, event and time |
| `zsss_ticket_read` | what a ticket says, unchecked, for its holder |
| `zsss_ticket_info_free` | free what those two filled in |
| `zsss_ticket_capacity` | the bytes a layer of a picture holds |

An app keeps the secret key in the Keychain or Keystore. An app that only checks tickets has no use for it and should not have it.

`zsss_ticket_verify` returns:

| Code | Meaning | `out_info` |
|---|---|---|
| `ZSSS_OK` | valid | filled |
| `ZSSS_ERR_TICKET_EXPIRED` | signed, but its time is over | filled |
| `ZSSS_ERR_TICKET_OTHER_EVENT` | signed, for another event | filled |
| `ZSSS_ERR_TICKET_INVALID` | not signed by this organizer, or changed since | empty |
| `ZSSS_ERR_TICKET_NOT_FOUND` | the password opens no ticket | empty |

Hiding and checking take part of a second and 64 MiB each: keep them off an app's main thread.

## Ticket format

UTF-8 text without control or writing-direction characters, one field a line, in this order. Anything else is not a ticket.

```
ZSSS_TICKET_V2
event_id=CONCERT-2026
ticket_id=095b14de93650b5e918818ffcfb2a9d6
issued_at=1767225600
seat=A-1                  (optional)
tier=VIP                  (optional)
expires_at=1798761600     (optional)
signature=<128 hex digits>
```

The signature is Ed25519 over every byte before the `signature=` line, line break included. Tickets of the earlier format, which had no real signature, are not read.

The picture format is described at the top of `src/stego.zig`; `tests/stego_v2.py` implements it independently.

## Pictures

An 8-bit PNG, not interlaced or indexed, of at most 16 megapixels. A ticket takes about 250 bytes plus its event, seat and tier. A layer holds:

| Picture (RGB) | Bytes per ticket |
|---|---|
| 512 x 512 | 347 |
| 1024 x 1024 | 1,499 |
| 2048 x 2048 | 6,107 |

Tickets need a picture zsss has not written before. Use a picture once, and do not publish the original: the two together show where something is hidden. Anything that recompresses the picture destroys the tickets: many messengers and social networks do. Send it as a file, or from a web page.

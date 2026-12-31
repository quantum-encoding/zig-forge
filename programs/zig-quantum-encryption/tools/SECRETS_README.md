# secrets

Keeps API keys in an encrypted file instead of in `.zshrc`. For macOS and Linux.

## Install

```sh
zig build -Doptimize=ReleaseSafe
cp zig-out/bin/secrets ~/.local/bin/
```

`zig build secrets-cross` builds it for other systems.

## Use

```sh
secrets set OPENAI_API_KEY          # asks for the value and does not show it
secrets list                        # names only
secrets get OPENAI_API_KEY
secrets delete OPENAI_API_KEY
grep "^export" ~/.zshrc | secrets import
```

Don't give the value on the command line: it stays in the history of your shell. `import` counts the lines that it can't
use; if an entry doesn't fit, it stores nothing.

To load all keys in a new shell, put this in `.zshrc`. It asks for the passphrase:

```sh
eval "$(secrets env)"
```

`secrets env --json` writes them as JSON, and `secrets export` as `KEY=VALUE`, both unencrypted.

## The passphrase

`secrets` asks for it at the terminal, or takes it from `SECRETS_PASSPHRASE`. On macOS the keychain can hold it:

```sh
security add-generic-password -s secrets-vault-passphrase -a "$(whoami)" -U -w      # asks for it
eval "$(SECRETS_PASSPHRASE="$(security find-generic-password -s secrets-vault-passphrase -w)" secrets env)"
```

If you forget the passphrase, the keys are lost.

## What it protects, and what not

- Somebody who reads your `.zshrc` or the vault file learns no key. A changed vault file is refused.
- **After `eval`, every program you start from that shell can read all keys.** For one program, use
  `secrets get` instead.
- A program that runs as you can ask the keychain for the passphrase as well.
- It has not been audited by anyone outside, and does not use hardware keys.

## The vault

The file is `~/.config/secrets/vault.qvlt`, readable by you only; `SECRETS_DIR` sets another folder. It is
encrypted with AES-256-GCM. The key comes from the passphrase by Argon2id (3 passes, 64 MiB). Each change
writes the whole file anew, with a new salt and nonce, and then puts it in the place of the old one.

| Bytes | |
|---|---|
| 4 | `QVLT` |
| 1 | Version 2; version 1 (PBKDF2) is still read, and written as 2 |
| 16 | Salt |
| 12 | Nonce |
| 16 | Authentication tag |
| rest | The encrypted names and values |

## License

MIT

# chronos-hook

Makes a small git commit after each tool call of a coding agent, so that you can see and undo each step.

## Install

```sh
./install.sh      # builds it and installs it into /usr/local/bin with sudo
```

Then tell the agent to run `/usr/local/bin/chronos-hook` after each tool call. For Claude Code that is a `PostToolUse` hook
for `*` in `~/.claude/settings.json`.

## Use

```sh
git config chronos.enabled true       # in each repository that wants it
chronos-push -m "what you did"        # one commit out of the small ones, and push
git config chronos.enabled false      # to stop
```

**It runs `git add .`**, so everything that `.gitignore` does not name goes into the commits. Without a `.gitignore` it refuses.
Put passwords, keys and build output there first.

The hook never pushes. [AGENT-GUIDE.md](AGENT-GUIDE.md) is for the agents that work in such a repository.

## Settings

| Variable | |
|---|---|
| `CHRONOS_ENABLED` | Turns the hook on without the git setting |
| `CHRONOS_AGENT` | The agent's name, if it isn't recognised |
| `CHRONOS_LEDGER_SOCKET` | Where the [log](../chronos-ledger) listens |

If no commits appear, check `git config --get chronos.enabled`, that there is a `.gitignore`, and that there was
something to commit.

Licence: GPL-3.0 or commercial, as the parent project.

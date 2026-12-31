# zig-ai agent

Agent mode enables autonomous task execution with tool calling across all 4 providers (Claude, Gemini, Grok, OpenAI). The AI can read/write files, search code, execute commands, and manage processes. Its own file tools stay below the sandbox root; commands that it runs have your rights (see *Security features*). Session cost is displayed after each task.

```bash
# Run a task with sandbox
zig-ai agent "Refactor main.zig for better error handling" --sandbox ./my-project

# Use a named agent config
zig-ai agent "Add unit tests" --config code-assistant

# Interactive mode
zig-ai agent --interactive --sandbox .

# With xAI server-side tools (Grok provider)
zig-ai agent "Research and implement a cache" --config grok-agent --web-search
zig-ai agent "Find API docs and write a client" --sandbox . --web-search --x-search

# With MCP tools (Grok provider)
zig-ai agent "Sync project tasks" --sandbox . --mcp https://mcp.example.com/jira

# With code interpreter
zig-ai agent "Analyze this CSV data" --sandbox . --code-interpreter

# List available agent configs
zig-ai agent list

# Show agent config details
zig-ai agent show code-assistant

# Create a new agent config
zig-ai agent init my-agent --sandbox ./project
```

**Multi-turn state preservation:** When using Grok with server-side tools, the agent automatically chains requests via `previous_response_id`. This preserves server-side tool state (web search results, code interpreter sessions, MCP connections) across turns without resending the full conversation. Storage is auto-enabled when server-side or MCP tools are present.

**Available tools (17):**

| Tool | Tier | Description |
|------|------|-------------|
| `read_file` | auto | Read file contents (with offset/limit) |
| `write_file` | confirm | Create or modify files in writable paths |
| `list_files` | auto | List directory contents (recursive, max depth) |
| `search_files` | auto | Grep-like content search with file pattern filter |
| `grep` | auto | Search text patterns with context lines, case options |
| `cat` | auto | Concatenate/display files with line numbering |
| `wc` | auto | Count lines, words, bytes, characters |
| `find` | auto | Find files by name pattern, type, size |
| `execute_command` | varies | Run shell commands (allowlisted, per-command tiers) |
| `confirm_action` | auto | Request human confirmation for risky operations |
| `trash_file` | confirm | Move file to trash (recoverable delete) |
| `rm` | confirm | Remove files/directories with safety caps |
| `cp` | confirm | Copy files with overwrite protection |
| `mv` | confirm | Move/rename files and directories |
| `mkdir` | confirm | Create directories (with parents flag) |
| `touch` | confirm | Create empty files or update timestamps |
| `kill_process` | auto | Send signals to agent-spawned processes only |

**Permission tiers:**

Every tool call is resolved to a permission tier before execution:

| Tier | Behavior |
|------|----------|
| `auto` | Runs immediately, no confirmation needed |
| `confirm` | User prompted with `[y/N]` before execution |
| `askpass` | User must type `"yes"` (for sudo, chown, chgrp) |
| `blocked` | Hard rejection, structured error returned to AI |

External commands (via `execute_command`) have per-command tier resolution with subcommand rules. For example, `git status` can be auto while `git push` requires confirmation.

The `kill_process` tool has a built-in conditional safety check: it only allows killing PIDs that the agent itself spawned via `execute_command`. Untracked PIDs are rejected.

**Security features:**

- **Path sandboxing**: The file tools are restricted to the sandbox root. Commands are not, unless `sandbox.isolation` is `jail`: one that is allowed runs with your rights, can open any file that you can and use the network, whatever `allow_network` says
- **Jail**: With `sandbox.isolation` set to `jail`, every command runs in [zig-jail](../../zig_jail) (Linux x86_64): only `writable_paths` can be written to, keys in the home directory are hidden, and there is no network without `allow_network`. Other files that you can read stay readable, and so do sockets with a path. If no jail can be made, the agent doesn't start
- **Environment**: Commands get `PATH`, `HOME`, `USER`, `LANG`, `LC_*`, `TERM`, `TMPDIR` and the variables named in `sandbox.pass_env`, in a jail or not. API keys stay with the agent, unless you name them, and its own environment isn't shown to other processes. Without a jail a command can still read files that hold keys
- **Links**: The file tools read a link only where it leads into the sandbox; deleting or moving one leaves what it points to. A link that a running command puts in the way after a path was checked is an error
- **Files only**: The file tools read and write regular files, no pipes or devices
- **Terminal**: What the model writes is shown without control characters, its last words and tool names included
- **Plans**: With `orchestrate`, a plan can leave a worker fewer tools than the configuration enables, never more; `max_tasks` and `worker_max_turns` hold for it
- **Permission tiers**: 4-tier system (auto/confirm/askpass/blocked) for all tools
- **Deny-by-default commands**: Only explicitly allowed commands can be started, found through `PATH`; one that is given by its path must be listed by that path, and `env`, `nice`, `sudo` and the like must be listed too. This is no wall: most programs on such a list (`git`, `make`, `npm`, `python`, `find`, `awk`) can start any other. Use the jail for that
- **Banned patterns**: Blocks commands that a pattern matches as a whole (`*` and `?`): a net for accidents, and easy to write around
- **Process table**: Tracks all spawned processes for safe kill_process
- **Process group killing**: The timeout kills the command and its process group. Without a jail, a process that starts a session of its own lives on
- **Command normalization**: Patterns are also held against a uniform spelling (`--force` = `-f`)
- **Runaway detection**: Stops agent if same tool called >3 times consecutively

**Output convention:**

Agents write generated artifacts to `{sandbox_root}/output/`. This directory is created automatically when the agent starts and is included in the default writable paths.

**Agent configuration:**

Agent configs are stored in `~/.config/zig_ai/agents/` as JSON files:

```json
{
  "agent_name": "code-assistant",
  "description": "AI coding assistant with sandbox access",
  "provider": {
    "name": "claude",
    "model": "claude-sonnet-5-6",
    "max_tokens": 32768,
    "max_turns": 50
  },
  "sandbox": {
    "root": ".",
    "writable_paths": [".", "./output"],
    "allow_network": false
  },
  "tools": {
    "enabled": ["read_file", "write_file", "list_files", "search_files",
                "execute_command", "confirm_action", "trash_file", "grep",
                "cat", "wc", "find", "rm", "cp", "mv", "mkdir", "touch",
                "kill_process"],
    "execute_command": {
      "allowed_commands": ["ls", "cat", "grep", "find", "wc", "head", "tail", "diff"],
      "banned_patterns": ["rm -rf /", "sudo *", "chmod -R 777"],
      "timeout_ms": 30000,
      "max_output_bytes": 65536,
      "kill_process_group": true
    },
    "permissions": {
      "auto": ["grep", "cat", "wc", "find", "read_file", "list_files", "search_files"],
      "confirm": ["write_file", "trash_file", "rm", "cp", "mv", "mkdir", "touch"]
    },
    "external_commands": {
      "auto": ["npm", "node", "zig", "cargo", "python", "git", "make"],
      "confirm": ["curl", "wget", "pip", "brew"],
      "blocked": ["docker", "systemctl", "reboot", "shutdown"]
    }
  },
  "limits": {
    "max_file_size_bytes": 1048576,
    "max_files_per_operation": 100
  },
  "system_prompt": "You are a helpful coding assistant. Write generated files to the output/ directory."
}
```

**Configuration fields:**

| Field | Description |
|-------|-------------|
| `provider.name` | AI provider: `claude`, `openai`, `gemini`, `grok` |
| `provider.max_tokens` | Max tokens per response (default: 32768) |
| `provider.max_turns` | Max agentic turns before stopping (default: 50) |
| `sandbox.root` | Root directory for the file tools and working directory of commands |
| `sandbox.isolation` | `none` (default) or `jail` |
| `sandbox.allow_network` | Holds with `isolation: jail` only |
| `sandbox.jail_program` | zig-jail's path (default: `zig-jail` in `PATH`) |
| `sandbox.jail_profiles` | Where its profiles `agent` and `agent-net` are (default: zig-jail's own) |
| `sandbox.writable_paths` | Paths where writes are allowed, relative ones below the root. Empty: all of the sandbox |
| `sandbox.readonly_paths` | Paths where writes are refused, whatever `writable_paths` says |
| `sandbox.pass_env` | Environment variables that commands get besides the usual ones |
| `tools.enabled` | List of enabled tools (17 available) |
| `tools.disabled` | Tools that are off even if enabled |
| `tools.require_confirmation` | Rules (`tool`, `pattern`) for calls that are asked about even where the tool or command is `auto` |
| `tools.permissions.auto` | Native tools that run without confirmation |
| `tools.permissions.confirm` | Native tools that require `[y/N]` |
| `tools.external_commands.auto` | Shell commands that run without confirmation |
| `tools.external_commands.blocked` | Shell commands that are always rejected |
| `tools.execute_command.allowed_commands` | Allowlisted executables |
| `tools.execute_command.banned_patterns` | Patterns that are always blocked |
| `limits.max_file_size_bytes` | Max file size for read/write |
| `limits.max_directory_depth` | Max depth of `list_files` and `find` |

`grep` and `search_files` read files up to 10 MB and give at most 256 KB, 1000 bytes of a line.

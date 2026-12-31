# zig-ai

Command-line tool and C library for text, images, video, music and speech from Claude, DeepSeek, Gemini,
Grok, OpenAI and Vertex AI. It also does web search, batch jobs, output that follows a JSON schema, and
tasks with an agent that uses tools.

## Install

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/zig-ai --help
```

Set the key of each provider that you use:

| Variable | For |
|---|---|
| `ANTHROPIC_API_KEY` | Claude |
| `DEEPSEEK_API_KEY` | DeepSeek |
| `GEMINI_API_KEY`, or `GOOGLE_GENAI_API_KEY` | Gemini, research, Google images, video and speech |
| `XAI_API_KEY` | Grok, web and X search, Grok images and video |
| `OPENAI_API_KEY` | OpenAI text, images and speech |
| `VERTEX_PROJECT_ID` | Vertex AI |

Music needs `gcloud auth login` and a project. The providers charge for what you send and receive.

## Use

```sh
zig-ai claude "What is a hash table?"
zig-ai --interactive gemini
zig-ai gemini "What is in this picture?" --image photo.png
zig-ai research "Zig package managers"
zig-ai gpt-image "a lighthouse at dusk"
zig-ai tts-openai "Good morning" -o morning.mp3
zig-ai stt-openai morning.mp3
```

Images, video and music are saved in the current directory, with a copy in
`~/Library/Application Support/zig-ai` (macOS) or `~/.local/share/zig-ai` (Linux), or in `MEDIA_STORE_PATH`.
All commands and options: [docs/COMMANDS.md](docs/COMMANDS.md).

## Agent

```sh
zig-ai agent "Explain what this project does" --sandbox ./my-project
```

The agent reads and writes files, searches, and runs commands. Its file tools stay below the sandbox
directory. **Commands it runs do not:** they have your rights and can use the network.

On Linux x86_64, set `sandbox.isolation` to `jail` in the agent's configuration to run each command in
[zig-jail](../zig_jail). Blocked patterns only catch accidents. Read [docs/AGENT.md](docs/AGENT.md) before you
let the agent work on files that matter.

## Library

```sh
zig build -Dlib            # shared
zig build -Dlib -Dstatic   # static
```

The C header is `include/zig_ai.h`; the functions are described in [docs/LIBRARY.md](docs/LIBRARY.md).

## Tests

`zig build test` and `zig build test-ffi` need no key. `zig build test-models` and `zig build test-tools` call the
providers, and cost money.

## License

MIT

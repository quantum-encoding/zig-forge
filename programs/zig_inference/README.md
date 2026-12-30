# zig_inference

`zig-infer` runs AI models on your own machine, on the processor: text generation, embeddings, speech to text, text
to speech, and removing the background of a picture. Written in Zig, without a framework.

```sh
zig build -Doptimize=ReleaseFast      # needs the espeak-ng library
./zig-out/bin/zig-infer generate --model llama.gguf --prompt "The capital of France is"
./zig-out/bin/zig-infer transcribe --model ggml-tiny.en.bin --audio models/jfk.wav
```

Models are not included.

| Command | Model |
|---|---|
| `generate`, `tokenize`, `info`, `bench` | LLaMA family, GGUF |
| `embed` | Qwen3-Embedding, GGUF |
| `transcribe` | Whisper, in the format of [whisper.cpp](https://github.com/ggerganov/whisper.cpp). The sound: WAV, 16 kHz, mono, 16 bit |
| `speak` | Piper (VITS), converted with `scripts/export_piper.py` |
| `segment` | U2NetP, converted with `scripts/export_u2netp.py` |

`zig-infer help` lists the options. Weights can be F32, F16, Q4_0, Q4_1, Q8_0 or Q6_K.

## In a program

| Step | |
|---|---|
| `zig build static`, `zig build shared` | C library with everything; header [include/ziginfer.h](include/ziginfer.h) |
| `zig build embed-lib` | Embeddings only, without espeak-ng; header [include/ziginfer_embed.h](include/ziginfer_embed.h) |

## Limits

- No graphics processor.
- Of the Whisper models only `tiny.en` has been tried.
- A debug build is very slow; use `-Doptimize=ReleaseFast`.
- Unaudited: use model files from a source you trust.

`zig build test` runs the tests.

# zig-ai as a library

## Shared Library (C/Rust/Tauri)

```bash
zig build -Dlib          # Build shared library (libzig_ai.dylib / .so)
zig build -Dlib -Dstatic # Build static library
```

The C header is at `include/zig_ai.h`. It exposes text AI, image/video/music generation, TTS/STT, file management, batch processing, research, structured output, voice agent, and agent mode.

## FFI Functions

**Text AI:**

| Function | Description |
|----------|-------------|
| `zig_ai_text_session_create` | Create a conversation session with config |
| `zig_ai_text_session_destroy` | Destroy session and free resources |
| `zig_ai_text_send` | Send message in session, get response |
| `zig_ai_text_send_ex` | Extended send with images, files, collections, server tools |
| `zig_ai_text_clear_history` | Clear conversation history |
| `zig_ai_text_query` | One-shot text query (no session) |
| `zig_ai_text_calculate_cost` | Calculate cost for token usage |
| `zig_ai_text_default_model` | Get default model for a provider |
| `zig_ai_text_provider_available` | Check if a provider's API key is set |
| `zig_ai_text_response_free` | Free response strings |
| `zig_ai_string_free` | Free a CString allocated by the library |

**Structured Output:**

| Function | Description |
|----------|-------------|
| `zig_ai_structured_generate` | Generate structured JSON from prompt + schema |
| `zig_ai_structured_list_templates` | List all built-in templates as JSON |
| `zig_ai_structured_get_template` | Get single template with schema |
| `zig_ai_structured_response_free` | Free structured response |

**Research:**

| Function | Description |
|----------|-------------|
| `zig_ai_research_web_search` | Web search with google_search grounding |
| `zig_ai_research_deep_start` | Start deep research (returns interaction ID) |
| `zig_ai_research_deep_poll` | Poll deep research once (non-blocking) |
| `zig_ai_research_response_free` | Free research response |

Deep research FFI is split into `start`/`poll` so the caller controls the polling loop (important for UI apps that need to update progress).

**Agent:**

| Function | Description |
|----------|-------------|
| `zig_ai_agent_create` | Create agent from flat config struct |
| `zig_ai_agent_destroy` | Destroy agent and free resources |
| `zig_ai_agent_set_callback` | Set event callback with userdata pointer |
| `zig_ai_agent_run` | Run task (blocking), writes result to out param |
| `zig_ai_agent_result_free` | Free result strings |

**Image/Video/Music:**

| Function | Description |
|----------|-------------|
| `zig_ai_image_generate` | Generate image from prompt |
| `zig_ai_image_edit` | Edit image (style transfer, try-on, etc.) |
| `zig_ai_video_generate` | Generate video from prompt |
| `zig_ai_music_generate` | Generate music from prompt |
| `zig_ai_lyria_session_create` | Create realtime Lyria streaming session |
| `zig_ai_lyria_connect` | Connect to Lyria RealTime API |
| `zig_ai_lyria_set_prompts` | Set weighted DJ-style prompts |
| `zig_ai_lyria_play/pause/stop` | Playback control |
| `zig_ai_lyria_get_audio_chunk` | Read audio data from stream |

**Voice Agent:**

| Function | Description |
|----------|-------------|
| `zig_ai_voice_session_create` | Create voice agent session |
| `zig_ai_voice_session_destroy` | Destroy voice agent session |
| `zig_ai_voice_connect` | Connect to xAI Realtime API |
| `zig_ai_voice_send_text` | Send text and get response |
| `zig_ai_voice_send_tool_result` | Send tool result, get next response |
| `zig_ai_voice_get_state` | Get current session state |
| `zig_ai_voice_is_connected` | Check if session is connected |
| `zig_ai_voice_close` | Close the connection |
| `zig_ai_voice_response_free` | Free a voice response |

**Gemini Live (Real-time WebSocket):**

| Function | Description |
|----------|-------------|
| `zig_ai_live_session_create` | Create Gemini Live session |
| `zig_ai_live_session_destroy` | Destroy session |
| `zig_ai_live_connect` | Connect with config (model, modality, voice) |
| `zig_ai_live_send_text` | Send text and get response |
| `zig_ai_live_send_tool_response` | Send tool result, get next response |
| `zig_ai_live_get_state` | Get session state |
| `zig_ai_live_is_connected` | Check if connected |
| `zig_ai_live_close` | Close connection |
| `zig_ai_live_response_free` | Free response (text, audio, tool calls) |
| `zig_ai_live_pcm_to_wav` | Convert raw PCM to WAV (24kHz 16-bit mono) |

**Batch Processing:**

| Function | Description |
|----------|-------------|
| `zig_ai_batch_create` | Create batch executor from request array |
| `zig_ai_batch_create_from_csv` | Create batch executor from CSV file |
| `zig_ai_batch_execute` | Execute all requests |
| `zig_ai_batch_get_results` | Get results after execution |
| `zig_ai_batch_write_results` | Write results to CSV |
| `zig_ai_batch_destroy` | Destroy executor |

**Text-to-Speech (TTS):**

| Function | Description |
|----------|-------------|
| `zig_ai_tts_openai` | Generate speech with OpenAI TTS (stops 2027-01-06; then use `zig_ai_tts_google`) |
| `zig_ai_tts_google` | Generate speech with Google Cloud TTS |
| `zig_ai_tts_response_free` | Free TTS response (audio data + strings) |

**Speech-to-Text (STT):**

| Function | Description |
|----------|-------------|
| `zig_ai_stt_openai` | Transcribe/translate audio with OpenAI Whisper |
| `zig_ai_stt_response_free` | Free STT response strings |

**File Management (xAI):**

| Function | Description |
|----------|-------------|
| `zig_ai_file_upload` | Upload a file for Grok file_search (48 MB limit) |
| `zig_ai_file_list` | List all uploaded files (returns JSON) |
| `zig_ai_file_delete` | Delete an uploaded file by ID |
| `zig_ai_file_response_free` | Free file response strings |

**Memory model:** C owns input strings (Zig copies on entry). Zig owns output strings (C calls `_free()`). Events are valid only during callback -- copy if needed.

## Agent FFI Example

```c
#include "zig_ai.h"

void on_event(const ZigAiAgentEvent* event, void* userdata) {
    if (event->type == ZIG_AI_EVENT_TOOL_COMPLETE) {
        printf("[%s] %s (%lums)\n",
            event->tool_success ? "ok" : "err",
            event->tool_name.ptr,
            event->duration_ms);
    }
}

int main() {
    ZigAiAgentConfig config = {
        .provider = { .ptr = "claude", .len = 6 },
        .sandbox_root = { .ptr = "/tmp/sandbox", .len = 12 },
        .max_tokens = 0,  // default
        .max_turns = 0,   // default
        .temperature = -1, // default
    };

    ZigAiAgentSession* agent = zig_ai_agent_create(&config);
    zig_ai_agent_set_callback(agent, on_event, NULL);

    ZigAiAgentResult result;
    ZigAiString task = { .ptr = "List all files", .len = 14 };
    zig_ai_agent_run(agent, task, &result);

    printf("Response: %.*s\n", (int)result.final_response.len, result.final_response.ptr);
    printf("Turns: %u, Tools: %u, Tokens: %u/%u\n",
        result.turns_used, result.tool_calls_made,
        result.input_tokens, result.output_tokens);

    zig_ai_agent_result_free(&result);
    zig_ai_agent_destroy(agent);
}
```

## Using as a Zig Dependency

Add to your `build.zig.zon`:

```zig
.dependencies = .{
    .zig_ai = .{
        .path = "../zig_ai",  // or use URL
    },
    .http_sentinel = .{
        .path = "../http_sentinel",
    },
},
```

In your `build.zig`:

```zig
const zig_ai = b.dependency("zig_ai", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zig-ai", zig_ai.module("zig-ai"));
```

The module has the text client of the command line: `CLI`, `CLIConfig` and `Provider`. Structured output,
media and the agent are reached through the C library or the command.

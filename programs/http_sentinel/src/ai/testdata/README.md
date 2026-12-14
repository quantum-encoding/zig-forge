# Provider response goldens

| File | Source (fetched 2026-12-14) |
|---|---|
| `google-send-chat-prompts-response.json` | The REST example response on Google Cloud's "Send chat prompts" page, https://cloud.google.com/vertex-ai/generative-ai/docs/multimodal/send-chat-prompts-gemini, copied verbatim (HTML entities decoded). A `GenerateContentResponse`: the same schema the Gemini Developer API documents at https://ai.google.dev/api/generate-content#Resource:GenerateContentResponse. |

The Anthropic and OpenAI goldens are inline in `anthropic.zig` and `openai.zig`,
each with its source URL.

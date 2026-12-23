# Provider response goldens

| File | Source |
|---|---|
| `google-send-chat-prompts-response.json` | The REST example response on Google Cloud's "Send chat prompts" page, https://cloud.google.com/vertex-ai/generative-ai/docs/multimodal/send-chat-prompts-gemini, copied verbatim (HTML entities decoded), fetched 2026-12-14. A `GenerateContentResponse`: the same schema the Gemini Developer API documents at https://ai.google.dev/api/generate-content#Resource:GenerateContentResponse. |
| `anthropic-stream-tool-use.sse` | "Streaming request with tool use", https://platform.claude.com/docs/en/build-with-claude/streaming, fetched 2026-12-22. |
| `anthropic-stream-thinking.sse` | "Streaming request with thinking" on the same page, fetched 2026-12-22. |
| `openai-stream-text.sse` | The streaming example of "Create a model response" in OpenAI's published `openapi.yaml`, https://github.com/openai/openai-openapi, fetched 2026-12-22. |
| `openai-stream-function-call.sse` | The streamed function call in the function-calling guide, https://developers.openai.com/api/docs/guides/function-calling, fetched 2026-12-22. The page shows the events up to the finished item, so the closing event is added by the test. |
| `openai-function-call-response.json` | The function-calling example in the same `openapi.yaml`, fetched 2026-12-22. |
| `xai-response.json` | The example response of `POST /v1/responses`, https://docs.grok.com/developers/rest-api-reference/inference/responses, fetched 2026-12-22. |

Other Anthropic and OpenAI goldens are inline in `anthropic.zig` and `openai.zig`,
each with its source URL.

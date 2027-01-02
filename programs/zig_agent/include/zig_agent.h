/* zig_agent.h — the C ABI of libzig_agent.a (pure Zig; no C source behind it).
 *
 * One handle is one agent: a model endpoint, its client tools, and the
 * session it is working in. Handles share nothing; a process may hold many.
 *
 * Threads: agent_send and agent_confirm block the calling thread until the
 * turn ends (its `done` event). agent_steer and agent_cancel may be called
 * from any other thread while they block. Events are delivered on the
 * thread that called agent_send / agent_confirm.
 *
 * Events: every event is one JSON object (spec 01) passed to the callback as
 * a NUL-terminated UTF-8 string, valid only for the duration of the call.
 * The callback must not call back into the same handle except agent_steer
 * and agent_cancel.
 *
 * Strings returned by agent_last_error and agent_take_pending_steer are
 * owned by the caller: release them with agent_free_string.
 */
#ifndef ZIG_AGENT_H
#define ZIG_AGENT_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AgentHandle AgentHandle;

typedef void (*AgentEventCallback)(void *user_data, const char *event_json);

/* Return codes of agent_send / agent_confirm. */
#define AGENT_OK 0          /* the turn ran; its outcome is in the `done` event */
#define AGENT_BAD_REQUEST 1 /* the request JSON was unusable */
#define AGENT_BUSY 2        /* a turn is already running on this handle */
#define AGENT_REFUSED 3     /* refused before or while running; see agent_last_error */
#define AGENT_CANCELLED 4   /* agent_cancel stopped the turn */

/* Create an agent. config_json:
 *   {"backend": {"base_url": "https://…", "api_key": "…"?, "api_key_env": "VAR"?,
 *                "kind": "auto" | "openai" | "responses" | "anthropic" |
 *                        "interactions" | "gemini" | "quantum"?},
 *    "default_model": "…",
 *    "system_prompt": "…"?, "max_iterations": N?, "max_output_tokens": N?,
 *    "context_window": N?, "effort": "low" | "medium" | "high" | …?, "ca_bundle_pem": "-----BEGIN CERTIFICATE-----…"?,
 *    "client_tools": [{"name", "description", "input_schema",
 *                      "confirm": bool?, "describe": "…"?, "primary_arg": "…"?}]?,
 *    "helper": {"program": "zig-agent", "ca_bundle": "/file.pem"?}?,
 *    "workdir": "/path"?, "sessions_dir": "/path"?, "env": {"PATH": "…", …}?}
 * Without a kind (or with "auto") the base URL names the wire.
 * workdir adds the built-in file and command tools, rooted there; writes and
 * commands arrive as cards to answer. sessions_dir keeps each session on disk.
 * helper, with workdir, adds the `helper` tool: read-only agents, each a process of
 * the named zig-agent, a path or a name looked up in env's PATH (not found there:
 * no such tool). They open no web pages; ca_bundle is their --ca-bundle.
 * env is the host's environment: commands get a fixed subset of it, and with no
 * api_key the provider's own variable (or api_key_env) is read from it.
 * Returns NULL on a bad config; agent_last_error says why. */
AgentHandle *agent_create(const char *config_json, AgentEventCallback cb, void *user_data);

/* Run a turn: {"message": "…", "session_id": "…"?}. With no session_id the
 * handle's current session continues, or a new one starts. */
int agent_send(AgentHandle *h, const char *request_json);

/* Answer a staged card or a client tool and resume the turn:
 *   {"session_id", "action_id",
 *    "decision": {"type": "confirm", "edited_input": {…}?,
 *                 "client_result": {"for_model": "…", "for_client": {…}?}?}
 *              | {"type": "reject", "reason": "…"?}} */
int agent_confirm(AgentHandle *h, const char *request_json);

/* Queue operator text; it is folded in before the next model call. */
void agent_steer(AgentHandle *h, const char *text);

/* Stop the running turn: the stream is closed, a running command is killed,
 * and agent_send / agent_confirm return AGENT_CANCELLED. */
void agent_cancel(AgentHandle *h);

/* The queued steers not yet folded, as a JSON array of strings; empties the queue. */
char *agent_take_pending_steer(AgentHandle *h);

/* Resolve every waiting card as abandoned (before the host lets a session go). */
void agent_abandon_pending(AgentHandle *h);

void agent_destroy(AgentHandle *h);

/* The last error on this thread, or NULL. */
char *agent_last_error(void);

void agent_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif /* ZIG_AGENT_H */

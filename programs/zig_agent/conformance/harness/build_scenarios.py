#!/usr/bin/env python3
"""Generate every scenario's scenario.json, script.json and fixtures.

  build_scenarios.py [NAME ...]     (default: all)

The scenario directories are the goldens' inputs; run_scenario.py records the outputs
next to them. Editing a scenario means editing this file and re-running both.
"""

import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", "scenarios"))

MODEL = "conf-model"

# Side endpoints the Rust agent probes around a call on an OpenAI-compatible base URL
# (served-window probes and Ollama's /api/show, /api/ps). All answer 404: the fake
# server is neither Ollama, vLLM nor llama.cpp unless a scenario says otherwise.
NOT_FOUND = {"status": 404, "reason": "Not Found", "headers": [["content-type", "text/plain"]],
             "chunks": [{"text": "404 page not found"}]}
OPENAI_SIDE = [
    {"match": {"method": "GET", "path": "/api/ps"}, "response": NOT_FOUND},
    {"match": {"method": "GET", "path": "/v1/models"}, "response": NOT_FOUND},
    {"match": {"method": "GET", "path": "/props"}, "response": NOT_FOUND},
    {"match": {"method": "POST", "path": "/api/show"}, "response": NOT_FOUND},
]

# The builtin tools v1 builds (spec/11-builtins.md). Everything else the Rust offers under
# --tools ro|rw|yolo is removed with deny rules, so request bodies carry only these.
V1_TOOLS = ["read_file", "write_file", "edit_file", "glob", "grep", "list_dir", "run_command"]
NON_V1_TOOLS = ["memory", "read_skill", "write_skill", "render_chart", "todo_write",
                "context_status", "run_in_background", "task_output", "task_stop"]
DENY_NON_V1 = [a for t in NON_V1_TOOLS for a in ("--deny", t)]


def openai_args(*extra, prompt, model=MODEL, db="none"):
    return (["--base-url", "http://127.0.0.1:{PORT}/v1", "--api-format", "openai",
             "--model", model, "--db", db, "--events", "{EVENTS}", "--json"]
            + list(extra) + [prompt])


# ---------------------------------------------------------------------------
# OpenAI chat/completions SSE
# ---------------------------------------------------------------------------

def oa_chunk(delta=None, finish=None, usage=None, cid="chatcmpl-1", model=MODEL, choices=True):
    c = {"id": cid, "object": "chat.completion.chunk", "created": 1, "model": model}
    if choices:
        c["choices"] = [{"index": 0, "delta": delta or {}, "finish_reason": finish}]
    else:
        c["choices"] = []
    if usage is not None:
        c["usage"] = usage
    return {"sse": c}


def oa_usage(prompt, completion, cached=None, cache_write=None, reasoning=None):
    u = {"prompt_tokens": prompt, "completion_tokens": completion,
         "total_tokens": prompt + completion}
    if cached is not None:
        u["prompt_tokens_details"] = {"cached_tokens": cached}
    if cache_write is not None:
        u["cache_creation_input_tokens"] = cache_write
    if reasoning is not None:
        u["completion_tokens_details"] = {"reasoning_tokens": reasoning}
    return u


def sse_ok(chunks):
    return {"status": 200, "reason": "OK", "headers": [["content-type", "text/event-stream"]],
            "chunks": chunks}


def oa_text_reply(pieces, usage, finish="stop", thinking=None):
    chunks = []
    for t in thinking or []:
        chunks.append(oa_chunk({"role": "assistant", "content": None, "reasoning_content": t}))
    for i, p in enumerate(pieces):
        chunks.append(oa_chunk({"role": "assistant", "content": p} if i == 0 else {"content": p}))
    chunks.append(oa_chunk({}, finish=finish))
    chunks.append(oa_chunk(usage=usage, choices=False))
    chunks.append({"sse_raw": "[DONE]"})
    return sse_ok(chunks)


def oa_tool_reply(calls, usage, text=None, finish="tool_calls", split_args=True):
    """calls: [(id, name, args_dict)] in one assistant message, each with its own index."""
    chunks = []
    if text:
        chunks.append(oa_chunk({"role": "assistant", "content": text}))
    for i, (cid, name, args) in enumerate(calls):
        s = json.dumps(args, separators=(",", ":"))
        head = {"index": i, "id": cid, "type": "function", "function": {"name": name, "arguments": ""}}
        chunks.append(oa_chunk({"tool_calls": [head]}))
        parts = [s[: len(s) // 2], s[len(s) // 2:]] if split_args and len(s) > 4 else [s]
        for p in parts:
            chunks.append(oa_chunk({"tool_calls": [{"index": i, "function": {"arguments": p}}]}))
    chunks.append(oa_chunk({}, finish=finish))
    chunks.append(oa_chunk(usage=usage, choices=False))
    chunks.append({"sse_raw": "[DONE]"})
    return sse_ok(chunks)


def openai_script(responses, side=None):
    return {"main": {"method": "POST", "path": "/v1/chat/completions"},
            "side": (side or []) + OPENAI_SIDE, "responses": responses}


def error_response(status, reason, body, headers=None):
    return {"status": status, "reason": reason,
            "headers": (headers or []) + [["content-type", "application/json"]],
            "chunks": [{"text": json.dumps(body, separators=(",", ":"))}]}


# ---------------------------------------------------------------------------
# Scenarios
# ---------------------------------------------------------------------------

SCENARIOS = {}


def scenario(name):
    def reg(fn):
        SCENARIOS[name] = fn
        return fn
    return reg


@scenario("plain_text")
def _():
    return {
        "dialect": "openai_chat",
        "description": "One prompt, a streamed two-delta text reply, usage on the final chunk.",
        "args": openai_args(prompt="Say hello."),
    }, openai_script([oa_text_reply(["Hello", " there."], oa_usage(120, 3))]), {}


@scenario("thinking")
def _():
    return {
        "dialect": "openai_chat",
        "description": "reasoning_content deltas stream as thinking events before the text.",
        "args": openai_args(prompt="What is 2+2?"),
    }, openai_script([oa_text_reply(["4"], oa_usage(130, 25, reasoning=20),
                                    thinking=["The user asks 2+2. ", "That is 4."])]), {}


FIXTURES = {"notes.txt": "alpha\nbeta\ngamma\n", "a.txt": "first file\n", "b.txt": "second file\n"}


@scenario("tool_call_one")
def _():
    return {
        "dialect": "openai_chat",
        "description": "One read_file call, its result sent back, then a text answer.",
        "args": openai_args("--tools", "ro", *DENY_NON_V1, prompt="What is in notes.txt?"),
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "notes.txt"})], oa_usage(900, 20)),
        oa_text_reply(["It lists alpha, beta and gamma."], oa_usage(960, 10)),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("tool_calls_parallel")
def _():
    return {
        "dialect": "openai_chat",
        "description": "Two read_file calls in one assistant message; results return in call order.",
        "args": openai_args("--tools", "ro", *DENY_NON_V1, prompt="Read a.txt and b.txt."),
    }, openai_script([
        oa_tool_reply([("call_a", "read_file", {"path": "a.txt"}),
                       ("call_b", "read_file", {"path": "b.txt"})], oa_usage(900, 40)),
        oa_text_reply(["a.txt says first file; b.txt says second file."], oa_usage(990, 12)),
    ]), {"a.txt": FIXTURES["a.txt"], "b.txt": FIXTURES["b.txt"]}


@scenario("xml_tool_recovery")
def _():
    xml = ('I will read it.\n<invoke name="read_file">\n<parameter name="path">notes.txt'
           '</parameter>\n</invoke>')
    return {
        "dialect": "openai_chat",
        "description": "A tool call written into the text as <invoke> XML is recovered, run, "
                       "and given an xmltool_<nonce>_0 id.",
        "args": openai_args("--tools", "ro", *DENY_NON_V1, prompt="What is in notes.txt?"),
    }, openai_script([
        oa_text_reply([xml[:30], xml[30:]], oa_usage(900, 30)),
        oa_text_reply(["alpha, beta, gamma."], oa_usage(970, 8)),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("tool_error")
def _():
    return {
        "dialect": "openai_chat",
        "description": "read_file on a missing file: the error result goes back to the model; "
                       "a second call names an unknown tool.",
        "args": openai_args("--tools", "ro", *DENY_NON_V1, prompt="Read missing.txt."),
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "missing.txt"})], oa_usage(900, 20)),
        oa_tool_reply([("call_2", "read_fil", {"path": "missing.txt"})], oa_usage(960, 20)),
        oa_text_reply(["The file does not exist."], oa_usage(1020, 8)),
    ]), {}


@scenario("max_tokens")
def _():
    return {
        "dialect": "openai_chat",
        "description": "The provider stops with finish_reason length.",
        "args": openai_args(prompt="Write a long essay."),
    }, openai_script([oa_text_reply(["Once upon a time"], oa_usage(110, 4096), finish="length")]), {}


@scenario("usage_cache")
def _():
    return {
        "dialect": "openai_chat",
        "description": "Usage with a cache read (prompt_tokens_details.cached_tokens) and a cache "
                       "write (cache_creation_input_tokens) on a priced model.",
        "args": openai_args(prompt="Hi again.", model="deepseek-chat"),
    }, openai_script([oa_text_reply(["Hi."], oa_usage(5000, 7, cached=4000, cache_write=600),
                                    )]), {}


@scenario("provider_retry")
def _():
    return {
        "dialect": "openai_chat",
        "description": "429 then 503 with Retry-After: 0, then success: two retry events.",
        "args": openai_args(prompt="Say hello."),
    }, openai_script([
        error_response(429, "Too Many Requests",
                       {"error": {"message": "Rate limit reached", "type": "rate_limit"}},
                       headers=[["retry-after", "0"]]),
        error_response(503, "Service Unavailable",
                       {"error": {"message": "overloaded", "type": "server_error"}},
                       headers=[["retry-after", "0"]]),
        oa_text_reply(["Hello."], oa_usage(120, 2)),
    ]), {}


@scenario("provider_error")
def _():
    return {
        "dialect": "openai_chat",
        "description": "A non-retryable 400: the turn ends with error + done(error).",
        "args": openai_args(prompt="Say hello."),
    }, openai_script([
        error_response(400, "Bad Request",
                       {"error": {"message": "model not found: conf-model", "type": "invalid_request_error"}}),
    ]), {}



# ---------------------------------------------------------------------------
# Quantum gateway (POST /qai/v1/chat), reached with AI_PROVIDER=quantum and
# QUANTUM_BASE_URL pointing at the fake server. Each event is one `data:` line.
# ---------------------------------------------------------------------------

QUANTUM_ENV = {"AI_PROVIDER": "quantum", "QUANTUM_API_KEY": "qai_k_conformance",
               "QUANTUM_BASE_URL": "http://127.0.0.1:{PORT}"}


def quantum_args(*extra, prompt, model="gemini-3.8-flash", db="none"):
    return ["--model", model, "--db", db, "--events", "{EVENTS}", "--json"] + list(extra) + [prompt]


def q(ev):
    return {"sse": ev}


def quantum_script(responses):
    return {"main": {"method": "POST", "path": "/qai/v1/chat"}, "side": [], "responses": responses}


@scenario("quantum_plain_text")
def _():
    return {
        "dialect": "quantum",
        "description": "Gateway stream: thinking_delta, content_delta, usage with cost_ticks and "
                       "cached_tokens, [DONE]. The cost is the provider's (cost_is_estimate false).",
        "env": QUANTUM_ENV,
        "args": quantum_args(prompt="Say hello."),
    }, quantum_script([sse_ok([
        q({"type": "thinking_delta", "delta": {"text": "Greet briefly."}}),
        q({"type": "content_delta", "delta": {"text": "Hello"}}),
        q({"type": "content_delta", "delta": {"text": " there."}}),
        q({"type": "usage", "input_tokens": 1200, "output_tokens": 3, "reasoning_tokens": 4,
           "cached_tokens": 1000, "cost_ticks": 15000}),
        {"sse_raw": "[DONE]"},
    ])]), {}


@scenario("quantum_tool_call")
def _():
    return {
        "dialect": "quantum",
        "description": "Gateway tool-call triplet (tool_use_start, tool_use_input_delta x2, "
                       "tool_use_complete) followed by the atomic tool_use carrying a Gemini "
                       "thought_signature, which is replayed on the next request.",
        "env": QUANTUM_ENV,
        "args": quantum_args("--tools", "ro", *DENY_NON_V1, prompt="What is in notes.txt?"),
    }, quantum_script([
        sse_ok([
            q({"type": "tool_use_start", "id": "toolu_1", "name": "read_file"}),
            q({"type": "tool_use_input_delta", "id": "toolu_1", "partial_json": "{\"path\":"}),
            q({"type": "tool_use_input_delta", "id": "toolu_1", "partial_json": "\"notes.txt\"}"}),
            q({"type": "tool_use_complete", "id": "toolu_1", "name": "read_file",
               "input": {"path": "notes.txt"}}),
            q({"type": "tool_use", "id": "toolu_1", "name": "read_file",
               "input": {"path": "notes.txt"}, "thought_signature": "c2lnLTE="}),
            q({"type": "usage", "input_tokens": 2000, "output_tokens": 15, "cost_ticks": 30000}),
            {"sse_raw": "[DONE]"},
        ]),
        sse_ok([
            q({"type": "content_delta", "delta": {"text": "alpha, beta, gamma."}}),
            q({"type": "usage", "input_tokens": 2100, "output_tokens": 6, "cached_tokens": 1900,
               "cost_ticks": 9000}),
            {"sse_raw": "[DONE]"},
        ]),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("quantum_stream_error")
def _():
    return {
        "dialect": "quantum",
        "description": "The gateway answers 200 and then classifies the stream as failed "
                       "(type rate_limit); the request is sent again and succeeds.",
        "env": QUANTUM_ENV,
        "args": quantum_args(prompt="Say hello."),
    }, quantum_script([
        sse_ok([
            q({"type": "rate_limit", "message": "stream failed: 429 from upstream"}),
            {"sse_raw": "[DONE]"},
        ]),
        sse_ok([
            q({"type": "content_delta", "delta": {"text": "Hello."}}),
            q({"type": "usage", "input_tokens": 900, "output_tokens": 2, "cost_ticks": 2000}),
            {"sse_raw": "[DONE]"},
        ]),
    ]), {}


# ---------------------------------------------------------------------------
# Google generateContent (:streamGenerateContent?alt=sse). The Rust reaches this wire
# only through its Vertex lane, so the scenario points the vertex route at the fake
# server (config.toml [routes.vertex] + an approval in the pinned home's trust record)
# and serves the metadata-server token. The body and the stream are the dialect; the
# URL and the bearer are Vertex's (spec/05-dialects.md says what v1 sends instead).
# ---------------------------------------------------------------------------

# The route trust record is read from the pinned config home, AGENT_CONFIG_HOME before
# BATON_HOME, so both name the scenario's baton-home.
VERTEX_ENV = {"GCP_PROJECT": "conf-project", "GCP_REGION": "global",
              "GCE_METADATA_HOST": "127.0.0.1:{PORT}", "AGENT_CONFIG_HOME": "{BATON_HOME}"}
VERTEX_FILES = {
    "@baton/config.toml": '[routes.vertex]\nbase_url = "http://127.0.0.1:{PORT}"\n',
    "@baton/trust/route-trust.json": json.dumps({"version": 1, "approvals": [{
        "route": "vertex", "base_url": "http://127.0.0.1:{PORT}",
        "origin": "http://127.0.0.1:{PORT}", "keys": []}]}, indent=2) + "\n",
}
METADATA_SIDE = [{"match": {"method": "GET", "path_prefix": "/computeMetadata/v1/instance/service-accounts/default/token"},
                  "response": {"status": 200, "reason": "OK",
                               "headers": [["content-type", "application/json"], ["metadata-flavor", "Google"]],
                               "chunks": [{"text": "{\"access_token\":\"ya29.conformance-token\",\"expires_in\":3599,\"token_type\":\"Bearer\"}"}]}}]


def gemini_args(*extra, prompt, model="gemini-3.8-flash", db="none"):
    return ["--model", model, "--db", db, "--events", "{EVENTS}", "--json"] + list(extra) + [prompt]


def gc_chunk(parts=None, finish=None, usage=None, rid="resp-1", model="gemini-3.8-flash"):
    c = {}
    if parts is not None or finish is not None:
        cand = {"content": {"role": "model", "parts": parts or []}, "index": 0}
        if finish:
            cand["finishReason"] = finish
        c["candidates"] = [cand]
    if usage is not None:
        c["usageMetadata"] = usage
    c["modelVersion"] = model
    c["responseId"] = rid
    return {"text": "data: " + json.dumps(c, separators=(",", ":")) + "\r\n\r\n"}


def gemini_script(responses):
    return {"main": {"method": "POST", "path_contains": ":streamGenerateContent"},
            "side": METADATA_SIDE, "responses": responses}


@scenario("gemini_plain_text")
def _():
    return {
        "dialect": "generate_content",
        "description": "A thought part, two text parts, cumulative usageMetadata with "
                       "cachedContentTokenCount and thoughtsTokenCount, finishReason STOP.",
        "env": VERTEX_ENV,
        "args": gemini_args(prompt="Say hello."),
    }, gemini_script([sse_ok([
        gc_chunk([{"text": "Plan a short greeting.", "thought": True}]),
        gc_chunk([{"text": "Hello"}]),
        gc_chunk([{"text": " there."}], finish="STOP",
                 usage={"promptTokenCount": 1500, "candidatesTokenCount": 3,
                        "thoughtsTokenCount": 12, "cachedContentTokenCount": 1024,
                        "totalTokenCount": 1515}),
    ])]), dict(VERTEX_FILES)


@scenario("gemini_tool_call")
def _():
    return {
        "dialect": "generate_content",
        "description": "A signed functionCall part arrives whole; its functionResponse and the "
                       "thoughtSignature go back on the next request.",
        "env": VERTEX_ENV,
        "args": gemini_args("--tools", "ro", *DENY_NON_V1, prompt="What is in notes.txt?"),
    }, gemini_script([
        sse_ok([
            gc_chunk([{"functionCall": {"name": "read_file", "args": {"path": "notes.txt"}},
                       "thoughtSignature": "c2lnLWdj"}], finish="STOP",
                     usage={"promptTokenCount": 2400, "candidatesTokenCount": 18,
                            "totalTokenCount": 2418}),
        ]),
        sse_ok([
            gc_chunk([{"text": "alpha, beta, gamma."}], finish="STOP",
                     usage={"promptTokenCount": 2480, "candidatesTokenCount": 6,
                            "cachedContentTokenCount": 2048, "totalTokenCount": 2486}),
        ]),
    ]), {"notes.txt": FIXTURES["notes.txt"], **VERTEX_FILES}


@scenario("session_resume")
def _():
    db = "{HOME}/agent.db"
    return {
        "dialect": "openai_chat",
        "description": "Run 1 stores a session; run 2 resumes it with --session and the request "
                       "carries the stored history before the new prompt.",
        "runs": [
            {"args": openai_args(prompt="Remember the word kiwi.", db=db)},
            {"args": openai_args("--session", "{SESSION_ID}", prompt="Which word did I ask you to remember?", db=db)},
        ],
    }, openai_script([
        oa_text_reply(["Noted: kiwi."], oa_usage(140, 5)),
        oa_text_reply(["kiwi"], oa_usage(170, 2, cached=128)),
    ]), {}


def approval_scenario(decision, command):
    db = "{HOME}/agent.db"
    common = ["--tools", "rw", "--approvals", "park", "--no-verify", *DENY_NON_V1]
    return {
        "dialect": "openai_chat",
        "description": "--tools rw --approvals park: a run_command call the guard classes as "
                       "needing approval is staged; the run exits 3 with the parked action. A "
                       "second process decides it (%s) with --confirm-action and the turn "
                       "resumes from the store." % decision,
        "runs": [
            {"args": openai_args(*common, prompt="Run the command.", db=db)},
            {"args": ["--base-url", "http://127.0.0.1:{PORT}/v1", "--api-format", "openai",
                      "--model", MODEL, "--db", db, "--events", "{EVENTS}", "--json", *common,
                      "--session", "{SESSION_ID}", "--confirm-action", "{ACTION_ID}",
                      "--decision", decision]},
        ],
    }, openai_script([
        oa_tool_reply([("call_r", "run_command", {"command": command})], oa_usage(900, 30)),
        oa_text_reply(["Done." if decision == "approve" else "Understood, I did not run it."],
                      oa_usage(980, 6)),
    ]), {}


@scenario("approval_allow")
def _():
    return approval_scenario("approve", "python3 -c 'print(1)'")


@scenario("approval_deny")
def _():
    return approval_scenario("deny", "python3 -c 'print(1)'")


@scenario("approval_tier_auto")
def _():
    spec, script, fixtures = approval_scenario("approve", "mkdir out")
    spec["runs"] = spec["runs"][:1]
    spec["description"] = ("--tools rw: mkdir is a write the guard allows under rw, so the card is "
                           "staged and the headless host confirms it at once in the same run "
                           "(action_staged, done awaiting_confirmation, action_resolved, then the "
                           "resumed turn).")
    return spec, script, fixtures


# Compaction runs against a 100,000-token window with a 4,096-token reply cap: hard trigger
# 62,500, soft 52,500, tier-1 limit 75,000, summary cap 12,500 (spec/08-compaction.md).
COMPACT_FLAGS = ["--context-window", "100000", "--max-output-tokens", "4096", "--tools", "ro",
                 *DENY_NON_V1]


@scenario("compaction_tier2")
def _():
    return {
        "dialect": "openai_chat",
        "description": "The first reply reports 70,000 prompt tokens, past the 62,500 trigger: the "
                       "loop asks the model for a handoff summary (tool_choice none, max_tokens "
                       "12,500), replaces the history with the pinned task + handoff, emits "
                       "compaction{handoff:true}, and continues.",
        "args": openai_args(*COMPACT_FLAGS, prompt="Summarise notes.txt for me."),
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "notes.txt"})], oa_usage(70000, 20)),
        oa_text_reply(["## Handoff\nTask: summarise notes.txt. Done so far: read notes.txt "
                       "(alpha, beta, gamma). Next: answer the user."], oa_usage(70100, 40)),
        oa_text_reply(["notes.txt lists alpha, beta and gamma."], oa_usage(900, 10)),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("compaction_tier1")
def _():
    # Each result is longer than the tier-1 placeholder, which shorter results are not swapped for.
    calls = [("call_%d" % i, "read_file", {"path": "big.txt", "limit": 100 + i}) for i in range(1, 8)]
    return {
        "dialect": "openai_chat",
        "description": "With --max-iterations 2 a summary call cannot run, so a prompt of 80,000 "
                       "tokens (past the 75,000 tier-1 limit) blanks the oldest tool result and "
                       "keeps the newest 6: tool_results_cleared.",
        "args": openai_args(*COMPACT_FLAGS, "--max-iterations", "2",
                            prompt="Read big.txt seven times."),
    }, openai_script([
        oa_tool_reply(calls, oa_usage(80000, 120), split_args=False),
        oa_text_reply(["Done reading."], oa_usage(81000, 4)),
    ]), {"big.txt": "".join("line %02d of the big fixture file\n" % i for i in range(1, 41))}


@scenario("context_overflow_compaction")
def _():
    return {
        "dialect": "openai_chat",
        "description": "The provider refuses a request with a 400 naming its real window (65,536); "
                       "the loop records that window, writes a condensed handoff (max_tokens "
                       "8,192), compacts, and re-sends the turn.",
        "args": openai_args(*COMPACT_FLAGS, prompt="Summarise notes.txt for me."),
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "notes.txt"})], oa_usage(1000, 20)),
        error_response(400, "Bad Request", {"error": {"message": "This model's maximum context "
                       "length is 65536 tokens. However, your messages resulted in 70000 tokens.",
                       "type": "invalid_request_error"}}),
        oa_text_reply(["Task: summarise notes.txt. Read it: alpha, beta, gamma. Next: answer."],
                      oa_usage(1200, 30)),
        oa_text_reply(["notes.txt lists alpha, beta and gamma."], oa_usage(700, 10)),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("context_exceeded")
def _():
    models = {"status": 200, "reason": "OK", "headers": [["content-type", "application/json"]],
              "chunks": [{"text": json.dumps({"object": "list", "data": [
                  {"id": MODEL, "object": "model", "owned_by": "vllm", "max_model_len": 50000}]},
                  separators=(",", ":"))}]}
    return {
        "dialect": "openai_chat",
        "description": "The server's /v1/models reports max_model_len 50,000 (context_window event, "
                       "previous 100,000); a reply whose prompt filled the whole window ends the "
                       "turn with context_exceeded.",
        "args": openai_args(*COMPACT_FLAGS, prompt="Summarise notes.txt for me."),
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "notes.txt"})], oa_usage(49999, 20)),
        oa_text_reply(["unused"], oa_usage(100, 1)),
    ], side=[{"match": {"method": "GET", "path": "/v1/models"}, "response": models}]), \
        {"notes.txt": FIXTURES["notes.txt"]}


# ---------------------------------------------------------------------------
# FFI (C ABI, agent_ffi.h) scenarios, driven by ffi_driver.c. The handle registers only
# host-executed (client) tools; AI Conductor runs every tool this way.
# ---------------------------------------------------------------------------

GET_TIME = {"name": "get_time", "description": "Current local time in a time zone.",
            "input_schema": {"type": "object", "properties": {"zone": {"type": "string"}},
                             "required": ["zone"], "additionalProperties": False}}
RUN_BASH = {"name": "run_bash", "description": "Run a shell command on the user's Mac.",
            "input_schema": {"type": "object", "properties": {"command": {"type": "string"}},
                             "required": ["command"], "additionalProperties": False},
            "confirm": True, "primary_arg": "command"}


def ffi_config(client_tools=()):
    return {"backend": {"kind": "openai_chat", "base_url": "http://127.0.0.1:{PORT}/v1"},
            "default_model": MODEL, "client_tools": list(client_tools)}


def ffi_send(message, session=False):
    body = {"message": message}
    if session:
        body["session_id"] = "{SESSION_ID}"
    return "send " + json.dumps(body, separators=(",", ":"))


def ffi_confirm(decision):
    return "confirm " + json.dumps({"session_id": "{SESSION_ID}", "action_id": "{ACTION_ID}",
                                    "decision": decision}, separators=(",", ":"))


@scenario("ffi_client_tool")
def _():
    return {
        "dialect": "openai_chat", "driver": "ffi",
        "description": "A host-executed tool (no approval): client_tool, done awaiting_confirmation; "
                       "the host posts the result with agent_confirm and the turn resumes.",
        "runs": [{"ffi": {"config": ffi_config([GET_TIME]), "plan": [
            ffi_send("What time is it in Tokyo?"),
            ffi_confirm({"type": "confirm", "client_result": {"for_model": "09:30 JST",
                                                              "for_client": {"time": "09:30"}}}),
        ]}}],
    }, openai_script([
        oa_tool_reply([("call_t", "get_time", {"zone": "Asia/Tokyo"})], oa_usage(300, 12)),
        oa_text_reply(["It is 09:30 in Tokyo."], oa_usage(340, 8)),
    ]), {}


def ffi_approval(decision, reply):
    return {
        "dialect": "openai_chat", "driver": "ffi",
        "description": "A confirm-class host tool: action_staged, done awaiting_confirmation; the "
                       "operator's decision goes back through agent_confirm.",
        "runs": [{"ffi": {"config": ffi_config([RUN_BASH]), "plan": [
            ffi_send("List my home directory."),
            ffi_confirm(decision),
        ]}}],
    }, openai_script([
        oa_tool_reply([("call_b", "run_bash", {"command": "ls ~"})], oa_usage(300, 12)),
        oa_text_reply([reply], oa_usage(340, 8)),
    ]), {}


@scenario("ffi_approval_allow")
def _():
    return ffi_approval({"type": "confirm", "client_result": {"for_model": "exit 0\nDesktop\nDocuments\n"}},
                        "You have Desktop and Documents.")


@scenario("ffi_approval_deny")
def _():
    return ffi_approval({"type": "reject", "reason": "not now"}, "Understood, I will not run it.")


@scenario("ffi_steer_queued")
def _():
    return {
        "dialect": "openai_chat", "driver": "ffi",
        "description": "agent_steer before agent_send: the queued message enters history at the "
                       "turn's first drain point (steered event) and rides the first request.",
        "runs": [{"ffi": {"config": ffi_config(), "plan": [
            "steer Answer in French.",
            ffi_send("Say hello."),
        ]}}],
    }, openai_script([oa_text_reply(["Bonjour."], oa_usage(150, 3))]), {}


@scenario("ffi_steer_mid_turn")
def _():
    slow = oa_tool_reply([("call_t", "get_time", {"zone": "Europe/Paris"})], oa_usage(300, 12))
    for c in slow["chunks"]:
        c["after_ms"] = 150
    return {
        "dialect": "openai_chat", "driver": "ffi",
        "description": "agent_steer while the first model call is streaming: the message is folded "
                       "in after that call's tool round (here the client tool's result), before "
                       "the next model call.",
        "runs": [{"ffi": {"config": ffi_config([GET_TIME]), "plan": [
            "steer_on main#1 Also tell me the date.",
            ffi_send("What time is it in Paris?"),
            ffi_confirm({"type": "confirm", "client_result": {"for_model": "14:05 CET, 15 Dec"}}),
        ]}}],
    }, openai_script([
        slow,
        oa_text_reply(["It is 14:05 on 15 December in Paris."], oa_usage(380, 12)),
    ]), {}


@scenario("ffi_cancel")
def _():
    return {
        "dialect": "openai_chat", "driver": "ffi",
        "description": "agent_cancel while the reply is streaming (the provider holds the stream "
                       "open after one text delta): error Cancelled., done error, rc 4.",
        "runs": [{"ffi": {"config": ffi_config(), "plan": [
            "cancel_on hold_",
            ffi_send("Write a long story."),
        ]}}],
    }, openai_script([sse_ok([
        oa_chunk({"role": "assistant", "content": "Once upon"}),
        {"after_ms": 100, "hold": True},
    ])]), {}


# ---------------------------------------------------------------------------
# ADK envelope and spans: rust-agent emits neither; the SDK's launcher does. These run
# agent-launcher (built from 3ff2cfd4) with one profile on the `splash` provider, whose
# address is fixed at http://127.0.0.1:8000/v1, so the fake provider listens there.
# ---------------------------------------------------------------------------

def launcher_profile(builtin=(), tier="ro"):
    tools = "[tools]\nbuiltin = [%s]\n" % ", ".join('"%s"' % b for b in builtin) if builtin else ""
    return ('name = "conf"\ndescription = "conformance"\n\n[model]\nprovider = "splash"\n'
            'model = "%s"\n\n%s\n[guardrails]\ntier = "%s"\nworkdir = "{WORKDIR}"\n'
            % (MODEL, tools, tier))


def launcher_run(prompt, builtin=(), tier="ro"):
    return {"launcher": {"app": "conf", "profile_toml": launcher_profile(builtin, tier), "requests": [
        {"method": "POST", "path": "/api/apps/conf/users/u1/sessions", "body": {},
         "capture": {"SESSION_ID": "id"}},
        {"method": "POST", "path": "/api/run_sse",
         "body": {"appName": "conf", "userId": "u1", "sessionId": "{SESSION_ID}",
                  "newMessage": {"role": "user", "parts": [{"text": prompt}]}, "streaming": True},
         "save": "adk-run.sse"},
        {"method": "GET", "path": "/api/debug/trace/session/{SESSION_ID}", "save": "adk-trace.json"},
        {"method": "GET", "path": "/api/apps/conf/users/u1/sessions/{SESSION_ID}",
         "save": "adk-session.json"},
    ]}}


@scenario("adk_plain_text")
def _():
    return {
        "dialect": "openai_chat", "driver": "launcher", "provider_port": 8000,
        "description": "ADK projection of a text-only turn: partial text events, the final event "
                       "with usageMetadata and customMetadata.call, the invoke_agent and "
                       "generate_content spans, the stored-session projection.",
        "runs": [launcher_run("Say hello.")],
    }, openai_script([oa_text_reply(["Hel", "lo"], oa_usage(12, 2))]), {}


@scenario("adk_tool_call")
def _():
    return {
        "dialect": "openai_chat", "driver": "launcher", "provider_port": 8000,
        "description": "ADK projection of two model calls around one read_file call, with cache "
                       "read and reasoning on a priced model: functionCall/functionResponse "
                       "events and an execute_tool span.",
        "runs": [launcher_run("What is in notes.txt?", builtin=["read_file"])],
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "notes.txt"})],
                      oa_usage(900, 20, cached=512, reasoning=8)),
        oa_text_reply(["It lists alpha, beta and gamma."], oa_usage(960, 10, cached=896)),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("adk_error")
def _():
    return {
        "dialect": "openai_chat", "driver": "launcher", "provider_port": 8000,
        "description": "ADK projection of a provider refusal (HTTP 400): an error event and the "
                       "turn's end; no generate_content span.",
        "runs": [launcher_run("Say hello.")],
    }, openai_script([error_response(400, "Bad Request",
                                     {"error": {"message": "model not found: conf-model",
                                                "type": "invalid_request_error"}})]), {}


@scenario("tier_change_mid_turn")
def _():
    db = "{HOME}/agent.db"
    rest = ["--approvals", "park", "--no-verify", *DENY_NON_V1]
    return {
        "dialect": "openai_chat",
        "description": "The tier changes inside one turn: run 1 (--tools rw) parks a call that "
                       "needs approval; run 2 resumes the same turn under --tools yolo, approves "
                       "it, and the model's next risky call runs inline with no card.",
        "runs": [
            {"args": openai_args("--tools", "rw", *rest, prompt="Run both scripts.", db=db)},
            {"args": ["--base-url", "http://127.0.0.1:{PORT}/v1", "--api-format", "openai",
                      "--model", MODEL, "--db", db, "--events", "{EVENTS}", "--json",
                      "--tools", "yolo", *rest, "--session", "{SESSION_ID}",
                      "--confirm-action", "{ACTION_ID}", "--decision", "approve"]},
        ],
    }, openai_script([
        oa_tool_reply([("call_a", "run_command", {"command": "python3 -c 'print(1)'"})], oa_usage(900, 30)),
        oa_tool_reply([("call_b", "run_command", {"command": "python3 -c 'print(2)'"})], oa_usage(980, 30)),
        oa_text_reply(["Both ran: 1 and 2."], oa_usage(1060, 8)),
    ]), {}


@scenario("builtins_tour")
def _():
    steps = [
        ("write_file", {"path": "docs/a.md", "content": "# A\nalpha line\nbeta line\n"}),
        ("edit_file", {"path": "docs/a.md", "old_string": "beta line", "new_string": "BETA line"}),
        ("edit_file", {"path": "docs/a.md", "old_string": "delta", "new_string": "x"}),
        ("glob", {"pattern": "**/*.md"}),
        ("grep", {"pattern": "line"}),
        ("list_dir", {}),
        ("read_file", {"path": "docs/a.md", "offset": 2, "limit": 1}),
        ("read_file", {"path": "/etc/hosts"}),
        ("run_command", {"command": "echo hello | tr a-z A-Z"}),
        ("run_command", {"command": "cat missing.txt"}),
        ("run_command", {"command": "sleep 1"}),
        ("run_command", {"command": "cat docs/a.md"}),
    ]
    responses = [oa_tool_reply([("call_%02d" % i, name, a)], oa_usage(900 + 50 * i, 20))
                 for i, (name, a) in enumerate(steps, 1)]
    responses.append(oa_text_reply(["All steps done."], oa_usage(1600, 5)))
    return {
        "dialect": "openai_chat",
        "description": "One builtin call per model call under --tools yolo: write, edit (hit and "
                       "miss), glob, grep, list_dir, a read window, a read outside the workdir, "
                       "run_command with a pipe, a failing command, a program off the allowlist, "
                       "and a plain read. Each result is what the next request carries. Every "
                       "run_command here has an argv/pipeline equivalent (conformance README).",
        "args": openai_args("--tools", "yolo", "--no-verify", *DENY_NON_V1, prompt="Exercise the tools."),
    }, openai_script(responses), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("max_iterations")
def _():
    return {
        "dialect": "openai_chat",
        "description": "--max-iterations 2: the second request carries tool_choice none; the "
                       "model still calls a tool, which runs, and the turn ends max_iterations.",
        "args": openai_args("--tools", "ro", "--max-iterations", "2", *DENY_NON_V1,
                            prompt="Keep reading notes.txt."),
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "notes.txt"})], oa_usage(900, 20)),
        oa_tool_reply([("call_2", "read_file", {"path": "notes.txt", "offset": 2})], oa_usage(960, 20)),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("budget")
def _():
    return {
        "dialect": "openai_chat",
        "description": "--max-cost 0.0001 on a priced model: the first call's estimated cost "
                       "passes the ceiling, so the next iteration stops before calling the model: "
                       "error + done budget.",
        "args": openai_args("--tools", "ro", "--max-cost", "0.0001", *DENY_NON_V1,
                            prompt="Read notes.txt.", model="deepseek-chat"),
    }, openai_script([
        oa_tool_reply([("call_1", "read_file", {"path": "notes.txt"})], oa_usage(900, 20)),
        oa_text_reply(["unused"], oa_usage(100, 1)),
    ]), {"notes.txt": FIXTURES["notes.txt"]}


@scenario("estimate")
def _():
    return {
        "dialect": "openai_chat",
        "description": "A 40,000-character prompt on a priced model crosses the $0.10 pre-flight "
                       "threshold: an estimate event follows session.",
        "args": openai_args(prompt="x" * 40000, model="gpt-6-astra"),
    }, openai_script([oa_text_reply(["ok"], oa_usage(10600, 1))]), {}

def write(name):
    spec, script, fixtures = SCENARIOS[name]()
    d = os.path.join(ROOT, name)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "scenario.json"), "w") as f:
        json.dump(spec, f, indent=2, ensure_ascii=False)
        f.write("\n")
    with open(os.path.join(d, "script.json"), "w") as f:
        json.dump(script, f, indent=2, ensure_ascii=False)
        f.write("\n")
    for rel, body in fixtures.items():
        if rel.startswith("@baton/"):
            p = os.path.join(d, "baton-home", rel[len("@baton/"):])
        else:
            p = os.path.join(d, "fixtures", rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            f.write(body)
    return d


if __name__ == "__main__":
    names = sys.argv[1:] or list(SCENARIOS)
    for n in names:
        print(write(n))

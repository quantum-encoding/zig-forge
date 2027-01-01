#!/usr/bin/env python3
"""Drive zig-agent over loopback on the messages, responses and interactions wires.

  wires_e2e.py ZIG_AGENT

Each wire gets a tool round trip: the model thinks, reads a file, and answers. The
server refuses a request that breaks the provider's documented rules, so a wrong body
fails the run the way the provider would fail it. A second pass has the server refuse
the replayed reasoning once, a third cuts the stream before its terminal event, and a
fourth refuses the key, which must be said on stderr.
The wire is named by the URL alone.
"""
import json, os, subprocess, sys, tempfile, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SIG = "c2lnbmF0dXJl"
ANSWER = "It lists alpha, beta and gamma."


def need(ok, why):
    if not ok:
        raise ValueError(why)


def sse(events, named):
    return "".join(("event: %s\n" % e.get("type", e.get("event_type")) if named else "") +
                   "data: %s\n\n" % json.dumps(e) for e in events)


class Messages:
    path, ending = "/v1/messages", "/v1/messages"
    refusal = "messages.1.content.0: Invalid `signature` in `thinking` block"
    terminal = "message_stop"

    @staticmethod
    def check(h, b):
        need(h.get("anthropic-version") == "2026-10-21", "anthropic-version")
        need(h.get("x-api-key") == "k" and not h.get("authorization"), "key header")
        need(b["stream"] is True and b["max_tokens"] > 0, "stream or max_tokens")
        need(not {"temperature", "top_p", "top_k"} & set(b), "sampling parameter")
        roles = [m["role"] for m in b["messages"]]
        need(roles == ["user", "assistant"] * (len(roles) // 2) + ["user"], "roles %s" % roles)
        need(all("input_schema" in t for t in b["tools"]), "tool shape")
        if len(roles) == 1:
            return 1, False
        prev, last = b["messages"][1]["content"], b["messages"][2]["content"]
        use = [x for x in prev if x["type"] == "tool_use"][0]
        need(last[0]["type"] == "tool_result" and last[0]["tool_use_id"] == use["id"], "tool_result")
        need("gamma" in json.dumps(last[0]["content"]), "result text")
        return 2, any(x["type"] == "thinking" and x["signature"] == SIG for x in prev)

    @staticmethod
    def reply(step):
        start = {"type": "message_start", "message": {"usage": {"input_tokens": 100, "output_tokens": 1}}}
        if step == 2:
            blocks = [({"type": "text", "text": ""}, [{"type": "text_delta", "text": ANSWER}])]
        else:
            blocks = [({"type": "thinking", "thinking": "", "signature": ""},
                       [{"type": "thinking_delta", "thinking": "I should read it."}, {"type": "signature_delta", "signature": SIG}]),
                      ({"type": "tool_use", "id": "toolu_1", "name": "read_file", "input": {}},
                       [{"type": "input_json_delta", "partial_json": p} for p in ("", '{"path": "no', 'tes.txt"}')])]
        ev = [start]
        for i, (b, ds) in enumerate(blocks):
            ev += [{"type": "content_block_start", "index": i, "content_block": b}]
            ev += [{"type": "content_block_delta", "index": i, "delta": d} for d in ds]
            ev += [{"type": "content_block_stop", "index": i}]
        ev += [{"type": "message_delta", "delta": {"stop_reason": "tool_use" if step == 1 else "end_turn"}, "usage": {"output_tokens": 20}},
               {"type": "message_stop"}]
        return sse(ev, True)


class Responses:
    path, ending = "/v1/responses", "/v1/responses"
    refusal = "The encrypted content could not be verified. (invalid_encrypted_content)"
    terminal = "response.completed"
    item = {"id": "rs_1", "type": "reasoning", "summary": [], "encrypted_content": SIG}

    @classmethod
    def check(cls, h, b):
        need(h.get("authorization") == "Bearer k", "key header")
        need(b["stream"] is True and b["store"] is False, "stream or store")
        need("reasoning.encrypted_content" in b["include"], "include")
        need(all(t["type"] == "function" and "name" in t for t in b["tools"]), "tool shape")
        kinds = [i.get("type", i.get("role")) for i in b["input"]]
        if "function_call" not in kinds:
            return 1, False
        at = kinds.index("function_call")
        call, out = b["input"][at], b["input"][at + 1]
        need(json.loads(call["arguments"]) == {"path": "notes.txt"}, "arguments")
        need(out["type"] == "function_call_output" and out["call_id"] == call["call_id"] and "gamma" in out["output"], "output")
        return 2, b["input"][at - 1] == cls.item

    @classmethod
    def reply(cls, step):
        if step == 2:
            ev = [{"type": "response.output_text.delta", "output_index": 0, "delta": ANSWER},
                  {"type": "response.output_item.done", "output_index": 0, "item": {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": ANSWER}]}}]
        else:
            call = {"type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "read_file", "arguments": ""}
            args = '{"path":"notes.txt"}'
            ev = [{"type": "response.reasoning_summary_text.delta", "output_index": 0, "delta": "I should read it."},
                  {"type": "response.output_item.done", "output_index": 0, "item": cls.item},
                  {"type": "response.output_item.added", "output_index": 1, "item": call},
                  {"type": "response.function_call_arguments.delta", "output_index": 1, "delta": args[:9]},
                  {"type": "response.function_call_arguments.delta", "output_index": 1, "delta": args[9:]},
                  {"type": "response.output_item.done", "output_index": 1, "item": dict(call, arguments=args)}]
        return sse(ev + [{"type": "response.completed", "response": {"status": "completed", "usage": {"input_tokens": 100, "output_tokens": 20}}}], True)


class Interactions:
    path, ending = "/v1beta/interactions", "/v1beta/interactions"
    refusal = "Thought signature is not valid."
    terminal = "interaction.completed"

    @staticmethod
    def check(h, b):
        need(h.get("x-goog-api-key") == "k" and not h.get("authorization"), "key header")
        need(b["stream"] is True and b["store"] is False, "stream or store")
        need(all(t["type"] == "function" and "name" in t for t in b["tools"]), "tool shape")
        kinds = [i["type"] for i in b["input"]]
        if "function_call" not in kinds:
            return 1, False
        at = kinds.index("function_call")
        call, res = b["input"][at], b["input"][at + 1]
        need(call["arguments"] == {"path": "notes.txt"}, "arguments")
        need(res["type"] == "function_result" and res["call_id"] == call["id"] and res["name"] == "read_file", "result")
        return 2, b["input"][at - 1].get("signature") == SIG

    @staticmethod
    def reply(step):
        if step == 2:
            steps = [({"type": "model_output"}, [{"type": "text", "text": ANSWER}])]
        else:
            steps = [({"type": "thought"}, [{"type": "thought_summary", "content": {"type": "text", "text": "I should read it."}},
                                            {"type": "thought_signature", "signature": SIG}]),
                     ({"type": "function_call", "id": "c1", "name": "read_file", "arguments": {}},
                      [{"type": "arguments_delta", "arguments": p} for p in ('{"path":', '"notes.txt"}')])]
        ev = []
        for i, (s, ds) in enumerate(steps):
            ev += [{"event_type": "step.start", "index": i, "step": s}]
            ev += [{"event_type": "step.delta", "index": i, "delta": d} for d in ds]
            ev += [{"event_type": "step.stop", "index": i}]
        return sse(ev + [{"event_type": "interaction.completed", "interaction": {"status": "completed" if step == 2 else "requires_action",
                   "usage": {"total_input_tokens": 100, "total_output_tokens": 15, "total_thought_tokens": 5}}}], True)


def serve(wire, mode):
    """A loopback provider: (server, requests seen, rule breaks)."""
    seen, faults = [], []

    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["content-length"])))
            try:
                need(self.path == wire.path, "path %s" % self.path)
                step, signed = wire.check(self.headers, body)
            except (ValueError, KeyError, IndexError, TypeError) as e:
                faults.append("%s: %s" % (type(e).__name__, e))
                return self.send(400, "application/json", json.dumps({"error": {"message": str(e)}}))
            seen.append((step, signed))
            if mode == "denied":
                return self.send(401, "application/json", json.dumps({"error": {"message": "no such key"}}))
            if mode == "refuse" and signed:
                return self.send(400, "application/json", json.dumps({"error": {"type": "invalid_request_error", "message": wire.refusal}}))
            out = wire.reply(step)
            if mode == "cut" and len(seen) == 1:
                out = out[:out.rindex("event: " + wire.terminal)]
            self.send(200, "text/event-stream", out)

        def send(self, status, kind, text):
            data = text.encode()
            self.send_response(status)
            self.send_header("content-type", kind)
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, seen, faults


def run(agent, wire, mode):
    srv, seen, faults = serve(wire, mode)
    with tempfile.TemporaryDirectory() as d:
        open(os.path.join(d, "notes.txt"), "w").write("alpha\nbeta\ngamma\n")
        p = subprocess.run([agent, "--base-url", "http://127.0.0.1:%d%s" % (srv.server_port, wire.ending), "--api-key-env", "K",
                            "--model", "gpt-6.3-astra", "--db", "none"] + (["--json"] if mode != "denied" else []) + ["--tools", "ro", "--cwd", d, "What is in notes.txt?"],
                           env={"K": "k", "HOME": d, "PATH": "/usr/bin:/bin", "TMPDIR": d}, capture_output=True, text=True, timeout=60)
    srv.shutdown()
    want = {"plain": [(1, False), (2, True)],
            "refuse": [(1, False), (2, True), (2, False)],
            "cut": [(1, False), (1, False), (2, True)],
            "denied": [(1, False)]}[mode]
    told = p.returncode == 1 and "no such key" in p.stderr if mode == "denied" else p.returncode == 0 and ANSWER in p.stdout
    ok = told and seen == want and not faults
    print("%s %s %s" % ("PASS" if ok else "FAIL", wire.__name__.lower(), mode))
    if not ok:
        print("  requests %s, want %s\n  faults %s\n  exit %d\n  %s\n  %s" % (seen, want, faults, p.returncode, p.stdout[:600], p.stderr[:600]))
    return ok


if __name__ == "__main__":
    results = [run(sys.argv[1], w, m) for w in (Messages, Responses, Interactions) for m in ("plain", "refuse", "cut", "denied")]
    print("%d/%d" % (sum(results), len(results)))
    sys.exit(0 if all(results) else 1)

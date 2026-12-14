#!/usr/bin/env python3
"""Scripted fake model provider for the zig_agent conformance goldens.

Replays canned HTTP responses in order and records every request it receives.
It is a harness, not the product: the layout it writes is documented in
../README.md, and a replayer in any language can serve the same files.

A script is a JSON object:

  {
    "responses": [ RESPONSE, ... ],   # served in order to requests matching "main"
    "main": {"method": "POST", "path_prefix": "/v1/chat/completions"},
    "side": [ {"match": MATCH, "response": RESPONSE}, ... ]   # answered any time, repeatable
  }

RESPONSE:
  {"status": 200, "reason": "OK",
   "headers": [["content-type", "text/event-stream"]],
   "chunks": [ {"after_ms": 0, "text": "data: {...}\\n\\n"} | {"after_ms": 0, "sse": {...}} |
               {"after_ms": 0, "sse_raw": "[DONE]"} | {"after_ms": 0, "hold": true} ],
   "close_after": false}

"sse" is serialised compactly as one `data:` frame; "hold" keeps the connection open
until the client goes away (used by cancel). Each chunk is one write and one HTTP/1.1
chunk (Transfer-Encoding: chunked), flushed before the next.

Every exchange is written to OUT/exchanges/NNN.request.json and NNN.response.json the
moment it happens, with secrets masked. The server also writes OUT/server.log.
"""

import argparse
import json
import os
import re
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SECRET_HEADERS = {"authorization", "x-api-key", "x-goog-api-key", "api-key"}
VOLATILE_HEADERS = {"idempotency-key"}


def mask_header(name, value):
    low = name.lower()
    if low in SECRET_HEADERS:
        if value.lower().startswith("bearer "):
            return "Bearer <KEY>"
        return "<KEY>"
    if low in VOLATILE_HEADERS:
        return "<UUID>"
    return value


def matches(match, method, path):
    if "method" in match and match["method"] != method:
        return False
    if "path" in match and match["path"] != path.split("?", 1)[0]:
        return False
    if "path_prefix" in match and not path.startswith(match["path_prefix"]):
        return False
    if "path_contains" in match and match["path_contains"] not in path:
        return False
    return True


def chunk_text(chunk):
    if "text" in chunk:
        return chunk["text"]
    if "sse" in chunk:
        return "data: " + json.dumps(chunk["sse"], separators=(",", ":"), ensure_ascii=False) + "\n\n"
    if "sse_raw" in chunk:
        return "data: " + chunk["sse_raw"] + "\n\n"
    return None


class State:
    def __init__(self, script, out):
        self.script = script
        self.out = out
        self.lock = threading.Lock()
        self.seq = 0
        self.main_index = 0
        self.unexpected = 0
        os.makedirs(os.path.join(out, "exchanges"), exist_ok=True)
        self.log = open(os.path.join(out, "server.log"), "a", buffering=1)
        self.trigger_path = os.path.join(out, "triggers.log")

    def next_seq(self):
        with self.lock:
            self.seq += 1
            return self.seq

    def pick(self, method, path):
        with self.lock:
            for rule in self.script.get("side", []):
                if matches(rule["match"], method, path):
                    return "side", rule["response"]
            main = self.script.get("main", {})
            if matches(main, method, path):
                responses = self.script.get("responses", [])
                if self.main_index < len(responses):
                    r = responses[self.main_index]
                    self.main_index += 1
                    return "main#%d" % self.main_index, r
                self.unexpected += 1
                return "exhausted", {
                    "status": 500,
                    "reason": "Internal Server Error",
                    "headers": [["content-type", "text/plain"]],
                    "chunks": [{"after_ms": 0, "text": "fake provider: script exhausted"}],
                }
            self.unexpected += 1
            return "unmatched", {
                "status": 404,
                "reason": "Not Found",
                "headers": [["content-type", "text/plain"]],
                "chunks": [{"after_ms": 0, "text": "fake provider: no rule for this request"}],
            }

    def trigger(self, name):
        # A line the scenario runner watches to time a signal or a steer.
        with open(self.trigger_path, "a") as f:
            f.write(name + "\n")


def make_handler(state):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version = "fake-provider/1"
        sys_version = ""

        def log_message(self, fmt, *args):
            state.log.write("%s %s\n" % (time.strftime("%H:%M:%S"), fmt % args))

        def handle_any(self):
            seq = state.next_seq()
            length = int(self.headers.get("content-length") or 0)
            raw = self.rfile.read(length) if length else b""
            body_text = raw.decode("utf-8", errors="replace")
            try:
                body_json = json.loads(body_text) if body_text else None
            except ValueError:
                body_json = None
            req = {
                "seq": seq,
                "method": self.command,
                "path": self.path,
                "http_version": self.request_version,
                "headers": [[k.lower(), mask_header(k, v)] for k, v in self.headers.items()],
            }
            if body_json is not None:
                req["body_json"] = body_json
            elif body_text:
                req["body_text"] = body_text
            kind, resp = state.pick(self.command, self.path)
            req["served_by"] = kind
            if raw:
                with open(os.path.join(state.out, "exchanges", "%03d.request.body" % seq), "wb") as f:
                    f.write(raw)
            with open(os.path.join(state.out, "exchanges", "%03d.request.json" % seq), "w") as f:
                json.dump(req, f, indent=2, ensure_ascii=False)
                f.write("\n")
            state.trigger("request %d %s %s" % (seq, kind, self.path))
            self.serve(seq, resp)

        def serve(self, seq, resp):
            status = resp.get("status", 200)
            reason = resp.get("reason", "OK")
            headers = [list(h) for h in resp.get("headers", [])]
            sent = {"seq": seq, "status": status, "reason": reason, "headers": headers, "chunks": []}
            path = os.path.join(state.out, "exchanges", "%03d.response.json" % seq)

            def flush_record():
                with open(path, "w") as f:
                    json.dump(sent, f, indent=2, ensure_ascii=False)
                    f.write("\n")

            self.send_response_only(status, reason)
            for k, v in headers:
                self.send_header(k, v)
            self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            flush_record()
            try:
                for i, chunk in enumerate(resp.get("chunks", [])):
                    delay = chunk.get("after_ms", 0)
                    if delay:
                        time.sleep(delay / 1000.0)
                    if chunk.get("hold"):
                        sent["chunks"].append({"after_ms": delay, "hold": True})
                        flush_record()
                        state.trigger("hold %d %d" % (seq, i))
                        self.hold_until_closed()
                        return
                    text = chunk_text(chunk)
                    data = text.encode("utf-8")
                    self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
                    self.wfile.flush()
                    sent["chunks"].append({"after_ms": delay, "text": text})
                    flush_record()
                    state.trigger("chunk %d %d" % (seq, i))
                if resp.get("abort_after_chunks"):
                    # Cut the connection without the terminating chunk.
                    sent["aborted"] = True
                    flush_record()
                    self.connection.shutdown(socket.SHUT_RDWR)
                    self.close_connection = True
                    return
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                # A client that stops reading early is timing, not content: logged, not recorded.
                state.log.write("client closed during response %d\n" % seq)
                state.trigger("closed %d" % seq)
                self.close_connection = True
                return
            if resp.get("close_after"):
                self.close_connection = True

        def hold_until_closed(self):
            # Wait until the peer closes; poll so a cancelled client is noticed.
            self.connection.settimeout(0.2)
            deadline = time.time() + 120
            while time.time() < deadline:
                try:
                    data = self.connection.recv(1)
                    if not data:
                        break
                except socket.timeout:
                    continue
                except OSError:
                    break
            state.trigger("closed %d" % self.seq_hint if hasattr(self, "seq_hint") else "closed")
            self.close_connection = True

        do_GET = handle_any
        do_POST = handle_any
        do_PUT = handle_any
        do_DELETE = handle_any

    return Handler


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--script", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--port-file", required=True)
    ap.add_argument("--port", type=int, default=0, help="fixed port (0: any free port)")
    args = ap.parse_args()
    with open(args.script) as f:
        script = json.load(f)
    state = State(script, args.out)
    class Server(ThreadingHTTPServer):
        def handle_error(self, request, client_address):
            # A client closing a kept-alive connection is normal; note it, do not print it.
            state.log.write("connection error from %s: %s\n" % (client_address, sys.exc_info()[1]))

    server = Server(("127.0.0.1", args.port), make_handler(state))
    server.daemon_threads = True
    with open(args.port_file + ".tmp", "w") as f:
        f.write(str(server.server_address[1]))
    os.replace(args.port_file + ".tmp", args.port_file)
    try:
        server.serve_forever(poll_interval=0.1)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()

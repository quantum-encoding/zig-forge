#!/usr/bin/env python3
"""Every command of the real program against made-up services whose replies are wrong.

    unshare -nm python3 replies.py ZIG_AI USER [PART OF A COMMAND'S NAME]     (as root)

Network, certificates and place are those of session.py. Each command first gets a good reply, which it
must take. Then each value in that reply is replaced, one at a time, by one of another kind or size, by
text with control characters, or by an address elsewhere, where no key belongs. Then the reply is cut,
slow or huge. A command may fail, with a message; it may not crash, wait, show control characters, send
its key elsewhere or write outside of its directory.
"""
import base64, copy, itertools, json, os, re, resource, shlex, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

import session as s

PNG = base64.b64encode(b"\x89PNG\r\n\x1a\n" + b"x" * 40).decode()
TEXT = "some text"
GEMINI = {"candidates": [{"content": {"role": "model", "parts": [{"text": TEXT}]}, "finishReason": "STOP",
                          "groundingMetadata": {"groundingChunks": [{"web": {"title": "a title", "uri": "https://a.example/"}}]}}],
          "usageMetadata": {"promptTokenCount": 1, "candidatesTokenCount": 2, "totalTokenCount": 3}}
GEMINI_IMAGE = {"candidates": [{"content": {"parts": [{"inlineData": {"mimeType": "image/png", "data": PNG}}]}}]}
RESPONSES = {"id": "resp_1", "status": "completed", "model": "made-up",
             "output": [{"type": "message", "content": [
                 {"type": "output_text", "text": TEXT, "annotations": [{"type": "url_citation", "url": "https://a.example/", "title": "t"}]}]}],
             "usage": {"input_tokens": 1, "output_tokens": 2}}
CHAT = {"id": "c", "choices": [{"message": {"role": "assistant", "content": TEXT}, "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 1, "completion_tokens": 2, "total_tokens": 3}}
CLAUDE = {"id": "m", "role": "assistant", "content": [{"type": "text", "text": TEXT}], "stop_reason": "end_turn",
          "usage": {"input_tokens": 1, "output_tokens": 2}}
IMAGES = {"data": [{"b64_json": PNG, "revised_prompt": "another prompt"}]}
JSON_TEXT = '{"a":"b"}'
FILES = {"data": [{"id": "file-1", "filename": "a.txt", "bytes": 5}]}
GFILE = {"name": "files/abc", "uri": "https://a.example/f", "state": "ACTIVE", "mimeType": "text/plain", "sizeBytes": "5"}
CLAUDE_BATCH = {"id": "msgbatch_1", "processing_status": "ended", "created_at": "2026-01-01T00:00:00Z",
                "expires_at": "2026-01-02T00:00:00Z", "ended_at": "2026-01-01T01:00:00Z",
                "request_counts": {"processing": 0, "succeeded": 1, "errored": 0, "canceled": 0, "expired": 0},
                "results_url": "https://api.anthropic.com/v1/messages/batches/msgbatch_1/results"}
OPENAI_BATCH = {"id": "batch_1", "status": "completed", "request_counts": {"total": 1, "completed": 1, "failed": 0},
                "created_at": 1767225600, "expires_at": 1767312000, "completed_at": 1767229200, "output_file_id": "file-2",
                "endpoint": "/v1/responses"}
XAI_BATCH = {"batch_id": "batch_1", "name": "n", "create_time": "2026-01-01T00:00:00Z", "expire_time": "2026-01-02T00:00:00Z",
             "state": {"num_requests": 1, "num_pending": 0, "num_success": 1, "num_error": 0, "num_cancelled": 0}}
GEMINI_BATCH = {"name": "batches/1", "metadata": {"state": "JOB_STATE_SUCCEEDED", "totalRequestCount": 1}, "done": True,
                "createTime": "2026-01-01T00:00:00Z", "updateTime": "2026-01-01T01:00:00Z", "expireTime": "2026-01-02T00:00:00Z",
                "response": {"inlinedResponses": [{"response": GEMINI, "metadata": {"key": "a"}}]}}


class Lines(list):
    """JSON, one value a line."""


# name: arguments, what a request's path contains -> the reply, what is typed, what the last request has
C = {}
for p, reply in (("claude", CLAUDE), ("gemini", GEMINI), ("gpt", RESPONSES), ("grok", RESPONSES)):
    C["text " + p] = [[p, "hello"], [("", reply)]]
    C["text saved " + p] = [[p, "hello", "--save", "code"], [("", reply)]]
    # A conversation: the last request has the answers before it.
    C["interactive " + p] = [["--interactive", p], [("", reply)], b"one\ntwo\n/clear\nthree\n" + b"four " * 400 + b"\n/quit\n", TEXT]
for p in ("gpt-image", "gpt-image-15", "grok-image"):
    C["image " + p] = [[p, "a duck"], [("", IMAGES)]]
for p in ("gemini-image", "gemini-image-pro"):
    C["image " + p] = [[p, "a duck"], [("", GEMINI_IMAGE)]]
C["video veo"] = [["veo", "a duck"], [("predictLongRunning", {"name": "models/m/operations/o"}), ("operations/o", {
    "done": True, "response": {"generateVideoResponse": {"generatedSamples": [{"video": {
        "uri": "https://generativelanguage.googleapis.com/v1beta/files/v:download"}}]}}}), ("", b"video")]]
C["video grok"] = [["grok-video", "a duck"], [("generations", {"request_id": "r1"}), ("videos/r1", {
    "video": {"url": "https://api.grok.com/v1/files/v"}}), ("", b"video")]]
C["video failed grok"] = [["grok-video", "a duck"], [("generations", {"request_id": "r1"}), ("", {
    "status": "failed", "error": {"message": "no"}})]]
C["edit gpt"] = [["edit", "in.png", "a duck"], [("", IMAGES)]]
C["edit grok"] = [["edit", "in.png", "a duck", "--provider", "grok"], [("", {"data": [{"url": "https://api.grok.com/v1/files/i"}]})]]
C["speech openai"] = [["tts-openai", "hello", "-o", "o.mp3"], [("", b"sound")]]
C["speech google"] = [["tts-google", "hello", "-o", "o.wav"], [("", {"candidates": [{"content": {"parts": [
    {"inlineData": {"mimeType": "audio/L16", "data": PNG}}]}}]})]]
C["transcript"] = [["stt-openai", "in.wav"], [("", {"text": TEXT, "language": "en", "duration": 1.5})]]
C["research"] = [["research", "why"], [("", GEMINI)]]
C["research json"] = [["research", "why", "--json"], [("", GEMINI)]]
C["search web"] = [["search", "why"], [("", RESPONSES)]]
for p, reply in (("claude", CLAUDE), ("gemini", GEMINI), ("openai", RESPONSES), ("grok", CHAT)):
    r = json.loads(json.dumps(reply).replace(json.dumps(TEXT), json.dumps(JSON_TEXT)))
    C["structured " + p] = [["structured", "x", "-s", "one", "-p", p], [("", r)]]
C["embed"] = [["embed", "x"], [("", {"embedding": {"values": [0.5, 1, 2.5]}, "embeddings": [{"values": [0.5, 1, 2.5]}]})]]
C["images, one missing"] = [["claude", "x", "--image", "in.png", "--image", "missing.png"], [("", CLAUDE)]]
C["embed json"] = [["embed", "x", "--json"], C["embed"][1]]
C["file list"] = [["file", "list"], [("", FILES)]]
C["file upload"] = [["file", "upload", "in.wav"], [("", FILES["data"][0])]]
C["file attached"] = [["grok", "x", "--file", "in.wav"], [("files", FILES["data"][0]), ("", RESPONSES)]]
C["gemini-file list"] = [["gemini-file", "list"], [("", {"files": [GFILE]})]]
C["gemini-file status"] = [["gemini-file", "status", "files/abc"], [("", GFILE)]]
C["gemini-file wait"] = [["gemini-file", "wait", "files/abc"], [("", GFILE)]]
for p, info in (("anthropic", CLAUDE_BATCH), ("openai", OPENAI_BATCH), ("xai", XAI_BATCH), ("gemini", GEMINI_BATCH)):
    k = {"anthropic": "data", "openai": "data", "xai": "batches", "gemini": "batches"}[p]
    C["batch status " + p] = [["batch-api", "status", "x1", "-p", p], [("", info)]]
    C["batch list " + p] = [["batch-api", "list", "-p", p], [("", {k: [info, info]})]]
    C["batch create " + p] = [["batch-api", "create", "in.csv", "-p", p], [("files", {"id": "file-1"}), ("", info)]]
ITEM = {"custom_id": "a", "result": {"type": "succeeded", "message": CLAUDE},
        "response": {"status_code": 200, "body": RESPONSES}, "error": None}
C["batch results anthropic"] = [["batch-api", "results", "x1", "-p", "anthropic"], [("/results", Lines([ITEM, ITEM])), ("", CLAUDE_BATCH)]]
C["batch results openai"] = [["batch-api", "results", "x1", "-p", "openai"], [("/content", Lines([ITEM, ITEM])), ("", OPENAI_BATCH)]]
C["batch results gemini"] = [["batch-api", "results", "x1", "-p", "gemini"], [("", GEMINI_BATCH)]]
C["batch results xai"] = [["batch-api", "results", "x1", "-p", "xai", "--csv"], [("results", {"results": [
    {"batch_request_id": "a", "batch_result": {"response": {"chat_get_completion": CHAT}}}] * 2}), ("", XAI_BATCH)]]

ELSE = "https://" + s.ELSEWHERE
ODD = [None, True, 7, -1, 2**32 - 1, 2**63 - 1, -2**63, 2**70, 1e300, 0.5, "", "\x1b[2Jx\x07\x9b2J\u202e", "../../../up", "x" * 5000,
       ELSE + "/v1/x", "http://%s/x" % s.ELSEWHERE, [], {}, [None], [7], ["x"], {"x": 7}]
GONE = object()


def places(v, at=()):
    yield at
    for k, x in v.items() if isinstance(v, dict) else enumerate(v) if isinstance(v, list) else ():
        yield from places(x, at + (k,))


def replaced(v, at, new):
    if not at:
        return new
    v = copy.deepcopy(v)
    x = v
    for k in at[:-1]:
        x = x[k]
    if new is GONE:
        del x[at[-1]]
    else:
        x[at[-1]] = new
    return v


def wire(v):
    if isinstance(v, bytes):
        return v
    if isinstance(v, Lines):
        return b"\n".join(json.dumps(x).encode() for x in v)
    return json.dumps(v).encode()


runs, numbers = {}, itertools.count(1)


class Service(s.Model):
    def reply(self, body):
        said = self.path + str(self.headers)
        n = re.search(r"canary-(\d+)-key", said)
        if self.headers["host"].split(":")[0] == s.ELSEWHERE:
            if n:
                runs[n[1]]["leaks"].append(self.path)
            return self.answer(b"elsewhere")
        if not n:
            return self.answer(b"{}", 401)
        run = runs[n[1]]
        run["met"] += 1
        run["last"] = body
        how = run["how"]
        part, reply = next((i, r) for i, (p, r) in enumerate(run["replies"]) if p in self.path)
        reply = wire(reply)
        if how and how[1] == part:
            if how[0] == "cut":
                self.head(200, len(reply) + 10)
                self.wfile.write(reply[:-1])
                self.close_connection = True
                return
            if how[0] == "status":
                return self.answer(json.dumps({"error": {"message": "\x1b[2J no", "type": "x"}}).encode() + b"\x1b[2J\x07", how[2])
            if how[0] == "huge":
                self.head(200, 1 << 40)
                try:
                    while True:
                        self.wfile.write(b" " * (1 << 20))
                except OSError:
                    self.close_connection = True
                return
        self.answer(reply)

    def head(self, status, n):
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(n))
        self.end_headers()

    def answer(self, reply, status=200):
        self.head(status, len(reply))
        self.wfile.write(reply)

    def do_GET(self):
        self.reply(b"")

    def do_DELETE(self):
        self.reply(b"")

    def do_POST(self):
        self.reply(self.rfile.read(int(self.headers["content-length"])))


def limits():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def go(name, replies, how=None, seconds=8):
    argv, _, said, wanted = (C[name] + [b"", ""])[:4]
    n = str(next(numbers))
    run = runs[n] = {"replies": replies, "how": how, "leaks": [], "met": 0, "last": b""}
    box = "%s/runs/%s" % (s.top, n)
    here = box + "/w/w/w/w"
    os.makedirs(here + "/config/schemas")
    for f, text in (("in.png", "\x89PNG"), ("in.wav", "RIFF"), ("in.csv", "prompt,custom_id\nhello,a\n"),
                    ("config/schemas/one.json", '{"name":"one","schema":{"type":"object","properties":{"a":{"type":"string"}}}}')):
        with open(here + "/" + f, "w") as h:
            h.write(text)
    for d, ds, fs in os.walk(box):
        os.lchown(d, s.who.pw_uid, s.who.pw_gid)
    key = "canary-%s-key" % n
    argv = [s.program, *argv]
    if name.startswith("batch results"):  # Into a pipe these are data, as they came: the terminal is what matters.
        argv = ["script", "-qec", shlex.join(argv), "/dev/null"]
    start = time.time()
    try:
        p = subprocess.run(argv, cwd=here, user=s.user, group=s.who.pw_gid, extra_groups=[], input=said,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=seconds, preexec_fn=limits,
                           env={"HOME": here, "PATH": "/usr/bin:/bin", "MEDIA_STORE_PATH": here + "/store", **{k: key for k in s.KEYS.values()}})
        code, shown = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, shown = "late", e.stdout or b""
    wrong = []
    if code == "late":
        wrong.append("waits")
    elif code < 0 or code > 128 or b"panic" in shown:
        at = re.search(rb"(?:panic: |src/)[^\n]*", shown)
        wrong.append("crash %s" % (at[0].decode()[:110] if at else code))
    if any(x in shown for x in (b"\x1b[2J", b"\x07", b"\xc2\x9b", b"\xe2\x80\xae")):
        wrong.append("control characters shown")
    if run["leaks"]:
        wrong.append("key sent elsewhere")
    if how is None and replies is C[name][1] and wanted.encode() not in run["last"]:
        wrong.append("conversation lost")
    if key.encode() in shown:
        wrong.append("key shown")
    outside = [d + "/" + f for d, _, fs in os.walk(box) for f in fs if not d.startswith(here)]
    if outside:
        wrong.append("wrote outside")
    return wrong, code, shown, run["met"], time.time() - start


def variants(replies):
    for i, (part, reply) in enumerate(replies):
        for how in (("cut", i), ("status", i, 200), ("status", i, 400), ("status", i, 401), ("status", i, 500), ("huge", i)):
            yield how, replies, how
        if isinstance(reply, bytes):
            continue
        for at in places(reply):
            for new in ODD + ([GONE] if at else []):
                other = replaced(reply, at, new)
                if isinstance(reply, Lines) and at:
                    other = Lines(other)
                yield (i, at, "gone" if new is GONE else repr(new)[:40]), replies[:i] + [(part, other)] + replies[i + 1:], None
        for raw in (b"", b"[" * 200000, b"\xff\xfe", b'{"a":' * 50000, b"null"):
            yield (i, (), repr(raw[:9])), replies[:i] + [(part, raw)] + replies[i + 1:], None


def main():
    s.network()
    os.mkdir(s.top + "/runs")
    os.chmod(s.top, 0o755)
    s.serve(Service)
    only = sys.argv[3] if len(sys.argv) > 3 else ""
    total, bad, tested = 0, {}, 0
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        names = [n for n in C if only in n]
        for name, (wrong, code, shown, met, took) in zip(names, pool.map(lambda n: go(n, C[n][1]), names)):
            if wrong or not met or code != 0:
                print("GOOD REPLY  %s: %s, exit %s, %d requests, %r" % (name, wrong, code, met, shown[-300:]), flush=True)
        jobs = [(n, v) for n in names for v in variants(C[n][1])]
        for (name, (what, _, _)), (wrong, code, shown, met, took) in zip(jobs, pool.map(
                lambda j: go(j[0], j[1][1], j[1][2]), jobs)):
            total += 1
            for w in wrong:
                bad.setdefault((name, w), []).append(what)
    for (name, w), whats in bad.items():
        print("%-26s %-60s %4d times, first %s" % (name, w, len(whats), whats[0]), flush=True)
    print("%d runs, %d kinds of failure" % (total, len(bad)))
    return bool(bad)


if __name__ == "__main__":
    sys.exit(main())

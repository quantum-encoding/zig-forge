"""official_client.py PORT: what the official Python client (nats-py) does with the server there,
which has JetStream on. Prints one line for each thing; the lines of two servers can be compared."""
import asyncio, sys
import nats
from nats.js import api
from nats.js.errors import APIError, NotFoundError

port = int(sys.argv[1])
said = []

async def errors(e): said.append(type(e).__name__)

async def main():
    nc = await nats.connect(f"nats://127.0.0.1:{port}", error_cb=errors, allow_reconnect=False)
    got = []
    async def cb(m): got.append((m.subject, len(m.data), dict(m.headers or {})))
    await nc.subscribe("a.*", cb=cb); await nc.subscribe("a.>", cb=cb)
    await nc.publish("a.b", b"x"); await nc.publish("a.b.c", b"y" * 100_000)
    await nc.publish("a.h", b"z", headers={"K": "v w"}); await nc.flush(); await asyncio.sleep(0.2)
    print("core", sorted(got, key=str))

    groups = [0, 0]
    async def one(m): groups[0] += 1
    async def two(m): groups[1] += 1
    await nc.subscribe("q", "g", cb=one); await nc.subscribe("q", "g", cb=two)
    for _ in range(200): await nc.publish("q", b"")
    await nc.flush(); await asyncio.sleep(0.2)
    print("queue group", sum(groups), "both" if min(groups) > 20 else groups)

    async def echo(m): await m.respond(m.data[::-1])
    await nc.subscribe("svc", cb=echo)
    print("request", (await nc.request("svc", b"abc", timeout=2)).data)
    try: await nc.request("nobody", b"", timeout=2)
    except Exception as e: print("request to nobody", type(e).__name__)
    s = await nc.subscribe("once"); await s.unsubscribe(limit=2)
    for i in range(4): await nc.publish("once", b"%d" % i)
    await nc.flush(); await asyncio.sleep(0.2); print("unsubscribe after 2:", s.pending_msgs)

    js = nc.jetstream()
    info = await js.add_stream(name="S", subjects=["s.>"], max_msgs=50, storage=api.StorageType.MEMORY)
    print("stream", info.config.name, info.config.subjects, info.config.max_msgs, info.state.messages, info.created.year > 2020)
    for name, f in {
        "stream again, otherwise": lambda: js.add_stream(name="S", subjects=["t"]),
        "overlap": lambda: js.add_stream(name="T", subjects=["s.x"]),
        "all": lambda: js.add_stream(name="T", subjects=[">"]),
        "no stream": lambda: js.stream_info("none"),
        "no consumer": lambda: js.consumer_info("S", "none"),
        "no message": lambda: js.get_msg("S", 999),
    }.items():
        try: await f(); print(name, "ok")
        except APIError as e: print(name, type(e).__name__, e.err_code)
    for i in range(60):
        ack = await js.publish("s.%d" % (i % 3), b"m%d" % i, headers={"Nats-Msg-Id": str(i)})
    print("ack", ack.stream, ack.seq, "again", (await js.publish("s.1", b"", headers={"Nats-Msg-Id": "59"})).duplicate)
    st = (await js.stream_info("S")).state
    print("state", st.messages, st.first_seq, st.last_seq, st.bytes)
    m = await js.get_msg("S", 20); print("get", m.subject, m.seq, m.data, m.headers)
    m = await js.get_last_msg("S", "s.1"); print("last", m.subject, m.seq, m.data)
    print("delete", await js.delete_msg("S", 20))
    try: await js.get_msg("S", 20)
    except NotFoundError: print("gone")

    sub = await js.pull_subscribe("s.1", "d", stream="S")
    batch = await sub.fetch(5, timeout=2)
    print("pull", [(m.metadata.sequence.stream, m.metadata.sequence.consumer, m.data) for m in batch])
    for m in batch[:3]: await m.ack()
    await batch[3].nak(); await batch[4].term(); await nc.flush()
    batch = await sub.fetch(2, timeout=2)
    print("after a nak", [(m.metadata.sequence.stream, m.metadata.num_delivered) for m in batch])
    for m in batch: await m.ack()
    await nc.flush()
    ci = await js.consumer_info("S", "d")
    print("consumer", ci.name, ci.num_ack_pending, ci.delivered.stream_seq, ci.ack_floor.stream_seq, ci.num_redelivered >= 0)
    n = 0
    try:
        while True:
            batch = await sub.fetch(10, timeout=1)
            if not batch: break
            for m in batch: n += 1; await m.ack()
    except nats.errors.TimeoutError: pass
    print("the rest", n)

    pushed = []
    async def on(m): pushed.append(m.metadata.sequence.stream); await m.ack()
    await js.add_consumer("S", api.ConsumerConfig(durable_name="p", deliver_subject="dlv", ack_policy=api.AckPolicy.EXPLICIT, filter_subject="s.2"))
    await nc.subscribe("dlv", cb=on); await asyncio.sleep(1.5)
    await js.publish("s.2", b"new"); await asyncio.sleep(0.5)
    print("push", pushed)
    print("names", [c.name for c in sorted(await js.consumers_info("S"), key=lambda c: c.name)], await js.find_stream_name_by_subject("s.5"))
    print("purge", await js.purge_stream("S", subject="s.0"), (await js.stream_info("S")).state.messages)
    print("end", await js.delete_consumer("S", "p"), await js.delete_stream("S"), said)
    await nc.close()

asyncio.run(asyncio.wait_for(main(), 60))

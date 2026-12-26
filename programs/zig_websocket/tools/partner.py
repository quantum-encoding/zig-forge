"""partner.py BIN: our echo server and client against the Python package websockets, both ways."""
import asyncio, os, subprocess, sys, random
import websockets
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
B=sys.argv[1]; r=random.Random(1)
def msgs():
    for n in [0,1,125,126,127,65535,65536,3_000_000]:
        yield os.urandom(n); yield "é€😀a"*(n//10)
async def client():
    for comp in ("deflate",None):
        async with connect("ws://127.0.0.1:9201",compression=comp,max_size=None) as w:
            for m in msgs():
                await w.send(m); assert await w.recv()==m
                if len(m)>4: 
                    k=len(m)//3; await w.send([m[:k],m[k:k],m[k:]]); assert await w.recv()==m
            await w.ping()
        assert w.close_code==1000, w.close_code
async def server():
    done=asyncio.Queue()
    async def h(w):
        for m in msgs():
            await w.send(m); assert await w.recv()==m
            if len(m)>4: await w.send([m[:3],m[3:]]) ; assert await w.recv()==m
        await (await w.ping(b"x"))
        await w.close(4001,"bye"); await done.put(w.close_code)
    async with serve(h,"127.0.0.1",9202,max_size=None):
        p=await asyncio.create_subprocess_exec(B+"/websocket-echo_client","ws://127.0.0.1:9202/")
        assert await asyncio.wait_for(done.get(),60)==4001; assert await p.wait()==0
s=subprocess.Popen([B+"/websocket-echo_server","9201"],stderr=subprocess.DEVNULL)
import time; time.sleep(.4)
try: asyncio.run(client()); asyncio.run(server()); print("websockets",websockets.__version__,"both ways ok")
finally: s.kill()

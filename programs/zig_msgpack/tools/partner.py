#!/usr/bin/env python3
"""Read made-up and damaged messages with zig_msgpack and with msgpack-python, and compare the
values, where they end, and what each writes for them:

    zig build-exe -OReleaseSafe -lc --dep msgpack -Mroot=tools/partner.zig -Mmsgpack=src/lib.zig
    partner.py PARTNER SEED SECONDS

Known difference: msgpack-python refuses the extension types below -1, which are reserved.
"""
import sys,os,random,subprocess,struct,time,math,collections,msgpack
from msgpack import Unpacker,Packer,ExtType,Timestamp
print('msgpack',msgpack.version,Unpacker.__module__,flush=True)
class Pairs(list): pass
p=subprocess.Popen([os.path.abspath(sys.argv[1])],stdin=-1,stdout=-1)
def ask(b):
    p.stdin.write(struct.pack('<I',len(b))+b); p.stdin.flush(); h=p.stdout.read(4)
    if len(h)<4: raise SystemExit(f'CRASH {b!r}')
    return p.stdout.read(struct.unpack('<I',h)[0])
def parse(b):
    i=0
    def n(e):
        nonlocal i; j=b.index(e,i); r=int(b[i:j]); i=j+1; return r
    def by():
        nonlocal i; k=n(b':'); r=b[i:i+k]; i+=k; return r
    def v():
        nonlocal i; c=chr(b[i]); i+=1
        if c=='n': return ('n',)
        if c in 'TF': return ('B',c=='T')
        if c=='i': return ('i',n(b';'))
        if c=='f': return ('f',n(b';'))
        if c=='s': return ('s',by())
        if c=='b': return ('b',by())
        if c=='z': return ('z',n(b';'),n(b';'))
        if c=='e':
            t=n(b';'); i+=1; return ('e',t,by())
        if c=='a': return ('a',[v() for _ in range(n(b':'))])
        return ('m',[(v(),v()) for _ in range(n(b':'))])
    t=v(); assert b[i:i+1]==b'P'; i+=1; pos=n(b';'),n(b';'),n(b';'); return t,pos,b[i:]
def norm(x):
    if x is None: return ('n',)
    if x is True or x is False: return ('B',x)
    if type(x) is int: return ('i',x)
    if type(x) is float: return ('f',struct.unpack('<Q',struct.pack('<d',x))[0])
    if type(x) is str: return ('s',x.encode('utf-8','surrogateescape'))
    if type(x) is bytes: return ('b',x)
    if type(x) is Timestamp: return ('z',x.seconds,x.nanoseconds)
    if type(x) is ExtType: return ('e',x.code,x.data)
    if type(x) is Pairs: return ('m',[(norm(k),norm(v)) for k,v in x])
    return ('a',[norm(y) for y in x])
def nanless(t): 
    if t[0]=='f' and (t[1]>>52&2047)==2047 and t[1]&(1<<52)-1: return ('f','nan')
    if t[0]=='a': return ('a',[nanless(x) for x in t[1]])
    if t[0]=='m': return ('m',[(nanless(k),nanless(v)) for k,v in t[1]])
    return t
def py(b):
    u=Unpacker(None,raw=False,unicode_errors='surrogateescape',strict_map_key=False,use_list=True,object_pairs_hook=Pairs,max_buffer_size=1<<26); u.feed(b)
    try: return norm(u.unpack()),u.tell(),None
    except Exception as e: return None,0,type(e).__name__+' '+str(e)[:50]
def gen(r,d=0):
    k=r.randrange(11 if d<5 else 8)
    L=lambda:r.choice([0,1,2,4,5,8,15,16,17,31,32,33,255,256,r.randrange(300),r.choice([3,65535,65536]) if r.random()<.02 else 3])
    if k==0: return r.choice([b'\xc0',b'\xc2',b'\xc3'])
    if k<3:
        w=r.randrange(6)
        return [bytes([r.randrange(128)]),bytes([r.randrange(224,256)]),bytes([0xcc+r.randrange(1)])+r.randbytes(1),*[bytes([r.choice([0xcc,0xd0])+q])+r.randbytes(1<<q) for q in (1,2,3)]][w]
    if k==3: return b'\xca'+r.choice([r.randbytes(4),bytes(4),b'\x7f\x80\0\0',b'\0\0\0\1'])
    if k==4: return b'\xcb'+r.randbytes(8)
    if k<7:
        n=L(); s=r.randbytes(n) if r.random()<.3 else b'x'*n
        h=[bytes([0xa0|n])] if n<32 else []
        if n<256: h+=[b'\xd9'+bytes([n]),b'\xc4'+bytes([n])]
        if n<65536: h+=[b'\xda'+struct.pack('>H',n),b'\xc5'+struct.pack('>H',n)]
        h+=[b'\xdb'+struct.pack('>I',n),b'\xc6'+struct.pack('>I',n)]
        return r.choice(h)+s
    if k==7:
        t=bytes([r.randrange(256)])
        if r.random()<.5:
            q=r.randrange(3); ns=r.choice([0,1,999999999,10**9,r.getrandbits(30)])
            return [b'\xd6\xff'+r.randbytes(4),b'\xd7\xff'+struct.pack('>Q',ns<<34|r.getrandbits(34)),b'\xc7\x0c\xff'+struct.pack('>Iq',ns,r.getrandbits(64)-2**63)][q]
        n=L(); h=[b'\xc9'+struct.pack('>I',n)]
        if n<256:h+=[b'\xc7'+bytes([n])]
        if n<65536:h+=[b'\xc8'+struct.pack('>H',n)]
        if n in(1,2,4,8,16):h+=[bytes([0xd4+(n.bit_length()-1)])]
        return r.choice(h)+t+r.randbytes(n)
    n=r.choice([0,1,2,3,16]); m=k==10; h=[bytes([(0x80 if m else 0x90)|n])] if n<16 else []
    h+=[(b'\xde' if m else b'\xdc')+struct.pack('>H',n),(b'\xdf' if m else b'\xdd')+struct.pack('>I',n)]
    return r.choice(h)+b''.join(gen(r,d+1) for _ in range(n*(1+m)))
r=random.Random(int(sys.argv[2])); end=time.time()+float(sys.argv[3]); c=collections.Counter(); seen=collections.Counter()
def show(k,b,*a):
    c[k]+=1
    if c[k]<=3: print(k,repr(b)[:200],*a,flush=True)
def f32(t): return t[0]=='a' and any(map(f32,t[1])) or t[0]=='m' and any(f32(x) for q in t[1] for x in q) or t[0]=='f'
while time.time()<end:
    b=gen(r); k=r.randrange(4)
    if k==0: b=b[:r.randrange(len(b)+1)]
    elif k==1:
        b=bytearray(b)
        for _ in range(r.randrange(1,4)): b[r.randrange(len(b))]=r.choice([r.randrange(256),0xc1,0xdf,0xdd,0xdb,255])
        b=bytes(b)
    elif k==2: b=r.randbytes(r.randrange(40)) 
    z=ask(b); t,at,why=py(b)
    if z[:1]==b'E':
        e,s,d,_=z.split(b';')
        if t is None: c['both refuse']+=1
        else: show('only zig refuses '+e.decode(),b)
        if e!=b'EInvalidTimestamp' and (s!=b'-1' or d!=b'-1'): show('SKIP ACCEPTS',b,z)
        if s!=d: show('SKIP/DRAIN',b,z)
    elif t is None: show('only python refuses '+why[:30],b)
    else:
        q,pos,again=parse(z)
        if nanless(q)!=nanless(t) : show('DIFFER',b); continue
        if set(pos)!={at}: show('POSITION',b,pos,at)
        c['same']+=1
        x,_,_=py(again)
        if nanless(x)!=nanless(t): show('WRITTEN DIFFERS',b)
        if len(again)>at: show('WRITTEN LONGER',b)
        if not f32(t):
            u=Unpacker(None,raw=False,unicode_errors='surrogateescape',strict_map_key=False,object_pairs_hook=Pairs,max_buffer_size=1<<26); u.feed(b); 
            P=Packer(use_bin_type=True,unicode_errors='surrogateescape')
            def pk(o):
                if type(o) is Pairs: return P.pack_map_header(len(o))+b''.join(pk(k)+pk(v) for k,v in o)
                if type(o) is list: return P.pack_array_header(len(o))+b''.join(map(pk,o))
                return P.pack(o)
            if pk(u.unpack())!=again: show('WRITTEN OTHERWISE',b)
            else: c['written as msgpack-python does']+=1
print(dict(c)); p.stdin.close(); print('exit',p.wait())

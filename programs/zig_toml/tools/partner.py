#!/usr/bin/env python3
"""Read made-up and damaged documents with zig_toml and with CPython's tomllib, and compare:

    zig build-exe -OReleaseSafe -lc --dep zig_toml -Mroot=tools/partner.zig -Mzig_toml=src/lib.zig
    partner.py PARTNER TOML_TEST_DIR SEED SECONDS

Some of the damage is done to the files of toml-test. Known differences: integers that i64 does
not hold are refused here, tomllib refuses the second 60 and the year 0.
"""
import sys,os,random,subprocess,struct,tomllib,math,time,glob,collections
sys.setrecursionlimit(20000)
class Peer:
    def __init__(s): s.p=subprocess.Popen([os.path.abspath(sys.argv[1])],stdin=-1,stdout=-1)
    def ask(s,b):
        s.p.stdin.write(struct.pack('<I',len(b))+b); s.p.stdin.flush()
        h=s.p.stdout.read(4)
        if len(h)<4: raise SystemExit(f'CRASH {b!r}')
        return s.p.stdout.read(struct.unpack('<I',h)[0])
def tree(b):
    i=0
    def n():
        nonlocal i; j=b.index(b':',i); r=int(b[i:j]); i=j+1; return r
    def st():
        nonlocal i; k=n(); r=b[i:i+k].decode(); i+=k; return r
    def v():
        nonlocal i; c=b[i:i+1]; i+=1
        if c==b's': return ('s',st())
        if c==b'd': return ('d',st())
        if c in b'if':
            j=b.index(b';',i); x=int(b[i:j]); i=j+1
            return ('i',x) if c==b'i' else ('f',struct.unpack('<d',struct.pack('<Q',x))[0])
        if c==b'T': return ('b',True)
        if c==b'F': return ('b',False)
        if c==b'a': return ('a',[v() for _ in range(n())])
        k=n(); r={}
        for _ in range(k):
            q=st(); r[q]=v()
        return ('t',r)
    return v()
def same(z,p):
    k,x=z
    if k=='s': return isinstance(p,str) and x.replace('\r\n','\n')==p.replace('\r\n','\n')
    if k=='i': return type(p) is int and x==p
    if k=='b': return type(p) is bool and x==p
    if k=='f': return type(p) is float and (x==p and math.copysign(1,x)==math.copysign(1,p) or x!=x and p!=p)
    if k=='d': return tomllib.loads('x='+x)['x']==p
    if k=='a': return type(p) is list and len(x)==len(p) and all(map(same,x,p))
    return type(p) is dict and {q.replace('\r\n','\n') for q in x}=={q.replace('\r\n','\n') for q in p} and all(same(x[q],p.get(q,p.get(q.replace('\r\n','\n')))) for q in x)
def py(b):
    try: return tomllib.loads(b.decode()),None
    except RecursionError: return None,'deep'
    except Exception as e: return None,str(e)[:60]
def big(p):
    if type(p) is int: return not -2**63<=p<2**63
    if type(p) is list: return any(map(big,p))
    if type(p) is dict: return any(map(big,p.values()))
    return False
BITS=[b'a',b'b',b'c',b'"a"',b"'b'",b'"\\u0061"',b'.',b'.',b' ',b'\t',b'=',b'=',b' = ',b'\n',b'\n',b'\n',b'\r\n',b'\r',b'#',b'# x\n',b'[',b']',b'[[',b']]',b'{',b'}',b',',b',',b'1',b'0',b'_',b'+',b'-',b'e',b'1.5',b'0x',b'0b1',b'0o7',b'inf',b'nan',b'true',b'false',b'"',b"'",b'"""',b"'''",b'\\',b'\\n',b'\\U0001F600',b'\\ud800',b'\\\n  ',b'1979-05-27',b'T',b'07:32:00',b'.5',b'Z',b'+01:00',b'2024-02-29',b'\x00',b'\x7f',b'\x1f',b'\xc3\xa9',b'\xef\xbb\xbf',b'9223372036854775807',b'9223372036854775808',b'-9223372036854775808',b'1e400',b'0.1',b'{a=1}',b'a.b=1',b'[a.b]\n',b'[[a]]\n',b'a=[1]\n']
def key(r): return b'.'.join(r.choice([b'a',b'b',b'c',b'd',b'"a"',b"'b'",b'""',b'"\\u0063"']) for _ in range(r.choice([1,1,1,2,3])))
def val(r,d=0):
    k=r.randrange(14 if d<4 else 10)
    if k<2: return str(r.choice([0,1,-1,r.getrandbits(62),-r.getrandbits(62),2**63-1,-2**63])).encode()
    if k==2: return r.choice([b'0x%x'%r.getrandbits(60),b'0o%o'%r.getrandbits(60),b'0b101_1',b'+1_000',b'0xDEAD_beef'])
    if k<5: return r.choice([repr(struct.unpack('<d',r.randbytes(8))[0]).encode(),b'-0.0',b'+1.5e-3',b'6.02_2E+2_3',b'inf',b'-nan',b'1e400',b'%d.%d'%(r.getrandbits(60),r.getrandbits(80)),b'5e-324',b'%de%d'%(r.getrandbits(70),r.randrange(-340,310))])
    if k==5: return r.choice([b'true',b'false'])
    if k<8:
        s=b''.join(r.choice([b'a',b' ',b'#',b'\\n',b'\\t',b'\\"',b'\\\\',b'\\u00e9',b'\\U0001F600',b'\xe2\x82\xac',b"'",b'=',b']'])for _ in range(r.randrange(8)))
        return r.choice([b'"'+s+b'"',b"'"+s.replace(b"'",b'')+b"'",b'"""'+r.choice([b'',b'\n',b'\r\n'])+s+r.choice([b'\\\n  ',b'\n',b' \\  \r\n\n x',b'""x',b''])+s+r.choice([b'"""',b'""""',b'"""""']),b"'''"+s.replace(b"'",b'')+r.choice([b"'''",b"''''",b"'''''",b"''x'''"])])
    if k<10:
        date=b'%04d-%02d-%02d'%(r.randrange(1,10000),r.randrange(1,13),r.randrange(1,29)); t=b'%02d:%02d:%02d'%(r.randrange(24),r.randrange(60),r.randrange(60))+r.choice([b'',b'.5',b'.123456',b'.1234567'])
        return r.choice([date,t,date+r.choice([b'T',b't',b' '])+t+r.choice([b'',b'Z',b'z',b'-07:00',b'+23:59'])])
    ws=lambda:r.choice([b'',b'',b' ',b'\n',b' # c\n',b'\r\n'])
    if k<12: return b'['+ws()+b','.join(ws()+val(r,d+1)+ws() for _ in range(r.randrange(4)))+r.choice([b'',b''])+ws()+b']'
    return b'{ '+b', '.join(key(r)+b' = '+val(r,d+1) for _ in range(r.randrange(4)))+b' }'
def doc(r):
    o=[]
    for _ in range(r.randrange(1,9)):
        k=r.randrange(8)
        o.append(b'['+key(r)+b']' if k==0 else b'[['+key(r)+b']]' if k==1 else b'# c' if k==2 else key(r)+b' = '+val(r))
    return b''.join(x+r.choice([b'\n',b'\n',b'\r\n',b' # x\n']) for x in o)
def bend(r,b,corpus):
    b=bytearray(b)
    for _ in range(r.randrange(1,5)):
        i=r.randrange(len(b)+1); k=r.randrange(5)
        if k==0: b[i:i+r.randrange(1,5)]=b''
        elif k==1 and b: b[min(i,len(b)-1)]=r.randrange(256)
        elif k==2: j=r.randrange(len(b)+1); b[i:i]=b[j:j+r.randrange(1,20)]
        elif k==3: o=r.choice(corpus); j=r.randrange(len(o)+1); b[i:i]=o[j:j+r.randrange(1,40)]
        else: b[i:i]=r.choice(BITS)
    return bytes(b)
def judge(peer,b,c,show):
    z=peer.ask(b); p,why=py(b)
    if z[:1]==b'E':
        z=z.decode()
        if p is None: c['both refuse']+=1
        elif z=='EOverflow' and big(p): c['large integer']+=1
        else: c['only zig refuses '+z]+=1; show('only zig refuses '+z,b)
    elif p is None:
        k='only python refuses'; 
        try: b.decode()
        except: pass
        if why.startswith('Invalid value') or 'date' in why: k+=' (value)'
        c[k]+=1; show(k,b,why)
    else:
        try: ok=same(tree(z),p)
        except Exception as e: ok=False
        c['same' if ok else 'DIFFER']+=1
        if not ok: show('DIFFER',b)
if __name__=='__main__':
    c=collections.Counter(); seen=collections.Counter(); peer=Peer()
    def show(k,b,*a):
        seen[k]+=1
        if seen[k]<=3: print(k,repr(b)[:300],*a,flush=True)
    files=glob.glob(os.path.join(sys.argv[2],'tests/**/*.toml'),recursive=True)
    corpus=[open(f,'rb').read() for f in files]; corpus=[x for x in corpus if len(x)<4000]
    r=random.Random(int(sys.argv[3])); end=time.time()+float(sys.argv[4]); worst=(0,b'')
    while time.time()<end:
        for _ in range(200):
            k=r.randrange(4)
            b=doc(r) if k==0 else bend(r,doc(r),corpus) if k==1 else bend(r,r.choice(corpus),corpus) if k==2 else b''.join(r.choice(BITS) for _ in range(r.randrange(1,14)))
            t=time.time(); judge(peer,b,c,show)
    print(dict(c)); peer.p.stdin.close(); print('exit',peer.p.wait())

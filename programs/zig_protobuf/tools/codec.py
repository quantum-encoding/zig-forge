#!/usr/bin/env python3
"""Gives random and damaged messages to the conformance testee and to Google's Python, and compares.

    python3 tools/codec.py TESTEE GENERATED [SECONDS [SEED]]

TESTEE is what `zig build conformance` makes. GENERATED holds the Python code protoc makes of the
files named below. Both must accept or both refuse a message in the binary format, and what they
accept must say the same: after this library has written it again, and after it has written it as
JSON. JSON that is damaged is compared too; there Python takes more than the specification
does, so its differences are counted by kind and do not fail the run, unless both accept and
disagree.
"""
import collections, json, random, re, struct, subprocess, sys, time

import google.protobuf

sys.path.insert(0, sys.argv[2])
google.protobuf.__path__.append(sys.argv[2] + "/google/protobuf")
from google.protobuf import descriptor as D, json_format, unknown_fields
from google.protobuf.internal import api_implementation
from conformance import conformance_pb2 as C
from google.protobuf import test_messages_proto2_pb2 as P2, test_messages_proto3_pb2 as P3
from conformance.test_protos import test_messages_edition2023_pb2 as E3

assert api_implementation.Type() == "upb"
SECONDS = float(sys.argv[3]) if len(sys.argv) > 3 else 45
R = random.Random(int(sys.argv[4]) if len(sys.argv) > 4 else 1)
TYPES = [P2.TestAllTypesProto2, P3.TestAllTypesProto3, E3.TestAllTypesEdition2023]
F = D.FieldDescriptor
testee = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE)


def ask(T, out, **payload):
    r = C.ConformanceRequest(message_type=T.DESCRIPTOR.full_name, requested_output_format=out, test_category=C.BINARY_TEST if "protobuf_payload" in payload else C.JSON_TEST, **payload)
    b = r.SerializeToString()
    testee.stdin.write(struct.pack("<I", len(b)) + b)
    testee.stdin.flush()
    head = testee.stdout.read(4)
    if len(head) < 4:
        print("the testee died of", T.DESCRIPTOR.full_name, payload)
        sys.exit(1)
    a = C.ConformanceResponse.FromString(testee.stdout.read(struct.unpack("<I", head)[0]))
    kind = a.WhichOneof("result")
    return kind, getattr(a, kind)


def varint(n, longer=0):
    n &= (1 << 64) - 1
    out = bytearray()
    while n > 127:
        out.append(n & 127 | 128)
        n >>= 7
    out.append(n)
    while longer and len(out) < 10:
        out[-1] |= 128
        out.append(0)
        longer -= 1
    return bytes(out)


EDGES = [0, 1, 2, 127, 128, 300, 2**31 - 1, 2**31, 2**32 - 1, 2**32, 2**63 - 1, 2**63, 2**64 - 1, 2**64 - 2, -(2**31)]
TEXT = [b"", b"a", "\u00e9\u4e2d\U0001f600".encode(), b"\x00", b"\xff", b"\xed\xa0\x80", b"\xc0\x80", b"\"\\/\n", b"\xf4\x90\x80\x80", "\u2028\x7f".encode(), b"x" * 200]


def number():
    return R.choice(EDGES) if R.random() < .7 else R.getrandbits(R.randint(1, 64))


def raw(wire, depth):
    if wire == 0:
        return varint(number(), R.randint(1, 9) if R.random() < .05 else 0)
    if wire == 1:
        return R.choice([bytes(8), struct.pack("<d", R.choice([0.1, -0.0, 1e300, float("inf"), float("nan"), 5e-324])), R.randbytes(8)])
    if wire == 5:
        return R.choice([bytes(4), struct.pack("<f", R.choice([0.1, -0.0, 1e38, float("-inf"), float("nan"), 1e-45])), R.randbytes(4)])
    b = R.choice(TEXT) if R.random() < .7 else R.randbytes(R.randint(0, 20))
    return varint(len(b), R.random() < .03) + b


VARINTS = {F.TYPE_INT32, F.TYPE_INT64, F.TYPE_UINT32, F.TYPE_UINT64, F.TYPE_SINT32, F.TYPE_SINT64, F.TYPE_BOOL, F.TYPE_ENUM}
WIDE = {F.TYPE_DOUBLE, F.TYPE_FIXED64, F.TYPE_SFIXED64}
NARROW = {F.TYPE_FLOAT, F.TYPE_FIXED32, F.TYPE_SFIXED32}


def wire_of(f):
    return 0 if f.type in VARINTS else 1 if f.type in WIDE else 5 if f.type in NARROW else 3 if f.type == F.TYPE_GROUP else 2


def message(d, depth=0):
    out = b""
    for _ in range(R.choice([0, 1, 1, 2, 3, 6]) if depth else R.randint(1, 8)):
        if R.random() < .06:  # nobody knows this one
            n, w = R.choice([1000, 536870911, 7777, 19000]), R.choice([0, 1, 2, 5, 3])
            out += varint(n << 3 | w) + (varint(number()) if w == 0 else message(d, depth + 3) + varint(n << 3 | 4) if w == 3 and depth < 6 else varint(n << 3 | 4) if w == 3 else raw(w, depth))
            continue
        if not d.fields:
            break
        f = R.choice(d.fields)
        if f.message_type is not None:
            # A group in the binary format may be delimited by a feature.
            group = f.type == F.TYPE_GROUP
            b = message(f.message_type, depth + 1) if depth < 5 or R.random() < .3 and depth < 12 else b""
            if R.random() < .03:
                group = not group
            out += varint(f.number << 3 | 3) + b + varint(f.number << 3 | 4) if group else varint(f.number << 3 | 2) + varint(len(b)) + b
            continue
        w = wire_of(f)
        if f.is_repeated and w != 2 and R.random() < .5:
            b = b"".join(raw(w, depth) for _ in range(R.randint(0, 5)))
            out += varint(f.number << 3 | 2) + varint(len(b)) + b
        else:
            if R.random() < .03:
                w = R.choice([0, 1, 2, 5])
            out += varint(f.number << 3 | w) + raw(w, depth)
    return out


def damage(b):
    b = bytearray(b)
    for _ in range(R.choice([1, 1, 2, 4])):
        if not b:
            return bytes(b)
        i = R.randrange(len(b))
        k = R.randrange(5)
        if k == 0:
            b[i] ^= 1 << R.randrange(8)
        elif k == 1:
            del b[i:i + R.randint(1, 4)]
        elif k == 2:
            b[i:i] = R.randbytes(R.randint(1, 3))
        elif k == 3:
            del b[i:]
        else:
            b[i] = R.choice([0, 0x7f, 0x80, 0xff, 3, 4])
    return bytes(b)


def deep(T):
    """Around the limit of a hundred."""
    n = R.randint(95, 104)
    number = T.DESCRIPTOR.fields_by_name["recursive_message"].number
    b = b""
    for _ in range(n):
        b = varint(number << 3 | 2) + varint(len(b)) + b
    return b


def levels(b):
    """Of messages made by `deep`."""
    n = 0
    while len(b) > 2:
        i = 0
        for _ in range(2):
            while b[i] & 128:
                i += 1
            i += 1
        b, n = b[i:], n + 1
    return n + 1


def submessages(m):
    for f, v in m.ListFields():
        if f.message_type is None:
            continue
        if not f.message_type.GetOptions().map_entry:
            yield from (v if f.is_repeated else [v])
        elif f.message_type.fields_by_name["value"].message_type:
            for k in v:
                yield v[k]


def left_over(m):
    """The unknown fields. An enum's number has 32 bits, and Python keeps more of one it does not know."""
    def one(u):
        d = u.data
        return (u.field_number, u.wire_type, d % 2**32 if u.wire_type == 0 else str(d) if u.wire_type != 3 else sorted(map(str, map(one, d))))
    if m.DESCRIPTOR.GetOptions().message_set_wire_format:
        return []  # C++ and this library write what is not an item as one, Python leaves it
    return sorted(str(one(u)) for u in unknown_fields.UnknownFieldSet(m)), [left_over(x) for x in submessages(m)]


def same(a, b):
    if a == b:
        return True
    if left_over(a) != left_over(b):
        return False
    a, b = type(a).FromString(a.SerializePartialToString()), type(b).FromString(b.SerializePartialToString())
    a.DiscardUnknownFields()
    b.DiscardUnknownFields()
    return a.SerializePartialToString(deterministic=True) == b.SerializePartialToString(deterministic=True)


kinds, shown, wrong = collections.Counter(), collections.Counter(), 0


def differ(kind, T, *what, fatal=True):
    global wrong
    kinds[kind] += 1
    wrong += fatal
    shown[kind] += 1
    if shown[kind] <= 3:
        print("\n### %s: %s" % (kind, T.DESCRIPTOR.name))
        for w in what:
            print("  ", repr(w)[:700])


def set_aside(m):
    """Whether Python keeps a map entry as an unknown field: it does so when the entry holds
    anything it does not know. C++ and this library read the entry."""
    of = {f.number: f for f in m.DESCRIPTOR.fields}
    for u in unknown_fields.UnknownFieldSet(m):
        f = of.get(u.field_number)
        if f and f.message_type and f.message_type.GetOptions().map_entry and u.wire_type == 2:
            return True
    return any(set_aside(x) for x in submessages(m))


def binary(T):
    b = message(T.DESCRIPTOR) if R.random() < .97 else deep(T)
    if R.random() < .4:
        b = damage(b)
    try:
        theirs = T.FromString(b)
    except Exception as e:
        theirs, error = None, str(e)
    kind, ours = ask(T, C.PROTOBUF, protobuf_payload=b)
    if theirs is None or kind != "protobuf_payload":
        if theirs is None and kind == "parse_error":
            kinds["binary, both refuse"] += 1
        elif theirs is not None:
            # Python does not look for required fields when it reads.
            if ours == "TooDeep":
                kinds["only we refuse, too deep: %d levels" % levels(b)] += 1
            elif ours == "MissingRequired" and not theirs.IsInitialized():
                kinds["binary, a required field is missing"] += 1
            else:
                differ("only we refuse", T, b, ours)
        elif re.search(rb"[\x80-\xff]{5}", b):
            # Its lengths have five octets at most, those here ten, as in Go.
            differ("only Python refuses, long varints", T, b, error, fatal=False)
        else:
            differ("only Python refuses", T, b, error)
        return None
    kinds["binary, both accept"] += 1
    try:
        again = T.FromString(ours)
    except Exception as e:
        return differ("Python cannot read ours", T, b, ours, str(e))
    try:
        aside = set_aside(theirs)
    except UnicodeDecodeError:
        # A proto2 string that is not UTF-8 cannot be read as the key of a map.
        kinds["binary, Python cannot look into it"] += 1
        return None
    if aside:
        kinds["binary, Python sets a map entry aside"] += 1
        return None
    if not same(theirs, again):
        return differ("binary, other content", T, b, ours, str(theirs)[:300], str(again)[:300])
    return theirs


def minus(s):
    """Python takes the number -0 for an integer."""
    return re.sub(r"(?<=[\[:, ])-0(?=[,\]}])", "-0.0", s)


def known(m):
    m.DiscardUnknownFields()
    return m


def as_json(T, m):
    kind, ours = ask(T, C.JSON, protobuf_payload=m.SerializeToString())
    try:
        theirs = json_format.MessageToJson(m, ensure_ascii=R.random() < .5, indent=None)
    except Exception as e:
        theirs, error = None, str(e)
    if kind != "json_payload":
        if theirs is None:
            kinds["JSON, both cannot write it"] += 1
        else:
            differ("only Python writes it as JSON", T, m.SerializeToString(), ours, theirs, fatal=False)
        return None
    try:
        back = json_format.Parse(minus(ours), T())
    except Exception as e:
        differ("Python cannot read our JSON", T, ours, str(e), fatal=theirs is not None)
        return None
    if theirs is None:
        differ("only we write it as JSON", T, ours, error, fatal=False)
        return None
    if not same(json_format.Parse(theirs, T()), back):
        differ("JSON, other content", T, ours, theirs)
    kinds["JSON, both write the same"] += 1
    return theirs


JUNK = ['"', "'", "{", "}", "[", "]", ",", ":", "null", "true", "1", "-", "0", "1e5", "1.0", "1e400", "-0", '"NaN"', '"Infinity"', '"1"', '"1.5"', "9223372036854775808", "4294967296",
        "\\u0000", "\\ud83d", "\\ude00", "\\n", " ", "\t", "\x01", '"@type"', '"value"', '"0s"', '"1.0000000001s"', '"2020-01-01T00:00:00Z"', '"YQ"', '"YQ=="', '"-_"', '""', "{}", "[]", '"fooBar"', "00", "+1", ".5", "NaN"]
TOKEN = re.compile(r'"(?:\\.|[^"\\])*"|[\w.+-]+|.', re.S)


def from_json(T, s):
    if R.random() < .85:
        t = TOKEN.findall(s)
        for _ in range(R.choice([1, 1, 2])):
            i, k = R.randrange(len(t)), R.random()
            t[i:i + (k < .7)] = [R.choice(JUNK) if R.random() < .7 else R.choice(t)] if k < .9 else []
        s = "".join(t)
    try:
        theirs = json_format.Parse(minus(s), T())
    except Exception as e:
        theirs, error = None, "%s: %s" % (type(e).__name__, e)
    kind, ours = ask(T, C.PROTOBUF, json_payload=s)
    if theirs is None and kind == "parse_error":
        kinds["JSON, both refuse"] += 1
    elif theirs is None:
        differ("JSON that only we accept", T, s, error, fatal=False)
    elif kind != "protobuf_payload":
        differ("JSON that only we refuse, " + ours, T, s, fatal=False)
    elif not same(theirs, T.FromString(ours)):
        differ("JSON read otherwise", T, s, str(theirs)[:300], str(T.FromString(ours))[:300])
    else:
        kinds["JSON, both accept"] += 1


end = time.monotonic() + SECONDS
while time.monotonic() < end:
    T = R.choice(TYPES)
    m = binary(T)
    if m is not None and m.IsInitialized():
        s = as_json(T, known(m))
        if s:
            for _ in range(3):
                from_json(T, s)
testee.stdin.close()
print("\n" + "\n".join("%8d  %s" % (n, k) for k, n in sorted(kinds.items())))
print("%d that must not be" % wrong)
sys.exit(1 if wrong or testee.wait() else 0)

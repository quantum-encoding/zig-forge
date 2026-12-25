#!/usr/bin/env python3
"""Writes tests/golden: what Google's protoc and Python runtime make of tests/protos.

    record_goldens.py PROTOC INCLUDE      from programs/zig_protobuf, with `pip install protobuf`

descriptors-<file>.pb: protoc's descriptors. cases.txt: message type, binary form in hex, and
JSON form, tab-separated, one message a line, from the JSON in CASES.
"""
import json, os, subprocess, sys
from google.protobuf import descriptor_pb2, descriptor_pool, json_format, message_factory
import google.protobuf

protoc, include = sys.argv[1:3]
FILES = ["shared", "two", "three", "edition", "names"]
pool = descriptor_pool.DescriptorPool()
whole = "/tmp/record-goldens.pb"
subprocess.run([protoc, "-Itests/protos", f"-I{include}", "--include_imports", f"--descriptor_set_out={whole}"] + [f + ".proto" for f in FILES], check=True)
for f in FILES:
    subprocess.run([protoc, "-Itests/protos", f"-I{include}", f"--descriptor_set_out=tests/golden/descriptors-{f}.pb", f + ".proto"], check=True)
for f in descriptor_pb2.FileDescriptorSet.FromString(open(whole, "rb").read()).file:
    pool.Add(f) if hasattr(pool, "Add") else pool.AddSerializedFile(f.SerializeToString())

T, W, E = "test.three.Main", "test.two.Main", "test.edition.Main"
CASES = [
    (T, {}),
    (T, {"id": -1, "maybe": 0, "name": "naïve \"q\" \\ \n \u0001 😀", "raw": "AP/+", "flag": True}),
    (T, {"numbers": [0, 1, -1, 2147483647, -2147483648, 300], "loose": [0, 127, 128, 4294967295]}),
    (T, {"color": "COLOR_BLUE", "colors": ["COLOR_NONE", 5, "COLOR_RED"], "hue": 99}),
    (T, {"child": {"child": {"child": {"id": 3}}}, "children": [{}, {"id": 1}, {"children": [{}]}]}),
    (T, {"counts": {"a": "-9223372036854775808", "z": "9223372036854775807", "é": "5"}, "byFlag": {"true": {"id": 1}}}),
    # The order of map entries is not specified. Python has "" last and true first; this library sorts them first.
    (T, {"counts": {"": "0"}, "byFlag": {"false": {}}}),
    (T, {"text": ""}), (T, {"main": {}}), (T, {"none": None}), (T, {"hue": "COLOR_NONE"}),
    (T, {"at": "2026-12-25T18:00:00.123Z", "span": "-1.000000001s"}),
    (T, {"at": "0001-01-01T00:00:00Z", "span": "315576000000s"}), (T, {"at": "9999-12-31T23:59:59.999999999Z", "span": "0s"}),
    (T, {"at": "1969-12-31T23:59:59.500Z", "span": "0.010s"}), (T, {"at": "2000-02-29T12:00:00Z"}), (T, {"at": "1900-03-01T00:00:00Z"}),
    (T, {"any": {"@type": "type.googleapis.com/test.three.Main", "id": 7, "name": "in"}}),
    (T, {"any": {"@type": "type.googleapis.com/google.protobuf.Duration", "value": "1.5s"}}),
    (T, {"any": {"@type": "type.googleapis.com/google.protobuf.Any", "value": {"@type": "type.googleapis.com/google.protobuf.Int32Value", "value": 4}}}),
    (T, {"tree": {"a": None, "b": [1, "x", True, {"c": -2.5}, []], "d": {}}}),
    (T, {"wide": "0"}), (T, {"wide": "-5"}), (T, {"mask": "a,fooBar.bazQux"}),
    (T, {"real": 1e300, "small": 0.1}), (T, {"real": 5e-324, "small": 3.402823e38}), (T, {"real": -0.0, "small": 1e-45}),
    (T, {"real": "NaN", "small": "-Infinity"}), (T, {"real": 123456789.125, "small": 16777216}), (T, {"real": 0.1, "small": 1e10}),
    (T, {"fixed": "-1", "huge": "18446744073709551615", "zig": -2147483648, "shared": {"value": 1}}),
    (W, {"id": 0}),
    (W, {"id": 5, "name": "", "zig": ["-1", "1", "-9223372036854775808"], "ratio": 0.0, "kind": "MINUS", "flag": False}),
    (W, {"id": 1, "pair": {"a": 1, "b": -1}, "item": [{"key": "k"}, {"key": ""}]}),
    (W, {"id": 1, "inners": {"x": {"next": {"next": {}}}}, "kinds": {"-1": "TWO", "2": "ZERO"}, "other": 4294967295, "js": "1"}),
    # One extension at a time: Python does not write several in order of number.
    (W, {"id": 1, "[test.two.extra_int]": 9}), (W, {"id": 1, "[test.two.extra_strings]": ["a", ""]}),
    (E, {"needed": 0}),
    (E, {"needed": 1, "plain": 2, "present": 0, "wide": [1, 2, 300], "loose": "l", "framed": {"needed": 2, "framed": {"needed": 3}}, "closed": "SECOND"}),
    (E, {"needed": 1, "all": {"k": {"needed": 4}}, "b": "/w==", "[test.edition.closed_ext]": ["FIRST", "SECOND"]}),
]
with open("tests/golden/cases.txt", "w") as out:
    out.write(f"# protobuf for Python {google.protobuf.__version__}, {subprocess.run([protoc, '--version'], capture_output=True, text=True).stdout.strip()}; tools/record_goldens.py\n")
    for name, value in CASES:
        cls = message_factory.GetMessageClass(pool.FindMessageTypeByName(name))
        m = json_format.ParseDict(value, cls(), descriptor_pool=pool)
        data = m.SerializeToString(deterministic=True)
        text = json_format.MessageToDict(m, descriptor_pool=pool)
        out.write(f"{name}\t{data.hex()}\t{json.dumps(text, ensure_ascii=False, separators=(',', ':'))}\n")

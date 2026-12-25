#!/usr/bin/env python3
"""helpers.py BPF_H: the helper functions of the kernel's include/uapi/linux/bpf.h as tab
separated number, name, how many arguments it always has, and "moves" where the documentation
in that file says that the call may move the packet, so that pointers into it are void."""
import re, sys

text = open(sys.argv[1]).read()
numbers = {n: int(v) for n, v in re.findall(r"FN\((\w+), (\d+)", text)}
docs = text[text.index("Start of BPF helper function descriptions"):text.index("___BPF_FUNC_MAPPER")]
parts = re.split(r"^ \* ([a-z][\w \*]*?\**)(bpf_\w+)\((.*?)\)$", docs, flags=re.M)
seen = {}
for i in range(1, len(parts), 4):
    name, args, body = parts[i + 1][4:], parts[i + 2], parts[i + 3]
    args = [a for a in args.split(",") if a.strip() not in ("void", "...")]
    seen[name] = (len(args), "change the underlying" in body.replace("\n * \t\t", " "))
for name, number in sorted(numbers.items(), key=lambda x: x[1]):
    if number:
        n, moves = seen[name]
        print(number, name, n, "moves" if moves else "-", sep="\t")

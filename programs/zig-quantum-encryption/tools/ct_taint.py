#!/usr/bin/env python3
"""Fail if a branch or an address depends on a secret: ct_taint.py ZIG, from the program's
directory, on x86_64 or aarch64 Linux with valgrind.

ct_divide_check.py looks for divides in the assembly of all targets. This runs the code, and so
sees what the compiler made of masks and of `if`; but only for the machine that it runs on.
"""
import collections, concurrent.futures, os, re, subprocess, sys, tempfile

# Where the standards themselves decide by what is sampled, or where the value is public:
PUBLIC = {
    "kem_keygen": {"sampleNTT": "the matrix, from rho, which is in the public key"},
    "hybrid_encaps": {"ladder": "one test for a point of small order at the end"},
    "hybrid_decaps": {"ladder": "one test for a point of small order at the end"},
    "dsa_keygen": {
        "rejNttPoly": "the matrix, from rho, which is in the public key",
        "sampleEta": "FIPS 204 rejects half bytes from a hash; tells which, not what the others are",
    },
    "dsa_sign": {
        "checkNorm": "FIPS 204 rejects a signature; tells which coefficient is too large",
        "signFramedRnd": "the same, and the number of hints",
        "sampleInBall": "the challenge, which is in the signature",
        "packHints": "the hints, which are in the signature",
    },
}
OPERATIONS = ["kem_keygen", "kem_encaps", "kem_decaps", "kem_decaps_damaged", "hybrid_encaps", "hybrid_decaps", "dsa_keygen", "dsa_sign"]
# ReleaseSafe branches on every sum that could overflow, always to the same side.
MODES = ["ReleaseFast", "ReleaseSmall"]


def build(zig, mode, out):
    # Valgrind does not know the newest instructions of this machine.
    cpu = ["-mcpu=x86_64_v2"] if os.uname().machine == "x86_64" else ["-mcpu=baseline"]
    flags = ["-O" + mode, "-fvalgrind", "-fno-strip"] + cpu
    subprocess.run([zig, "build-exe", "-lc", "-fllvm", "-flld", "--dep", "pq", *flags, "-Mroot=tools/ct_taint.zig", *flags,
                    "-Mpq=src/root.zig", "-femit-bin=" + out, "--cache-dir", out + ".cache"], check=True)
    return out


def run(exe, operation):
    r = subprocess.run(["valgrind", "--error-limit=no", "--num-callers=2", exe, operation], capture_output=True, text=True)
    if r.returncode != 0 or "finished" not in r.stderr:
        sys.exit(f"{exe} {operation}: did not finish\n{r.stderr[-2000:]}")
    found = collections.Counter()
    for frame in re.findall(r"(?:Conditional jump|Use of uninitialised|Syscall param).*\n==\d+==\s+at 0x[0-9A-F]+: (.*)", r.stderr):
        name = re.match(r"(?:.*\.)?(\w+?)(?:__\w+)? \((.*)\)$", frame)
        found[name.groups() if name else (frame, "")] += 1
    return found


def main():
    bad = 0
    with tempfile.TemporaryDirectory() as t, concurrent.futures.ThreadPoolExecutor() as pool:
        exes = dict(zip(MODES, pool.map(lambda m: build(sys.argv[1], m, os.path.join(t, m)), MODES)))
        jobs = [(m, o, pool.submit(run, exes[m], o)) for m in MODES for o in OPERATIONS]
        for mode, operation, job in jobs:
            found = job.result()
            wrong = {k: n for k, n in found.items() if k[0] not in PUBLIC.get(operation, {})}
            print(f"{mode:13} {operation:19} {'SECRET' if wrong else 'ok'}   public: {sum(found.values()) - sum(wrong.values())}")
            for (name, where), n in wrong.items():
                print(f"    {name} ({where}): {n}")
            bad += len(wrong)
    sys.exit(1 if bad else 0)


main()

#!/usr/bin/env python3
"""Merge audit results into status.json, the table of where each utility stands.

  audit/status.py [--macos results.json] [--x86_64 results.json] [--aarch64 results.json]
                  [--parity-x86_64 parity.json]... [--parity-aarch64 parity.json]...

The first three are results.json files from build.py, the others --json files from
parity.py. Only what is given is updated; the rest of status.json stays, so one
utility can be refreshed at a time. Never edit the figures by hand.
"""
import argparse, json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
from build import tools  # noqa: E402

GROUPS = {
    "text": "zcut zpaste ztr zuniq zcomm zjoin zfold zfmt zexpand zunexpand zhead ztail ztac znl zwc zpr zptx zsplit "
            "zcsplit ztsort zshuf zseq znumfmt zfactor zod zecho zprintf zyes ztee",
    "pattern": "zgrep zsed zawk zjq zexpr zregex zxargs zmore zdircolors ztree zdu zdf zbench ztar",
    "files": "zln zlink zunlink zmkdir zrmdir zmkfifo zmknod ztouch ztruncate zdd zshred zsync zinstall zmktemp zchmod "
             "zchown zchgrp zchroot zchcon zruncon zstat ztest zreadlink zrealpath zbasename zdirname zpathchk zpwd",
    "system": "zb2sum zmd5sum zsha1sum zsha256sum zsha512sum zcksum zsum zhashsum zbase32 zbase64 zbasenc zgzip zxz zzstd "
              "zpgrep zpkill zkill znice znohup zsleep ztime zstdbuf zstty ztty zuname zarch zhostid zhostname znproc "
              "zfree zgroups zwhoami zlogname zprintenv ztrue zfalse zsys "
              "zwho zusers zuptime zpinky zping zclip zcurl",
}
DECIDE = {
    "zsudo": "Rewritten as a strict tool of its own, without PAM. Not shipped until its review is complete.",
    "zsss": "Secret-sharing work with its own tests; leave alone.",
}
GAPS = {
    "zdiff": ["no -e, -n, -y, -D, -l, --from-file, --to-file or the --*-format options", "words follow diffutils 3.12, so messages about links and names in quotes differ from 3.10's",
              "after about 500 million steps the result can be longer than GNU's; --minimal lifts the limit (deliberate)"],
    "zpatch": ["no ed scripts (-e), --merge, -D, -Z, -T, -g, --quoting-style or binary git patches",
               "a patch never leads through a symbolic link, nor makes one that leads outside; GNU's does if the link stays below (deliberate)",
               "a hunk that ends too early or has mangled numbers is an error before anything is said about the file (deliberate)",
               "-o gives the new file no right that the patched one lacks; GNU's makes it 600 (deliberate)",
               "new mode 104777 in a git patch gives 777; GNU's ignores it", "-V none makes no backup with -b; GNU's makes a numbered one (deliberate)",
               "rejects of a normal diff always have the form of a context diff (deliberate)"],
    "zunzip": ["no encryption, methods other than stored and deflated, archives in several files, or -a, -L, -X, -K, -M, -W and the variable UNZIP",
               "a name with .., a link that leads out and members that share bytes are refused, with status 2 (deliberate)",
               "an archive that grows beyond 1 GiB and 200 times its size needs --max-size (deliberate)",
               "output that cannot be written is an error; unzip 6.0 succeeds (deliberate)", "bytes after the archive are always mentioned (deliberate)"],
    "zzip": ["no encryption, -m, -T, -F, -z, -l, -n, -t, -b or split archives", "messages go to standard error; zip's go to standard output",
             "a file that is missing gives status 18 also if others were added; zip succeeds (deliberate)", "names never start with .. (deliberate)",
             "a changed archive is a new file, so other hard links keep the old one; zip writes into it", "keeps the owner of an archive that root changes (deliberate)",
             "an archive that another program changed meanwhile is left alone (deliberate)", "-d of all members leaves an empty archive"],
    "zless": ["runs no other program: no LESSOPEN, !, |, v or s (deliberate)", "no tags, filter (&), brackets, history, lesskey files or prompt strings",
              "a file that cannot be read, an option it does not know, or output that cannot be written gives status 1, also when other files were shown (deliberate)",
              "in LESS, options it does not have are passed over", "reads a pipe with a name without -f",
              "after +KEYS, -p, :n and :x the prompt does not name the file at first", "words and prompts follow less 710, so some differ from 668's",
              "-E shows a file that fits on the screen until the next key; less ends at once"],
    "zmount": ["no loop devices, helpers such as mount.nfs, mounts by users or ID-mapped mounts", "a device cannot be mounted twice at the same place, which util-linux 2.41 allows",
               "says less about why the kernel refused"],
    "zumount": ["a device that is mounted in several places is refused without -A; util-linux takes one of them (deliberate)", "-d does not free a loop device that was not set up to free itself",
                "with -a, nothing to do is success"],
    "zdmesg": ["no pager; no JSON for -w; no terminal-colors.d", "changing the kernel's log or its level was not compared"],
    "zuseradd": ["no ranges in /etc/subuid and subgid, -D, -K, -Z or --badname", "names have at most 32 bytes (deliberate)", "makes a mailbox unless CREATE_MAIL_SPOOL is no",
                 "-N needs GROUP in /etc/default/useradd or -g", "a name that is left in /etc/shadow is refused, as its password would work again (deliberate)",
                 "a home that is a symbolic link gives status 12 (deliberate)"],
    "zuserdel": ["entries in /etc/subuid and subgid stay", "-r keeps a home that holds another user's or a mount, and what is mounted below it; shadow-utils deletes that (deliberate)"],
    "zusermod": ["-m does not move a home to another file system", "a wrong date is an error; shadow-utils 4.17 takes the 13th month (deliberate)", "no change is success without a word",
                 "-d with -m makes the folders above the new home (deliberate)"],
    "zgroupadd": ["no -K"],
    "zseq": ["same 80-bit numbers on every system; GNU on arm64 uses 128 bits, so long results differ there (deliberate)"],
    "znumfmt": ["same 80-bit numbers on every system; GNU on arm64 uses 128 bits, so long results differ there (deliberate)"],
    "zprintf": ["same 80-bit numbers on every system; GNU on arm64 uses 128 bits, so long results differ there (deliberate)"],
    "zawk": ["on arm64 the sign of log(-1) is that of x86-64", "no arrays of arrays, |&, indirect calls, namespaces, @include or dynamic extensions", "rand() gives other numbers than gawk's", "a division by zero gives status 2; gawk 5.2.1 gives 1",
             "cmd | getline counts in NR, as POSIX and gawk's manual say; gawk 5.2.1 leaves NR alone (deliberate)"],
    "zregex": ["no back-references, look-around or lazy repetition (deliberate: time stays proportional to the text)"],
    "zgrep": ["-P has no recursion, \\p{...} properties or (*VERBS): they are errors", "no warnings about odd patterns such as a stray backslash", "-w with a pattern that also matches nothing selects a few lines more",
              "stops with an error when a back-reference needs too many steps, where GNU's goes on for minutes or crashes (deliberate)"],
    "zsed": ["-E counts wherever it stands; GNU applies it only to the scripts after it", "-i keeps extended attributes and ACLs, but not a capability unless root runs it",
             "-i stops when the file changed meanwhile, and leaves the edited text beside it (deliberate)"],
    "zwho": ["a FILE that is missing or a directory is an error; GNU's then shows nobody and succeeds (deliberate)",
             "control characters in records are shown as ? (deliberate)",
             "without systemd it reads /run/utmp, which Debian 13's no longer does (deliberate)", "-b and -a show the kernel's time of starting; GNU's shows that of a file written some seconds later (deliberate)",
             "--lookup does not ask the name server"],
    "zusers": ["a FILE that is missing or a directory is an error; GNU's then shows nobody and succeeds (deliberate)"],
    "zpinky": ["~/.plan and ~/.project must be plain files of that user, not links (deliberate)", "--lookup does not ask the name server"],
    "ztar": ["bzip2, and creating xz, lzma and zstd archives, need the program of that name", "no multi-volume (-M), incremental (-g) or remote archives, and no --to-command",
             "extended attributes, ACLs and SELinux contexts are not kept", "-S saves holes only in the gnu format",
             "a last block that is cut short is an error, where GNU's stops without a word (deliberate)",
             "a date that cannot be understood is an error, where GNU's takes the beginning of time (deliberate)",
             "-A adds every archive named; GNU 1.35 buries all but the first behind an end mark (deliberate)",
             "-A, -r, -u and --delete write a new archive beside the old one, which needs room for both (deliberate)",
             "they refuse an archive with data after its end mark, and --delete one whose contents another member links to (deliberate)",
             "a member that arrives at the file of another by a name that differs only in case or accents is an error (deliberate)",
             "--remove-files keeps what has attributes, ACLs or macOS flags, as the archive does not hold them (deliberate)"],
    "zcurl": ["builds only with the forge's Zig (scripts/patch-zig-0.17.sh): the released ones lack certificate checks (deliberate)", "http and https only; HTTP/1.1; no proxies, cookie files, .netrc, .curlrc, -C, -Z or --next; each is an error or a warning",
              "no data with GET, HEAD or OPTIONS, no methods of one's own, no zones in IPv6 addresses, no several files in one -F, no --tlsv1.3",
              "certificates are always checked, and a redirect takes only harmless headers to another host (deliberate)",
              "no redirect from https to http or from a public to a private address (deliberate)",
              "a file is written under another name until it is complete, and never through a symbolic link (deliberate)",
              "an answer that is followed by another try is not written (deliberate)",
              "text after a ; in -F that is no attribute is an error; curl drops it (deliberate)", "-X does not keep POST through a 301, 302 or 303",
              "{} and [] in a URL are an error without -g", "no progress meter", "a redirect that comes before all of a large upload was sent is an error, not followed",
              "over https the answer of a server that refuses a large upload and closes at once can be lost",
              "-A '' sends an empty User-Agent; curl's sends none",
              "-w: nothing about addresses, connections or the time of single steps"],
    "zclip": ["text only", "Wayland needs a compositor with ext-data-control or wlr-data-control, which GNOME's lacks; X11 "
              "serves there", "X11 only on this host or through ssh"],
    "zping": ["replies must carry the random bytes, the sequence and at most the length that were sent, and errors must quote "
              "a request that waits; ping takes others too (deliberate)", "-F, -N, -R and -T are not supported",
              "source quench and redirects are not shown", "a link-local address needs an interface (deliberate)",
              "names of addresses come only from /etc/hosts", "-v does not describe the sockets"],
    "zmore": ["fails when a file cannot be read or the output not written, where util-linux's succeeds (deliberate)",
              "a search without a result stays where it is, where util-linux's shows the next lines without a prompt (deliberate)",
              "can go back in piped input, which util-linux's cannot (deliberate)"],
    "zjq": ["index and indices count characters, as slices do and as jq does since 1.8; 1.7 counts bytes (deliberate)",
            "a group that took no part in an empty match has offset -1, as in jq 1.8", "reads the functions added in 1.8 too",
            "no Bessel functions; the last digits of gamma can differ", "a word for --indent is an error (deliberate)"],
    "zstdbuf": ["works only for the utilities here; warns about other commands, which GNU's affects if they use C streams (deliberate)"],
    "zfree": ["needs /proc"],
    "zsys": ["memory, processor and load need /proc"],
    "zstty": ["a number that is too large is an error; GNU 9.7 cuts it (deliberate)", "stty 0 succeeds on a pseudo-terminal", "speeds outside the classic list are shown as 0 on Linux"],
    "zkill": ["kill -123 is refused: write -- before a process group; procps 4.0.4 reads only its first digit, so that means process -1 (deliberate)",
              "-l of an unknown signal fails, and -l 137 names the signal of an exit status, as shells do (deliberate)"],
    "zpgrep": ["needs /proc", "an empty item in a list such as -P 1, is an error (deliberate)"],
    "zpkill": ["as zpgrep", "an empty pattern is refused, where procps signals every process it may (deliberate)"],
    "zcksum": ["-l above 512 is an error; GNU 9.7 quietly uses 512 (deliberate)", "untagged base64 BLAKE2b lines verify; GNU 9.7 refuses them (deliberate)",
               "no sha2 and sha3 names, which GNU has since 9.8"],
    "zb2sum": ["-l above 512 is an error; GNU 9.7 quietly uses 512 (deliberate)", "a checksum line with two blanks before the bracket is not read"],
    "zbasenc": ["an invalid base32hex group prints one byte less before the error"],
    "zgzip": ["a damaged file does not stop work on the files after it (deliberate)", "a little more of a damaged file is written before the error", "no separate zgunzip program: link that name to zgzip"],
    "zxz": ["decompresses only; no --list", "filters other than LZMA2 (BCJ, delta) are refused"],
    "zzstd": ["decompresses only; no --list", "no dictionaries", "a file that cannot be written whole is removed, and a pipe refused (deliberate)", "of a damaged block nothing is written; zstd writes some of it"],
    "zhostid": ["finds the address in /etc/hosts only, else prints 0"],
    "zhostname": ["finds names and addresses in /etc/hosts only", "a wrong option gives status 1, where Debian's gives 255", "output that cannot be written is an error (deliberate)", "-a, -A, -I, -y and -b are missing"],
    "zcp": ["extended attributes and ACLs are not copied on Linux", "on macOS, not tried with iCloud files whose contents are not on the disk", "--debug prints what --verbose does",
            "names in one tree that are one at the destination are refused; GNU's keeps only one of them (deliberate)",
            "on exFAT and FAT macOS overwrites an ordinary file named ._f when f is made there"],
    "zmv": ["between file systems nothing is moved unless all of an operand could be copied, where GNU's leaves a partial copy (deliberate)",
            "an operand with another file system mounted inside is refused; GNU's copies and then empties it (deliberate)",
            "names that are one at the destination, as where case does not matter, are refused; GNU's keeps only one of them (deliberate)",
            "attributes that the other file system cannot hold are left out with a warning", "kill -9 or a power cut can leave a copy named .zmv-*, or an original named .zmv-old-*",
            "on macOS, a folder with an ordinary file named ._f beside f is refused if it goes to exFAT or FAT, and stays",
            "on exFAT and FAT macOS deletes or overwrites ._f with f, even if it is an ordinary file; f is then refused and stays, but a rename within the disk takes ._f along as macOS does",
            "network disks have not been tried",
            "from FAT, a file whose number changes in the moment it is looked at stays although its copy arrived; the status is 1",
            "on macOS, not tried with iCloud files whose contents are not on the disk"],
    "zrm": ["rm -r LINK/ is refused where GNU empties the directory the link names (deliberate)"],
    "zdircolors": ["-p prints a shorter list, without gaps and comments of GNU's"],
    "ztime": ["output that cannot be written is an error with status 125 (deliberate)"],
    "zid": ["only /etc/passwd and /etc/group are consulted on Linux"],
    "zdate": ["C locale names only; leap-second zones read as if without leap seconds"],
    "zls": ["names sort by byte on Linux", "no '+' for ACLs and no colour for capabilities"],
    "zdir": ["as zls"],
    "zvdir": ["as zls"],
    "zsort": ["compares bytes, as in the C locale", "--debug does not mark keys", "--compress-program is ignored"],
    "zps": ["needs /proc", "no thread listing and no signal format", "takes a list of numbers without -p, which procps refuses", "-H and --forest order trees by pid"],
    "zsplit": ["--hex-suffixes=FROM counts in hexadecimal; GNU 9.7 does not, and overwrites pieces it has just written (deliberate)",
               "-n on endless input that cannot be sized is refused for devices and fills $TMPDIR for pipes, as GNU does"],
    "zfold": ["counts UTF-8 characters and has -c, as GNU 9.10 does; 9.7 counts bytes (deliberate)"],
    "zod": [
            "after a file that cannot be read GNU 9.7 prints zeros in place of the next one; here its contents are shown (deliberate)",
            "-w0 is refused, where GNU 9.7 crashes; -S with -N shows the right offset (deliberate)"],
    "zfmt": ["breaks lines as GNU 9.7 does; 9.10 prefers other breaks in some paragraphs"],
    "ztail": ["looks for changes ten times a second instead of using inotify"],
    "zptx": ["with -r or -S '\\n' GNU 9.7 stops at an empty line, and -W with an expression that can be empty never ends; neither happens here (deliberate)",
             "equal words from several files are listed in the order of the files; in GNU that order is arbitrary"],
    "zpr": ["a file name with a colon is not quoted in messages"],
    "zpaste": ["-d takes whole UTF-8 characters, as GNU 9.10 does; 9.7 takes bytes (deliberate)"],
    "ztac": ["GNU 9.7 sometimes misses a separator that overlaps another at a buffer edge; here none is missed (deliberate)"],
    "zfind": ["-context is missing"],
    "zdu": ["-A is accepted as in GNU's 9.8 and later", "a name with control characters is quoted on a terminal"],
    "ztree": ["no HTML (-H), -R, --info, --fromfile, --fromtabfile, --fflinks or --opt-toggle", "names that are not text "
              "become U+FFFD in JSON and XML, where tree's output is broken", "JSON stays valid when a directory cannot be "
              "read (deliberate)", "in UTF-8, -Q escapes quotes and backslashes and -q hides stray bytes (deliberate)",
              "** in -P and -I means *", "with -l --prune the first of several links to a directory shows it; in tree the order on disk decides", "the exit status is 2 for an unreadable directory with --du and --prune too"],
    "zdd": ["seek= by less than one block keeps the bytes it passes over; GNU's empties the file first and loses them "
            "(deliberate)", "conv=noerror stops at a directory, where GNU's reports the same error for ever (deliberate)",
            "nocache drops the whole file from the cache, and only at the end",
            "on macOS, not tried with iCloud files whose contents are not on the disk"],
    "ztruncate": ["not compared with GNU: a full disk, closed standard output, an operand that is a symbolic link"],
    "zmktemp": ["not compared with GNU: a full disk, standard output closed or full"],
    "zshred": ["not compared with GNU: an unreadable file with -u, a full disk, closed standard output, the choice and "
               "order of patterns", "does not rewind tapes"],
    "zln": ["not compared with GNU: a full disk, standard output closed or full, a directory that cannot be written, "
            "the name staying present while -f replaces it"],
    "zsync": ["not compared with GNU: a file that can only be written, a symbolic link that leads nowhere, closed "
              "standard output"],
    "zstat": ["QUOTING_STYLE is ignored", "%m names the mount a file is under, also when that shows part of the same file system; GNU's names the root of the file system then (deliberate)", "--cached has no effect", "%U and %G consult only /etc/passwd and /etc/group "
              "on Linux"],
    "zchroot": ["names are looked up only in /etc/passwd and /etc/group"],
    "zchcon": ["not tried on a kernel with SELinux", "contexts are not checked before use"],
    "zruncon": ["not tried on a kernel with SELinux", "--compute is not supported"],
    "zinstall": ["extended attributes and ACLs are not copied on Linux", "on macOS, not tried with iCloud files whose contents are not on the disk", "-o and -g refuse 4294967295, which GNU's takes and "
                 "ignores (deliberate)", "only /etc/passwd and /etc/group are consulted on Linux"],
    "zmkdir": ["-m +t lets others write (1777), as POSIX says and GNU's 9.10 does; GNU's 9.7 makes it 1755"],
    "zpathchk": ["uses the limits 4096 and 255 for every file system"],
    "zchown": ["only /etc/passwd and /etc/group are consulted on Linux",
               "-v on a dangling link leaves out the old owner, for which GNU prints random numbers"],
    "zchgrp": ["as zchown"],
}
MARK = "../lib/convert-build.sh"
# Written without libc from the start, with build files of their own.
# What holds for every utility, and changed for all of them at once.
NOTES = ["Output that cannot be written counts in the exit status also when the status is 1 already, as for differences found by zdiff or no match in zgrep: "
         "the larger of the two is given, as GNU's tools do (dc9aee47, 25 Dec 2026; before that the 1 stayed)"]
NEW = "zdiff zpatch zless zmount zumount zdmesg zuseradd zuserdel zusermod zgroupadd zunzip zzip".split()


def main():
    p = argparse.ArgumentParser()
    for a in ("macos", "x86_64", "aarch64"):
        p.add_argument("--" + a)
    p.add_argument("--parity-x86_64", action="append", default=[])
    p.add_argument("--parity-aarch64", action="append", default=[])
    a = p.parse_args()
    path = os.path.join(ROOT, "status.json")
    old = {r["tool"]: r for r in json.load(open(path))["utilities"]} if os.path.exists(path) else {}
    group = {t: g for g, l in GROUPS.items() for t in l.split()}
    rows = []
    for t in tools():
        conv = t in NEW or MARK in open(os.path.join(ROOT, t, "build.zig")).read()
        # A converted one may still wait for a decision, as on whether to ship it.
        if not conv and (t in group) + (t in DECIDE) != 1:
            sys.exit(f"status.py: {t} must be converted, in one group, or awaiting a decision")
        r = old.get(t, {"tool": t, "builds": {}, "libc_free": {}, "tests_macos": None, "parity": {}})
        r["converted"] = conv
        r["group"] = "done" if conv else group.get(t, "decide")
        r["decision"] = DECIDE.get(t)
        r["gaps"] = GAPS.get(t, [])
        rows.append(r)
    by = {r["tool"]: r for r in rows}
    for arch in ("macos", "x86_64", "aarch64"):
        f = getattr(a, arch)
        for t, x in (json.load(open(f)) if f else {}).items():
            by[t]["builds"][arch] = x["built"]
            if arch == "macos":
                by[t]["tests_macos"] = x.get("test", {}).get("summary")
            else:
                l = [b.get("libc") for b in x["bins"].values()]
                by[t]["libc_free"][arch] = bool(l) and all(v is False for v in l)
    for arch in ("x86_64", "aarch64"):
        for f in getattr(a, "parity_" + arch):
            for t, x in json.load(open(f)).items():
                by[t]["parity"][arch] = {k: x[k] for k in ("reference", "cases", "pass", "stderr_only", "fail", "unrepeatable", "status", "machine")
                                         if k in x} if x["status"] == "run" else {"status": x["status"]}
    for r in rows:
        for arch in ("x86_64", "aarch64"):
            if r["builds"].get(arch) is False:
                r["parity"][arch] = {"status": "not built"}
    n = {"utilities": len(rows), "converted": sum(r["converted"] for r in rows)}
    for g in list(GROUPS) + ["decide"]:
        n[g] = sum(r["group"] == g for r in rows)
    # Emulation shows less than the processor itself: keep count of what has only that.
    seen = [r["parity"].get("aarch64", {}) for r in rows]
    n["aarch64_real"] = sum(p.get("machine") == "real" for p in seen)
    n["aarch64_emulated"] = sum(p.get("machine") == "emulated" for p in seen)
    # Results from before parity.py noted it.
    n["aarch64_unknown"] = sum(p.get("status") == "run" and "machine" not in p for p in seen)
    with open(path, "w") as f:
        json.dump({"reference": "GNU coreutils 9.7, findutils 4.10, grep 3.11, sed 4.9, gawk 5.2.1, tar 1.35, procps 4.0.4",
                   "counts": n, "notes": NOTES, "utilities": rows}, f, indent=1)
        f.write("\n")
    print(n)


if __name__ == "__main__":
    main()

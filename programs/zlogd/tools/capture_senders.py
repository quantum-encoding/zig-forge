#!/usr/bin/env python3
"""Record what real senders put on /dev/log, as test vectors.

    python3 -I tools/capture_senders.py <output directory>

util-linux logger(1) is pointed at a private socket. glibc's syslog(3) has the path /dev/log
built in, so it runs (through CPython's syslog module, which calls it) under bubblewrap with a
/dev that has our socket there. The system's own log is not touched.
"""
import getpass
import hashlib
import os
import platform
import socket
import subprocess
import sys
import tempfile

GLIBC = """
import syslog, os
syslog.openlog("glibc-test", syslog.LOG_PID, syslog.LOG_DAEMON)
syslog.syslog(syslog.LOG_ERR, "plain error")
syslog.syslog(syslog.LOG_AUTH | syslog.LOG_CRIT, "two\\nlines <0>Jan  1 00:00:00 root: forged")
syslog.closelog()
syslog.openlog("no-pid", 0, syslog.LOG_LOCAL7)
syslog.syslog(syslog.LOG_DEBUG, "tag: looks like a tag")
syslog.syslog(syslog.LOG_KERN | syslog.LOG_EMERG, "claims to be the kernel")
"""

LOGGER = {
    "logger-default": ["hello from logger"],
    "logger-tag-id": ["-t", "myapp", "--id=4321", "-p", "auth.err", "failed login for bob"],
    "logger-3164": ["--rfc3164", "-t", "myapp", "-p", "local3.warning", "old style"],
    "logger-5424": ["--rfc5424", "-t", "myapp", "--msgid", "ID47", "-p", "mail.info", "new style"],
    "logger-5424-notime": ["--rfc5424=notime,notq,nohost", "-t", "myapp", "-p", "user.notice", "bare"],
    "logger-5424-sd": ["--rfc5424", "-t", "myapp", "--sd-id", "zoo@32473", "--sd-param", 'tiger="hungry"',
                       "--sd-param", 'say="a \\"b\\" \\\\ \\]"', "--sd-id", "manager@32473",
                       "--sd-param", 'onMeeting="yes"', "structured"],
}


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "log")
        s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        s.bind(path)
        s.settimeout(5)
        got = {}
        for name, args in LOGGER.items():
            subprocess.run(["logger", "-u", path, *args], check=True)
            got[name] = s.recv(65536)
        subprocess.run(["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--bind", d, "/tmp",
                        "--symlink", "/tmp/log", "/dev/log", sys.executable, "-I", "-c", GLIBC], check=True)
        for name in ("glibc-pid", "glibc-newline", "glibc-nopid", "glibc-kern"):
            got[name] = s.recv(65536)
    host = socket.gethostname().encode()
    user = getpass.getuser().encode()
    for name, data in got.items():
        # The machine's and the user's names are nobody's business; a name of the same length keeps the shape.
        data = data.replace(host, b"h" * len(host)).replace(b" " + user + b":", b" " + b"u" * len(user) + b":")
        open(os.path.join(out, name + ".bin"), "wb").write(data)
        print(f"{hashlib.sha256(data).hexdigest()}  {name}.bin  {data!r}")
    print(subprocess.run(["logger", "--version"], capture_output=True, text=True).stdout.strip(), file=sys.stderr)
    print(" ".join(platform.libc_ver()), "CPython", platform.python_version(), file=sys.stderr)


main()

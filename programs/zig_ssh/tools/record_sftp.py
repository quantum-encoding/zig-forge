#!/usr/bin/env python3
"""Records what OpenSSH's sftp and sftp-server say to each other.

record_sftp.py OPENSSH_PREFIX OUT_DIR writes sftp.client and sftp.server.
"""
import os, pathlib, subprocess, sys, tempfile, threading

if sys.argv[1] == "relay":
    server = subprocess.Popen([sys.argv[2]], stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def copy(source, to, log):
        with open(log, "wb") as f:
            while data := os.read(source, 65536):
                f.write(data)
                os.write(to, data)

    back = threading.Thread(target=copy, args=(server.stdout.fileno(), 1, sys.argv[3] + "/sftp.server"))
    back.start()
    copy(0, server.stdin.fileno(), sys.argv[3] + "/sftp.client")
    server.stdin.close()
    back.join()
    sys.exit(server.wait())

prefix, out = (pathlib.Path(x).resolve() for x in sys.argv[1:3])
d = pathlib.Path(tempfile.mkdtemp(prefix="sftp."))
(d / "file").write_bytes(b"0123456789" * 10)
(d / "sub").mkdir()
wrapper = d / "relay"
wrapper.write_text(f"#!/bin/sh\nexec {sys.executable} {pathlib.Path(__file__).resolve()} relay {prefix}/libexec/sftp-server {out}\n")
wrapper.chmod(0o755)
script = f"""cd {d}
put -p file copy
get -p copy {d}/back
put -f file synced
ls -l
rename copy moved
ln moved hard
ln -s target link
chmod 600 moved
chown -h {os.getuid()} link
mkdir made
rmdir made
rm moved
-get nothing
"""
subprocess.run([prefix / "bin/sftp", "-q", "-b", "-", "-D", wrapper], input=script.encode(), check=True, stdout=subprocess.DEVNULL, cwd=d)

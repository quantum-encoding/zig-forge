#!/bin/bash
# others.sh BIN: our client against dropbear, dropbear's client and paramiko against our server.
B=$1; PY=${PYTHON:-python3}; D=$(mktemp -d "$HOME/others.XXXXXX"); U=$(id -un); mkdir "$D/home"; export HOME=$D/home; trap 'kill $(jobs -p) 2>/dev/null' EXIT
ok() { if [ "$2" = "$3" ]; then echo "ok $1"; else echo "FAILED $1: '$2' is not '$3'"; fi; }
ssh-keygen -q -t ed25519 -N "" -f "$D/host"; ssh-keygen -q -t ed25519 -N "" -f "$D/user"
dropbearconvert openssh dropbear "$D/host" "$D/host.db" 2>/dev/null; dropbearconvert openssh dropbear "$D/user" "$D/user.db" 2>/dev/null
"$B/zig-ssh-serve" "$D/host" "$D/user.pub" secret > "$D/port" 2>"$D/serve.log" & sleep .5; P=$(cat "$D/port")
PATH=$PATH:/usr/sbin
# dropbear is mostly built without GCM.
for c in $(dbclient -c help x 2>&1 | grep -oE 'chacha20-poly1305@openssh.com|aes256-gcm@openssh.com' | sort -u); do
  ok "dbclient, $c" "$(dbclient -y -y -c $c -i "$D/user.db" -p "$P" "$U@127.0.0.1" 'echo hello' 2>"$D/err" </dev/null | tr -d '\r\n')" "$($B/zssh --batch --no-agent -i "$D/user" --accept-new -p "$P" "$U@127.0.0.1" 'echo hello' 2>/dev/null </dev/null | tr -d '\r\n')"
done; tail -2 "$D/err"
$PY - "$P" "$D/user" "$U" <<'P'
import sys, paramiko
c = paramiko.SSHClient(); c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
c.connect("127.0.0.1", int(sys.argv[1]), sys.argv[3], key_filename=sys.argv[2], allow_agent=False, look_for_keys=False)
i, o, e = c.exec_command("echo hello"); print("paramiko", paramiko.__version__, o.read(), o.channel.recv_exit_status(), c.get_transport().remote_cipher)
P
mkdir -p "$D/home/.ssh"; cp "$D/user.pub" "$D/home/.ssh/authorized_keys"; chmod 700 "$D/home/.ssh"; chmod 600 "$D/home/.ssh/authorized_keys"
dropbear -F -E -r "$D/host.db" -p 127.0.0.1:22990 -P "$D/pid" -D "$D/home/.ssh" 2>"$D/db.log" & sleep .5
ok "zssh to dropbear" "$("$B/zssh" --batch --no-agent -i "$D/user" --accept-new -p 22990 "$U@127.0.0.1" 'echo hello; exit 0' 2>"$D/err" </dev/null)" hello; cat "$D/err"; tail -3 "$D/db.log"

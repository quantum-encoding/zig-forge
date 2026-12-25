#!/bin/bash
# Records testdata/recordings from a real OpenSSH: record.sh BIN OPENSSH_PREFIX OUT_DIR
# An ordinary user, 127.0.0.1, high ports, keys made for this run; nothing from ~/.ssh.
set -euo pipefail
BIN=$1 O=$2 OUT=$3
D=$(mktemp -d); PIDS=()
trap 'for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done' EXIT
mkdir -p "$OUT"
"$O/bin/ssh-keygen" -q -t ed25519 -N '' -C recorded -f "$D/host"
cat > "$D/sshd_config" <<X
ListenAddress 127.0.0.1
HostKey $D/host
PidFile none
AuthorizedKeysFile none
X
port=22301
for m in mlkem768x25519-sha256 curve25519-sha256; do
  for c in chacha20-poly1305@openssh.com aes256-gcm@openssh.com; do
    name="$m.${c%@*}"
    "$O/sbin/sshd" -D -e -f "$D/sshd_config" -p $port 2>"$D/sshd.log" & PIDS+=($!)
    sleep 0.3
    "$BIN" client $port "$m" "$c" "$OUT/server.$name" || { cat "$D/sshd.log"; exit 1; }
    port=$((port + 1))
    "$BIN" server $port "$m" "$c" "$OUT/client.$name" & rec=$!; PIDS+=($rec)
    sleep 0.3
    env -u SSH_AUTH_SOCK HOME="$D" "$O/bin/ssh" -F none -p $port -oUserKnownHostsFile=/dev/null -oGlobalKnownHostsFile=/dev/null \
      -oStrictHostKeyChecking=no -oIdentityFile=none -oBatchMode=yes nobody@127.0.0.1 2>"$D/ssh.log" || true
    wait $rec || { cat "$D/ssh.log"; exit 1; }
    port=$((port + 1))
  done
done
cp "$D/host.pub" "$OUT/host.pub"
"$O/bin/ssh" -V 2>"$OUT/VERSION"
ls -l "$OUT"

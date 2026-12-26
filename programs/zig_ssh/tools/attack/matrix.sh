#!/bin/bash
# matrix.sh BIN OPENSSH [WORKERS]: states.py against OpenSSH's sshd and our test server.
B=$1 O=$2 N=${3:-12}; H=$(cd "$(dirname "$0")" && pwd); D=$(mktemp -d); trap 'kill $(jobs -p) 2>/dev/null' EXIT
"$O/bin/ssh-keygen" -q -t ed25519 -N "" -f "$D/host"; "$O/bin/ssh-keygen" -q -t ed25519 -N "" -f "$D/user"
A= Z=
for i in $(seq "$N"); do
  p=$((21000 + i)); printf '%s\n' "ListenAddress 127.0.0.1" "Port $p" "HostKey $D/host" "PidFile none" "AuthorizedKeysFile $D/user.pub" "StrictModes no" "PasswordAuthentication no" "KbdInteractiveAuthentication no" "MaxStartups 1000" "PerSourcePenalties no" "MaxAuthTries 7" > "$D/c$i"
  "$O/sbin/sshd" -D -e -f "$D/c$i" 2>/dev/null & A=$A,$p
  "$B/zig-ssh-serve" "$D/host" "$D/user.pub" secret > "$D/p$i" 2>/dev/null &
done; sleep 1; for i in $(seq "$N"); do Z=$Z,$(cat "$D/p$i"); done
"${PYTHON:-python3}" "$H/states.py" "${A#,}" "${Z#,}" "$D/user"

#!/usr/bin/env bash
# Starts an unprivileged sshd on 127.0.0.1:$2 with a throwaway key, for spikes against a local
# herdr. Usage: fixture-sshd.sh DIR PORT. Prints nothing secret. Stop with: kill "$(cat DIR/pid)".
set -euo pipefail
dir="$1"; port="$2"
mkdir -p "$dir"
[[ -f "$dir/hostkey" ]] || ssh-keygen -q -t ed25519 -N '' -f "$dir/hostkey"
[[ -f "$dir/userkey" ]] || ssh-keygen -q -t ed25519 -N '' -f "$dir/userkey"
cp "$dir/userkey.pub" "$dir/authorized_keys"
cat >"$dir/sshd_config" <<CFG
Port $port
ListenAddress 127.0.0.1
HostKey $dir/hostkey
PidFile $dir/pid
AuthorizedKeysFile $dir/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowStreamLocalForwarding yes
CFG
/usr/sbin/sshd -f "$dir/sshd_config" -E "$dir/sshd.log"
sleep 0.3
echo "sshd pid $(cat "$dir/pid") on 127.0.0.1:$port"

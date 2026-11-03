#!/usr/bin/env bash
# An unprivileged sshd on a free loopback port, for the UI tests. `$HOME` in its sessions is the fixture's
# own directory and authorized_keys lives there, so the real home is never touched. SFTP starts there too: sshd would
# otherwise start it in the account's real home, whatever `HOME` says, and a test that makes or deletes things there would be a disaster.
#
#   ui-fixture-sshd.sh start DIR     creates what is missing, starts, prints the port
#   ui-fixture-sshd.sh rekey DIR     stops, replaces the host key, starts again on the same port
#   ui-fixture-sshd.sh stop DIR
#   ui-fixture-sshd.sh fingerprint DIR
#   ui-fixture-sshd.sh herdr-link DIR       makes the local herdr binary visible in the fixture's home, if there is one
#   ui-fixture-sshd.sh herdr DIR ARGS...    runs it with the fixture's home, so with its config and sockets
#   ui-fixture-sshd.sh herdr-stop DIR       stops session nyatest there, if it runs
#   ui-fixture-sshd.sh herdr-fresh DIR      a new server there with nothing on it, and a home without what tests made
set -euo pipefail

command="$1"
dir="$2"

fingerprint() { ssh-keygen -lf "$dir/hostkey.pub" | awk '{print $2}'; }

stop() {
    [[ -f "$dir/pid" ]] || return 0
    pid="$(cat "$dir/pid")"
    # Only ever the process this fixture started, recognized by its own config path.
    if ps -o command= -p "$pid" 2>/dev/null | grep -qF "$dir/sshd_config"; then kill "$pid" 2>/dev/null || true; fi
    rm -f "$dir/pid"
}

start() {
    mkdir -p "$dir/home/.ssh"
    [[ -f "$dir/hostkey" ]] || ssh-keygen -q -t ed25519 -N '' -f "$dir/hostkey" -C fixture
    touch "$dir/home/.ssh/authorized_keys"
    [[ -f "$dir/port" ]] || python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])' >"$dir/port"
    cat >"$dir/sshd_config" <<CFG
Port $(cat "$dir/port")
ListenAddress 127.0.0.1
HostKey $dir/hostkey
PidFile $dir/pid
AuthorizedKeysFile $dir/home/.ssh/authorized_keys
StrictModes no
UsePAM no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AllowStreamLocalForwarding yes
SetEnv HOME=$dir/home
Subsystem sftp /usr/libexec/sftp-server -d $dir/home
UseDNS no
CFG
    /usr/sbin/sshd -f "$dir/sshd_config" -E "$dir/sshd.log"
    for _ in $(seq 1 50); do
        python3 -c "import socket,sys; socket.create_connection(('127.0.0.1',$(cat "$dir/port")),0.2)" 2>/dev/null && break
        sleep 0.1
    done
    cat "$dir/port"
}

herdr_binary() { echo "${NYA_HERDR:-$HOME/.local/bin/herdr}"; }

# With a clean environment. This script may itself run inside a herdr pane, whose HERDR_* variables point at the
# real session. `--session` wins over them in the versions read, but nothing here should depend on that.
herdr_in_fixture() { # args...
    env -i HOME="$dir/home" PATH="/usr/bin:/bin" LANG=en_US.UTF-8 \
        perl -e 'alarm 20; exec @ARGV' "$dir/home/.local/bin/herdr" --session nyatest "$@"
}

case "$command" in
    start) start ;;
    herdr-link)
        [[ -x "$(herdr_binary)" ]] || { echo "no herdr binary" >&2; exit 3; }
        mkdir -p "$dir/home/.local/bin"
        ln -sf "$(herdr_binary)" "$dir/home/.local/bin/herdr"
        ;;
    herdr) shift 2; herdr_in_fixture "$@" ;;
    herdr-stop) [[ -x "$dir/home/.local/bin/herdr" ]] && herdr_in_fixture server stop >/dev/null 2>&1 || true ;;
    herdr-fresh)
        # A new server with nothing on it, and a home with only its hidden files, for a stage that must not see what the last
        # one made. Only this fixture's session and home. A test may have taken a folder's permissions away.
        chmod -R u+rwx "$dir/home" 2>/dev/null || true
        find "$dir/home" -mindepth 1 -maxdepth 1 ! -name '.*' -exec rm -rf {} +
        herdr_in_fixture server stop >/dev/null 2>&1 || true
        session="$dir/home/.config/herdr/sessions/nyatest"
        for _ in $(seq 1 50); do [[ -S "$session/herdr.sock" ]] || break; sleep 0.1; done
        rm -rf "$session"
        env -i HOME="$dir/home" PATH="/usr/bin:/bin" LANG=en_US.UTF-8 \
            "$dir/home/.local/bin/herdr" --session nyatest server >/dev/null 2>&1 </dev/null &
        for _ in $(seq 1 100); do [[ -S "$session/herdr.sock" ]] && exit 0; sleep 0.1; done
        echo "the fixture's server did not start" >&2
        exit 1
        ;;
    stop) stop ;;
    rekey)
        stop
        rm -f "$dir/hostkey" "$dir/hostkey.pub"
        start ;;
    fingerprint) fingerprint ;;
    *) echo "unknown command $command" >&2; exit 2 ;;
esac

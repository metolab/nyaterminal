# herdr endpoint spike

Two client-owned shells, "mac" (160x45) and "phone" (50x30), on herdr's stable endpoint protocol (generation 1), against a real
server. It answers whether a client of this kind can show one pane alone, hand a server from one device to another, and get `done`,
OSC 52 and colours natively. Results and decisions: `docs/BACKENDS.md`.

It is built inside a herdr checkout, so that the protocol types are herdr's own and a wrong guess at bincode cannot pass for a server
behaviour. Nothing of it ships.

```sh
git clone https://github.com/herdrdev/herdr.git && cd herdr && git checkout v0.9.5
cp /path/to/nyaterminal/Spikes/herdr-endpoint/spike_endpoint.rs src/
git apply /path/to/nyaterminal/Spikes/herdr-endpoint/main.rs.patch
ZIG=/path/to/zig-0.16.0/zig cargo build --release        # libghostty-vt needs Zig 0.16.0

# A server of its own: its own HOME (short, for the 104-byte socket path) and session. Never the real one.
H=/tmp/nsp; mkdir -p $H
env -i HOME=$H PATH=/usr/bin:/bin SHELL=/bin/bash TERM=xterm-256color ~/.local/bin/herdr --session nyaspike server &
env -i HOME=$H PATH=/usr/bin:/bin SHELL=/bin/bash TERM=xterm-256color SPIKE_HERDR=$HOME/.local/bin/herdr \
    target/release/herdr --session nyaspike spike-endpoint
env -i HOME=$H ~/.local/bin/herdr --session nyaspike server stop
```

`run-2026-11-06-herdr-0.9.5.log` is the run the design was decided on: the client built from v0.9.5, the server the installed 0.9.5,
both on this Mac, so the times have no network in them.

## Over SSH

`spike_ssh.rs` runs the clients on this Mac against a server on another machine. Every client speaks SSH through OpenSSH: the
exec bridge (`herdr remote-client-bridge` on a channel's stdio) or a stream-local forward of `herdr-client.sock`, the two shapes
the app has in libssh2. A second device gets its own TCP connection (`ControlPath=none`); the rest share one master.

```sh
# The remote server: its own HOME and session, a UTF-8 locale. Never the real one.
ssh lyn 'mkdir -p /tmp/nsp; (env -i HOME=/tmp/nsp LANG=C.UTF-8 PATH=/usr/bin:/bin SHELL=/bin/bash TERM=xterm-256color \
    setsid ~/.local/bin/herdr --session nyaspike server >/tmp/nsp/server.out 2>&1 &)'
ssh -o ControlMaster=yes -o ControlPath=/tmp/ctl-lyn -o ControlPersist=2h -fN lyn
ssh -o ControlPath=/tmp/ctl-lyn -O forward -L /tmp/fwd.sock:/tmp/nsp/.config/herdr/sessions/nyaspike/herdr-client.sock lyn
export SPIKE_CTL=/tmp/ctl-lyn SPIKE_HOST=lyn SPIKE_RHOME=/tmp/nsp SPIKE_SESSION=nyaspike SPIKE_FWD=/tmp/fwd.sock SPIKE_OUT=/tmp/spike-out
HOME=/tmp/nsp-local target/release/herdr spike-ssh          # the full pass
HOME=/tmp/nsp-local target/release/herdr spike-ssh again    # the second pass: stall, history, UTF-8 fixtures, raw frames
python3 compress.py $SPIKE_OUT                              # zlib per frame, as SSH compression flushes per packet
SPIKE_FIXTURE=surfaces-pattern-utf8.json cargo test --release --bin herdr spike_fidelity -- --nocapture
ssh lyn 'env -i HOME=/tmp/nsp ~/.local/bin/herdr --session nyaspike server stop'
```

Do not give `cargo` the spike's `HOME`: rustup then installs a toolchain into it.

- `run-2026-11-06-ssh-lyn-1.log`: the full pass against lyn (Debian, x86_64, herdr 0.9.5; SSH round trip 21.7 ms median). Its
  section 8 is void: a SIGSTOP on an OpenSSH mux client stalls nothing, since the master holds its file descriptors. The second
  pass repeats it on a connection of its own. Its section 2 had a second client attached; the second pass repeats it alone. In
  section 3 PageUp produced no bytes (herdr scrolled its history instead), so from there each key's line is the next key's.
- `run-2026-11-06-ssh-lyn-2.log`: the second pass.
- `fidelity-2026-11-06-utf8.log`: recorded surfaces and patches, through herdr's `BlitEncoder` into a fresh libghostty terminal and
  back to cells, compared at every step.

## The app's fixtures

`spike_ssh.rs` also holds the generators of the endpoint fixtures the Swift tests check against, so that a herdr update can be
checked by regenerating them with herdr's own types:

```sh
# Tests/Fixtures/endpoint/golden: bincode of ClientMessage and ServerMessage values
NYA_GOLDEN_OUT=/path/to/nyaterminal/Tests/Fixtures/endpoint/golden cargo test --release --bin herdr nya_golden -- --nocapture
# Tests/Fixtures/endpoint-vt: BlitEncoder's bytes for recorded and synthetic frames
NYA_FIXTURE=$SPIKE_OUT/surfaces-pattern-utf8.json NYA_GOLDEN_OUT=/path/to/nyaterminal/Tests/Fixtures/endpoint-vt \
    cargo test --release --bin herdr nya_blit_golden -- --nocapture
```

`gen_width_tables.py` writes `EndpointVTEncoderWidthTables.swift` from unicode-width 0.2.2's `src/tables.rs`, the width herdr's
cells use.

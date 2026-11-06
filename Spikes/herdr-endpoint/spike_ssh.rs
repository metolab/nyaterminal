//! nyaterminal spike, part 2: endpoint clients on this Mac against a herdr server on another machine, over SSH.
//! Not part of herdr. Run as `herdr spike-ssh`, with an SSH master at SPIKE_CTL for host SPIKE_HOST, and the remote
//! server started with HOME=SPIKE_RHOME and session SPIKE_SESSION. Fixtures go to SPIKE_OUT.

use std::collections::BTreeMap;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use crate::protocol::endpoint::*;
use crate::protocol::{
    ClientHostAppearance, ClientHostColor, ClientHostDefaultColorKind, ClientHostThemeUpdate, ClientKeyCode,
    ClientKeyKind, ClientMessage, ClientMouseButton, ClientMouseKind, ClientMousePosition, ClientPaneInputEvent,
    ClientShellSnapshot, ClientSurfaceSize, FrameData, PaneSurfacePane, ServerMessage,
};

fn env(name: &str) -> String {
    std::env::var(name).unwrap_or_else(|_| panic!("{name}"))
}

fn ssh_base() -> Command {
    let mut command = Command::new("ssh");
    command.arg("-o").arg(format!("ControlPath={}", env("SPIKE_CTL"))).arg(env("SPIKE_HOST"));
    command
}

fn remote_herdr() -> String {
    format!(
        "env -i HOME={} LANG=C.UTF-8 PATH=/usr/bin:/bin SHELL=/bin/bash TERM=xterm-256color /root/.local/bin/herdr --session {}",
        env("SPIKE_RHOME"),
        env("SPIKE_SESSION")
    )
}

fn shq(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}

fn remote(command: &str) -> String {
    let output = ssh_base().arg(command).output().expect("ssh");
    String::from_utf8_lossy(&output.stdout).into_owned() + &String::from_utf8_lossy(&output.stderr)
}

fn herdr(args: &[&str]) -> String {
    let quoted: Vec<String> = args.iter().map(|a| shq(a)).collect();
    remote(&format!("{} {}", remote_herdr(), quoted.join(" ")))
}

fn json(text: &str) -> serde_json::Value {
    serde_json::from_str(text.trim()).unwrap_or(serde_json::Value::Null)
}

fn ms(d: Option<Duration>) -> String {
    d.map(|d| format!("{:.1} ms", d.as_secs_f64() * 1000.0)).unwrap_or_else(|| "TIMEOUT".into())
}

fn stats(mut v: Vec<f64>) -> String {
    if v.is_empty() {
        return "none".into();
    }
    v.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let p = |q: f64| v[((v.len() as f64 - 1.0) * q).round() as usize];
    format!("n {} min {:.1} median {:.1} p90 {:.1} max {:.1} ms", v.len(), v[0], p(0.5), p(0.9), v[v.len() - 1])
}

#[derive(Clone, Copy, PartialEq)]
enum Transport {
    /// `herdr remote-client-bridge` on an exec channel: stdin and stdout.
    Exec,
    /// A stream-local forward of the client socket, as `direct-streamlocal@openssh.com`.
    Forward,
}

#[derive(Clone, Copy, Default)]
struct Opts {
    compact: bool,
    graphics: bool,
    /// A TCP connection of its own, as a second device has, instead of a channel on the shared master.
    own: bool,
}

struct Got {
    at: Instant,
    bytes: usize,
    raw: Vec<u8>,
    msg: ServerMessage,
}

struct Client {
    name: String,
    cols: u16,
    rows: u16,
    w: Box<dyn Write + Send>,
    rx: Receiver<Got>,
    child: Option<Child>,
    boot: String,
    snap: Option<ClientShellSnapshot>,
    /// The current surface, kept from full surfaces and plain patches; stale in compact mode.
    frame: Option<FrameData>,
    panes: Vec<PaneSurfacePane>,
    frame_at: Option<Instant>,
    surface_width: u16,
    surfaces: usize,
    patches: usize,
    bytes: usize,
    kinds: BTreeMap<String, (usize, usize)>,
    gaps: Vec<Duration>,
    clipboard: Vec<String>,
    responses: BTreeMap<String, Vec<u8>>,
    done: BTreeMap<String, bool>,
    graphics: Vec<String>,
    record: Option<Vec<ServerMessage>>,
    raw: Option<Vec<Vec<u8>>>,
    next: u64,
}

fn read_frame(r: &mut impl Read) -> io::Result<(usize, ServerMessage)> {
    read_raw(r).map(|(n, _, m)| (n, m))
}

fn read_raw(r: &mut impl Read) -> io::Result<(usize, Vec<u8>, ServerMessage)> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len)?;
    let n = u32::from_le_bytes(len) as usize;
    let mut buf = vec![0u8; n];
    r.read_exact(&mut buf)?;
    let (msg, _) = bincode::serde::decode_from_slice(&buf, bincode::config::standard())
        .map_err(|e| io::Error::other(e.to_string()))?;
    let mut raw = len.to_vec();
    raw.extend_from_slice(&buf);
    Ok((n + 4, raw, msg))
}

fn kind_of(msg: &ServerMessage) -> String {
    match msg {
        ServerMessage::EndpointControl { kind, .. } => format!("control:{kind}"),
        other => format!("{other:?}").split(|c: char| !c.is_alphanumeric()).next().unwrap_or("?").to_string(),
    }
}

fn is_frame(kind: &str) -> bool {
    kind == "PaneSurface" || kind == "PaneSurfacePatch" || kind.contains("surface-")
}

fn key(code: ClientKeyCode, modifiers: u8) -> ClientPaneInputEvent {
    let generated_text = match &code {
        ClientKeyCode::Char(c) if modifiers & 0b110 == 0 => Some(c.to_string()),
        _ => None,
    };
    ClientPaneInputEvent::Key {
        code,
        modifiers,
        kind: ClientKeyKind::Press,
        repeat_count: 1,
        shifted_codepoint: None,
        generated_text,
        tracks_release: false,
        physical_key_id: None,
        windows_record: None,
    }
}

fn mouse(kind: ClientMouseKind, column: u16, row: u16) -> ClientPaneInputEvent {
    ClientPaneInputEvent::Mouse { kind, position: ClientMousePosition::Cell { column, row }, geometry: None, modifiers: 0, lines: 3 }
}

const SHIFT: u8 = 1;
const CTRL: u8 = 2;
const ALT: u8 = 4;

impl Client {
    fn connect(name: &str, cols: u16, rows: u16, transport: Transport, opts: Opts) -> (Client, Duration, Option<Duration>) {
        let started = Instant::now();
        let (mut w, mut r, child): (Box<dyn Write + Send>, Box<dyn Read + Send>, Option<Child>) = match transport {
            Transport::Exec => {
                let mut base = if opts.own {
                    let mut c = Command::new("ssh");
                    c.arg("-o").arg("ControlPath=none").arg(env("SPIKE_HOST"));
                    c
                } else {
                    ssh_base()
                };
                let mut child = base
                    .arg(format!("{} remote-client-bridge", remote_herdr()))
                    .stdin(Stdio::piped())
                    .stdout(Stdio::piped())
                    .stderr(Stdio::null())
                    .spawn()
                    .expect("ssh bridge");
                let w = child.stdin.take().unwrap();
                let r = child.stdout.take().unwrap();
                (Box::new(w), Box::new(r), Some(child))
            }
            Transport::Forward => {
                let s = UnixStream::connect(env("SPIKE_FWD")).expect("forwarded socket");
                (Box::new(s.try_clone().unwrap()), Box::new(s), None)
            }
        };
        let hello = EndpointClientHello {
            generation: ENDPOINT_PROTOCOL_GENERATION,
            cell_width_px: 8,
            cell_height_px: 16,
            surface_size: ClientSurfaceSize { cols, rows },
            pixel_mouse: false,
            direct_graphics: opts.graphics,
            endpoint_keybindings: false,
            mouse_capture: true,
            surface_active: true,
            surface_reuse: opts.compact,
            surface_delta: opts.compact,
            surface_scroll: opts.compact,
            snapshot_codecs: vec![SNAPSHOT_CODEC_V1.into()],
            surface_codecs: vec![SURFACE_CODEC_V1.into()],
            input_codecs: vec![INPUT_CODEC_V1.into()],
            blob_codecs: vec![BLOB_CODEC_V1.into()],
        };
        let message = ClientMessage::EndpointControl { kind: ENDPOINT_HELLO_KIND.into(), data: serde_json::to_string(&hello).unwrap() };
        crate::protocol::write_message(&mut w, &message).expect("hello");
        w.flush().ok();
        let (_, welcome) = read_frame(&mut r).expect("welcome");
        let handshake = started.elapsed();
        match &welcome {
            ServerMessage::EndpointControl { kind, data } if kind == ENDPOINT_WELCOME_KIND => {
                let welcome: EndpointServerWelcome = serde_json::from_str(data).unwrap();
                println!("[{name}] welcome {:?} capabilities {:?} error {:?}", ms(Some(handshake)), welcome.capabilities, welcome.error);
            }
            other => panic!("[{name}] expected welcome, got {}", kind_of(other)),
        }
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || loop {
            match read_raw(&mut r) {
                Ok((bytes, raw, msg)) => {
                    if tx.send(Got { at: Instant::now(), bytes, raw, msg }).is_err() {
                        return;
                    }
                }
                Err(_) => return,
            }
        });
        let mut client = Client {
            name: name.into(),
            cols,
            rows,
            w,
            rx,
            child,
            boot: String::new(),
            snap: None,
            frame: None,
            panes: vec![],
            frame_at: None,
            surface_width: 0,
            surfaces: 0,
            patches: 0,
            bytes: 0,
            kinds: BTreeMap::new(),
            gaps: vec![],
            clipboard: vec![],
            responses: BTreeMap::new(),
            done: BTreeMap::new(),
            graphics: vec![],
            record: None,
            raw: None,
            next: 0,
        };
        let first = client.until("first surface", started, Duration::from_secs(10), |c| c.surfaces > 0 && c.snap.is_some());
        (client, handshake, first)
    }

    fn send(&mut self, msg: &ClientMessage) {
        crate::protocol::write_message(&mut self.w, msg).expect("write");
        self.w.flush().ok();
    }

    fn take(&mut self, got: Got) {
        let kind = kind_of(&got.msg);
        self.bytes += got.bytes;
        if let Some(raw) = self.raw.as_mut() {
            raw.push(got.raw.clone());
        }
        let entry = self.kinds.entry(kind.clone()).or_default();
        entry.0 += 1;
        entry.1 += got.bytes;
        if is_frame(&kind) {
            if let Some(last) = self.frame_at {
                self.gaps.push(got.at.saturating_duration_since(last));
            }
            self.frame_at = Some(got.at);
        }
        if let Some(record) = self.record.as_mut() {
            if matches!(got.msg, ServerMessage::PaneSurface(_) | ServerMessage::PaneSurfacePatch(_)) {
                record.push(got.msg.clone());
            }
        }
        match got.msg {
            ServerMessage::EndpointControl { kind, data } if kind == ENDPOINT_SNAPSHOT_KIND => {
                let snap: ClientShellSnapshot = serde_json::from_str(&data).expect("snapshot json");
                self.boot = snap.boot_id.clone();
                self.snap = Some(snap);
            }
            ServerMessage::PaneSurface(surface) => {
                self.surfaces += 1;
                self.surface_width = surface.frame.width;
                if !surface.graphics.assets.is_empty() || !surface.graphics.placements.is_empty() {
                    self.graphics.push(format!(
                        "surface graphics: {} assets ({} B), {} placements",
                        surface.graphics.assets.len(),
                        surface.graphics.assets.iter().map(|a| a.data.len()).sum::<usize>(),
                        surface.graphics.placements.len()
                    ));
                }
                self.frame = Some(surface.frame);
                self.panes = surface.panes;
            }
            ServerMessage::PaneSurfacePatch(patch) => {
                self.patches += 1;
                if let Some(frame) = self.frame.as_mut() {
                    crate::protocol::surface_delta::apply_rows(&mut frame.cells, frame.width, &patch.rows);
                    frame.cursor = patch.cursor;
                }
                for pane in patch.panes {
                    if let Some(old) = self.panes.iter_mut().find(|p| p.pane_id == pane.pane_id) {
                        *old = pane;
                    }
                }
            }
            ServerMessage::Clipboard { data } => self.clipboard.push(data),
            ServerMessage::ClientShellEndpointResponseChunk { request_id, data, final_chunk, .. } => {
                self.responses.entry(request_id.clone()).or_default().extend(data);
                if final_chunk {
                    self.done.insert(request_id, true);
                }
            }
            ServerMessage::GraphicsFile { .. } | ServerMessage::Graphics { .. } => self.graphics.push(kind),
            _ => {}
        }
    }

    fn pump(&mut self, for_: Duration) {
        let end = Instant::now() + for_;
        while let Some(left) = end.checked_duration_since(Instant::now()) {
            match self.rx.recv_timeout(left) {
                Ok(got) => self.take(got),
                Err(RecvTimeoutError::Timeout) => return,
                Err(RecvTimeoutError::Disconnected) => {
                    println!("[{}] disconnected", self.name);
                    return;
                }
            }
        }
    }

    fn drain(&mut self) {
        while let Ok(got) = self.rx.try_recv() {
            self.take(got);
        }
    }

    /// Pumps until no frame arrived for `quiet`, and says when the last one came.
    fn settle(&mut self, quiet: Duration, within: Duration) -> Option<Instant> {
        let end = Instant::now() + within;
        loop {
            match self.rx.recv_timeout(quiet) {
                Ok(got) => self.take(got),
                Err(_) => return self.frame_at,
            }
            if Instant::now() > end {
                return None;
            }
        }
    }

    fn until(&mut self, what: &str, since: Instant, within: Duration, done: impl Fn(&Client) -> bool) -> Option<Duration> {
        let end = Instant::now() + within;
        loop {
            if done(self) {
                return Some(since.elapsed());
            }
            let Some(left) = end.checked_duration_since(Instant::now()) else {
                println!("[{}] TIMEOUT waiting for {what}", self.name);
                return None;
            };
            match self.rx.recv_timeout(left.min(Duration::from_millis(20))) {
                Ok(got) => self.take(got),
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => {
                    println!("[{}] disconnected waiting for {what}", self.name);
                    return None;
                }
            }
        }
    }

    fn frame_after(&mut self, t: Instant, within: Duration) -> Option<Duration> {
        self.until("a frame", t, within, move |c| c.frame_at.is_some_and(|at| at > t)).map(|_| {
            self.frame_at.unwrap().duration_since(t)
        })
    }

    fn request(&mut self, method: &str, params: serde_json::Value) -> (String, Option<Duration>) {
        self.next += 1;
        let id = format!("{}-{}", self.name, self.next);
        let request = serde_json::json!({ "id": id, "method": method, "params": params }).to_string();
        let t = Instant::now();
        self.send(&ClientMessage::ClientShellEndpointRequest { boot_id: self.boot.clone(), request });
        let took = self.until(&format!("{method} response"), t, Duration::from_secs(10), |c| c.done.contains_key(&id));
        let response = String::from_utf8_lossy(self.responses.get(&id).map(Vec::as_slice).unwrap_or_default()).into_owned();
        (response, took)
    }

    fn input(&mut self, pane: &str, events: Vec<ClientPaneInputEvent>) {
        self.send(&ClientMessage::ClientShellPaneInput { pane_id: pane.into(), events });
    }

    fn text(&mut self, pane: &str, text: &str) {
        self.input(pane, vec![ClientPaneInputEvent::TextCommit(text.into())]);
    }

    fn focus(&mut self, focused: bool) {
        self.send(&ClientMessage::ClientShellFocus { focused });
    }

    fn theme(&mut self, dark: bool) {
        let (bg, fg) = if dark { ((0x10, 0x10, 0x10), (0xee, 0xee, 0xee)) } else { ((0xfa, 0xfa, 0xfa), (0x22, 0x22, 0x22)) };
        let color = |(r, g, b)| ClientHostColor { r, g, b };
        for update in [
            ClientHostThemeUpdate::DefaultColor { kind: ClientHostDefaultColorKind::Background, color: color(bg) },
            ClientHostThemeUpdate::DefaultColor { kind: ClientHostDefaultColorKind::Foreground, color: color(fg) },
            ClientHostThemeUpdate::Appearance(if dark { ClientHostAppearance::Dark } else { ClientHostAppearance::Light }),
        ] {
            self.send(&ClientMessage::ClientShellHostTheme { update });
        }
    }

    fn pane(&self, id: &str) -> Option<&PaneSurfacePane> {
        self.panes.iter().find(|p| p.pane_id == id)
    }

    fn sees(&self) -> Vec<(String, u16, u16)> {
        self.panes.iter().map(|p| (p.pane_id.clone(), p.inner_rect.width, p.inner_rect.height)).collect()
    }

    /// Text of one row of a pane's inner rect, from the kept surface.
    fn row_text(&self, pane: &str, row: u16) -> String {
        let (Some(frame), Some(p)) = (self.frame.as_ref(), self.pane(pane)) else { return String::new() };
        let r = p.inner_rect;
        let y = r.y + row;
        (r.x..r.x + r.width)
            .filter_map(|x| frame.cells.get(usize::from(y) * usize::from(frame.width) + usize::from(x)))
            .filter(|c| !c.skip)
            .map(|c| c.symbol.as_str())
            .collect::<String>()
            .trim_end()
            .to_string()
    }

    fn reset_counts(&mut self) {
        self.drain();
        self.bytes = 0;
        self.kinds.clear();
        self.gaps.clear();
    }

    fn kinds_line(&self) -> String {
        self.kinds.iter().map(|(k, (n, b))| format!("{k} {n}x {b}B")).collect::<Vec<_>>().join(", ")
    }

    fn kill(&mut self, signal: &str) {
        if let Some(child) = self.child.as_ref() {
            Command::new("kill").arg(format!("-{signal}")).arg(child.id().to_string()).status().ok();
        }
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            child.kill().ok();
            child.wait().ok();
        }
    }
}

/// `herdr terminal session control`, today's per-pane stream, for comparison.
struct Control {
    child: Child,
    w: std::process::ChildStdin,
    rx: Receiver<(Instant, String)>,
    bytes: usize,
    lines: usize,
    last: Option<Instant>,
    raw: Option<Vec<String>>,
    last_line: String,
}

impl Control {
    fn open(pane: &str, cols: u16, rows: u16) -> (Control, Option<Duration>) {
        let t = Instant::now();
        let mut child = ssh_base()
            .arg(format!(
                "{} terminal session control {} --takeover --cols {cols} --rows {rows}",
                remote_herdr(),
                shq(pane)
            ))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let w = child.stdin.take().unwrap();
        let out = child.stdout.take().unwrap();
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut reader = BufReader::new(out);
            let mut line = String::new();
            while reader.read_line(&mut line).map(|n| n > 0).unwrap_or(false) {
                if tx.send((Instant::now(), line.clone())).is_err() {
                    return;
                }
                line.clear();
            }
        });
        let mut control = Control { child, w, rx, bytes: 0, lines: 0, last: None, raw: None, last_line: String::new() };
        let first = control.frame_after(t, Duration::from_secs(10));
        (control, first)
    }

    fn take(&mut self, (at, line): (Instant, String)) {
        self.bytes += line.len();
        if let Some(raw) = self.raw.as_mut() {
            raw.push(line.clone());
        }
        self.last_line = line.chars().take(200).collect();
        self.lines += 1;
        self.last = Some(at);
    }

    fn frame_after(&mut self, t: Instant, within: Duration) -> Option<Duration> {
        let end = Instant::now() + within;
        loop {
            if let Some(last) = self.last.filter(|l| *l > t) {
                return Some(last - t);
            }
            let left = end.checked_duration_since(Instant::now())?;
            if let Ok(got) = self.rx.recv_timeout(left) {
                self.take(got);
            }
        }
    }

    fn settle(&mut self, quiet: Duration) -> Option<Instant> {
        while let Ok(got) = self.rx.recv_timeout(quiet) {
            self.take(got);
        }
        self.last
    }

    fn drain(&mut self) {
        while let Ok(got) = self.rx.try_recv() {
            self.take(got);
        }
    }

    fn text(&mut self, text: &str) {
        let line = serde_json::json!({ "type": "terminal.input", "text": text }).to_string() + "\n";
        self.w.write_all(line.as_bytes()).unwrap();
        self.w.flush().ok();
    }
}

impl Drop for Control {
    fn drop(&mut self) {
        self.child.kill().ok();
        self.child.wait().ok();
    }
}

fn pty_size(pane: &str) -> String {
    herdr(&["pane", "run", pane, "clear; stty size"]);
    thread::sleep(Duration::from_millis(400));
    let text = herdr(&["pane", "read", pane, "--source", "visible"]);
    text.lines()
        .map(str::trim)
        .filter(|l| l.split(' ').count() == 2 && l.chars().all(|c| c.is_ascii_digit() || c == ' '))
        .last()
        .unwrap_or("?")
        .to_string()
}

fn status(pane: &str) -> String {
    json(&herdr(&["pane", "get", pane]))["result"]["pane"]["agent_status"].as_str().unwrap_or("?").to_string()
}

fn keylog() -> String {
    remote(&format!("cat {}/keys.log 2>/dev/null; : > {}/keys.log", env("SPIKE_RHOME"), env("SPIKE_RHOME")))
}

const DUMP_PY: &str = r#"import os, sys, tty, termios
mode = sys.argv[1] if len(sys.argv) > 1 else ""
old = termios.tcgetattr(0)
tty.setraw(0)
on = {"kitty": b"\x1b[>1u", "kittyall": b"\x1b[>31u", "mouse": b"\x1b[?1000h\x1b[?1002h\x1b[?1006h", "paste": b"\x1b[?2004h"}.get(mode, b"")
off = {"kitty": b"\x1b[<u", "kittyall": b"\x1b[<u", "mouse": b"\x1b[?1006l\x1b[?1002l\x1b[?1000l", "paste": b"\x1b[?2004l"}.get(mode, b"")
os.write(1, on + b"READY " + mode.encode() + b"\r\n")
log = open(os.path.join(os.environ.get("HOME", "/tmp"), "keys.log"), "ab")
try:
    while True:
        b = os.read(0, 4096)
        log.write(repr(b).encode() + b"\n"); log.flush()
        if b == b"Q":
            break
finally:
    os.write(1, off)
    termios.tcsetattr(0, termios.TCSADRAIN, old)
"#;

const PATTERN_SH: &str = r#"export LC_ALL=C.UTF-8
clear
printf 'plain ASCII 0123456789\n'
printf '中文宽字符 テスト 한국어\n'
printf 'emoji: \U1F600 \U1F44D\U1F3FD \U1F1EF\U1F1F5 \U1F468‍\U1F469‍\U1F467 ok\n'
printf 'combining: é ä ñ ok\n'
printf '\e[1mbold\e[0m \e[2mfaint\e[0m \e[3mitalic\e[0m \e[4munder\e[0m \e[4:3mcurly\e[0m \e[4:2mdouble\e[0m \e[4:4mdotted\e[0m \e[9mstrike\e[0m \e[7mreverse\e[0m \e[5mblink\e[0m \e[8mhidden\e[0m \e[53moverline\e[0m\n'
printf '\e[31mred\e[0m \e[91mbright\e[0m \e[38;5;208m256\e[0m \e[38;2;10;200;120mtruecolor\e[0m \e[48;2;40;40;90mbg\e[0m \e[4;58;2;255;0;0munderline colour\e[0m \e[1;3;4;38;5;45;48;5;236mmixed\e[0m\n'
printf '\e]8;;https://example.com/a\e\\link one\e]8;;\e\\ and \e]8;id=x;https://example.com/b\e\\link two\e]8;;\e\\ end\n'
printf 'box: ┌─┬─┐│ │ │└─┴─┘ powerline:  nerd: \n'
printf 'tab\tstop\tend\n'
printf "%$(( $(tput cols) - 1 ))s中\n" 'edge'
printf '\e[48;5;22m%s\e[0m\n' 'trailing background ->'
printf '\e[44m\e[K\e[0mcleared line with background\n'
printf '\e[5 q'
"#;

pub fn run(args: &[String]) -> io::Result<()> {
    if args.first().map(String::as_str) == Some("again") {
        return again();
    }
    let out = env("SPIKE_OUT");
    std::fs::create_dir_all(&out).ok();
    let rhome = env("SPIKE_RHOME");
    let mut put = ssh_base().arg(format!("cat > {rhome}/dump.py")).stdin(Stdio::piped()).spawn().unwrap();
    put.stdin.take().unwrap().write_all(DUMP_PY.as_bytes()).unwrap();
    put.wait().ok();
    let mut put = ssh_base().arg(format!("cat > {rhome}/pattern.sh")).stdin(Stdio::piped()).spawn().unwrap();
    put.stdin.take().unwrap().write_all(PATTERN_SH.as_bytes()).unwrap();
    put.wait().ok();

    println!("== setup on {}: one workspace, tab 1 split in two, tab 2 behind", env("SPIKE_HOST"));
    let created = json(&herdr(&["workspace", "create", "--label", "spike"]));
    let result = &created["result"];
    let tab1 = result["tab"]["tab_id"].as_str().unwrap().to_string();
    let p1 = result["root_pane"]["pane_id"].as_str().unwrap().to_string();
    let workspace = result["workspace"]["workspace_id"].as_str().unwrap().to_string();
    let split = json(&herdr(&["pane", "split", &p1, "--direction", "right"]));
    let p2 = split["result"]["pane"]["pane_id"].as_str().unwrap_or("?").to_string();
    let tab2c = json(&herdr(&["tab", "create", "--workspace", &workspace, "--label", "behind"]));
    let tab2 = tab2c["result"]["tab"]["tab_id"].as_str().unwrap_or("?").to_string();
    let p3 = tab2c["result"]["root_pane"]["pane_id"].as_str().unwrap_or("?").to_string();
    herdr(&["tab", "focus", &tab1]);
    println!("workspace {workspace} tab1 {tab1} [{p1} | {p2}] tab2 {tab2} [{p3}]");

    println!("\n== 1. transports: exec bridge and stream-local forward, 160x45");
    for _ in 0..3 {
        let (c, hs, first) = Client::connect("exec", 160, 45, Transport::Exec, Opts::default());
        println!("[exec] spawn to welcome {}, to snapshot + first surface {} ({} B surface)", ms(Some(hs)), ms(first), c.bytes);
    }
    for _ in 0..3 {
        let (c, hs, first) = Client::connect("fwd", 160, 45, Transport::Forward, Opts::default());
        println!("[fwd] connect to welcome {}, to first surface {} ({} B)", ms(Some(hs)), ms(first), c.bytes);
    }
    let (mut mac, _, _) = Client::connect("mac", 160, 45, Transport::Exec, Opts::default());
    mac.pump(Duration::from_millis(500));
    println!("[mac] sees {:?}; kinds {}", mac.sees(), mac.kinds_line());

    println!("\n== 2. key echo over SSH: TextCommit 'x' to the first frame, then Backspace");
    for (name, transport) in [("exec", Transport::Exec), ("fwd", Transport::Forward)] {
        let (mut c, _, _) = Client::connect(name, 160, 45, transport, Opts::default());
        c.pump(Duration::from_millis(300));
        let mut v = vec![];
        for _ in 0..30 {
            c.drain();
            let t = Instant::now();
            c.text(&p1, "x");
            if let Some(d) = c.frame_after(t, Duration::from_secs(3)) {
                v.push(d.as_secs_f64() * 1000.0);
            }
            c.pump(Duration::from_millis(60));
            c.input(&p1, vec![key(ClientKeyCode::Backspace, 0)]);
            c.pump(Duration::from_millis(120));
        }
        println!("[{name}] echo {}", stats(v));
    }
    mac.text(&p1, " ");
    mac.input(&p1, vec![key(ClientKeyCode::Backspace, 0)]);
    mac.pump(Duration::from_millis(300));

    println!("\n== 3. keys: semantic events to a raw byte dumper, legacy and kitty");
    for mode in ["legacy", "kitty", "kittyall"] {
        keylog();
        herdr(&["pane", "run", &p1, &format!("clear; python3 {rhome}/dump.py {mode}")]);
        thread::sleep(Duration::from_millis(900));
        mac.drain();
        let mut report_all = mac.kinds.get("ClientShellKeyboardReportAll").map(|k| k.0).unwrap_or(0);
        let keys: Vec<(&str, ClientPaneInputEvent)> = vec![
            ("a", key(ClientKeyCode::Char('a'), 0)),
            ("Enter", key(ClientKeyCode::Enter, 0)),
            ("Up", key(ClientKeyCode::Up, 0)),
            ("Ctrl-C", key(ClientKeyCode::Char('c'), CTRL)),
            ("Alt-x", key(ClientKeyCode::Char('x'), ALT)),
            ("Ctrl-Left", key(ClientKeyCode::Left, CTRL)),
            ("Shift-Tab", key(ClientKeyCode::BackTab, SHIFT)),
            ("F5", key(ClientKeyCode::F(5), 0)),
            ("PageUp", key(ClientKeyCode::PageUp, 0)),
            ("Esc", key(ClientKeyCode::Esc, 0)),
            ("Ctrl-Enter", key(ClientKeyCode::Enter, CTRL)),
            ("Shift-Enter", key(ClientKeyCode::Enter, SHIFT)),
            ("Backspace", key(ClientKeyCode::Backspace, 0)),
            ("Alt-Backspace", key(ClientKeyCode::Backspace, ALT)),
            ("é text", ClientPaneInputEvent::TextCommit("é中".into())),
            ("paste", ClientPaneInputEvent::Paste("pasted\nline".into())),
        ];
        for (_, event) in &keys {
            mac.input(&p1, vec![event.clone()]);
            mac.pump(Duration::from_millis(120));
        }
        report_all = mac.kinds.get("ClientShellKeyboardReportAll").map(|k| k.0).unwrap_or(0) - report_all;
        mac.text(&p1, "Q");
        thread::sleep(Duration::from_millis(400));
        let log = keylog();
        let lines: Vec<&str> = log.lines().collect();
        println!("[{mode}] ClientShellKeyboardReportAll messages: {report_all}");
        for (i, (name, _)) in keys.iter().enumerate() {
            println!("  {name:<14} -> {}", lines.get(i).copied().unwrap_or("(nothing)"));
        }
        if lines.len() != keys.len() + 1 {
            println!("  (log has {} lines for {} keys: {:?})", lines.len(), keys.len() + 1, lines);
        }
    }

    println!("\n== 4. mouse: to an app with SGR mouse on, in the right pane");
    keylog();
    herdr(&["pane", "run", &p2, &format!("clear; python3 {rhome}/dump.py mouse")]);
    thread::sleep(Duration::from_millis(900));
    mac.pump(Duration::from_millis(300));
    println!("[mac] {p2} mouse_reporting {:?}; MouseCapture messages {:?}", mac.pane(&p2).map(|p| p.mouse_reporting), mac.kinds.get("MouseCapture"));
    let events = vec![
        ("down 5,3", mouse(ClientMouseKind::Down(ClientMouseButton::Left), 5, 3)),
        ("drag 8,3", mouse(ClientMouseKind::Drag(ClientMouseButton::Left), 8, 3)),
        ("up 8,3", mouse(ClientMouseKind::Up(ClientMouseButton::Left), 8, 3)),
        ("right down 0,0", mouse(ClientMouseKind::Down(ClientMouseButton::Right), 0, 0)),
        ("wheel up 2,2", mouse(ClientMouseKind::ScrollUp, 2, 2)),
    ];
    for (_, event) in &events {
        mac.input(&p2, vec![event.clone()]);
        mac.pump(Duration::from_millis(120));
    }
    mac.text(&p2, "Q");
    thread::sleep(Duration::from_millis(400));
    let log = keylog();
    for (i, (name, _)) in events.iter().enumerate() {
        println!("  {name:<14} -> {}", log.lines().nth(i).unwrap_or("(nothing)"));
    }

    println!("\n== 5. scrollback and selection, server side, over SSH");
    herdr(&["pane", "run", &p1, "clear; seq 1 3000"]);
    thread::sleep(Duration::from_millis(1500));
    mac.pump(Duration::from_millis(300));
    println!("[mac] {p1} scroll before {:?}", mac.pane(&p1).and_then(|p| p.scroll));
    let t = Instant::now();
    let (r, took) = mac.request("pane.scroll", serde_json::json!({ "pane_id": p1, "offset_from_bottom": 500 }));
    let p1c = p1.clone();
    let shown = mac.until("scrolled surface", t, Duration::from_secs(5), move |c| {
        c.pane(&p1c).and_then(|p| p.scroll).is_some_and(|s| s.offset_from_bottom == 500)
    });
    println!("[mac] pane.scroll 500: response {} ({}), surface scrolled {}", ms(took), r.chars().take(100).collect::<String>(), ms(shown));
    let metrics = mac.pane(&p1).and_then(|p| p.scroll);
    println!("[mac] metrics {metrics:?}; top rows {:?} {:?}", mac.row_text(&p1, 0), mac.row_text(&p1, 1));
    if let Some(m) = metrics {
        let top = (m.max_offset_from_bottom - m.offset_from_bottom) as u32;
        let (r, took) = mac.request(
            "pane.selection.read",
            serde_json::json!({ "pane_id": p1, "anchor": { "row": top, "col": 0 }, "cursor": { "row": top + 2, "col": 3 } }),
        );
        println!("[mac] pane.selection.read rows {top}..{}: {} -> {}", top + 2, ms(took), r.chars().take(200).collect::<String>());
        let (r, took) = mac.request(
            "pane.selection.read",
            serde_json::json!({ "pane_id": p1, "anchor": { "row": 0, "col": 0 }, "cursor": { "row": m.max_offset_from_bottom as u32 + m.viewport_rows as u32 - 1, "col": 200 } }),
        );
        println!("[mac] pane.selection.read whole history: {} -> {} bytes", ms(took), r.len());
    }
    mac.drain();
    let t = Instant::now();
    mac.input(&p1, vec![mouse(ClientMouseKind::ScrollUp, 3, 3)]);
    let p1c = p1.clone();
    let wheel = mac.until("wheel scroll", t, Duration::from_secs(3), move |c| {
        c.pane(&p1c).and_then(|p| p.scroll).is_some_and(|s| s.offset_from_bottom != 500)
    });
    println!("[mac] wheel up as pane input, no mouse reporting: {} -> {:?}", ms(wheel), mac.pane(&p1).and_then(|p| p.scroll));
    let t = Instant::now();
    mac.input(&p1, vec![key(ClientKeyCode::Char('z'), 0)]);
    let p1c = p1.clone();
    let back = mac.until("live end", t, Duration::from_secs(3), move |c| {
        c.pane(&p1c).and_then(|p| p.scroll).is_some_and(|s| s.offset_from_bottom == 0)
    });
    println!("[mac] a key while scrolled back: back to the live end {}", ms(back));
    mac.request("pane.scroll", serde_json::json!({ "pane_id": p1, "offset_from_bottom": 0 }));
    mac.input(&p1, vec![key(ClientKeyCode::Backspace, 0)]);

    println!("\n== 6. phone over SSH: one pane alone, then switching");
    let (mut phone, hs, first) = Client::connect("phone", 50, 30, Transport::Exec, Opts::default());
    println!("[phone] welcome {} first surface {}", ms(Some(hs)), ms(first));
    let t = Instant::now();
    phone.request("pane.focus", serde_json::json!({ "pane_id": p2 }));
    phone.request("pane.zoom", serde_json::json!({ "pane_id": p2, "mode": "on" }));
    let p2c = p2.clone();
    let zoomed = phone.until("alone", t, Duration::from_secs(5), move |c| c.panes.len() == 1 && c.panes[0].pane_id == p2c);
    println!("[phone] focus + zoom to one pane: {} sees {:?}", ms(zoomed), phone.sees());
    let mut v = vec![];
    for _ in 0..5 {
        for device in [&mut mac, &mut phone] {
            device.drain();
            let t = Instant::now();
            let cols = device.cols;
            device.text(&p2, " ");
            let took = device.until("own geometry", t, Duration::from_secs(5), move |c| {
                c.frame_at.is_some_and(|at| at > t) && c.surface_width == cols
            });
            device.text(&p2, "\u{7f}");
            if let Some(d) = took {
                v.push(d.as_secs_f64() * 1000.0);
            }
        }
    }
    println!("handover, keystroke to the device's own geometry: {}", stats(v));

    println!("\n== 7. done, OSC 52, OSC 11 over SSH");
    phone.focus(false);
    mac.focus(false);
    herdr(&["pane", "run", &p1, "sleep 600"]);
    thread::sleep(Duration::from_millis(600));
    let report = |state: &str| herdr(&["pane", "report-agent", &p1, "--source", "spike", "--agent", "spike-agent", "--state", state]);
    report("working");
    report("idle");
    println!("finished, nobody focused: {}", status(&p1));
    mac.focus(true);
    thread::sleep(Duration::from_millis(300));
    println!("mac focused on that tab: {}", status(&p1));
    herdr(&["pane", "send-keys", &p1, "C-c"]);
    mac.theme(false);
    phone.theme(true);
    for device in ["mac", "phone"] {
        let target = if device == "mac" { &mut mac } else { &mut phone };
        target.text(&p2, " ");
        target.text(&p2, "\u{7f}");
        target.pump(Duration::from_millis(300));
        herdr(&["pane", "run", &p2, r#"clear; printf '\033]52;c;aGVsbG8=\a'"#]);
        thread::sleep(Duration::from_millis(600));
        mac.pump(Duration::from_millis(200));
        phone.pump(Duration::from_millis(200));
        println!("{device} in front: OSC 52 mac {:?} phone {:?}", mac.clipboard, phone.clipboard);
        mac.clipboard.clear();
        phone.clipboard.clear();
        herdr(&["pane", "run", &p2, r#"clear; printf '\033]11;?\033\\'; IFS= read -rs -t 2 -d '\' r; printf 'BG<%q>\n' "$r""#]);
        thread::sleep(Duration::from_millis(2300));
        let text = herdr(&["pane", "read", &p2, "--source", "visible"]);
        println!("{device} in front: OSC 11 {}", text.lines().filter(|l| l.contains("BG<")).last().unwrap_or("?").trim());
    }

    println!("\n== 8. the phone stalls (SIGSTOP on its ssh), while the mac works");
    phone.text(&p2, " ");
    phone.text(&p2, "\u{7f}");
    phone.pump(Duration::from_millis(300));
    phone.kill("STOP");
    mac.reset_counts();
    let t = Instant::now();
    mac.text(&p1, "seq 1 300000\r");
    let last = mac.settle(Duration::from_millis(1500), Duration::from_secs(60));
    let gap = mac.gaps.iter().max().copied();
    println!(
        "[mac] flood with the phone stalled: settled after {} ({} B, {} frames, longest gap {})",
        ms(last.map(|l| l - t)),
        mac.bytes,
        mac.gaps.len() + 1,
        ms(gap)
    );
    println!("PTY {p1} while the phone is stalled: {}", pty_size(&p1));
    let before = phone.bytes;
    phone.kill("CONT");
    let t = Instant::now();
    let caught = phone.settle(Duration::from_millis(800), Duration::from_secs(30));
    println!("[phone] resumed: caught up {} after {} B more; kinds {}", ms(caught.map(|c| c.saturating_duration_since(t))), phone.bytes - before, phone.kinds_line());

    println!("\n== 9. the phone in front, zoomed, loses its connection (ssh killed)");
    phone.request("pane.zoom", serde_json::json!({ "pane_id": p2, "mode": "on" }));
    phone.text(&p2, " ");
    phone.text(&p2, "\u{7f}");
    phone.pump(Duration::from_millis(400));
    println!("PTY {p2} with the phone in front: {}", pty_size(&p2));
    phone.kill("KILL");
    let t = Instant::now();
    let reverted = mac.until("mac geometry", t, Duration::from_secs(5), |c| c.surface_width == 160 && c.frame_at.is_some_and(|at| at > t));
    println!("[mac] surface back at mac size without input: {}; sees {:?}", ms(reverted), mac.sees());
    println!("PTY {p2} after the phone dropped: {}", pty_size(&p2));
    drop(phone);
    let t = Instant::now();
    let (mut phone, _, first) = Client::connect("phone", 50, 30, Transport::Exec, Opts::default());
    println!("[phone] reconnect to first surface {} (from {:?})", ms(first), t.elapsed());
    mac.request("pane.zoom", serde_json::json!({ "pane_id": p2, "mode": "off" }));
    phone.request("client_shell.surface.set", serde_json::json!({ "active": false }));
    drop(phone);

    println!("\n== 10. two Mac windows: 160x45 on tab 1, 120x40 on tab 2");
    let (mut win2, _, _) = Client::connect("win2", 120, 40, Transport::Exec, Opts::default());
    let t = Instant::now();
    win2.request("tab.focus", serde_json::json!({ "tab_id": tab2 }));
    let p3c = p3.clone();
    let moved = win2.until("tab 2", t, Duration::from_secs(5), move |c| c.panes.iter().any(|p| p.pane_id == p3c));
    mac.pump(Duration::from_millis(300));
    println!("[win2] tab.focus tab2: {} sees {:?}; [mac] sees {:?}", ms(moved), win2.sees(), mac.sees());
    for _ in 0..3 {
        mac.text(&p1, " ");
        mac.text(&p1, "\u{7f}");
        win2.text(&p3, " ");
        win2.text(&p3, "\u{7f}");
        mac.pump(Duration::from_millis(150));
        win2.pump(Duration::from_millis(150));
    }
    println!("after typing in both: [mac] {} wide sees {:?}; [win2] {} wide sees {:?}", mac.surface_width, mac.sees(), win2.surface_width, win2.sees());
    println!("PTY {p1} {}, {p3} {}", pty_size(&p1), pty_size(&p3));
    let snap = json(&herdr(&["workspace", "list"]));
    println!("server's own focused tab: {}", snap["result"].to_string().chars().take(0).collect::<String>() + &herdr(&["tab", "list", "--workspace", &workspace]).lines().filter(|l| l.contains("focused")).collect::<Vec<_>>().join(" | "));

    println!("\n== 11. kitty graphics to a client with direct_graphics");
    let (mut gfx, _, _) = Client::connect("gfx", 120, 40, Transport::Exec, Opts { graphics: true, ..Default::default() });
    gfx.request("tab.focus", serde_json::json!({ "tab_id": tab2 }));
    gfx.pump(Duration::from_millis(300));
    herdr(&["pane", "run", &p3, r#"clear; printf '\033_Ga=T,f=24,s=4,v=4,c=8,r=4;%s\033\\' "$(head -c 48 /dev/zero | tr '\0' '\377' | base64 -w0)"; echo; echo after-image"#]);
    gfx.pump(Duration::from_millis(1500));
    println!("[gfx] {:?}; kinds {}", gfx.graphics, gfx.kinds_line());
    mac.pump(Duration::from_millis(100));
    println!("[mac, no direct_graphics] graphics {:?}", mac.graphics);
    drop(gfx);

    println!("\n== 12. fidelity fixtures: the pattern in tab 2, recorded as surfaces and patches");
    win2.record = Some(vec![]);
    herdr(&["pane", "run", &p3, &format!("bash {rhome}/pattern.sh")]);
    win2.pump(Duration::from_millis(1500));
    for c in "typed after the pattern 中文".chars() {
        win2.text(&p3, &c.to_string());
        win2.pump(Duration::from_millis(30));
    }
    win2.pump(Duration::from_millis(500));
    herdr(&["pane", "run", &p3, "seq 1 60; printf '\\e[2 q'"]);
    win2.pump(Duration::from_millis(1000));
    let recorded = win2.record.take().unwrap();
    let path = format!("{out}/surfaces-pattern.json");
    std::fs::write(&path, serde_json::to_vec(&recorded).unwrap()).unwrap();
    println!("[win2] recorded {} messages to {path}; sees {:?}", recorded.len(), win2.sees());
    if let Some(frame) = win2.frame.as_ref() {
        std::fs::write(format!("{out}/final-pattern.json"), serde_json::to_vec(frame).unwrap()).unwrap();
    }
    std::fs::write(format!("{out}/pane-read-pattern.txt"), herdr(&["pane", "read", &p3, "--source", "visible"])).unwrap();
    drop(win2);

    println!("\n== 13. bandwidth: one pane at 160x45, endpoint plain, endpoint compact, control stream");
    mac.request("tab.focus", serde_json::json!({ "tab_id": tab2 }));
    mac.request("client_shell.surface.set", serde_json::json!({ "active": false }));
    drop(mac);
    thread::sleep(Duration::from_millis(500));
    let workloads: [(&str, &str); 4] = [
        ("typing", ""),
        ("seq 1 200000", "seq 1 200000\r"),
        ("top 5 s", "top -d 0.5\r"),
        ("less, 40 lines down", "seq 1 2000 | less\r"),
    ];
    for mode in ["endpoint plain", "endpoint compact", "control stream"] {
        let mut client = None;
        let mut control = None;
        if mode == "control stream" {
            let (c, first) = Control::open(&p3, 160, 45);
            println!("[{mode}] open to first frame {}", ms(first));
            control = Some(c);
        } else {
            let (mut c, _, _) = Client::connect(mode, 160, 45, Transport::Exec, Opts { compact: mode.ends_with("compact"), ..Default::default() });
            c.request("tab.focus", serde_json::json!({ "tab_id": tab2 }));
            c.pump(Duration::from_millis(500));
            client = Some(c);
        }
        fn send(client: &mut Option<Client>, control: &mut Option<Control>, pane: &str, text: &str) {
            if let Some(c) = client.as_mut() {
                c.text(pane, text);
            }
            if let Some(c) = control.as_mut() {
                c.text(text);
            }
        }
        send(&mut client, &mut control, &p3, "clear\r");
        thread::sleep(Duration::from_millis(500));
        let mut echo = vec![];
        for (name, command) in workloads {
            if let Some(c) = client.as_mut() {
                c.settle(Duration::from_millis(300), Duration::from_secs(5));
                c.reset_counts();
            }
            if let Some(c) = control.as_mut() {
                c.settle(Duration::from_millis(300));
                c.bytes = 0;
                c.lines = 0;
            }
            let t = Instant::now();
            match name {
                "typing" => {
                    for ch in "echo the quick brown fox jumps over the lazy dog".chars() {
                        let s = Instant::now();
                        if let Some(c) = client.as_mut() {
                            c.text(&p3, &ch.to_string());
                            if let Some(d) = c.frame_after(s, Duration::from_secs(2)) {
                                echo.push(d.as_secs_f64() * 1000.0);
                            }
                        }
                        if let Some(c) = control.as_mut() {
                            c.text(&ch.to_string());
                            if let Some(d) = c.frame_after(s, Duration::from_secs(2)) {
                                echo.push(d.as_secs_f64() * 1000.0);
                            }
                        }
                        thread::sleep(Duration::from_millis(40));
                    }
                    if let Some(c) = client.as_mut() {
                        c.text(&p3, "\r");
                    }
                    if let Some(c) = control.as_mut() {
                        c.text("\r");
                    }
                }
                "top 5 s" => {
                    if let Some(c) = client.as_mut() {
                        c.text(&p3, command);
                        c.pump(Duration::from_secs(5));
                        c.text(&p3, "q");
                    }
                    if let Some(c) = control.as_mut() {
                        c.text(command);
                        thread::sleep(Duration::from_secs(5));
                        c.text("q");
                    }
                }
                "less, 40 lines down" => {
                    if let Some(c) = client.as_mut() {
                        c.text(&p3, command);
                        c.pump(Duration::from_millis(800));
                        c.reset_counts();
                        for _ in 0..40 {
                            c.input(&p3, vec![key(ClientKeyCode::Down, 0)]);
                            c.pump(Duration::from_millis(30));
                        }
                        c.pump(Duration::from_millis(300));
                    }
                    if let Some(c) = control.as_mut() {
                        c.text(command);
                        thread::sleep(Duration::from_millis(800));
                        c.drain();
                        c.bytes = 0;
                        c.lines = 0;
                        for _ in 0..40 {
                            c.text("\x1b[B");
                            thread::sleep(Duration::from_millis(30));
                        }
                        thread::sleep(Duration::from_millis(300));
                    }
                }
                _ => send(&mut client, &mut control, &p3, command),
            }
            let (bytes, frames, last, kinds) = if let Some(c) = client.as_mut() {
                let last = c.settle(Duration::from_millis(1200), Duration::from_secs(90));
                (c.bytes, c.kinds.iter().filter(|(k, _)| is_frame(k)).map(|(_, v)| v.0).sum::<usize>(), last, c.kinds_line())
            } else {
                let c = control.as_mut().unwrap();
                let last = c.settle(Duration::from_millis(1200));
                (c.bytes, c.lines, last, String::new())
            };
            println!(
                "[{mode}] {name:<20} {:>9} B in {:>4} frames, settled {:>10}  {kinds}",
                bytes,
                frames,
                ms(last.map(|l| l.saturating_duration_since(t)))
            );
            if name == "less, 40 lines down" {
                send(&mut client, &mut control, &p3, "q");
                thread::sleep(Duration::from_millis(300));
            }
        }
        println!("[{mode}] typing echo {}", stats(echo));
        if let Some(mut c) = client {
            c.request("client_shell.surface.set", serde_json::json!({ "active": false }));
        }
        thread::sleep(Duration::from_millis(500));
    }
    Ok(())
}

fn server_rss() -> String {
    remote(&format!(
        "ps -o rss= -p $(pgrep -f 'herdr --session {} server' | head -1) | tr -d ' '",
        env("SPIKE_SESSION")
    ))
    .trim()
    .to_string()
        + " KB"
}

fn write_raw(path: &str, frames: &[Vec<u8>]) {
    let mut out = Vec::new();
    for f in frames {
        out.extend_from_slice(&(f.len() as u32).to_le_bytes());
        out.extend_from_slice(f);
    }
    std::fs::write(path, out).unwrap();
}

/// The second pass: what the first run could not measure cleanly.
fn again() -> io::Result<()> {
    let out = env("SPIKE_OUT");
    std::fs::create_dir_all(&out).ok();
    let rhome = env("SPIKE_RHOME");
    let mut put = ssh_base().arg(format!("cat > {rhome}/pattern.sh")).stdin(Stdio::piped()).spawn().unwrap();
    put.stdin.take().unwrap().write_all(PATTERN_SH.as_bytes()).unwrap();
    put.wait().ok();
    println!("remote locale in a pane's environment: {}", remote(&format!("{} --version >/dev/null; echo LANG=$LANG", remote_herdr())).trim());

    let created = json(&herdr(&["workspace", "create", "--label", "again"]));
    let result = &created["result"];
    let tab1 = result["tab"]["tab_id"].as_str().unwrap().to_string();
    let p1 = result["root_pane"]["pane_id"].as_str().unwrap().to_string();
    let workspace = result["workspace"]["workspace_id"].as_str().unwrap().to_string();
    let split = json(&herdr(&["pane", "split", &p1, "--direction", "right"]));
    let p2 = split["result"]["pane"]["pane_id"].as_str().unwrap_or("?").to_string();
    let tab2c = json(&herdr(&["tab", "create", "--workspace", &workspace, "--label", "behind"]));
    let tab2 = tab2c["result"]["tab"]["tab_id"].as_str().unwrap_or("?").to_string();
    let p3 = tab2c["result"]["root_pane"]["pane_id"].as_str().unwrap_or("?").to_string();
    herdr(&["tab", "focus", &tab1]);
    println!("workspace {workspace} tab1 {tab1} [{p1} | {p2}] tab2 {tab2} [{p3}]");

    println!("\n== A. connecting, one client at a time, alternating");
    for round in 0..5 {
        for (name, transport) in [("exec", Transport::Exec), ("fwd", Transport::Forward)] {
            let (c, hs, first) = Client::connect(name, 160, 45, transport, Opts::default());
            println!("[{name} {round}] welcome {} first surface {}", ms(Some(hs)), ms(first));
            drop(c);
            thread::sleep(Duration::from_millis(400));
        }
    }
    let (c, hs, first) = Client::connect("own", 160, 45, Transport::Exec, Opts { own: true, ..Default::default() });
    println!("[exec on a new TCP connection] welcome {} first surface {}", ms(Some(hs)), ms(first));
    drop(c);

    println!("\n== B. key echo, one client alone");
    for (name, transport) in [("exec", Transport::Exec), ("fwd", Transport::Forward), ("exec", Transport::Exec)] {
        let (mut c, _, _) = Client::connect(name, 160, 45, transport, Opts::default());
        c.pump(Duration::from_millis(400));
        let mut v = vec![];
        for _ in 0..40 {
            c.drain();
            let t = Instant::now();
            c.text(&p1, "x");
            if let Some(d) = c.frame_after(t, Duration::from_secs(3)) {
                v.push(d.as_secs_f64() * 1000.0);
            }
            c.pump(Duration::from_millis(60));
            c.input(&p1, vec![key(ClientKeyCode::Backspace, 0)]);
            c.pump(Duration::from_millis(100));
        }
        println!("[{name}] echo {}", stats(v));
        c.request("client_shell.surface.set", serde_json::json!({ "active": false }));
    }

    println!("\n== C. the phone, on its own TCP connection, stalls (SIGSTOP on its ssh) while the mac works");
    let (mut mac, _, _) = Client::connect("mac", 160, 45, Transport::Exec, Opts::default());
    let (mut phone, _, _) = Client::connect("phone", 50, 30, Transport::Exec, Opts { own: true, ..Default::default() });
    phone.text(&p2, " ");
    phone.text(&p2, "\u{7f}");
    phone.pump(Duration::from_millis(500));
    mac.pump(Duration::from_millis(200));
    println!("server RSS before: {}", server_rss());
    phone.kill("STOP");
    let mut v = vec![];
    for _ in 0..8 {
        mac.drain();
        let t = Instant::now();
        mac.text(&p1, "x");
        if let Some(d) = mac.frame_after(t, Duration::from_secs(3)) {
            v.push(d.as_secs_f64() * 1000.0);
        }
        mac.pump(Duration::from_millis(60));
        mac.input(&p1, vec![key(ClientKeyCode::Backspace, 0)]);
        mac.pump(Duration::from_millis(100));
    }
    println!("[mac] echo with the phone stalled {}", stats(v));
    mac.reset_counts();
    let t = Instant::now();
    mac.text(&p1, "seq 1 300000\r");
    let first = mac.frame_after(t, Duration::from_secs(5));
    let last = mac.settle(Duration::from_millis(1500), Duration::from_secs(60));
    println!(
        "[mac] flood with the phone stalled: first frame {}, settled {}, {} B in {} frames, longest gap {}",
        ms(first),
        ms(last.map(|l| l.saturating_duration_since(t))),
        mac.bytes,
        mac.gaps.len() + 1,
        ms(mac.gaps.iter().max().copied())
    );
    println!("[mac] last row of {p1}: {:?}", (0..43).rev().map(|r| mac.row_text(&p1, r)).find(|r| !r.is_empty()));
    mac.reset_counts();
    mac.text(&p1, "top -d 0.2\r");
    for i in 1..=3 {
        mac.pump(Duration::from_secs(5));
        println!("[mac] top, {}s with the phone stalled: {} B so far, server RSS {}", i * 5, mac.bytes, server_rss());
    }
    mac.text(&p1, "q");
    mac.pump(Duration::from_millis(500));
    let before = phone.bytes;
    let surfaces_before = phone.surfaces;
    phone.kill("CONT");
    let t = Instant::now();
    let first = phone.frame_after(t, Duration::from_secs(10));
    let last = phone.settle(Duration::from_millis(1000), Duration::from_secs(60));
    println!(
        "[phone] resumed: first frame {}, settled {}, {} B more, {} new full surfaces; server RSS {}",
        ms(first),
        ms(last.map(|l| l.saturating_duration_since(t))),
        phone.bytes - before,
        phone.surfaces - surfaces_before,
        server_rss()
    );
    drop(phone);

    println!("\n== D. history: whole-history selection, and PageUp");
    herdr(&["pane", "run", &p1, "clear; seq 1 3000"]);
    thread::sleep(Duration::from_millis(1500));
    mac.pump(Duration::from_millis(300));
    if let Some(m) = mac.pane(&p1).and_then(|p| p.scroll) {
        let last_row = (m.max_offset_from_bottom + m.viewport_rows - 1) as u32;
        let (r, took) = mac.request(
            "pane.selection.read",
            serde_json::json!({ "pane_id": p1, "anchor": { "row": 0, "col": 0 }, "cursor": { "row": last_row, "col": 76 } }),
        );
        println!("[mac] selection rows 0..{last_row}: {} -> {} bytes, starts {:?}", ms(took), r.len(), r.chars().take(160).collect::<String>());
    }
    mac.drain();
    let t = Instant::now();
    mac.input(&p1, vec![key(ClientKeyCode::PageUp, 0)]);
    let p1c = p1.clone();
    let paged = mac.until("page up", t, Duration::from_secs(3), move |c| {
        c.pane(&p1c).and_then(|p| p.scroll).is_some_and(|s| s.offset_from_bottom > 0)
    });
    println!("[mac] PageUp at a shell prompt: {} scroll {:?}", ms(paged), mac.pane(&p1).and_then(|p| p.scroll));
    mac.input(&p1, vec![key(ClientKeyCode::Char('z'), 0), key(ClientKeyCode::Backspace, 0)]);
    mac.text(&p1, "seq 1 500 | less\r");
    mac.pump(Duration::from_millis(1000));
    let top_before = mac.row_text(&p1, 0);
    mac.input(&p1, vec![key(ClientKeyCode::PageDown, 0)]);
    mac.pump(Duration::from_millis(500));
    println!(
        "[mac] PageDown in less (alternate screen {:?}): top row {:?} -> {:?}",
        mac.pane(&p1).map(|p| p.alternate_screen_active),
        top_before,
        mac.row_text(&p1, 0)
    );
    mac.text(&p1, "q");
    mac.pump(Duration::from_millis(300));

    println!("\n== E. fidelity fixtures again, with a UTF-8 locale");
    let (mut win2, _, _) = Client::connect("win2", 120, 40, Transport::Exec, Opts::default());
    win2.request("tab.focus", serde_json::json!({ "tab_id": tab2 }));
    win2.pump(Duration::from_millis(500));
    win2.record = Some(vec![]);
    herdr(&["pane", "run", &p3, &format!("bash {rhome}/pattern.sh")]);
    win2.pump(Duration::from_millis(1500));
    for c in "typed: 中文 é 😀".chars() {
        win2.text(&p3, &c.to_string());
        win2.pump(Duration::from_millis(40));
    }
    win2.pump(Duration::from_millis(500));
    herdr(&["pane", "run", &p3, "seq 1 60; printf '\\e[2 q'"]);
    win2.pump(Duration::from_millis(1000));
    let recorded = win2.record.take().unwrap();
    std::fs::write(format!("{out}/surfaces-pattern-utf8.json"), serde_json::to_vec(&recorded).unwrap()).unwrap();
    println!("[win2] recorded {} messages", recorded.len());
    win2.request("client_shell.surface.set", serde_json::json!({ "active": false }));
    drop(win2);

    println!("\n== F. raw frames for compression and the control stream's less");
    mac.request("tab.focus", serde_json::json!({ "tab_id": tab2 }));
    mac.pump(Duration::from_millis(500));
    for (name, command, secs) in [("seq", "seq 1 200000\r", 3u64), ("top", "top -d 0.5\r", 5), ("less", "seq 1 2000 | less\r", 3)] {
        mac.settle(Duration::from_millis(300), Duration::from_secs(5));
        mac.raw = Some(vec![]);
        mac.text(&p3, command);
        if name == "less" {
            mac.pump(Duration::from_millis(800));
            for _ in 0..40 {
                mac.input(&p3, vec![key(ClientKeyCode::Down, 0)]);
                mac.pump(Duration::from_millis(30));
            }
        }
        mac.pump(Duration::from_secs(secs));
        if name != "seq" {
            mac.text(&p3, "q");
        }
        mac.settle(Duration::from_millis(800), Duration::from_secs(30));
        let raw = mac.raw.take().unwrap();
        write_raw(&format!("{out}/raw-endpoint-{name}.bin"), &raw);
        println!("[mac] {name}: {} frames, {} B", raw.len(), raw.iter().map(Vec::len).sum::<usize>());
    }
    mac.request("client_shell.surface.set", serde_json::json!({ "active": false }));
    drop(mac);
    thread::sleep(Duration::from_millis(500));
    let (mut control, _) = Control::open(&p3, 160, 45);
    for (name, command, secs) in [("seq", "seq 1 200000\r", 3u64), ("top", "top -d 0.5\r", 5), ("less", "seq 1 2000 | less\r", 3)] {
        control.settle(Duration::from_millis(300));
        control.raw = Some(vec![]);
        control.text(command);
        if name == "less" {
            thread::sleep(Duration::from_millis(800));
            for _ in 0..40 {
                control.text("\u{1b}[B");
                thread::sleep(Duration::from_millis(30));
            }
        }
        thread::sleep(Duration::from_secs(secs));
        if name != "seq" {
            control.text("q");
        }
        control.settle(Duration::from_millis(800));
        let raw = control.raw.take().unwrap();
        write_raw(&format!("{out}/raw-control-{name}.bin"), &raw.iter().map(|l| l.as_bytes().to_vec()).collect::<Vec<_>>());
        println!("[control] {name}: {} lines, {} B; last {:?}", raw.len(), raw.iter().map(String::len).sum::<usize>(), control.last_line);
    }
    Ok(())
}

#[cfg(test)]
mod fidelity {
    //! Cells to VT with herdr's own encoder, VT into a fresh libghostty terminal, and back to cells the way the server
    //! makes them. What survives is what nyaterminal's libghostty would show from an endpoint surface.
    use crate::protocol::render_ansi::BlitEncoder;
    use crate::protocol::{CellData, FrameData, ServerMessage};
    use ratatui::layout::Rect;

    fn roundtrip(bytes: &[u8], width: u16, height: u16) -> FrameData {
        let runtime = crate::terminal::TerminalRuntime::test_with_screen_bytes(width, height, bytes);
        let area = Rect::new(0, 0, width, height);
        let (buffer, cursor) = crate::server::render_stream::render_terminal_virtual(&runtime, area);
        let links = runtime.visible_hyperlinks(area);
        FrameData::from_ratatui_buffer_with_hyperlinks(&buffer, cursor, &links)
    }

    fn link(frame: &FrameData, cell: &CellData) -> Option<String> {
        cell.hyperlink.and_then(|i| frame.hyperlinks.get(i as usize).cloned())
    }

    fn compare(label: &str, want: &FrameData, got: &FrameData) -> usize {
        let mut diffs = 0;
        for y in 0..want.height {
            for x in 0..want.width {
                let i = usize::from(y) * usize::from(want.width) + usize::from(x);
                let (a, b) = (&want.cells[i], &got.cells[i]);
                let same = a.symbol == b.symbol && a.fg == b.fg && a.bg == b.bg && a.modifier == b.modifier && a.skip == b.skip;
                let same_link = link(want, a) == link(got, b);
                if !same || !same_link {
                    diffs += 1;
                    if diffs <= 25 {
                        println!(
                            "{label} ({x},{y}): want {:?} fg {:08x} bg {:08x} mod {:04x} skip {} link {:?} / got {:?} fg {:08x} bg {:08x} mod {:04x} skip {} link {:?}",
                            a.symbol, a.fg, a.bg, a.modifier, a.skip, link(want, a), b.symbol, b.fg, b.bg, b.modifier, b.skip, link(got, b)
                        );
                    }
                }
            }
        }
        let cursor = want.cursor == got.cursor;
        println!("{label}: {diffs} cells differ of {}; cursor same {cursor} ({:?} / {:?})", want.cells.len(), want.cursor, got.cursor);
        diffs + usize::from(!cursor)
    }

    #[tokio::test]
    async fn spike_fidelity() {
        let dir = std::env::var("SPIKE_OUT").expect("SPIKE_OUT");
        let messages: Vec<ServerMessage> =
            serde_json::from_slice(&std::fs::read(format!("{dir}/{}", std::env::var("SPIKE_FIXTURE").unwrap_or("surfaces-pattern.json".into()))).unwrap()).unwrap();
        let mut encoder = BlitEncoder::new();
        let mut stream = Vec::new();
        let mut kept: Option<FrameData> = None;
        let (mut fulls, mut patches, mut fallbacks, mut diffs) = (0, 0, 0, 0);
        for message in messages {
            match message {
                ServerMessage::PaneSurface(surface) => {
                    fulls += 1;
                    let encoded = encoder.encode(&surface.frame, false);
                    stream.extend_from_slice(&encoded.bytes);
                    encoder.commit(surface.frame.clone(), encoded);
                    kept = Some(surface.frame);
                }
                ServerMessage::PaneSurfacePatch(patch) => {
                    patches += 1;
                    let Some(frame) = kept.as_mut() else { continue };
                    crate::protocol::surface_delta::apply_rows(&mut frame.cells, frame.width, &patch.rows);
                    frame.cursor = patch.cursor.clone();
                    match encoder.encode_patch(&patch.rows, patch.cursor.clone(), false) {
                        Some(encoded) => {
                            stream.extend_from_slice(&encoded.bytes);
                            encoder.commit_patch(&patch.rows, patch.cursor.clone(), encoded);
                        }
                        None => {
                            fallbacks += 1;
                            let encoded = encoder.encode(frame, false);
                            stream.extend_from_slice(&encoded.bytes);
                            encoder.commit(frame.clone(), encoded);
                        }
                    }
                }
                _ => {}
            }
            // Every step, not only the end: the picture must be right after each frame.
            if let Some(frame) = kept.as_ref() {
                let got = roundtrip(&stream, frame.width, frame.height);
                let step = compare(&format!("after message {}", fulls + patches), frame, &got);
                diffs += step;
            }
        }
        println!("{fulls} surfaces, {patches} patches ({fallbacks} re-encoded whole), {} VT bytes, {diffs} differences over all steps", stream.len());
        for shape in [b"\x1b[5 q", b"\x1b[2 q"] {
            println!("VT carries {:?}: {}", String::from_utf8_lossy(shape), stream.windows(shape.len()).any(|w| w == shape));
        }
        let final_frame = kept.unwrap();
        let first_rows: Vec<String> = (0..14u16)
            .map(|y| {
                (0..final_frame.width)
                    .map(|x| &final_frame.cells[usize::from(y) * usize::from(final_frame.width) + usize::from(x)])
                    .filter(|c| !c.skip)
                    .map(|c| c.symbol.as_str())
                    .collect::<String>()
                    .trim_end()
                    .to_string()
            })
            .collect();
        println!("final rows: {first_rows:#?}");
        println!("hyperlinks: {:?}", final_frame.hyperlinks);
    }
}

/// nyaterminal: golden bincode and JSON fixtures for the Swift endpoint codec, written with herdr's own types.
/// Run: `cargo test --release --bin herdr nya_golden -- --nocapture`. Output dir: NYA_GOLDEN_OUT.
#[cfg(test)]
mod nya_golden {
    use crate::protocol::endpoint::*;
    use crate::protocol::*;

    fn out_dir() -> std::path::PathBuf {
        let dir = std::env::var("NYA_GOLDEN_OUT")
            .unwrap_or_else(|_| "/Users/lyn/Code/nyaterminal/Tests/Fixtures/endpoint/golden".into());
        std::fs::create_dir_all(&dir).unwrap();
        dir.into()
    }

    fn write<M: serde::Serialize + serde::de::DeserializeOwned + PartialEq + std::fmt::Debug>(name: &str, msg: &M) {
        let bytes = bincode::serde::encode_to_vec(msg, bincode::config::standard()).unwrap();
        let (back, used): (M, usize) = bincode::serde::decode_from_slice(&bytes, bincode::config::standard()).unwrap();
        assert_eq!(&back, msg);
        assert_eq!(used, bytes.len());
        std::fs::write(out_dir().join(format!("{name}.bin")), &bytes).unwrap();
        println!("{name}: {} bytes", bytes.len());
    }

    fn write_json(name: &str, json: String) {
        std::fs::write(out_dir().join(format!("{name}.json")), json).unwrap();
    }

    fn key(code: ClientKeyCode, modifiers: u8) -> ClientPaneInputEvent {
        ClientPaneInputEvent::Key {
            code,
            modifiers,
            kind: ClientKeyKind::Press,
            repeat_count: 1,
            shifted_codepoint: None,
            generated_text: None,
            tracks_release: false,
            physical_key_id: None,
            windows_record: None,
        }
    }

    fn mouse(kind: ClientMouseKind, column: u16, row: u16, modifiers: u8, lines: u16) -> ClientPaneInputEvent {
        ClientPaneInputEvent::Mouse {
            kind,
            position: ClientMousePosition::Cell { column, row },
            geometry: None,
            modifiers,
            lines,
        }
    }

    fn color(r: u8, g: u8, b: u8) -> ClientHostColor {
        ClientHostColor { r, g, b }
    }

    fn cell(symbol: &str, fg: u32, bg: u32, modifier: u16, skip: bool, hyperlink: Option<u32>) -> CellData {
        CellData { symbol: symbol.into(), fg, bg, modifier, skip, hyperlink }
    }

    fn rect(x: u16, y: u16, width: u16, height: u16) -> SurfaceRect {
        SurfaceRect { x, y, width, height }
    }

    fn client_messages() {
        write("client-control", &ClientMessage::EndpointControl {
            kind: ENDPOINT_HELLO_KIND.into(),
            data: r#"{"generation":1}"#.into(),
        });
        write("client-control-long", &ClientMessage::EndpointControl {
            kind: HEALTH_PING_KIND.into(),
            data: format!("é漢🙂{}", "x".repeat(300)),
        });
        write("client-resize", &ClientMessage::ClientShellResize {
            cell_width_px: 70_000,
            cell_height_px: 300,
            surface_size: ClientSurfaceSize { cols: 251, rows: 24 },
            pixel_mouse: false,
        });
        let codes = [
            ClientKeyCode::Backspace, ClientKeyCode::Enter, ClientKeyCode::Left, ClientKeyCode::Right,
            ClientKeyCode::Up, ClientKeyCode::Down, ClientKeyCode::Home, ClientKeyCode::End,
            ClientKeyCode::PageUp, ClientKeyCode::PageDown, ClientKeyCode::Tab, ClientKeyCode::BackTab,
            ClientKeyCode::Delete, ClientKeyCode::Insert, ClientKeyCode::Esc, ClientKeyCode::Char('a'),
            ClientKeyCode::Char('é'), ClientKeyCode::Char('漢'), ClientKeyCode::Char('🙂'), ClientKeyCode::F(1),
            ClientKeyCode::F(12), ClientKeyCode::F(255), ClientKeyCode::Null,
        ];
        let mut events: Vec<_> = codes.iter().enumerate().map(|(i, c)| key(c.clone(), i as u8)).collect();
        events.push(ClientPaneInputEvent::Key {
            code: ClientKeyCode::Char('é'),
            modifiers: 0xFF,
            kind: ClientKeyKind::Repeat,
            repeat_count: 300,
            shifted_codepoint: Some(0x1F600),
            generated_text: Some("É🙂".into()),
            tracks_release: true,
            physical_key_id: Some(70_000),
            windows_record: None,
        });
        events.push(ClientPaneInputEvent::Key {
            code: ClientKeyCode::Enter,
            modifiers: 2,
            kind: ClientKeyKind::Release,
            repeat_count: 0,
            shifted_codepoint: Some(250),
            generated_text: Some(String::new()),
            tracks_release: false,
            physical_key_id: Some(251),
            windows_record: None,
        });
        write("client-pane-keys", &ClientMessage::ClientShellPaneInput { pane_id: "w1:p2".into(), events });
        let events = vec![
            ClientPaneInputEvent::TextCommit("héllo 🙂".into()),
            ClientPaneInputEvent::Paste("line1\nline2\t漢".into()),
            mouse(ClientMouseKind::Down(ClientMouseButton::Left), 0, 0, 0, 1),
            mouse(ClientMouseKind::Up(ClientMouseButton::Right), 251, 300, 4, 1),
            mouse(ClientMouseKind::Drag(ClientMouseButton::Middle), 65_535, 7, 8, 1),
            mouse(ClientMouseKind::Moved, 3, 4, 0, 1),
            mouse(ClientMouseKind::ScrollUp, 1, 2, 2, 3),
            mouse(ClientMouseKind::ScrollDown, 1, 2, 0, 300),
            mouse(ClientMouseKind::ScrollLeft, 1, 2, 0, 1),
            mouse(ClientMouseKind::ScrollRight, 1, 2, 0, 1),
        ];
        write("client-pane-mixed", &ClientMessage::ClientShellPaneInput { pane_id: "工作:p1".into(), events });
        write("client-pane-empty", &ClientMessage::ClientShellPaneInput { pane_id: String::new(), events: vec![] });
        write("client-request", &ClientMessage::ClientShellEndpointRequest {
            boot_id: "1481547-179395476437531138".into(),
            request: r#"{"id":"nya-1","method":"pane.focus","params":{"pane_id":"w1:p2"}}"#.into(),
        });
        write("client-theme-fg", &ClientMessage::ClientShellHostTheme {
            update: ClientHostThemeUpdate::DefaultColor {
                kind: ClientHostDefaultColorKind::Foreground,
                color: color(0xee, 0xdd, 0xcc),
            },
        });
        write("client-theme-bg", &ClientMessage::ClientShellHostTheme {
            update: ClientHostThemeUpdate::DefaultColor {
                kind: ClientHostDefaultColorKind::Background,
                color: color(0x10, 0x20, 0xff),
            },
        });
        write("client-theme-palette", &ClientMessage::ClientShellHostTheme {
            update: ClientHostThemeUpdate::PaletteColors(vec![(0, color(1, 2, 3)), (255, color(251, 252, 253))]),
        });
        write("client-theme-dark", &ClientMessage::ClientShellHostTheme {
            update: ClientHostThemeUpdate::Appearance(ClientHostAppearance::Dark),
        });
        write("client-theme-light", &ClientMessage::ClientShellHostTheme {
            update: ClientHostThemeUpdate::Appearance(ClientHostAppearance::Light),
        });
        write("client-focus-true", &ClientMessage::ClientShellFocus { focused: true });
        write("client-focus-false", &ClientMessage::ClientShellFocus { focused: false });
        write("client-detach", &ClientMessage::Detach);
    }

    fn asset_key(source: SurfaceGraphicsSource, format: SurfaceGraphicsFormat) -> SurfaceGraphicsAssetKey {
        SurfaceGraphicsAssetKey {
            source,
            image_width: 70_000,
            image_height: 2,
            format,
            data_len: 300,
            data_fingerprint: u64::MAX,
        }
    }

    fn full_surface() -> PaneSurfaceFrame {
        let frame = FrameData {
            cells: vec![
                cell("a", 0, 0, 0, false, None),
                cell("漢", 0x02_FF_80_00, 0x01_00_00_FB, 0xF001, false, Some(0)),
                cell("", 0x02_FF_80_00, 0x01_00_00_FB, 0xF001, true, Some(0)),
                cell("👩‍💻", 0x00_00_00_10, 0x02_00_00_00, 0x0100, false, Some(70_000)),
                cell("e\u{301}", 7, 0, 1, false, None),
                cell(" ", 0, 0, 0, false, None),
            ],
            width: 3,
            height: 2,
            cursor: Some(CursorState { x: 2, y: 1, visible: true, shape: 5 }),
            hyperlinks: vec!["https://example.com/é".into()],
            graphics: vec![0x1b, b'_', b'G', 0xff, 0],
        };
        let popup_frame = FrameData {
            cells: vec![cell("p", 1, 2, 3, false, None)],
            width: 1,
            height: 1,
            cursor: None,
            hyperlinks: vec![],
            graphics: vec![],
        };
        let pane_key = asset_key(
            SurfaceGraphicsSource::Terminal {
                target: SurfaceGraphicsTarget::Pane { pane_id: "w1:p1".into() },
                image_id: 70_000,
            },
            SurfaceGraphicsFormat::Png,
        );
        PaneSurfaceFrame {
            boot_id: "boot-é".into(),
            projection_revision: 1 << 40,
            surface_revision: 65_536,
            frame,
            panes: vec![
                PaneSurfacePane {
                    pane_id: "w1:p1".into(),
                    content_revision: 251,
                    rect: rect(0, 0, 2, 2),
                    inner_rect: rect(0, 0, 2, 1),
                    scrollbar_rect: Some(rect(1, 0, 1, 1)),
                    scroll: Some(PaneSurfaceScrollMetrics {
                        offset_from_bottom: 0,
                        max_offset_from_bottom: 1 << 33,
                        viewport_rows: 300,
                    }),
                    focused: true,
                    mouse_reporting: false,
                    sgr_pixel_mouse: true,
                    alternate_screen_active: false,
                    pixel_width: 70_000,
                    pixel_height: 250,
                },
                PaneSurfacePane {
                    pane_id: "w1:p2".into(),
                    content_revision: 0,
                    rect: rect(2, 0, 1, 2),
                    inner_rect: rect(2, 0, 1, 2),
                    scrollbar_rect: None,
                    scroll: None,
                    focused: false,
                    mouse_reporting: true,
                    sgr_pixel_mouse: false,
                    alternate_screen_active: true,
                    pixel_width: 0,
                    pixel_height: 0,
                },
            ],
            splits: vec![
                PaneSurfaceSplit {
                    direction: PaneSurfaceSplitDirection::Vertical,
                    pos: 300,
                    area: rect(0, 0, 3, 2),
                    hit_rect: rect(1, 0, 1, 2),
                    path: vec![true, false, true],
                },
                PaneSurfaceSplit {
                    direction: PaneSurfaceSplitDirection::Horizontal,
                    pos: 1,
                    area: rect(0, 0, 3, 2),
                    hit_rect: rect(0, 1, 3, 1),
                    path: vec![],
                },
            ],
            popup: Some(Box::new(ClientShellPopupSurface {
                terminal_id: "popup-1".into(),
                title: "Popup ✨".into(),
                width: Some(ClientShellPopupSize::Cells(300)),
                height: Some(ClientShellPopupSize::Percent(50)),
                frame: popup_frame,
                mouse_reporting: true,
                sgr_pixel_mouse: false,
                pixel_width: 8,
                pixel_height: 16,
            })),
            graphics: SurfaceGraphicsScene {
                assets: vec![SurfaceGraphicsAsset { key: pane_key.clone(), data: (0..=255).chain(0..44).collect() }],
                placements: vec![SurfaceGraphicsPlacement {
                    asset: pane_key,
                    logical_placement_id: 70_000,
                    x: 1,
                    y: 251,
                    cols: 2,
                    rows: 3,
                    source_x: 4,
                    source_y: 5,
                    source_width: 600,
                    source_height: 70_001,
                    x_offset: 7,
                    y_offset: 8,
                    z: -1_000_000_000,
                    scrollback_offset: 9,
                }],
                retained_assets: vec![
                    asset_key(
                        SurfaceGraphicsSource::PaneLayer { pane_id: "w1:p2".into(), layer_id: "layer".into() },
                        SurfaceGraphicsFormat::Rgb,
                    ),
                    asset_key(
                        SurfaceGraphicsSource::Terminal {
                            target: SurfaceGraphicsTarget::Popup { terminal_id: "popup-1".into() },
                            image_id: 1,
                        },
                        SurfaceGraphicsFormat::Rgba,
                    ),
                ],
            },
        }
    }

    fn server_messages() {
        write("server-shutdown-none", &ServerMessage::ServerShutdown { reason: None });
        write("server-shutdown-some", &ServerMessage::ServerShutdown { reason: Some("bye é".into()) });
        write("server-clipboard", &ServerMessage::Clipboard { data: "aGVsbG8=".into() });
        write("server-bell", &ServerMessage::TerminalBell { count: 300 });
        write("server-surface", &ServerMessage::PaneSurface(full_surface()));
        write("server-surface-minimal", &ServerMessage::PaneSurface(PaneSurfaceFrame {
            boot_id: "b".into(),
            projection_revision: 0,
            surface_revision: 1,
            frame: FrameData {
                cells: vec![],
                width: 0,
                height: 0,
                cursor: None,
                hyperlinks: vec![],
                graphics: vec![],
            },
            panes: vec![],
            splits: vec![],
            popup: None,
            graphics: SurfaceGraphicsScene::default(),
        }));
        let surface = full_surface();
        write("server-patch", &ServerMessage::PaneSurfacePatch(PaneSurfacePatch {
            boot_id: "boot-é".into(),
            projection_revision: 1 << 40,
            base_surface_revision: 65_536,
            surface_revision: 65_537,
            rows: vec![
                PaneSurfacePatchRow { x: 1, y: 0, cells: surface.frame.cells[1..3].to_vec() },
                PaneSurfacePatchRow { x: 0, y: 1, cells: vec![cell("Z", 3, 4, 5, false, None)] },
            ],
            panes: vec![surface.panes[0].clone()],
            cursor: Some(CursorState { x: 300, y: 1, visible: false, shape: 0 }),
        }));
        write("server-patch-nocursor", &ServerMessage::PaneSurfacePatch(PaneSurfacePatch {
            boot_id: "b".into(),
            projection_revision: 2,
            base_surface_revision: 3,
            surface_revision: 4,
            rows: vec![],
            panes: vec![],
            cursor: None,
        }));
        write("server-response-chunk", &ServerMessage::ClientShellEndpointResponseChunk {
            boot_id: "boot".into(),
            request_id: "nya-1".into(),
            final_chunk: true,
            data: br#"{"id":"nya-1","result":{"type":"ok"}}"#.to_vec(),
        });
        write("server-response-chunk-partial", &ServerMessage::ClientShellEndpointResponseChunk {
            boot_id: "boot".into(),
            request_id: "nya-2".into(),
            final_chunk: false,
            data: vec![0xe6, 0xbc],
        });
        write("server-control", &ServerMessage::EndpointControl {
            kind: ENDPOINT_WELCOME_KIND.into(),
            data: r#"{"generation":1}"#.into(),
        });
        write("server-shell-error", &ServerMessage::ClientShellError { message: "nope 🙅".into() });
        write("server-title-some", &ServerMessage::WindowTitle { title: Some("vim — é".into()) });
        write("server-title-none", &ServerMessage::WindowTitle { title: None });
        // Variants the Swift client reads past by tag.
        write("server-welcome", &ServerMessage::Welcome {
            version: 22,
            encoding: RenderEncoding::TerminalAnsi,
            error: Some("x".into()),
        });
        write("server-reload-sound", &ServerMessage::ReloadSoundConfig);
        write("server-mouse-capture", &ServerMessage::MouseCapture { enabled: true, sgr_pixels: false });
        write("server-keyboard-report-all", &ServerMessage::ClientShellKeyboardReportAll { enabled: true });
        write("server-notify", &ServerMessage::Notify {
            kind: NotifyKind::Toast,
            message: "m".into(),
            body: None,
        });
    }

    fn json_fixtures() {
        let hello = EndpointClientHello {
            generation: ENDPOINT_PROTOCOL_GENERATION,
            cell_width_px: 8,
            cell_height_px: 17,
            surface_size: ClientSurfaceSize { cols: 120, rows: 40 },
            pixel_mouse: false,
            direct_graphics: false,
            endpoint_keybindings: false,
            mouse_capture: true,
            surface_active: true,
            surface_reuse: false,
            surface_delta: false,
            surface_scroll: false,
            snapshot_codecs: vec![SNAPSHOT_CODEC_V1.into()],
            surface_codecs: vec![SURFACE_CODEC_V1.into()],
            input_codecs: vec![INPUT_CODEC_V1.into()],
            blob_codecs: vec![BLOB_CODEC_V1.into()],
        };
        write_json("hello", serde_json::to_string(&hello).unwrap());
        let mut welcome = EndpointServerWelcome::compatible(vec!["pane.focus".into(), "tab.focus".into()]);
        welcome.server_version = "0.9.5".into();
        write_json("welcome", serde_json::to_string(&welcome).unwrap());
        let mut refused = EndpointServerWelcome::incompatible("unsupported_generation", "generation 2 required");
        refused.server_version = "0.9.5".into();
        write_json("welcome-error", serde_json::to_string(&refused).unwrap());
        write_json("snapshot", serde_json::to_string(&snapshot()).unwrap());
        write_json(
            "agent-completions",
            serde_json::to_string(&EndpointAgentCompletions {
                boot_id: "boot".into(),
                revision: 9,
                completions: [("w1:p2".to_string(), 3u64)].into_iter().collect(),
            })
            .unwrap(),
        );
        let success = crate::api::schema::SuccessResponse {
            id: "nya-1".into(),
            result: crate::api::schema::ResponseResult::Pong {
                version: "0.9.5".into(),
                protocol: 22,
                capabilities: None,
            },
        };
        write_json("response-success", serde_json::to_string(&success).unwrap());
        write_json(
            "response-error",
            crate::server::client_commands::error_response("nya-2".into(), "pane_not_found", "no pane w9:p9"),
        );
    }

    fn snapshot() -> ClientShellSnapshot {
        use crate::api::schema::AgentStatus;
        ClientShellSnapshot {
            boot_id: "boot".into(),
            revision: 7,
            config_diagnostic: None,
            product_announcement: None,
            update_available: None,
            update_install_command: "herdr update".into(),
            server_keybindings_toml: None,
            latest_release_notes_available: false,
            integration_updates_available: false,
            worktree_directory: "/tmp/wt".into(),
            release_notes: None,
            focused_workspace_id: Some("w1".into()),
            focused_tab_id: Some("w1:t2".into()),
            focused_pane_id: Some("w1:p3".into()),
            tab_bar_right: vec![],
            tab_bar_right_separator: " · ".into(),
            agent_view_label: None,
            agent_order: vec!["w1:p3".into()],
            workspaces: vec![ClientShellWorkspace {
                workspace_id: "w1".into(),
                active_tab_id: "w1:t2".into(),
                new_workspace_cwd: "/home/lyn".into(),
                number: 1,
                label: "nyaterminal".into(),
                custom_label: false,
                branch: Some("main".into()),
                git_ahead_behind: Some((1, 2)),
                tokens: vec![("k".into(), "v".into())],
                worktree: None,
                focused: true,
                agent_status: AgentStatus::Working,
            }],
            tabs: vec![ClientShellTab {
                tab_id: "w1:t2".into(),
                workspace_id: "w1".into(),
                number: 2,
                label: "claude".into(),
                custom_label: true,
                zoomed: false,
                focused: true,
                agent_status: AgentStatus::Done,
            }],
            panes: vec![ClientShellPane {
                pane_id: "w1:p3".into(),
                workspace_id: "w1".into(),
                tab_id: "w1:t2".into(),
                label: None,
                cwd: Some("/home/lyn".into()),
                foreground_cwd: None,
                focused: true,
                right_click_passthrough: false,
            }],
            agents: vec![ClientShellAgent {
                pane_id: "w1:p3".into(),
                workspace_id: "w1".into(),
                tab_id: "w1:t2".into(),
                name: None,
                display_agent: Some("Claude".into()),
                agent: Some("claude".into()),
                title: None,
                terminal_title: None,
                terminal_title_stripped: None,
                agent_status: AgentStatus::Done,
                state_change_seq: 4,
                state_labels: vec![],
                tokens: vec![],
                focused: true,
            }],
            commands: vec![],
        }
    }

    #[test]
    fn nya_golden() {
        client_messages();
        server_messages();
        json_fixtures();
    }
}

#[cfg(test)]
mod nya_blit_golden {
    //! Golden VT bytes for nyaterminal's Swift port of BlitEncoder: inputs and herdr's output, driven the way herdr's
    //! client drives the encoder (`ClientState::try_present_frame_to`, `ClientState::present_surface_patch`).
    use crate::protocol::render_ansi::BlitEncoder;
    use crate::protocol::{CellData, CursorState, FrameData, PaneSurfacePatchRow, ServerMessage};
    use base64::Engine;
    use serde_json::{json, Value};
    use unicode_width::UnicodeWidthStr;

    fn b64(bytes: &[u8]) -> String {
        base64::engine::general_purpose::STANDARD.encode(bytes)
    }

    fn cell_json(cell: &CellData) -> Vec<Value> {
        vec![json!(cell.symbol), json!(cell.fg), json!(cell.bg), json!(cell.modifier), json!(cell.skip as u8), json!(cell.hyperlink)]
    }

    /// Runs of equal cells: [count, symbol, fg, bg, modifier, skip, hyperlink].
    fn cells_json(cells: &[CellData]) -> Value {
        let mut runs: Vec<Value> = Vec::new();
        let mut i = 0;
        while i < cells.len() {
            let mut n = 1;
            while i + n < cells.len() && cells[i + n] == cells[i] {
                n += 1;
            }
            let mut run = vec![json!(n)];
            run.extend(cell_json(&cells[i]));
            runs.push(Value::Array(run));
            i += n;
        }
        Value::Array(runs)
    }

    fn cursor_json(cursor: &Option<CursorState>) -> Value {
        match cursor {
            Some(c) => json!([c.x, c.y, c.visible, c.shape]),
            None => Value::Null,
        }
    }

    fn frame_json(frame: &FrameData) -> Value {
        json!({"w": frame.width, "h": frame.height, "cursor": cursor_json(&frame.cursor), "links": frame.hyperlinks, "cells": cells_json(&frame.cells)})
    }

    fn rows_json(rows: &[PaneSurfacePatchRow]) -> Value {
        Value::Array(rows.iter().map(|r| json!({"x": r.x, "y": r.y, "cells": cells_json(&r.cells)})).collect())
    }

    /// One client: an encoder and the frame it last committed, as `ClientState` and its shell keep them.
    struct Client {
        encoder: BlitEncoder,
        kept: Option<FrameData>,
        steps: Vec<Value>,
    }

    impl Client {
        fn new() -> Self {
            Self { encoder: BlitEncoder::new(), kept: None, steps: Vec::new() }
        }

        fn frame(&mut self, frame: FrameData, repaint: bool) {
            let encoded = self.encoder.encode(&frame, repaint);
            self.steps.push(json!({"kind": "frame", "repaint": repaint, "frame": frame_json(&frame), "out": b64(&encoded.bytes)}));
            self.encoder.commit(frame.clone(), encoded);
            self.kept = Some(frame);
        }

        fn patch(&mut self, rows: Vec<PaneSurfacePatchRow>, cursor: Option<CursorState>) {
            let Some(kept) = self.kept.as_mut() else { return };
            let mut next = kept.clone();
            crate::protocol::surface_delta::apply_rows(&mut next.cells, next.width, &rows);
            next.cursor = cursor.clone();
            let (bytes, fallback) = match self.encoder.encode_patch(&rows, cursor.clone(), false) {
                Some(encoded) => {
                    let bytes = encoded.bytes.clone();
                    assert!(self.encoder.commit_patch(&rows, cursor.clone(), encoded));
                    (bytes, false)
                }
                None => {
                    let encoded = self.encoder.encode(&next, false);
                    let bytes = encoded.bytes.clone();
                    self.encoder.commit(next.clone(), encoded);
                    (bytes, true)
                }
            };
            *kept = next;
            self.steps.push(json!({"kind": "patch", "rows": rows_json(&rows), "cursor": cursor_json(&cursor), "fallback": fallback, "out": b64(&bytes)}));
        }

        fn case(self, name: &str) -> Value {
            json!({"name": name, "steps": self.steps})
        }
    }

    fn cell(symbol: &str) -> CellData {
        CellData { symbol: symbol.into(), fg: 0, bg: 0, modifier: 0, skip: false, hyperlink: None }
    }

    fn styled(symbol: &str, fg: u32, bg: u32, modifier: u16) -> CellData {
        CellData { symbol: symbol.into(), fg, bg, modifier, skip: false, hyperlink: None }
    }

    fn blank_frame(width: u16, height: u16) -> FrameData {
        FrameData { cells: vec![cell(" "); usize::from(width) * usize::from(height)], width, height, cursor: None, hyperlinks: Vec::new(), graphics: Vec::new() }
    }

    fn put(frame: &mut FrameData, x: u16, y: u16, cells: Vec<CellData>) {
        let start = usize::from(y) * usize::from(frame.width) + usize::from(x);
        for (i, c) in cells.into_iter().enumerate() {
            frame.cells[start + i] = c;
        }
    }

    /// A wide symbol followed by the blank cells ratatui leaves under it.
    fn wide(symbol: &str) -> Vec<CellData> {
        let mut cells = vec![cell(symbol)];
        for _ in 1..symbol.width().max(1) {
            cells.push(cell(" "));
        }
        cells
    }

    fn cursor(x: u16, y: u16, visible: bool, shape: u8) -> Option<CursorState> {
        Some(CursorState { x, y, visible, shape })
    }

    fn recorded() -> Value {
        let path = std::env::var("NYA_FIXTURE").expect("NYA_FIXTURE");
        let messages: Vec<ServerMessage> = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        let mut client = Client::new();
        for message in messages {
            match message {
                ServerMessage::PaneSurface(surface) => client.frame(surface.frame, false),
                ServerMessage::PaneSurfacePatch(patch) => client.patch(patch.rows, patch.cursor),
                _ => {}
            }
        }
        client.case("recorded")
    }

    fn colours() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(24, 6);
        let mut colours: Vec<u32> = (0..=17).collect();
        colours.extend([0x0100_0000, 0x0100_0007, 0x0100_00FF, 0x0200_0000, 0x02FF_8040, 0x02FF_FFFF, 0x0300_0001, 0xFF00_0005]);
        for (i, colour) in colours.iter().enumerate() {
            let (x, y) = ((i % 12) as u16 * 2, (i / 12) as u16);
            put(&mut frame, x, y, vec![styled("f", *colour, 0, 0), styled("b", 0, *colour, 0)]);
        }
        // Two styles that build the same SGR: 0x11 and 0 are both the default.
        put(&mut frame, 0, 4, vec![styled("x", 0x11, 0, 0), styled("y", 0, 0, 0), styled("z", 0x0300_0000, 0x0400_0000, 0)]);
        frame.cursor = cursor(0, 5, true, 0);
        client.frame(frame.clone(), false);
        put(&mut frame, 3, 1, vec![styled("Q", 0x0200_1020, 0x0100_0010, 1)]);
        put(&mut frame, 4, 1, vec![styled("R", 0x0200_1020, 0x0100_0010, 1)]);
        put(&mut frame, 10, 3, vec![styled("S", 5, 12, 0)]);
        client.frame(frame, false);
        client.case("colours")
    }

    fn modifiers() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(20, 4);
        for bit in 0..16u16 {
            put(&mut frame, bit, 0, vec![styled("m", 0, 0, 1 << bit)]);
        }
        for style in 0..8u16 {
            put(&mut frame, style * 2, 1, vec![styled("u", 0, 0, 0x08 | (style << 12)), styled("v", 0, 0, style << 12)]);
        }
        put(&mut frame, 0, 2, vec![styled("a", 3, 4, 0x1FF | (3 << 12)), styled("b", 3, 4, 0x1FF | (3 << 12)), styled("c", 0x0100_00C8, 0, 0x41)]);
        frame.cursor = cursor(1, 3, false, 2);
        client.frame(frame, false);
        client.case("modifiers")
    }

    fn cursors() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(10, 4);
        put(&mut frame, 0, 0, vec![cell("$"), cell(" "), cell("l"), cell("s")]);
        let cursors = [
            cursor(4, 0, true, 0), cursor(4, 0, true, 1), cursor(4, 0, true, 2), cursor(5, 1, true, 3), cursor(5, 1, true, 4),
            cursor(5, 1, true, 5), cursor(5, 1, true, 6), cursor(5, 1, true, 7), cursor(5, 1, true, 255), cursor(6, 2, true, 5),
            cursor(2, 2, false, 5), None, cursor(40, 30, true, 2), None, cursor(1, 1, false, 0), None,
        ];
        for c in cursors {
            frame.cursor = c;
            client.frame(frame.clone(), false);
        }
        let mut fresh = Client::new();
        frame.cursor = None;
        fresh.frame(frame.clone(), false);
        fresh.frame(frame, true);
        json!([client.case("cursors"), fresh.case("cursor-none-first")])
    }

    fn wides() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(12, 6);
        put(&mut frame, 10, 0, wide("中"));
        put(&mut frame, 0, 1, [wide("👨\u{200d}👩\u{200d}👧"), wide("🇯🇵"), wide("❤\u{fe0f}"), vec![cell("e\u{301}")], wide("👍🏽")].concat());
        put(&mut frame, 0, 2, [vec![cell("ｶ\u{ff9e}"), cell(" ")], vec![cell("\u{17D8}"), cell(" "), cell(" ")], wide("कि"), wide("한"), vec![cell("\u{2764}")]].concat());
        put(&mut frame, 0, 3, [wide("宽"), wide("字"), vec![cell("a"), cell("b")], wide("１"), vec![cell("☺\u{fe0e}")]].concat());
        put(&mut frame, 11, 4, vec![cell("文")]);
        put(&mut frame, 0, 5, vec![cell(""), cell("x"), cell("\u{200b}"), cell("y")]);
        frame.cursor = cursor(2, 3, true, 5);
        client.frame(frame.clone(), false);
        // Narrow over wide and wide over narrow: the cells right of each change are written again.
        put(&mut frame, 0, 3, vec![cell("n"), cell("m")]);
        put(&mut frame, 4, 3, wide("新"));
        put(&mut frame, 10, 0, vec![cell("o"), cell("k")]);
        put(&mut frame, 2, 1, wide("😀"));
        client.frame(frame.clone(), false);
        put(&mut frame, 0, 3, wide("再"));
        put(&mut frame, 10, 0, wide("中"));
        client.frame(frame, false);
        client.case("wide")
    }

    fn skips() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(10, 3);
        let mut skipped = cell("X");
        skipped.skip = true;
        let mut wide_skipped = cell("宽");
        wide_skipped.skip = true;
        put(&mut frame, 0, 0, vec![cell("a"), skipped.clone(), cell("b"), cell("c"), skipped.clone(), skipped.clone(), cell("d")]);
        put(&mut frame, 0, 1, vec![wide_skipped.clone(), cell("w"), cell("z")]);
        put(&mut frame, 0, 2, [wide("中"), vec![skipped.clone(), cell("q")]].concat());
        frame.cursor = cursor(9, 2, true, 0);
        client.frame(frame.clone(), false);
        put(&mut frame, 0, 0, vec![cell("A"), skipped.clone(), cell("B"), cell("C")]);
        put(&mut frame, 1, 1, vec![cell("W")]);
        put(&mut frame, 0, 2, vec![cell("n"), skipped, cell("p")]);
        client.frame(frame, false);
        client.case("skip")
    }

    fn links() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(16, 3);
        frame.hyperlinks = vec![
            "https://example.com/a".into(),
            "https://example.com/\u{1b}]8;;evil\u{7}x\ny\u{9b}z\u{7f}".into(),
            "\u{1b}\u{7}\n".into(),
            "https://example.com/文字".into(),
        ];
        let linked = |s: &str, i: u32| CellData { hyperlink: Some(i), ..cell(s) };
        put(&mut frame, 0, 0, vec![linked("a", 0), linked("b", 0), cell(" "), linked("c", 1), linked("d", 1), linked("e", 2), linked("f", 9), linked("g", 3)]);
        put(&mut frame, 0, 1, vec![linked("h", 0), styled("i", 2, 0, 1), CellData { hyperlink: Some(0), ..styled("j", 2, 0, 1) }]);
        frame.cursor = cursor(0, 2, true, 0);
        client.frame(frame.clone(), false);
        // Same URI under another index looks the same and is not written again; a changed URI is.
        let mut next = frame.clone();
        next.hyperlinks = vec!["https://example.com/b".into(), "https://example.com/\u{1b}]8;;evil\u{7}x\ny\u{9b}z\u{7f}".into(), "x".into(), "https://example.com/文字".into(), "https://example.com/a".into()];
        put(&mut next, 0, 0, vec![linked("a", 4), linked("b", 0)]);
        put(&mut next, 5, 0, vec![linked("e", 2)]);
        client.frame(next, false);
        client.case("links")
    }

    fn sizes() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(6, 2);
        put(&mut frame, 0, 0, vec![cell("o"), cell("n"), cell("e")]);
        frame.cursor = cursor(3, 0, true, 0);
        client.frame(frame, false);
        let mut bigger = blank_frame(8, 3);
        put(&mut bigger, 0, 2, vec![cell("t"), cell("w"), cell("o")]);
        bigger.cursor = cursor(3, 2, true, 0);
        client.frame(bigger.clone(), false);
        client.frame(bigger.clone(), true);
        client.frame(bigger, false);
        client.case("resize")
    }

    fn patches() -> Value {
        let mut client = Client::new();
        let mut frame = blank_frame(12, 4);
        frame.hyperlinks = vec!["https://example.com".into()];
        put(&mut frame, 0, 0, vec![cell("a"), cell("b"), cell("c")]);
        put(&mut frame, 0, 3, vec![CellData { hyperlink: Some(0), ..cell("L") }]);
        put(&mut frame, 4, 1, wide("中"));
        frame.cursor = cursor(3, 0, true, 0);
        client.frame(frame, false);
        let row = |x: u16, y: u16, cells: Vec<CellData>| PaneSurfacePatchRow { x, y, cells };
        client.patch(vec![row(3, 0, vec![cell("d"), cell("e")])], cursor(5, 0, true, 0));
        client.patch(vec![], cursor(5, 0, true, 0));
        client.patch(vec![], cursor(5, 0, true, 6));
        client.patch(vec![], None);
        client.patch(vec![row(4, 1, vec![cell("x"), cell("y"), cell("z")]), row(0, 2, [wide("字"), vec![styled("s", 2, 0, 8 | (4 << 12))]].concat())], cursor(0, 2, false, 0));
        client.patch(vec![row(4, 1, wide("宽")), row(0, 0, vec![cell("A")])], cursor(1, 1, true, 2));
        client.patch(vec![row(0, 1, vec![cell("o"), cell("v")]), row(1, 1, vec![cell("w")])], cursor(1, 1, true, 2));
        client.patch(vec![row(2, 3, vec![CellData { hyperlink: Some(0), ..cell("k") }])], cursor(1, 1, true, 2));
        client.patch(vec![row(0, 3, vec![cell("M")])], cursor(1, 1, true, 2));
        client.patch(vec![row(1, 3, vec![cell("p"), cell("q")])], cursor(1, 1, true, 2));
        client.case("patch")
    }

    /// The Swift side's cut: a wide symbol cut by either edge becomes a space in its style.
    fn crop(frame: &FrameData, x: u16, y: u16, width: u16, height: u16) -> FrameData {
        let mut out = blank_frame(width, height);
        out.hyperlinks = frame.hyperlinks.clone();
        let (start, count) = (usize::from(x), usize::from(width));
        for row in 0..usize::from(height) {
            let fy = usize::from(y) + row;
            if fy >= usize::from(frame.height) {
                break;
            }
            let end = (start + count).min(usize::from(frame.width));
            let (mut covered, mut owner) = (0usize, 0usize);
            for fx in 0..end {
                let mut c = frame.cells[fy * usize::from(frame.width) + fx].clone();
                let covered_here = covered > 0;
                let mut w = 1;
                if covered_here {
                    covered -= 1;
                } else if !c.skip {
                    // render_ansi's private `cell_width`: unicode-width, but a halfwidth voiced kana is two.
                    let chars: Vec<char> = c.symbol.chars().collect();
                    let kana = chars.len() == 2 && ('\u{ff66}'..='\u{ff9d}').contains(&chars[0]) && matches!(chars[1], '\u{ff9e}' | '\u{ff9f}');
                    w = if kana { 2 } else { c.symbol.width() };
                    covered = w.saturating_sub(1);
                    owner = fx;
                }
                if fx < start {
                    continue;
                }
                if (covered_here && owner < start) || fx + w > start + count {
                    c.symbol = " ".into();
                }
                out.cells[row * count + fx - start] = c;
            }
        }
        out.cursor = frame.cursor.clone().filter(|c| c.x >= x && c.y >= y && c.x < x + width && c.y < y + height).map(|c| CursorState { x: c.x - x, y: c.y - y, ..c });
        out
    }

    fn panes() -> Value {
        // Two panes side by side, a border column between; wide symbols across both inner edges.
        let mut frame = blank_frame(21, 4);
        frame.hyperlinks = vec!["https://example.com/left".into()];
        for y in 0..4 {
            put(&mut frame, 10, y, vec![styled("│", 0x0100_00F0, 0, 0)]);
        }
        put(&mut frame, 0, 0, vec![styled("l", 2, 0, 1), CellData { hyperlink: Some(0), ..cell("k") }]);
        put(&mut frame, 9, 1, wide("中"));
        put(&mut frame, 9, 2, wide("文"));
        put(&mut frame, 11, 0, vec![cell("r"), cell("i")]);
        put(&mut frame, 19, 3, wide("字"));
        frame.cursor = cursor(13, 0, true, 5);
        let rects = [(0u16, 0u16, 10u16, 4u16), (11, 0, 10, 4)];
        let mut next = frame.clone();
        put(&mut next, 11, 1, vec![cell("A"), cell("B")]);
        put(&mut next, 2, 2, wide("宽"));
        put(&mut next, 9, 3, vec![cell("ｶ\u{ff9e}"), styled("│", 0x0100_00F0, 0, 0)]);
        next.cursor = cursor(3, 2, true, 1);
        let mut cases = Vec::new();
        for (i, (x, y, w, h)) in rects.iter().enumerate() {
            let mut client = Client::new();
            client.frame(crop(&frame, *x, *y, *w, *h), false);
            client.frame(crop(&next, *x, *y, *w, *h), false);
            cases.push(json!({"name": format!("pane-{i}"), "rect": [x, y, w, h], "steps": client.steps}));
        }
        json!({"surface": frame_json(&frame), "next": frame_json(&next), "panes": cases})
    }

    /// Runs of equal widths over every scalar, alone and in the sequences that change widths.
    fn widths() -> Value {
        let forms: [(&str, fn(char) -> String); 6] = [
            ("alone", |c| c.to_string()),
            ("vs16", |c| format!("{c}\u{fe0f}")),
            ("vs15", |c| format!("{c}\u{fe0e}")),
            ("modifier", |c| format!("{c}\u{1f3fd}")),
            ("zwj", |c| format!("\u{1f600}\u{200d}{c}")),
            ("alef", |c| format!("{c}\u{627}")),
        ];
        let mut out = serde_json::Map::new();
        for (name, form) in forms {
            let mut runs: Vec<Value> = Vec::new();
            let (mut last, mut start) = (usize::MAX, 0u32);
            for cp in (0..=0x10FFFFu32).filter(|cp| char::from_u32(*cp).is_some()) {
                let w = form(char::from_u32(cp).unwrap()).width();
                if w != last {
                    runs.push(json!([cp, w]));
                    last = w;
                    start = cp;
                }
            }
            let _ = start;
            out.insert(name.into(), Value::Array(runs));
        }
        let sequences = [
            "\r\n", "a\u{301}\u{302}", "🏴\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}", "1\u{fe0f}\u{20e3}", "#\u{20e3}",
            "🇯🇵🇺🇸", "🇯", "🇯🇵🇺", "👩\u{200d}❤\u{fe0f}\u{200d}💋\u{200d}👨", "🏳\u{fe0f}\u{200d}🌈", "👁\u{fe0f}\u{200d}🗨\u{fe0f}",
            "ក្ក", "ក\u{17d2}", "\u{17d2}ក", "\u{644}\u{627}", "\u{644}\u{64e}\u{627}", "\u{5dc}\u{200d}\u{5d0}", "\u{5d0}\u{200d}\u{5dc}",
            "\u{1a10}\u{200d}\u{1a17}\u{1a15}", "\u{2d31}\u{2d7f}\u{2d31}", "\u{2d31}\u{200d}\u{2d31}", "\u{a4fc}\u{a4f8}",
            "\u{10c03}\u{200d}\u{10c32}", "\u{16d67}\u{16d63}", "\u{16d63}\u{16d67}\u{16d67}", "\u{2018}\u{fe01}", "a\u{fe01}",
            "\u{1100}\u{1161}\u{11a8}", "\u{1100}\u{1161}", "क्षि", "ﾊﾟ", "ｶﾞ", "a\u{200d}b", "😀\u{200d}", "\u{200d}😀",
            "👍\u{1f3fd}\u{200d}", "🇯\u{200d}🇵🇺🇸", "\u{1f1ef}\u{200d}\u{1f1f5}\u{1f1fa}\u{1f1f8}\u{1f1e6}", "x\u{e0067}\u{e007f}",
            "🏴\u{e0031}\u{e0032}\u{e0033}\u{e007f}", "\u{0}", "\u{1b}", "\u{7f}", "\u{9b}", "\u{a0}", "\u{ad}", "\u{17d8}",
        ];
        let seq: Vec<Value> = sequences.iter().map(|s| json!([s, s.width()])).collect();
        out.insert("sequences".into(), Value::Array(seq));
        Value::Object(out)
    }

    #[test]
    fn nya_blit_golden() {
        let dir = std::env::var("NYA_GOLDEN_OUT").expect("NYA_GOLDEN_OUT");
        let mut cases = vec![recorded(), colours(), modifiers(), wides(), skips(), links(), sizes(), patches()];
        if let Value::Array(more) = cursors() {
            cases.extend(more);
        }
        let write = |name: &str, value: &Value| {
            let text = serde_json::to_vec(value).unwrap();
            println!("{name}: {} bytes", text.len());
            std::fs::write(format!("{dir}/{name}"), text).unwrap();
        };
        write("cases.json", &json!({"cases": cases}));
        write("panes.json", &panes());
        write("widths.json", &widths());
    }
}

//! nyaterminal spike: two endpoint clients ("mac", "phone") against a running server, to measure what a client-owned shell gets.
//! Not part of herdr. Run as `HOME=... herdr --session NAME spike-endpoint`, with SPIKE_HERDR the installed herdr for CLI setup.

use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::process::Command;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use crate::protocol::endpoint::*;
use crate::protocol::{
    ClientHostAppearance, ClientHostColor, ClientHostDefaultColorKind, ClientHostThemeUpdate, ClientMessage,
    ClientPaneInputEvent, ClientShellSnapshot, ClientSurfaceSize, ServerMessage,
};

struct Got {
    at: Instant,
    bytes: usize,
    msg: ServerMessage,
}

#[derive(Clone, Debug, Default)]
struct Surface {
    at: Option<Instant>,
    width: u16,
    height: u16,
    bytes: usize,
    panes: Vec<(String, (u16, u16, u16, u16), bool)>,
}

struct Client {
    name: &'static str,
    cols: u16,
    rows: u16,
    w: UnixStream,
    rx: Receiver<Got>,
    boot: String,
    snap: Option<ClientShellSnapshot>,
    surface: Surface,
    surfaces: usize,
    patches: usize,
    patch_bytes: usize,
    clipboard: Vec<(Instant, String)>,
    responses: BTreeMap<String, String>,
    other: BTreeMap<String, usize>,
    next: u64,
}

fn read_frame(r: &mut impl Read) -> io::Result<(usize, ServerMessage)> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len)?;
    let n = u32::from_le_bytes(len) as usize;
    let mut buf = vec![0u8; n];
    r.read_exact(&mut buf)?;
    let (msg, _) = bincode::serde::decode_from_slice(&buf, bincode::config::standard())
        .map_err(|e| io::Error::other(e.to_string()))?;
    Ok((n + 4, msg))
}

fn write_msg(w: &mut UnixStream, msg: &ClientMessage) {
    crate::protocol::write_message(w, msg).expect("write");
    w.flush().ok();
}

fn variant(msg: &ServerMessage) -> String {
    let debug = format!("{msg:?}");
    debug.split(|c: char| !c.is_alphanumeric()).next().unwrap_or("?").to_string()
}

impl Client {
    fn connect(name: &'static str, cols: u16, rows: u16, active: bool) -> (Client, Duration) {
        let path = crate::server::socket_paths::client_socket_path();
        let started = Instant::now();
        let mut w = UnixStream::connect(&path).expect("connect client socket");
        let hello = EndpointClientHello {
            generation: ENDPOINT_PROTOCOL_GENERATION,
            cell_width_px: 8,
            cell_height_px: 16,
            surface_size: ClientSurfaceSize { cols, rows },
            pixel_mouse: false,
            direct_graphics: false,
            endpoint_keybindings: false,
            mouse_capture: true,
            surface_active: active,
            surface_reuse: false,
            surface_delta: false,
            surface_scroll: false,
            snapshot_codecs: vec![SNAPSHOT_CODEC_V1.into()],
            surface_codecs: vec![SURFACE_CODEC_V1.into()],
            input_codecs: vec![INPUT_CODEC_V1.into()],
            blob_codecs: vec![BLOB_CODEC_V1.into()],
        };
        write_msg(
            &mut w,
            &ClientMessage::EndpointControl {
                kind: ENDPOINT_HELLO_KIND.into(),
                data: serde_json::to_string(&hello).unwrap(),
            },
        );
        let mut r = w.try_clone().unwrap();
        let (_, welcome) = read_frame(&mut r).expect("welcome");
        let handshake = started.elapsed();
        match &welcome {
            ServerMessage::EndpointControl { kind, data } if kind == ENDPOINT_WELCOME_KIND => {
                let welcome: EndpointServerWelcome = serde_json::from_str(data).unwrap();
                println!(
                    "[{name}] welcome in {handshake:?}: server {} gen {} methods {} capabilities {:?} error {:?}",
                    welcome.server_version,
                    welcome.generation,
                    welcome.methods.len(),
                    welcome.capabilities,
                    welcome.error
                );
            }
            other => panic!("[{name}] expected welcome, got {}", variant(other)),
        }
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || loop {
            match read_frame(&mut r) {
                Ok((bytes, msg)) => {
                    if tx.send(Got { at: Instant::now(), bytes, msg }).is_err() {
                        return;
                    }
                }
                Err(_) => return,
            }
        });
        let client = Client {
            name,
            cols,
            rows,
            w,
            rx,
            boot: String::new(),
            snap: None,
            surface: Surface::default(),
            surfaces: 0,
            patches: 0,
            patch_bytes: 0,
            clipboard: vec![],
            responses: BTreeMap::new(),
            other: BTreeMap::new(),
            next: 0,
        };
        (client, handshake)
    }

    fn take(&mut self, got: Got) {
        match got.msg {
            ServerMessage::EndpointControl { kind, data } if kind == ENDPOINT_SNAPSHOT_KIND => {
                let snap: ClientShellSnapshot = serde_json::from_str(&data).expect("snapshot json");
                self.boot = snap.boot_id.clone();
                self.snap = Some(snap);
            }
            ServerMessage::EndpointControl { kind, .. } => *self.other.entry(format!("control:{kind}")).or_default() += 1,
            ServerMessage::PaneSurface(frame) => {
                self.surfaces += 1;
                self.surface = Surface {
                    at: Some(got.at),
                    width: frame.frame.width,
                    height: frame.frame.height,
                    bytes: got.bytes,
                    panes: frame
                        .panes
                        .iter()
                        .map(|p| (p.pane_id.clone(), (p.inner_rect.x, p.inner_rect.y, p.inner_rect.width, p.inner_rect.height), p.focused))
                        .collect(),
                };
            }
            ServerMessage::PaneSurfacePatch(_) => {
                self.patches += 1;
                self.patch_bytes += got.bytes;
            }
            ServerMessage::Clipboard { data } => self.clipboard.push((got.at, data)),
            ServerMessage::ClientShellEndpointResponseChunk { request_id, data, .. } => {
                self.responses.insert(request_id, String::from_utf8_lossy(&data).into_owned());
            }
            other => *self.other.entry(variant(&other)).or_default() += 1,
        }
    }

    fn pump(&mut self, for_: Duration) {
        let end = Instant::now() + for_;
        while let Some(left) = end.checked_duration_since(Instant::now()) {
            match self.rx.recv_timeout(left) {
                Ok(got) => self.take(got),
                Err(RecvTimeoutError::Timeout) => return,
                Err(RecvTimeoutError::Disconnected) => panic!("[{}] disconnected", self.name),
            }
        }
    }

    /// Pumps until `done`, and says how long it took from `since`.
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
                Err(RecvTimeoutError::Disconnected) => panic!("[{}] disconnected", self.name),
            }
        }
    }

    fn request(&mut self, method: &str, params: serde_json::Value) -> String {
        self.next += 1;
        let id = format!("{}-{}", self.name, self.next);
        let request = serde_json::json!({ "id": id, "method": method, "params": params }).to_string();
        write_msg(&mut self.w, &ClientMessage::ClientShellEndpointRequest { boot_id: self.boot.clone(), request });
        let since = Instant::now();
        self.until(&format!("{method} response"), since, Duration::from_secs(5), |c| c.responses.contains_key(&id));
        let response = self.responses.get(&id).cloned().unwrap_or_default();
        let short: String = response.chars().take(160).collect();
        println!("[{}] {method} {params} -> {short}", self.name);
        response
    }

    fn text(&mut self, pane: &str, text: &str) {
        write_msg(
            &mut self.w,
            &ClientMessage::ClientShellPaneInput { pane_id: pane.into(), events: vec![ClientPaneInputEvent::TextCommit(text.into())] },
        );
    }

    fn focus(&mut self, focused: bool) {
        write_msg(&mut self.w, &ClientMessage::ClientShellFocus { focused });
    }

    fn theme(&mut self, dark: bool) {
        let (bg, fg) = if dark { ((0x10, 0x10, 0x10), (0xee, 0xee, 0xee)) } else { ((0xfa, 0xfa, 0xfa), (0x22, 0x22, 0x22)) };
        let color = |(r, g, b)| ClientHostColor { r, g, b };
        for update in [
            ClientHostThemeUpdate::DefaultColor { kind: ClientHostDefaultColorKind::Background, color: color(bg) },
            ClientHostThemeUpdate::DefaultColor { kind: ClientHostDefaultColorKind::Foreground, color: color(fg) },
            ClientHostThemeUpdate::Appearance(if dark { ClientHostAppearance::Dark } else { ClientHostAppearance::Light }),
        ] {
            write_msg(&mut self.w, &ClientMessage::ClientShellHostTheme { update });
        }
    }

    fn describe(&self) -> String {
        let s = &self.surface;
        format!(
            "[{}] surface {}x{} ({} B), panes {:?}; surfaces {} patches {} ({} B) other {:?}",
            self.name, s.width, s.height, s.bytes, s.panes, self.surfaces, self.patches, self.patch_bytes, self.other
        )
    }

    fn sees(&self, pane: &str) -> Option<(u16, u16)> {
        self.surface.panes.iter().find(|p| p.0 == pane).map(|p| (p.1 .2, p.1 .3))
    }
}

fn herdr(args: &[&str]) -> String {
    let binary = std::env::var("SPIKE_HERDR").expect("SPIKE_HERDR");
    let session = crate::session::active_name().unwrap_or_default();
    let output = Command::new(binary).arg("--session").arg(&session).args(args).output().expect("run herdr");
    String::from_utf8_lossy(&output.stdout).into_owned() + &String::from_utf8_lossy(&output.stderr)
}

fn json(text: &str) -> serde_json::Value {
    serde_json::from_str(text.trim()).unwrap_or(serde_json::Value::Null)
}

fn pane_status(pane: &str) -> String {
    json(&herdr(&["pane", "get", pane]))["result"]["pane"]["agent_status"].as_str().unwrap_or("?").to_string()
}

/// The PTY size the program in `pane` sees, by `stty size` typed through the API.
fn pty_size(pane: &str) -> String {
    herdr(&["pane", "run", pane, "clear; stty size"]);
    thread::sleep(Duration::from_millis(500));
    let text = herdr(&["pane", "read", pane, "--source", "visible"]);
    text.lines().map(str::trim).filter(|l| l.split(' ').count() == 2 && l.chars().all(|c| c.is_ascii_digit() || c == ' ')).last().unwrap_or("?").to_string()
}

fn osc11(pane: &str) -> String {
    herdr(&["pane", "run", pane, r#"clear; printf '\033]11;?\033\\'; IFS= read -rs -t 2 -d '\' r; printf 'BG<%q>\n' "$r""#]);
    thread::sleep(Duration::from_millis(2500));
    let text = herdr(&["pane", "read", pane, "--source", "visible"]);
    text.lines().filter(|l| l.contains("BG<")).last().unwrap_or("?").trim().to_string()
}

pub fn run(_args: &[String]) -> io::Result<()> {
    println!("== setup: one workspace, tab 1 split in two, tab 2 behind");
    let created = json(&herdr(&["workspace", "create", "--label", "spike"]));
    let result = &created["result"];
    let tab1 = result["tab"]["tab_id"].as_str().unwrap().to_string();
    let p1 = result["root_pane"]["pane_id"].as_str().unwrap().to_string();
    let workspace = result["workspace"]["workspace_id"].as_str().unwrap().to_string();
    let split = json(&herdr(&["pane", "split", &p1, "--direction", "right"]));
    let p2 = split["result"]["pane"]["pane_id"].as_str().unwrap_or("?").to_string();
    let tab2created = json(&herdr(&["tab", "create", "--workspace", &workspace, "--label", "behind"]));
    let tab2 = tab2created["result"]["tab"]["tab_id"].as_str().unwrap_or("?").to_string();
    let p3 = tab2created["result"]["root_pane"]["pane_id"].as_str().unwrap_or("?").to_string();
    herdr(&["tab", "focus", &tab1]);
    println!("workspace {workspace} tab1 {tab1} [{p1} | {p2}] tab2 {tab2} [{p3}]");
    thread::sleep(Duration::from_millis(500));

    println!("\n== 1. mac connects, 160x45");
    let t = Instant::now();
    let (mut mac, _) = Client::connect("mac", 160, 45, true);
    let first = mac.until("first surface", t, Duration::from_secs(5), |c| c.surfaces > 0 && c.snap.is_some());
    println!("[mac] snapshot + first surface after {first:?}");
    mac.pump(Duration::from_millis(500));
    println!("{}", mac.describe());
    println!("PTY sizes: {p1} {}, {p2} {}", pty_size(&p1), pty_size(&p2));

    println!("\n== 2. phone connects, 50x30, and wants {p2} alone");
    let t = Instant::now();
    let (mut phone, _) = Client::connect("phone", 50, 30, true);
    let first = phone.until("first surface", t, Duration::from_secs(5), |c| c.surfaces > 0 && c.snap.is_some());
    println!("[phone] snapshot + first surface after {first:?}");
    phone.pump(Duration::from_millis(300));
    println!("{}", phone.describe());
    let t = Instant::now();
    phone.request("pane.focus", serde_json::json!({ "pane_id": p2 }));
    phone.request("pane.zoom", serde_json::json!({ "pane_id": p2, "mode": "on" }));
    let p2c = p2.clone();
    let zoomed = phone.until("zoomed surface", t, Duration::from_secs(5), move |c| c.surface.panes.len() == 1 && c.surface.panes[0].0 == p2c);
    println!("[phone] focus + zoom to one-pane surface: {zoomed:?}");
    phone.pump(Duration::from_millis(300));
    println!("{}", phone.describe());
    println!("PTY sizes: {p1} {}, {p2} {}", pty_size(&p1), pty_size(&p2));
    mac.pump(Duration::from_millis(300));
    println!("{}", mac.describe());

    println!("\n== 3. back to the mac: one keystroke, then unzoom");
    let t = Instant::now();
    mac.text(&p2, " ");
    let p2c = p2.clone();
    let back = mac.until("mac-sized surface", t, Duration::from_secs(5), move |c| c.surface.at.is_some_and(|at| at > t) && c.sees(&p2c).is_some_and(|(w, _)| w > 50));
    println!("[mac] keystroke to a surface at mac size: {back:?}");
    mac.text(&p2, "\u{7f}");
    println!("PTY {p2} after the keystroke: {}", pty_size(&p2));
    let t = Instant::now();
    mac.request("pane.zoom", serde_json::json!({ "pane_id": p2, "mode": "off" }));
    let unzoom = mac.until("two panes", t, Duration::from_secs(5), |c| c.surface.panes.len() == 2);
    println!("[mac] unzoom to two panes: {unzoom:?}");
    mac.pump(Duration::from_millis(300));
    println!("{}", mac.describe());
    println!("PTY sizes: {p1} {}, {p2} {}", pty_size(&p1), pty_size(&p2));

    println!("\n== 4. switching, five round trips: keystroke on one device to its own geometry");
    let mut times = vec![];
    for round in 0..5 {
        for device in [&mut phone, &mut mac] {
            let t = Instant::now();
            let (cols, pane) = (device.cols, p2.clone());
            device.text(&pane, " ");
            let took = device.until("own geometry", t, Duration::from_secs(5), move |c| {
                c.surface.at.is_some_and(|at| at > t) && c.surface.width == cols
            });
            device.text(&pane, "\u{7f}");
            times.push((round, device.name, took));
        }
    }
    println!("{times:?}");
    let phone_sees = phone.surface.panes.len();
    println!("after switching the phone sees {phone_sees} pane(s): zoom stays off, the phone would zoom again on taking over");

    println!("\n== 5. done: an agent finishing in the tab both look at");
    phone.focus(false);
    mac.focus(false);
    phone.pump(Duration::from_millis(200));
    herdr(&["pane", "run", &p1, "sleep 600"]);
    thread::sleep(Duration::from_millis(800));
    let report = |state: &str| herdr(&["pane", "report-agent", &p1, "--source", "spike", "--agent", "spike-agent", "--state", state]);
    report("working");
    thread::sleep(Duration::from_millis(500));
    println!("working: {}", pane_status(&p1));
    report("idle");
    thread::sleep(Duration::from_millis(500));
    println!("finished, nobody focused: {}", pane_status(&p1));
    mac.focus(true);
    thread::sleep(Duration::from_millis(500));
    println!("mac focused again on that tab: {}", pane_status(&p1));
    report("working");
    thread::sleep(Duration::from_millis(300));
    report("idle");
    thread::sleep(Duration::from_millis(500));
    println!("finished while the mac is focused on it: {}", pane_status(&p1));
    mac.focus(false);
    let t = Instant::now();
    mac.request("tab.focus", serde_json::json!({ "tab_id": tab2 }));
    let _ = t;
    mac.focus(true);
    report("working");
    thread::sleep(Duration::from_millis(300));
    report("idle");
    thread::sleep(Duration::from_millis(500));
    println!("finished in tab 1 while the mac is focused on tab 2: {}", pane_status(&p1));
    println!("phone, still on tab 1 but unfocused: no TUI. {}", pane_status(&p1));
    mac.request("tab.focus", serde_json::json!({ "tab_id": tab1 }));
    thread::sleep(Duration::from_millis(500));
    println!("mac goes back to tab 1: {}", pane_status(&p1));
    herdr(&["pane", "send-keys", &p1, "C-c"]);

    println!("\n== 6. OSC 52 from a program");
    for device in ["mac", "phone"] {
        let target = if device == "mac" { &mut mac } else { &mut phone };
        target.text(&p2, " ");
        target.text(&p2, "\u{7f}");
        target.pump(Duration::from_millis(300));
        herdr(&["pane", "run", &p2, r#"clear; printf '\033]52;c;aGVsbG8=\a'"#]);
        thread::sleep(Duration::from_millis(800));
        mac.pump(Duration::from_millis(200));
        phone.pump(Duration::from_millis(200));
        println!(
            "{device} in front: mac got {:?}, phone got {:?}",
            mac.clipboard.iter().map(|c| &c.1).collect::<Vec<_>>(),
            phone.clipboard.iter().map(|c| &c.1).collect::<Vec<_>>()
        );
        mac.clipboard.clear();
        phone.clipboard.clear();
    }

    println!("\n== 7. colours: mac light, phone dark, asked with OSC 11");
    mac.theme(false);
    phone.theme(true);
    for device in ["mac", "phone", "mac"] {
        let target = if device == "mac" { &mut mac } else { &mut phone };
        target.text(&p2, " ");
        target.text(&p2, "\u{7f}");
        target.pump(Duration::from_millis(300));
        println!("{device} in front: {}", osc11(&p2));
        mac.pump(Duration::from_millis(100));
        phone.pump(Duration::from_millis(100));
    }

    println!("\n== 8. the phone leaves: surface.set inactive, then the mac alone");
    phone.request("client_shell.surface.set", serde_json::json!({ "active": false }));
    phone.pump(Duration::from_millis(300));
    println!("PTY {p2}: {}", pty_size(&p2));
    mac.pump(Duration::from_millis(300));
    println!("{}", mac.describe());
    println!("{}", phone.describe());
    Ok(())
}

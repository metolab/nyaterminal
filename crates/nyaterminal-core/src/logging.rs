//! Lightweight in-memory ring-buffer `tracing` layer (2000 entries) + optional Swift `os.Logger`
//! forwarding callback so macOS/iOS apps can export Rust core diagnostics without extra crates.

use chrono::Utc;
use parking_lot::Mutex;
use std::collections::VecDeque;
use std::fmt;
use std::sync::{Arc, Once, OnceLock};
use tracing::field::{Field, Visit};
use tracing::subscriber::Interest;
use tracing::{Event, Metadata, Subscriber};
use tracing_subscriber::Layer;
use tracing_subscriber::layer::{Context, SubscriberExt};
use tracing_subscriber::util::SubscriberInitExt;

const MAX_LOG_ENTRIES: usize = 2000;
const MAX_LINE_BYTES: usize = 1024;

pub type LogForwardFn = Arc<dyn Fn(String, String, String) + Send + Sync>;

#[derive(Default)]
struct RingLogStore {
    lines: VecDeque<String>,
    forwarder: Option<(u64, LogForwardFn)>,
}

fn store() -> &'static Mutex<RingLogStore> {
    static STORE: OnceLock<Mutex<RingLogStore>> = OnceLock::new();
    STORE.get_or_init(|| Mutex::new(RingLogStore::default()))
}

struct MessageVisitor {
    message: String,
    fields: String,
}

impl MessageVisitor {
    fn new() -> Self {
        Self {
            message: String::new(),
            fields: String::new(),
        }
    }
}

impl Visit for MessageVisitor {
    fn record_debug(&mut self, field: &Field, value: &dyn fmt::Debug) {
        if field.name() == "message" {
            let _ = fmt::write(&mut self.message, format_args!("{value:?}"));
        } else {
            if !self.fields.is_empty() {
                self.fields.push(' ');
            }
            let _ = fmt::write(&mut self.fields, format_args!("{}={value:?}", field.name()));
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "message" {
            self.message.push_str(value);
        } else {
            if !self.fields.is_empty() {
                self.fields.push(' ');
            }
            let _ = fmt::write(&mut self.fields, format_args!("{}={value}", field.name()));
        }
    }
}

struct CoreRingLayer;

impl<S: Subscriber> Layer<S> for CoreRingLayer {
    fn register_callsite(&self, metadata: &'static Metadata<'static>) -> Interest {
        if metadata.target().starts_with("nyaterminal") {
            Interest::always()
        } else {
            Interest::never()
        }
    }

    fn enabled(&self, metadata: &Metadata<'_>, _ctx: Context<'_, S>) -> bool {
        metadata.target().starts_with("nyaterminal")
    }

    fn on_event(&self, event: &Event<'_>, _ctx: Context<'_, S>) {
        let meta = event.metadata();
        let target = meta.target();
        if !target.starts_with("nyaterminal") {
            return;
        }
        let level = meta.level().as_str();
        let mut visitor = MessageVisitor::new();
        event.record(&mut visitor);

        let body = if visitor.fields.is_empty() {
            visitor.message
        } else if visitor.message.is_empty() {
            visitor.fields
        } else {
            format!("{} | {}", visitor.message, visitor.fields)
        };
        let ts = Utc::now().format("%Y-%m-%dT%H:%M:%S%.3fZ");
        let mut line = format!("{ts} [{level}] {target}: {body}");
        if line.len() > MAX_LINE_BYTES {
            let mut cut = MAX_LINE_BYTES;
            while cut > 0 && !line.is_char_boundary(cut) {
                cut -= 1;
            }
            line.truncate(cut);
            line.push('…');
        }

        let forwarder = {
            let mut st = store().lock();
            if st.lines.len() >= MAX_LOG_ENTRIES {
                st.lines.pop_front();
            }
            st.lines.push_back(line);
            st.forwarder.as_ref().map(|(_, cb)| cb.clone())
        };

        if let Some(cb) = forwarder {
            cb(level.to_string(), target.to_string(), body);
        }
    }
}

/// Installs the global in-memory core logging subscriber once (no-op if another subscriber, such
/// as `nyaterminal-cli`'s fmt subscriber, was already installed).
pub fn init_core_logging() {
    static INIT: Once = Once::new();
    INIT.call_once(|| {
        let _ = tracing_subscriber::registry()
            .with(CoreRingLayer)
            .try_init();
    });
}

/// Registers (or clears) a host-provided callback forwarding Rust tracing events to `os.Logger`.
pub fn set_core_log_forwarder(forwarder: Option<LogForwardFn>) {
    set_core_log_forwarder_for(0, forwarder);
}

/// Registers (or clears) a forwarder owned by `owner_id` so dropping one `NyaTerminalClient`
/// instance never clobbers another live client's forwarder.
pub fn set_core_log_forwarder_for(owner_id: u64, forwarder: Option<LogForwardFn>) {
    let mut st = store().lock();
    match forwarder {
        Some(cb) => st.forwarder = Some((owner_id, cb)),
        None => {
            if owner_id == 0 || st.forwarder.as_ref().is_some_and(|(id, _)| *id == owner_id) {
                st.forwarder = None;
            }
        }
    }
}

/// Exports up to the last 2000 Rust core log lines joined by newlines for diagnostics.
pub fn export_core_logs() -> String {
    let st = store().lock();
    let mut out = String::new();
    for line in &st.lines {
        out.push_str(line);
        out.push('\n');
    }
    out
}

//! Zero-overhead C-ABI data-plane fast path for pushing decrypted VT byte slices
//! straight into Apple `libghostty` (`InMemoryTerminalSession.receive`) and writing
//! keyboard input + backpressure credits straight back to Rust.
//!
//! Lifetime & concurrency guarantees:
//! - Callers pass a retained `ctx` pointer plus an optional `on_drop` finalizer.
//! - Each `RegisteredSink` is held in an `Arc` and protected by a per-sink `dispatch_lock`
//!   and `active` flag, ensuring strict FIFO ordering between buffered replay and live frames,
//!   and guaranteeing `unregister_stream_sink` drains any in-flight callback before returning
//!   (while detecting same-thread re-entrant unregister to avoid self-deadlock).
//! - `on_drop(ctx)` runs inside `RegisteredSink::drop` strictly after all references and
//!   callbacks have finished, making UAF impossible across the FFI boundary.
//! - All mutex locks recover from poison via `unwrap_or_else(|e| e.into_inner())` so a panic
//!   can never unwind or abort across `extern "C"`.

use crate::peer::PeerClient;
use nyaterminal_proto::WindowId;
use std::cell::Cell;
use std::collections::HashMap;
use std::ffi::{c_char, c_void, CString};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use tokio::sync::Notify;

pub type OnBytesCallback = extern "C" fn(
    ctx: *mut c_void,
    ptr: *const u8,
    len: usize,
    is_snapshot: bool,
    resync: bool,
    epoch: u64,
    seq: u64,
);

pub type OnResizeCallback =
    extern "C" fn(ctx: *mut c_void, cols: u16, rows: u16, controller_utf8: *const c_char);

pub type OnClosedCallback = extern "C" fn(ctx: *mut c_void, exit_code: i32);

pub type OnDropCallback = extern "C" fn(ctx: *mut c_void);

thread_local! {
    static IN_DISPATCH_TOKEN: Cell<u64> = const { Cell::new(0) };
}

struct DispatchThreadGuard(u64);

impl DispatchThreadGuard {
    fn enter(token: u64) -> Self {
        let prev = IN_DISPATCH_TOKEN.with(|c| {
            let p = c.get();
            c.set(token);
            p
        });
        Self(prev)
    }
}

impl Drop for DispatchThreadGuard {
    fn drop(&mut self) {
        IN_DISPATCH_TOKEN.with(|c| c.set(self.0));
    }
}

struct RegisteredSink {
    ctx_addr: usize,
    on_bytes: OnBytesCallback,
    on_resize: OnResizeCallback,
    on_closed: OnClosedCallback,
    on_drop: Option<OnDropCallback>,
    active: AtomicBool,
    paused: AtomicBool,
    dispatch_lock: Mutex<()>,
}

// SAFETY: `ctx_addr` is an opaque caller-owned pointer whose lifetime is managed by `on_drop`,
// and all invocations on `ctx_addr` are serialized under `dispatch_lock`.
unsafe impl Send for RegisteredSink {}
unsafe impl Sync for RegisteredSink {}

impl Drop for RegisteredSink {
    fn drop(&mut self) {
        if let Some(cb) = self.on_drop {
            cb(self.ctx_addr as *mut c_void);
        }
    }
}

struct StreamControl {
    sink_ready: Arc<Notify>,
    pause_notify: Arc<Notify>,
}

#[derive(Default)]
struct FastPathState {
    sinks: HashMap<u64, Arc<RegisteredSink>>,
    writers: HashMap<u64, (PeerClient, WindowId, Arc<AtomicBool>)>,
    controls: HashMap<u64, StreamControl>,
    pending_before_sink: HashMap<u64, Vec<PendingEvent>>,
}

enum PendingEvent {
    Bytes {
        data: Vec<u8>,
        is_snapshot: bool,
        resync: bool,
        epoch: u64,
        seq: u64,
    },
    Resize {
        cols: u16,
        rows: u16,
        controller: Option<String>,
    },
    Closed {
        exit_code: i32,
    },
}

const MAX_PENDING_EVENTS: usize = 4096;

fn registry() -> &'static Mutex<FastPathState> {
    static REG: OnceLock<Mutex<FastPathState>> = OnceLock::new();
    REG.get_or_init(|| Mutex::new(FastPathState::default()))
}

fn lock_registry() -> MutexGuard<'static, FastPathState> {
    registry().lock().unwrap_or_else(|e| e.into_inner())
}

pub(crate) fn register_stream_writer(
    token: u64,
    peer: PeerClient,
    window_id: WindowId,
    suspended: Arc<AtomicBool>,
    sink_ready: Arc<Notify>,
    pause_notify: Arc<Notify>,
) {
    let mut st = lock_registry();
    st.writers.insert(token, (peer, window_id, suspended));
    let already_has_sink = st.sinks.contains_key(&token);
    st.controls.insert(
        token,
        StreamControl {
            sink_ready: sink_ready.clone(),
            pause_notify,
        },
    );
    drop(st);
    if already_has_sink {
        sink_ready.notify_waiters();
    }
}

pub(crate) fn unregister_stream_writer(token: u64) {
    let ctrl = {
        let mut st = lock_registry();
        st.writers.remove(&token);
        st.pending_before_sink.remove(&token);
        st.controls.remove(&token)
    };
    if let Some(c) = ctrl {
        c.sink_ready.notify_waiters();
        c.pause_notify.notify_waiters();
    }
}

pub(crate) fn has_sink(token: u64) -> bool {
    let st = lock_registry();
    st.sinks
        .get(&token)
        .map(|s| s.active.load(Ordering::Acquire))
        .unwrap_or(false)
}

pub(crate) fn is_stream_paused(token: u64) -> bool {
    let st = lock_registry();
    st.sinks
        .get(&token)
        .map(|s| s.paused.load(Ordering::Acquire))
        .unwrap_or(false)
}

pub(crate) fn dispatch_bytes(
    token: u64,
    bytes: &[u8],
    is_snapshot: bool,
    resync: bool,
    epoch: u64,
    seq: u64,
) {
    let sink = {
        let mut st = lock_registry();
        if let Some(s) = st.sinks.get(&token).cloned() {
            Some(s)
        } else {
            let queue = st.pending_before_sink.entry(token).or_default();
            if queue.len() < MAX_PENDING_EVENTS {
                queue.push(PendingEvent::Bytes {
                    data: bytes.to_vec(),
                    is_snapshot,
                    resync,
                    epoch,
                    seq,
                });
            }
            None
        }
    };
    if let Some(sink) = sink {
        let _guard = sink.dispatch_lock.lock().unwrap_or_else(|e| e.into_inner());
        if !sink.active.load(Ordering::Acquire) {
            return;
        }
        let _reentrancy = DispatchThreadGuard::enter(token);
        (sink.on_bytes)(
            sink.ctx_addr as *mut c_void,
            bytes.as_ptr(),
            bytes.len(),
            is_snapshot,
            resync,
            epoch,
            seq,
        );
    }
}

pub(crate) fn dispatch_resize(token: u64, cols: u16, rows: u16, controller: Option<&str>) {
    let sink = {
        let mut st = lock_registry();
        if let Some(s) = st.sinks.get(&token).cloned() {
            Some(s)
        } else {
            let queue = st.pending_before_sink.entry(token).or_default();
            if queue.len() < MAX_PENDING_EVENTS {
                queue.push(PendingEvent::Resize {
                    cols,
                    rows,
                    controller: controller.map(ToOwned::to_owned),
                });
            }
            None
        }
    };
    if let Some(sink) = sink {
        let _guard = sink.dispatch_lock.lock().unwrap_or_else(|e| e.into_inner());
        if !sink.active.load(Ordering::Acquire) {
            return;
        }
        let _reentrancy = DispatchThreadGuard::enter(token);
        let cstr = controller.and_then(|s| CString::new(s).ok());
        let ptr = cstr.as_ref().map_or(std::ptr::null(), |c| c.as_ptr());
        (sink.on_resize)(sink.ctx_addr as *mut c_void, cols, rows, ptr);
    }
}

pub(crate) fn dispatch_closed(token: u64, exit_code: i32) {
    let sink = {
        let mut st = lock_registry();
        if let Some(s) = st.sinks.get(&token).cloned() {
            Some(s)
        } else {
            st.pending_before_sink
                .entry(token)
                .or_default()
                .push(PendingEvent::Closed { exit_code });
            None
        }
    };
    if let Some(sink) = sink {
        let _guard = sink.dispatch_lock.lock().unwrap_or_else(|e| e.into_inner());
        if !sink.active.load(Ordering::Acquire) {
            return;
        }
        let _reentrancy = DispatchThreadGuard::enter(token);
        (sink.on_closed)(sink.ctx_addr as *mut c_void, exit_code);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_register_stream_sink(
    stream_token: u64,
    ctx: *mut c_void,
    on_bytes: OnBytesCallback,
    on_resize: OnResizeCallback,
    on_closed: OnClosedCallback,
    on_drop: Option<OnDropCallback>,
) {
    let sink = Arc::new(RegisteredSink {
        ctx_addr: ctx as usize,
        on_bytes,
        on_resize,
        on_closed,
        on_drop,
        active: AtomicBool::new(true),
        paused: AtomicBool::new(false),
        dispatch_lock: Mutex::new(()),
    });

    // Lock the brand-new sink BEFORE publishing it into the registry so any pending replay
    // runs strictly BEFORE any subsequent live dispatch on this sink (no lock inversion because
    // no other thread has a handle to `sink` yet).
    let _dispatch_guard = sink.dispatch_lock.lock().unwrap_or_else(|e| e.into_inner());
    let (prev_sink, pending, sink_ready) = {
        let mut st = lock_registry();
        let prev = st.sinks.insert(stream_token, sink.clone());
        let pending = st
            .pending_before_sink
            .remove(&stream_token)
            .unwrap_or_default();
        let ready = st.controls.get(&stream_token).map(|c| c.sink_ready.clone());
        (prev, pending, ready)
    };

    // Replay buffered events under `_dispatch_guard` in strict FIFO order.
    {
        let _reentrancy = DispatchThreadGuard::enter(stream_token);
        for ev in pending {
            if !sink.active.load(Ordering::Acquire) {
                break;
            }
            match ev {
                PendingEvent::Bytes {
                    data,
                    is_snapshot,
                    resync,
                    epoch,
                    seq,
                } => (sink.on_bytes)(
                    sink.ctx_addr as *mut c_void,
                    data.as_ptr(),
                    data.len(),
                    is_snapshot,
                    resync,
                    epoch,
                    seq,
                ),
                PendingEvent::Resize {
                    cols,
                    rows,
                    controller,
                } => {
                    let cstr = controller.and_then(|s| CString::new(s).ok());
                    let ptr = cstr.as_ref().map_or(std::ptr::null(), |c| c.as_ptr());
                    (sink.on_resize)(sink.ctx_addr as *mut c_void, cols, rows, ptr);
                }
                PendingEvent::Closed { exit_code } => {
                    (sink.on_closed)(sink.ctx_addr as *mut c_void, exit_code);
                }
            }
        }
    }
    drop(_dispatch_guard);

    if let Some(ready) = sink_ready {
        ready.notify_waiters();
    }

    if let Some(old) = prev_sink {
        old.active.store(false, Ordering::Release);
        if IN_DISPATCH_TOKEN.with(|c| c.get()) != stream_token {
            let _drain = old.dispatch_lock.lock().unwrap_or_else(|e| e.into_inner());
        }
        drop(old);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_unregister_stream_sink(stream_token: u64) {
    let (removed, ctrl) = {
        let mut st = lock_registry();
        let removed = st.sinks.remove(&stream_token);
        st.pending_before_sink.remove(&stream_token);
        let ctrl = st
            .controls
            .get(&stream_token)
            .map(|c| (c.sink_ready.clone(), c.pause_notify.clone()));
        (removed, ctrl)
    };

    if let Some((ready, pause)) = ctrl {
        ready.notify_waiters();
        pause.notify_waiters();
    }

    if let Some(sink) = removed {
        sink.active.store(false, Ordering::Release);
        // Drain barrier: wait until any in-flight callback on another thread has exited.
        // Skip locking if called re-entrantly from inside our own dispatch callback.
        if IN_DISPATCH_TOKEN.with(|c| c.get()) != stream_token {
            let _drain = sink.dispatch_lock.lock().unwrap_or_else(|e| e.into_inner());
        }
        drop(sink);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_set_stream_paused(stream_token: u64, paused: bool) {
    let pause_notify = {
        let st = lock_registry();
        if let Some(sink) = st.sinks.get(&stream_token) {
            sink.paused.store(paused, Ordering::Release);
        }
        st.controls
            .get(&stream_token)
            .map(|c| c.pause_notify.clone())
    };
    if !paused {
        if let Some(notify) = pause_notify {
            notify.notify_waiters();
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_write_input(
    stream_token: u64,
    ptr: *const u8,
    len: usize,
) -> bool {
    if ptr.is_null() || len == 0 {
        return false;
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
    let writer = {
        let st = lock_registry();
        st.writers.get(&stream_token).cloned()
    };
    let Some((peer, wid, suspended)) = writer else {
        return false;
    };
    if suspended.load(Ordering::Acquire) {
        return false;
    }
    peer.try_send_input(wid, slice.to_vec())
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_add_credits(stream_token: u64, credits: u32) -> bool {
    let writer = {
        let st = lock_registry();
        st.writers.get(&stream_token).cloned()
    };
    let Some((peer, wid, _)) = writer else {
        return false;
    };
    peer.try_send_credit(wid, credits)
}

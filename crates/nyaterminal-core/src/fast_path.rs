//! Zero-overhead C-ABI data-plane fast path for pushing decrypted VT byte slices
//! straight into Apple `libghostty` (`InMemoryTerminalSession.receive`) and writing
//! keyboard input + FIFO-ordered terminal resize messages straight back to Rust.
//!
//! Lifetime & concurrency guarantees:
//! - Every `extern "C"` entrypoint wraps its body in `catch_unwind` so a Rust panic can NEVER
//!   unwind across FFI.
//! - Callback pointers (`on_bytes`, `on_resize`, `on_closed`, `on_disconnected`, `on_drop`) are
//!   `Option<...>` so null pointers from C/Swift never cause UB.
//! - `sink_ready` and `paused` state live in `StreamControl` backed by `watch::Sender<bool>`
//!   so `pump_task` never misses wakeups and pauses cleanly even if `set_stream_paused` is called
//!   before `register_stream_sink`.
//! - When replacing an existing sink, the previous sink is drained BEFORE invoking any callback
//!   on the new sink (and `IN_DISPATCH_TOKEN` uses `Cell<Option<u64>>` so token `0` is safe).
//! - Pre-sink buffering is capped at `MAX_PENDING_BYTES` (2 MiB); overflow sets a resync flag so
//!   `pump_task` requests a clean fresh `TerminalSnapshot` instead of silently dropping deltas.

use crate::peer::PeerClient;
use nyaterminal_proto::{MIN_TERMINAL_COLS, MIN_TERMINAL_ROWS, WindowId};
use parking_lot::{Mutex, MutexGuard};
use std::cell::Cell;
use std::collections::HashMap;
use std::ffi::{CString, c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use tokio::sync::watch;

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

pub type OnDisconnectedCallback = extern "C" fn(ctx: *mut c_void);

pub type OnDropCallback = extern "C" fn(ctx: *mut c_void);

thread_local! {
    static IN_DISPATCH_TOKEN: Cell<Option<u64>> = const { Cell::new(None) };
}

struct DispatchThreadGuard(Option<u64>);

impl DispatchThreadGuard {
    fn enter(token: u64) -> Self {
        let prev = IN_DISPATCH_TOKEN.with(|c| {
            let p = c.get();
            c.set(Some(token));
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
    on_bytes: Option<OnBytesCallback>,
    on_resize: Option<OnResizeCallback>,
    on_closed: Option<OnClosedCallback>,
    on_disconnected: Option<OnDisconnectedCallback>,
    on_drop: Option<OnDropCallback>,
    active: AtomicBool,
    dispatch_lock: Mutex<()>,
}

// SAFETY: `ctx_addr` is an opaque caller-owned pointer whose lifetime is managed by `on_drop`,
// and all invocations on `ctx_addr` are serialized under `dispatch_lock`.
unsafe impl Send for RegisteredSink {}
unsafe impl Sync for RegisteredSink {}

impl Drop for RegisteredSink {
    fn drop(&mut self) {
        if let Some(cb) = self.on_drop {
            let _ = catch_unwind(AssertUnwindSafe(|| {
                cb(self.ctx_addr as *mut c_void);
            }));
        }
    }
}

struct StreamControl {
    sink_ready_tx: watch::Sender<bool>,
    paused_tx: watch::Sender<bool>,
    paused: Arc<AtomicBool>,
    resync_needed: Arc<AtomicBool>,
    last_dims: (u16, u16),
}

#[derive(Default)]
struct PendingQueue {
    events: Vec<PendingEvent>,
    total_bytes: usize,
    overflowed: bool,
    pending_closed: Option<i32>,
    pending_disconnected: bool,
    preserved_order: Option<u64>,
}

#[derive(Default)]
struct FastPathState {
    sinks: HashMap<u64, Arc<RegisteredSink>>,
    writers: HashMap<u64, (PeerClient, WindowId, Arc<AtomicBool>)>,
    controls: HashMap<u64, StreamControl>,
    /// Tracks early `set_stream_paused` calls arriving before `register_stream_writer`.
    early_paused: HashMap<u64, bool>,
    pending_before_sink: HashMap<u64, PendingQueue>,
    next_preserved_order: u64,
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
    Disconnected,
}

const MAX_PENDING_EVENTS: usize = 4096;
const MAX_PENDING_BYTES: usize = 2 * 1024 * 1024; // 2 MiB ceiling before triggering resync
const MAX_PRESERVED_TERMINAL_ENTRIES: usize = 64;
const DISPATCH_REPLACEMENT_RETRIES: usize = 4;

fn registry() -> &'static Mutex<FastPathState> {
    static REG: OnceLock<Mutex<FastPathState>> = OnceLock::new();
    REG.get_or_init(|| Mutex::new(FastPathState::default()))
}

fn lock_registry() -> MutexGuard<'static, FastPathState> {
    registry().lock()
}

pub(crate) struct RegisteredStreamHandles {
    pub sink_ready_rx: watch::Receiver<bool>,
    pub paused_rx: watch::Receiver<bool>,
    pub paused: Arc<AtomicBool>,
}

pub(crate) fn register_stream_writer(
    token: u64,
    peer: PeerClient,
    window_id: WindowId,
    suspended: Arc<AtomicBool>,
    init_cols: u16,
    init_rows: u16,
) -> RegisteredStreamHandles {
    let mut st = lock_registry();
    st.writers.insert(token, (peer, window_id, suspended));
    let already_has_sink = st
        .sinks
        .get(&token)
        .is_some_and(|s| s.active.load(Ordering::Acquire));
    let initial_paused = st.early_paused.remove(&token).unwrap_or(false);
    let (sink_ready_tx, sink_ready_rx) = watch::channel(already_has_sink);
    let (paused_tx, paused_rx) = watch::channel(initial_paused);
    let paused = Arc::new(AtomicBool::new(initial_paused));
    let resync_needed = Arc::new(AtomicBool::new(false));
    st.controls.insert(
        token,
        StreamControl {
            sink_ready_tx,
            paused_tx,
            paused: paused.clone(),
            resync_needed,
            last_dims: (init_cols, init_rows),
        },
    );
    RegisteredStreamHandles {
        sink_ready_rx,
        paused_rx,
        paused,
    }
}

pub(crate) fn update_stream_dims(token: u64, cols: u16, rows: u16) {
    if cols >= MIN_TERMINAL_COLS && rows >= MIN_TERMINAL_ROWS {
        let mut st = lock_registry();
        if let Some(ctrl) = st.controls.get_mut(&token) {
            ctrl.last_dims = (cols, rows);
        }
    }
}

pub(crate) fn current_stream_dims(token: u64) -> Option<(u16, u16)> {
    let st = lock_registry();
    st.controls.get(&token).map(|c| c.last_dims)
}

pub(crate) fn unregister_stream_writer(token: u64) {
    let mut st = lock_registry();
    st.writers.remove(&token);
    st.pending_before_sink.remove(&token);
    st.early_paused.remove(&token);
    if let Some(ctrl) = st.controls.remove(&token) {
        let _ = ctrl.sink_ready_tx.send(false);
        let _ = ctrl.paused_tx.send(false);
    }
}

/// Tears down writer/control state while preserving any undelivered terminal notification
/// (`pending_closed` / `pending_disconnected`) in `pending_before_sink` (bounded to 64 orphaned
/// entries) until `nyaterminal_register_stream_sink` or `unregister_stream_writer` consumes it.
pub(crate) fn finish_stream_writer_preserve_terminal(token: u64) {
    let mut st = lock_registry();
    st.writers.remove(&token);
    st.early_paused.remove(&token);
    if let Some(ctrl) = st.controls.remove(&token) {
        let _ = ctrl.sink_ready_tx.send(false);
        let _ = ctrl.paused_tx.send(false);
    }
    let next_order = st.next_preserved_order.wrapping_add(1);
    let has_terminal = st.pending_before_sink.get_mut(&token).is_some_and(|q| {
        q.events.clear();
        q.total_bytes = 0;
        if q.pending_closed.is_some() || q.pending_disconnected {
            q.preserved_order = Some(next_order);
            true
        } else {
            false
        }
    });
    if !has_terminal {
        st.pending_before_sink.remove(&token);
    } else {
        st.next_preserved_order = next_order;
        let mut orphaned: Vec<(u64, u64)> = st
            .pending_before_sink
            .iter()
            .filter_map(|(&k, q)| {
                let order = q.preserved_order?;
                if !st.writers.contains_key(&k) && !st.controls.contains_key(&k) {
                    Some((order, k))
                } else {
                    None
                }
            })
            .collect();
        if orphaned.len() > MAX_PRESERVED_TERMINAL_ENTRIES {
            orphaned.sort_unstable_by_key(|&(order, _)| order);
            let excess = orphaned.len() - MAX_PRESERVED_TERMINAL_ENTRIES;
            for (_, k) in orphaned
                .into_iter()
                .filter(|&(_, k)| k != token)
                .take(excess)
            {
                st.pending_before_sink.remove(&k);
            }
        }
    }
}

#[cfg(test)]
pub(crate) fn has_sink(token: u64) -> bool {
    let st = lock_registry();
    st.sinks
        .get(&token)
        .is_some_and(|s| s.active.load(Ordering::Acquire))
}

#[cfg(test)]
pub(crate) fn is_stream_paused(token: u64) -> bool {
    let st = lock_registry();
    if let Some(ctrl) = st.controls.get(&token) {
        return ctrl.paused.load(Ordering::Acquire);
    }
    st.early_paused.get(&token).copied().unwrap_or(false)
}

pub(crate) fn take_resync_needed(token: u64) -> bool {
    let st = lock_registry();
    st.controls
        .get(&token)
        .is_some_and(|c| c.resync_needed.swap(false, Ordering::AcqRel))
}

pub(crate) fn dispatch_bytes(
    token: u64,
    bytes: &[u8],
    is_snapshot: bool,
    resync: bool,
    epoch: u64,
    seq: u64,
) {
    for _ in 0..DISPATCH_REPLACEMENT_RETRIES {
        let sink = {
            let mut st = lock_registry();
            if let Some(s) = st.sinks.get(&token).cloned() {
                Some(s)
            } else {
                let overflowed = {
                    let queue = st.pending_before_sink.entry(token).or_default();
                    if !queue.overflowed
                        && queue.events.len() < MAX_PENDING_EVENTS
                        && queue.total_bytes.saturating_add(bytes.len()) <= MAX_PENDING_BYTES
                    {
                        queue.total_bytes = queue.total_bytes.saturating_add(bytes.len());
                        queue.events.push(PendingEvent::Bytes {
                            data: bytes.to_vec(),
                            is_snapshot,
                            resync,
                            epoch,
                            seq,
                        });
                        false
                    } else {
                        queue.overflowed = true;
                        queue.events.clear();
                        queue.total_bytes = 0;
                        true
                    }
                };
                if overflowed && let Some(ctrl) = st.controls.get(&token) {
                    ctrl.resync_needed.store(true, Ordering::Release);
                }
                None
            }
        };
        let Some(sink) = sink else {
            return;
        };
        let _guard = sink.dispatch_lock.lock();
        if !sink.active.load(Ordering::Acquire) {
            drop(_guard);
            drop(sink);
            continue;
        }
        if let Some(cb) = sink.on_bytes {
            let _reentrancy = DispatchThreadGuard::enter(token);
            let _ = catch_unwind(AssertUnwindSafe(|| {
                cb(
                    sink.ctx_addr as *mut c_void,
                    bytes.as_ptr(),
                    bytes.len(),
                    is_snapshot,
                    resync,
                    epoch,
                    seq,
                );
            }));
        }
        return;
    }
}

pub(crate) fn dispatch_resize(token: u64, cols: u16, rows: u16, controller: Option<&str>) {
    for _ in 0..DISPATCH_REPLACEMENT_RETRIES {
        let sink = {
            let mut st = lock_registry();
            if let Some(s) = st.sinks.get(&token).cloned() {
                Some(s)
            } else {
                let overflowed = {
                    let queue = st.pending_before_sink.entry(token).or_default();
                    if !queue.overflowed && queue.events.len() < MAX_PENDING_EVENTS {
                        queue.events.push(PendingEvent::Resize {
                            cols,
                            rows,
                            controller: controller.map(ToOwned::to_owned),
                        });
                        false
                    } else {
                        queue.overflowed = true;
                        queue.events.clear();
                        queue.total_bytes = 0;
                        true
                    }
                };
                if overflowed && let Some(ctrl) = st.controls.get(&token) {
                    ctrl.resync_needed.store(true, Ordering::Release);
                }
                None
            }
        };
        let Some(sink) = sink else {
            return;
        };
        let _guard = sink.dispatch_lock.lock();
        if !sink.active.load(Ordering::Acquire) {
            drop(_guard);
            drop(sink);
            continue;
        }
        if let Some(cb) = sink.on_resize {
            let _reentrancy = DispatchThreadGuard::enter(token);
            let cstr = controller.and_then(|s| CString::new(s).ok());
            let ptr = cstr.as_ref().map_or(std::ptr::null(), |c| c.as_ptr());
            let _ = catch_unwind(AssertUnwindSafe(|| {
                cb(sink.ctx_addr as *mut c_void, cols, rows, ptr);
            }));
        }
        return;
    }
}

pub(crate) fn dispatch_closed(token: u64, exit_code: i32) {
    for _ in 0..DISPATCH_REPLACEMENT_RETRIES {
        let sink = {
            let mut st = lock_registry();
            if let Some(s) = st.sinks.get(&token).cloned() {
                Some(s)
            } else {
                let q = st.pending_before_sink.entry(token).or_default();
                q.pending_closed = Some(exit_code);
                if !q.overflowed && q.events.len() < MAX_PENDING_EVENTS {
                    q.events.push(PendingEvent::Closed { exit_code });
                }
                None
            }
        };
        let Some(sink) = sink else {
            return;
        };
        let _guard = sink.dispatch_lock.lock();
        if !sink.active.load(Ordering::Acquire) {
            drop(_guard);
            drop(sink);
            continue;
        }
        if let Some(cb) = sink.on_closed {
            let _reentrancy = DispatchThreadGuard::enter(token);
            let _ = catch_unwind(AssertUnwindSafe(|| {
                cb(sink.ctx_addr as *mut c_void, exit_code);
            }));
        }
        return;
    }
}

pub(crate) fn dispatch_disconnected(token: u64) {
    for _ in 0..DISPATCH_REPLACEMENT_RETRIES {
        let sink = {
            let mut st = lock_registry();
            if let Some(s) = st.sinks.get(&token).cloned() {
                Some(s)
            } else {
                let q = st.pending_before_sink.entry(token).or_default();
                q.pending_disconnected = true;
                if !q.overflowed
                    && q.pending_closed.is_none()
                    && q.events.len() < MAX_PENDING_EVENTS
                {
                    q.events.push(PendingEvent::Disconnected);
                }
                None
            }
        };
        let Some(sink) = sink else {
            return;
        };
        let _guard = sink.dispatch_lock.lock();
        if !sink.active.load(Ordering::Acquire) {
            drop(_guard);
            drop(sink);
            continue;
        }
        if let Some(cb) = sink.on_disconnected {
            let _reentrancy = DispatchThreadGuard::enter(token);
            let _ = catch_unwind(AssertUnwindSafe(|| {
                cb(sink.ctx_addr as *mut c_void);
            }));
        }
        return;
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_register_stream_sink(
    stream_token: u64,
    ctx: *mut c_void,
    on_bytes: Option<OnBytesCallback>,
    on_resize: Option<OnResizeCallback>,
    on_closed: Option<OnClosedCallback>,
    on_disconnected: Option<OnDisconnectedCallback>,
    on_drop: Option<OnDropCallback>,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let sink = Arc::new(RegisteredSink {
            ctx_addr: ctx as usize,
            on_bytes,
            on_resize,
            on_closed,
            on_disconnected,
            on_drop,
            active: AtomicBool::new(true),
            dispatch_lock: Mutex::new(()),
        });

        // Loop Steps 1 & 2 so that even if another thread (or `old.on_drop`) races to register a
        // sink for `stream_token` between Step 1 and Step 2, we extract and drain/drop that
        // displaced sink OUTSIDE `lock_registry()` and `sink.dispatch_lock`, preventing both
        // drop-under-mutex self-deadlock and concurrent callbacks on old + new sinks.
        let (_dispatch_guard, pending, sink_ready_tx) = loop {
            // Step 1: Detach, drain, and drop any previously registered sink BEFORE locking the new
            // sink's `dispatch_lock` or publishing it into the registry.
            let prev_sink = {
                let mut st = lock_registry();
                st.sinks.remove(&stream_token)
            };
            if let Some(old) = prev_sink {
                old.active.store(false, Ordering::Release);
                if IN_DISPATCH_TOKEN.with(|c| c.get()) != Some(stream_token) {
                    let _drain = old.dispatch_lock.lock();
                }
                drop(old);
            }

            // Step 2: Lock the brand-new sink BEFORE publishing it into the registry so pending
            // replay runs strictly BEFORE any subsequent live dispatch on this sink.
            let dispatch_guard = sink.dispatch_lock.lock();
            let raced_or_published = {
                let mut st = lock_registry();
                if let Some(raced) = st.sinks.remove(&stream_token) {
                    Err(raced)
                } else {
                    st.sinks.insert(stream_token, sink.clone());
                    let pending = st
                        .pending_before_sink
                        .remove(&stream_token)
                        .unwrap_or_default();
                    if pending.overflowed
                        && let Some(ctrl) = st.controls.get(&stream_token)
                    {
                        ctrl.resync_needed.store(true, Ordering::Release);
                    }
                    let ready_tx = st
                        .controls
                        .get(&stream_token)
                        .map(|c| c.sink_ready_tx.clone());
                    Ok((pending, ready_tx))
                }
            };
            match raced_or_published {
                Ok((pending, ready_tx)) => break (dispatch_guard, pending, ready_tx),
                Err(raced) => {
                    drop(dispatch_guard);
                    raced.active.store(false, Ordering::Release);
                    if IN_DISPATCH_TOKEN.with(|c| c.get()) != Some(stream_token) {
                        let _drain = raced.dispatch_lock.lock();
                    }
                    drop(raced);
                }
            }
        };

        // Step 3: Replay buffered events under `_dispatch_guard` in strict FIFO order.
        // If `pending` overflowed the 2 MiB pre-sink cap (or had events cleared when preserving
        // a terminal notification after pump exit), skip stale deltas (`pump_task` will request a
        // fresh snapshot if still alive) while still delivering any `pending_closed` or
        // `pending_disconnected` notification.
        {
            let _reentrancy = DispatchThreadGuard::enter(stream_token);
            let mut delivered_closed = false;
            let mut delivered_disconnected = false;
            if !pending.overflowed {
                for ev in pending.events {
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
                        } => {
                            if let Some(cb) = sink.on_bytes {
                                cb(
                                    sink.ctx_addr as *mut c_void,
                                    data.as_ptr(),
                                    data.len(),
                                    is_snapshot,
                                    resync,
                                    epoch,
                                    seq,
                                );
                            }
                        }
                        PendingEvent::Resize {
                            cols,
                            rows,
                            controller,
                        } => {
                            if let Some(cb) = sink.on_resize {
                                let cstr = controller.and_then(|s| CString::new(s).ok());
                                let ptr = cstr.as_ref().map_or(std::ptr::null(), |c| c.as_ptr());
                                cb(sink.ctx_addr as *mut c_void, cols, rows, ptr);
                            }
                        }
                        PendingEvent::Closed { exit_code } => {
                            delivered_closed = true;
                            if let Some(cb) = sink.on_closed {
                                cb(sink.ctx_addr as *mut c_void, exit_code);
                            }
                        }
                        PendingEvent::Disconnected => {
                            delivered_disconnected = true;
                            if let Some(cb) = sink.on_disconnected {
                                cb(sink.ctx_addr as *mut c_void);
                            }
                        }
                    }
                }
            }
            if !delivered_closed
                && let Some(exit_code) = pending.pending_closed
                && sink.active.load(Ordering::Acquire)
            {
                delivered_closed = true;
                if let Some(cb) = sink.on_closed {
                    cb(sink.ctx_addr as *mut c_void, exit_code);
                }
            }
            if !delivered_closed
                && !delivered_disconnected
                && pending.pending_disconnected
                && sink.active.load(Ordering::Acquire)
                && let Some(cb) = sink.on_disconnected
            {
                cb(sink.ctx_addr as *mut c_void);
            }
        }
        drop(_dispatch_guard);

        if let Some(ready_tx) = sink_ready_tx
            && sink.active.load(Ordering::Acquire)
        {
            let _ = ready_tx.send(true);
        }
    }));
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_unregister_stream_sink(stream_token: u64) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let (removed, ready_tx) = {
            let mut st = lock_registry();
            let removed = st.sinks.remove(&stream_token);
            if removed.is_some() || !st.writers.contains_key(&stream_token) {
                st.pending_before_sink.remove(&stream_token);
            }
            st.early_paused.remove(&stream_token);
            let ready_tx = st
                .controls
                .get(&stream_token)
                .map(|c| c.sink_ready_tx.clone());
            (removed, ready_tx)
        };

        if let Some(tx) = ready_tx {
            let _ = tx.send(false);
        }

        if let Some(sink) = removed {
            sink.active.store(false, Ordering::Release);
            // Drain barrier: wait until any in-flight callback on another thread has exited.
            // Skip locking if called re-entrantly from inside our own dispatch callback.
            if IN_DISPATCH_TOKEN.with(|c| c.get()) != Some(stream_token) {
                let _drain = sink.dispatch_lock.lock();
            }
            drop(sink);
        }
    }));
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_set_stream_paused(stream_token: u64, paused: bool) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let paused_tx = {
            let mut st = lock_registry();
            if let Some(ctrl) = st.controls.get(&stream_token) {
                ctrl.paused.store(paused, Ordering::Release);
                Some(ctrl.paused_tx.clone())
            } else {
                if paused {
                    st.early_paused.insert(stream_token, true);
                } else {
                    st.early_paused.remove(&stream_token);
                }
                None
            }
        };
        if let Some(tx) = paused_tx {
            let _ = tx.send(paused);
        }
    }));
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_is_stream_alive(stream_token: u64) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        let st = lock_registry();
        st.writers
            .get(&stream_token)
            .is_some_and(|(peer, _, _)| !peer.is_closed())
    }))
    .unwrap_or(false)
}

#[allow(clippy::not_unsafe_ptr_arg_deref)]
#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_write_input(stream_token: u64, ptr: *const u8, len: usize) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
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
    }))
    .unwrap_or(false)
}

/// Non-blocking FIFO-ordered terminal resize sharing the exact same `ctrl_tx` channel as
/// `nyaterminal_write_input` so resize claims are never reordered behind subsequent keystrokes!
/// Returns `false` if dimensions are zero, stream is missing/suspended, or the channel is full
/// (caller should fall back to async `resize_terminal`).
#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_resize_terminal(
    stream_token: u64,
    cols: u16,
    rows: u16,
    take_control: bool,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if cols == 0 || rows == 0 {
            return false;
        }
        let (peer, wid) = {
            let mut st = lock_registry();
            let Some((peer, wid, suspended)) = st.writers.get(&stream_token).cloned() else {
                return false;
            };
            if suspended.load(Ordering::Acquire) {
                return false;
            }
            if !peer.is_closed()
                && cols >= MIN_TERMINAL_COLS
                && rows >= MIN_TERMINAL_ROWS
                && let Some(ctrl) = st.controls.get_mut(&stream_token)
            {
                ctrl.last_dims = (cols, rows);
            }
            (peer, wid)
        };
        peer.try_send_resize(wid, cols, rows, take_control)
    }))
    .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;

    struct TestCtx {
        received: Mutex<Vec<Vec<u8>>>,
        resizes: Mutex<Vec<(u16, u16)>>,
        closed_code: Mutex<Option<i32>>,
        disconnected: Arc<AtomicUsize>,
        dropped: Arc<AtomicUsize>,
    }

    extern "C" fn on_bytes_cb(
        ctx: *mut c_void,
        ptr: *const u8,
        len: usize,
        _is_snapshot: bool,
        _resync: bool,
        _epoch: u64,
        _seq: u64,
    ) {
        let t = unsafe { &*(ctx as *const TestCtx) };
        let bytes = unsafe { std::slice::from_raw_parts(ptr, len) };
        t.received.lock().push(bytes.to_vec());
    }

    extern "C" fn on_resize_cb(ctx: *mut c_void, cols: u16, rows: u16, _controller: *const c_char) {
        let t = unsafe { &*(ctx as *const TestCtx) };
        t.resizes.lock().push((cols, rows));
    }

    extern "C" fn on_closed_cb(ctx: *mut c_void, exit_code: i32) {
        let t = unsafe { &*(ctx as *const TestCtx) };
        *t.closed_code.lock() = Some(exit_code);
    }

    extern "C" fn on_disconnected_cb(ctx: *mut c_void) {
        let t = unsafe { &*(ctx as *const TestCtx) };
        t.disconnected.fetch_add(1, Ordering::AcqRel);
    }

    extern "C" fn on_drop_cb(ctx: *mut c_void) {
        let boxed = unsafe { Box::from_raw(ctx as *mut TestCtx) };
        boxed.dropped.fetch_add(1, Ordering::AcqRel);
    }

    #[test]
    fn fast_path_replays_pending_in_fifo_and_drops_cleanly_including_token_zero() {
        let token = 0u64; // Explicitly test token 0 (verifying Option<u64> reentrancy tracking).
        let dropped = Arc::new(AtomicUsize::new(0));
        let disconnected = Arc::new(AtomicUsize::new(0));
        let ctx = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            disconnected: disconnected.clone(),
            dropped: dropped.clone(),
        }));

        // Buffer events before sink registration.
        dispatch_resize(token, 100, 30, Some("mac"));
        dispatch_bytes(token, b"hello", true, false, 1, 5);
        dispatch_bytes(token, b" world", false, false, 1, 11);

        nyaterminal_register_stream_sink(
            token,
            ctx.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
            Some(on_disconnected_cb),
            Some(on_drop_cb),
        );

        assert!(has_sink(token));
        dispatch_bytes(token, b"!", false, false, 1, 12);
        dispatch_closed(token, 0);

        {
            let t = unsafe { &*ctx };
            assert_eq!(*t.resizes.lock(), vec![(100, 30)]);
            assert_eq!(
                *t.received.lock(),
                vec![b"hello".to_vec(), b" world".to_vec(), b"!".to_vec()]
            );
            assert_eq!(*t.closed_code.lock(), Some(0));
            assert_eq!(disconnected.load(Ordering::Acquire), 0);
        }

        nyaterminal_unregister_stream_sink(token);
        assert!(!has_sink(token));
        assert_eq!(dropped.load(Ordering::Acquire), 1);
    }

    #[test]
    fn fast_path_null_callbacks_and_early_pause_are_safe() {
        let token = 900_001u64;
        nyaterminal_set_stream_paused(token, true);
        assert!(is_stream_paused(token));
        nyaterminal_register_stream_sink(token, std::ptr::null_mut(), None, None, None, None, None);
        dispatch_bytes(token, b"abc", false, false, 1, 3);
        dispatch_resize(token, 80, 24, None);
        dispatch_closed(token, -1);
        dispatch_disconnected(token);
        nyaterminal_unregister_stream_sink(token);
        assert!(!is_stream_paused(token));
    }

    extern "C" fn reentrant_unregister_on_drop(ctx: *mut c_void) {
        let token = unsafe { *Box::from_raw(ctx as *mut u64) };
        nyaterminal_unregister_stream_sink(token);
    }

    #[test]
    fn fast_path_sink_replacement_on_drop_reentrancy_does_not_deadlock_or_evict_new_sink() {
        let token = 900_002u64;
        let old_ctx = Box::into_raw(Box::new(token));
        nyaterminal_register_stream_sink(
            token,
            old_ctx.cast(),
            None,
            None,
            None,
            None,
            Some(reentrant_unregister_on_drop),
        );

        let dropped = Arc::new(AtomicUsize::new(0));
        let disconnected = Arc::new(AtomicUsize::new(0));
        let new_ctx = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            disconnected,
            dropped: dropped.clone(),
        }));
        nyaterminal_register_stream_sink(
            token,
            new_ctx.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
            Some(on_disconnected_cb),
            Some(on_drop_cb),
        );

        assert!(has_sink(token));
        dispatch_bytes(token, b"live", false, false, 1, 4);
        {
            let t = unsafe { &*new_ctx };
            assert_eq!(*t.received.lock(), vec![b"live".to_vec()]);
        }
        nyaterminal_unregister_stream_sink(token);
        assert_eq!(dropped.load(Ordering::Acquire), 1);
    }

    #[test]
    fn fast_path_preserves_closed_event_after_pre_sink_overflow() {
        let token = 900_003u64;
        let big = vec![b'x'; 512 * 1024];
        for i in 0..6 {
            dispatch_bytes(token, &big, false, false, 1, i as u64);
        }
        dispatch_closed(token, 42);
        dispatch_disconnected(token);

        let dropped = Arc::new(AtomicUsize::new(0));
        let disconnected = Arc::new(AtomicUsize::new(0));
        let ctx = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            disconnected: disconnected.clone(),
            dropped: dropped.clone(),
        }));
        nyaterminal_register_stream_sink(
            token,
            ctx.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
            Some(on_disconnected_cb),
            Some(on_drop_cb),
        );

        {
            let t = unsafe { &*ctx };
            assert!(t.received.lock().is_empty());
            assert_eq!(*t.closed_code.lock(), Some(42));
            assert_eq!(disconnected.load(Ordering::Acquire), 0);
        }
        nyaterminal_unregister_stream_sink(token);
        assert_eq!(dropped.load(Ordering::Acquire), 1);
    }

    #[test]
    fn fast_path_reentrant_unregister_during_replay_keeps_sink_ready_false() {
        let token = 900_004u64;
        let (sink_ready_tx, sink_ready_rx) = watch::channel(false);
        let (paused_tx, _paused_rx) = watch::channel(false);
        {
            let mut st = lock_registry();
            st.controls.insert(
                token,
                StreamControl {
                    sink_ready_tx,
                    paused_tx,
                    paused: Arc::new(AtomicBool::new(false)),
                    resync_needed: Arc::new(AtomicBool::new(false)),
                    last_dims: (80, 24),
                },
            );
        }
        dispatch_bytes(token, b"trigger", false, false, 1, 1);

        struct UnregCtx {
            token: u64,
            dropped: Arc<AtomicUsize>,
        }
        extern "C" fn on_bytes_unreg(
            ctx: *mut c_void,
            _ptr: *const u8,
            _len: usize,
            _is_snapshot: bool,
            _resync: bool,
            _epoch: u64,
            _seq: u64,
        ) {
            let c = unsafe { &*(ctx as *const UnregCtx) };
            nyaterminal_unregister_stream_sink(c.token);
        }
        extern "C" fn on_drop_unreg(ctx: *mut c_void) {
            let c = unsafe { Box::from_raw(ctx as *mut UnregCtx) };
            c.dropped.fetch_add(1, Ordering::AcqRel);
        }

        let dropped = Arc::new(AtomicUsize::new(0));
        let ctx = Box::into_raw(Box::new(UnregCtx {
            token,
            dropped: dropped.clone(),
        }));
        nyaterminal_register_stream_sink(
            token,
            ctx.cast(),
            Some(on_bytes_unreg),
            None,
            None,
            None,
            Some(on_drop_unreg),
        );

        assert!(!*sink_ready_rx.borrow());
        assert_eq!(dropped.load(Ordering::Acquire), 1);
        lock_registry().controls.remove(&token);
    }

    static PRESERVED_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn fast_path_preserves_disconnected_across_overflow_and_writer_finish() {
        let _guard = PRESERVED_TEST_LOCK.lock();
        // Case A: Pre-sink overflow followed by disconnect delivers on_disconnected.
        let token_ov = 900_005u64;
        let big = vec![b'y'; 512 * 1024];
        for i in 0..6 {
            dispatch_bytes(token_ov, &big, false, false, 1, i as u64);
        }
        dispatch_disconnected(token_ov);

        let dropped_ov = Arc::new(AtomicUsize::new(0));
        let disc_ov = Arc::new(AtomicUsize::new(0));
        let ctx_ov = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            disconnected: disc_ov.clone(),
            dropped: dropped_ov.clone(),
        }));
        nyaterminal_register_stream_sink(
            token_ov,
            ctx_ov.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
            Some(on_disconnected_cb),
            Some(on_drop_cb),
        );
        {
            let t = unsafe { &*ctx_ov };
            assert!(t.received.lock().is_empty());
            assert_eq!(*t.closed_code.lock(), None);
            assert_eq!(disc_ov.load(Ordering::Acquire), 1);
        }
        nyaterminal_unregister_stream_sink(token_ov);
        assert_eq!(dropped_ov.load(Ordering::Acquire), 1);

        // Case B: finish_stream_writer_preserve_terminal clears stale bytes but preserves disconnect.
        let token_fin = 900_006u64;
        dispatch_bytes(token_fin, b"stale", true, false, 1, 5);
        dispatch_disconnected(token_fin);
        finish_stream_writer_preserve_terminal(token_fin);

        let dropped_fin = Arc::new(AtomicUsize::new(0));
        let disc_fin = Arc::new(AtomicUsize::new(0));
        let ctx_fin = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            disconnected: disc_fin.clone(),
            dropped: dropped_fin.clone(),
        }));
        nyaterminal_register_stream_sink(
            token_fin,
            ctx_fin.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
            Some(on_disconnected_cb),
            Some(on_drop_cb),
        );
        {
            let t = unsafe { &*ctx_fin };
            assert!(t.received.lock().is_empty());
            assert_eq!(disc_fin.load(Ordering::Acquire), 1);
        }
        nyaterminal_unregister_stream_sink(token_fin);
        assert_eq!(dropped_fin.load(Ordering::Acquire), 1);
    }

    #[test]
    fn fast_path_resize_overflow_sets_resync_and_zero_dims_rejected() {
        let token = 900_007u64;
        let (sink_ready_tx, _sink_ready_rx) = watch::channel(false);
        let (paused_tx, _paused_rx) = watch::channel(false);
        {
            let mut st = lock_registry();
            st.controls.insert(
                token,
                StreamControl {
                    sink_ready_tx,
                    paused_tx,
                    paused: Arc::new(AtomicBool::new(false)),
                    resync_needed: Arc::new(AtomicBool::new(false)),
                    last_dims: (80, 24),
                },
            );
        }

        // Valid dims update last_dims; undersized or zero dims are ignored/rejected.
        update_stream_dims(token, 120, 40);
        assert_eq!(current_stream_dims(token), Some((120, 40)));
        update_stream_dims(token, 0, 40);
        update_stream_dims(token, MIN_TERMINAL_COLS - 1, 40);
        assert_eq!(current_stream_dims(token), Some((120, 40)));
        assert!(!nyaterminal_resize_terminal(token, 0, 24, true));
        assert!(!nyaterminal_resize_terminal(token, 80, 0, true));
        assert!(!nyaterminal_is_stream_alive(token));

        // Overflowing MAX_PENDING_EVENTS via dispatch_resize sets resync_needed.
        for i in 0..=MAX_PENDING_EVENTS {
            dispatch_resize(token, 80 + (i % 10) as u16, 24, None);
        }
        assert!(take_resync_needed(token));
        unregister_stream_writer(token);
    }

    #[test]
    fn fast_path_preserved_terminal_entries_are_bounded_to_64() {
        let _guard = PRESERVED_TEST_LOCK.lock();
        let base = 910_000u64;
        for i in 0..80u64 {
            let tok = base + i;
            dispatch_disconnected(tok);
            finish_stream_writer_preserve_terminal(tok);
        }
        {
            let st = lock_registry();
            let orphaned_count = st
                .pending_before_sink
                .keys()
                .filter(|k| **k >= base && **k < base + 80)
                .count();
            assert!(
                orphaned_count <= MAX_PRESERVED_TERMINAL_ENTRIES,
                "expected <= {MAX_PRESERVED_TERMINAL_ENTRIES} preserved entries, got {orphaned_count}"
            );
            // Most recent entry must be retained.
            assert!(st.pending_before_sink.contains_key(&(base + 79)));
        }
        for i in 0..80u64 {
            unregister_stream_writer(base + i);
        }
    }

    #[test]
    fn fast_path_dispatch_retries_across_sink_replacement_without_dropping_or_deadlock() {
        let token = 900_008u64;
        let dropped1 = Arc::new(AtomicUsize::new(0));
        let disc1 = Arc::new(AtomicUsize::new(0));
        let ctx1 = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            disconnected: disc1,
            dropped: dropped1.clone(),
        }));
        nyaterminal_register_stream_sink(
            token,
            ctx1.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
            Some(on_disconnected_cb),
            Some(on_drop_cb),
        );

        // Hold sink1's dispatch_lock, spawn dispatch_bytes on another thread so it grabs sink1
        // and blocks on sink1.dispatch_lock, then deactivate sink1 and install sink2.
        let sink1 = { lock_registry().sinks.get(&token).cloned().unwrap() };
        let sink1_guard = sink1.dispatch_lock.lock();

        let dispatcher = std::thread::spawn(move || {
            dispatch_bytes(token, b"must-not-drop", false, false, 1, 99);
            dispatch_disconnected(token);
        });
        // Give the dispatcher thread time to fetch `sink1` and block on `sink1.dispatch_lock`.
        std::thread::sleep(std::time::Duration::from_millis(25));

        let dropped2 = Arc::new(AtomicUsize::new(0));
        let disc2 = Arc::new(AtomicUsize::new(0));
        let ctx2 = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            disconnected: disc2.clone(),
            dropped: dropped2.clone(),
        }));

        // Replace sink1 in registry while sink1 is deactivated, then release sink1_guard so
        // the blocked dispatcher sees `!sink1.active`, drops its guard, and retries onto sink2.
        {
            let mut st = lock_registry();
            st.sinks.remove(&token);
            sink1.active.store(false, Ordering::Release);
            st.sinks.insert(
                token,
                Arc::new(RegisteredSink {
                    ctx_addr: ctx2 as usize,
                    on_bytes: Some(on_bytes_cb),
                    on_resize: Some(on_resize_cb),
                    on_closed: Some(on_closed_cb),
                    on_disconnected: Some(on_disconnected_cb),
                    on_drop: Some(on_drop_cb),
                    active: AtomicBool::new(true),
                    dispatch_lock: Mutex::new(()),
                }),
            );
        }
        drop(sink1_guard);
        drop(sink1);

        dispatcher.join().unwrap();
        {
            let t2 = unsafe { &*ctx2 };
            assert_eq!(*t2.received.lock(), vec![b"must-not-drop".to_vec()]);
            assert_eq!(disc2.load(Ordering::Acquire), 1);
        }

        nyaterminal_unregister_stream_sink(token);
        assert_eq!(dropped1.load(Ordering::Acquire), 1);
        assert_eq!(dropped2.load(Ordering::Acquire), 1);
    }
}

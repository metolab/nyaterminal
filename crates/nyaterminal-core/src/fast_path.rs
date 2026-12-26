//! Zero-overhead C-ABI data-plane fast path for pushing decrypted VT byte slices
//! straight into Apple `libghostty` (`InMemoryTerminalSession.receive`) and writing
//! keyboard input + FIFO-ordered terminal resize messages straight back to Rust.
//!
//! Lifetime & concurrency guarantees:
//! - Every `extern "C"` entrypoint wraps its body in `catch_unwind` so a Rust panic can NEVER
//!   unwind across FFI.
//! - Callback pointers (`on_bytes`, `on_resize`, `on_closed`, `on_drop`) are `Option<...>` so
//!   null pointers from C/Swift never cause UB.
//! - `sink_ready` and `paused` state live in `StreamControl` backed by `watch::Sender<bool>`
//!   so `pump_task` never misses wakeups and pauses cleanly even if `set_stream_paused` is called
//!   before `register_stream_sink`.
//! - When replacing an existing sink, the previous sink is drained BEFORE invoking any callback
//!   on the new sink (and `IN_DISPATCH_TOKEN` uses `Cell<Option<u64>>` so token `0` is safe).
//! - Pre-sink buffering is capped at `MAX_PENDING_BYTES` (2 MiB); overflow sets a resync flag so
//!   `pump_task` requests a clean fresh `TerminalSnapshot` instead of silently dropping deltas.

use crate::peer::PeerClient;
use nyaterminal_proto::WindowId;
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
}

#[derive(Default)]
struct PendingQueue {
    events: Vec<PendingEvent>,
    total_bytes: usize,
    overflowed: bool,
    pending_closed: Option<i32>,
}

#[derive(Default)]
struct FastPathState {
    sinks: HashMap<u64, Arc<RegisteredSink>>,
    writers: HashMap<u64, (PeerClient, WindowId, Arc<AtomicBool>)>,
    controls: HashMap<u64, StreamControl>,
    /// Tracks early `set_stream_paused` calls arriving before `register_stream_writer`.
    early_paused: HashMap<u64, bool>,
    pending_before_sink: HashMap<u64, PendingQueue>,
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
const MAX_PENDING_BYTES: usize = 2 * 1024 * 1024; // 2 MiB ceiling before triggering resync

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
        },
    );
    RegisteredStreamHandles {
        sink_ready_rx,
        paused_rx,
        paused,
    }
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
    if let Some(sink) = sink {
        let _guard = sink.dispatch_lock.lock();
        if !sink.active.load(Ordering::Acquire) {
            return;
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
    }
}

pub(crate) fn dispatch_resize(token: u64, cols: u16, rows: u16, controller: Option<&str>) {
    let sink = {
        let mut st = lock_registry();
        if let Some(s) = st.sinks.get(&token).cloned() {
            Some(s)
        } else {
            let queue = st.pending_before_sink.entry(token).or_default();
            if !queue.overflowed && queue.events.len() < MAX_PENDING_EVENTS {
                queue.events.push(PendingEvent::Resize {
                    cols,
                    rows,
                    controller: controller.map(ToOwned::to_owned),
                });
            }
            None
        }
    };
    if let Some(sink) = sink {
        let _guard = sink.dispatch_lock.lock();
        if !sink.active.load(Ordering::Acquire) {
            return;
        }
        if let Some(cb) = sink.on_resize {
            let _reentrancy = DispatchThreadGuard::enter(token);
            let cstr = controller.and_then(|s| CString::new(s).ok());
            let ptr = cstr.as_ref().map_or(std::ptr::null(), |c| c.as_ptr());
            let _ = catch_unwind(AssertUnwindSafe(|| {
                cb(sink.ctx_addr as *mut c_void, cols, rows, ptr);
            }));
        }
    }
}

pub(crate) fn dispatch_closed(token: u64, exit_code: i32) {
    let sink = {
        let mut st = lock_registry();
        if let Some(s) = st.sinks.get(&token).cloned() {
            Some(s)
        } else {
            let q = st.pending_before_sink.entry(token).or_default();
            q.pending_closed = Some(exit_code);
            if !q.overflowed {
                q.events.push(PendingEvent::Closed { exit_code });
            }
            None
        }
    };
    if let Some(sink) = sink {
        let _guard = sink.dispatch_lock.lock();
        if !sink.active.load(Ordering::Acquire) {
            return;
        }
        if let Some(cb) = sink.on_closed {
            let _reentrancy = DispatchThreadGuard::enter(token);
            let _ = catch_unwind(AssertUnwindSafe(|| {
                cb(sink.ctx_addr as *mut c_void, exit_code);
            }));
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_register_stream_sink(
    stream_token: u64,
    ctx: *mut c_void,
    on_bytes: Option<OnBytesCallback>,
    on_resize: Option<OnResizeCallback>,
    on_closed: Option<OnClosedCallback>,
    on_drop: Option<OnDropCallback>,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let sink = Arc::new(RegisteredSink {
            ctx_addr: ctx as usize,
            on_bytes,
            on_resize,
            on_closed,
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
        // If `pending` overflowed the 2 MiB pre-sink cap, skip stale deltas (`pump_task` will
        // request a fresh snapshot) while still delivering any `pending_closed` notification.
        {
            let _reentrancy = DispatchThreadGuard::enter(stream_token);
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
                            if let Some(cb) = sink.on_closed {
                                cb(sink.ctx_addr as *mut c_void, exit_code);
                            }
                        }
                    }
                }
            } else if let Some(exit_code) = pending.pending_closed
                && sink.active.load(Ordering::Acquire)
                && let Some(cb) = sink.on_closed
            {
                cb(sink.ctx_addr as *mut c_void, exit_code);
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
            if removed.is_some() {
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
/// Returns `false` if the channel is full (caller should fall back to async `resize_terminal`).
#[unsafe(no_mangle)]
pub extern "C" fn nyaterminal_resize_terminal(
    stream_token: u64,
    cols: u16,
    rows: u16,
    take_control: bool,
) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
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

    extern "C" fn on_drop_cb(ctx: *mut c_void) {
        let boxed = unsafe { Box::from_raw(ctx as *mut TestCtx) };
        boxed.dropped.fetch_add(1, Ordering::AcqRel);
    }

    #[test]
    fn fast_path_replays_pending_in_fifo_and_drops_cleanly_including_token_zero() {
        let token = 0u64; // Explicitly test token 0 (verifying Option<u64> reentrancy tracking).
        let dropped = Arc::new(AtomicUsize::new(0));
        let ctx = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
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
        nyaterminal_register_stream_sink(token, std::ptr::null_mut(), None, None, None, None);
        dispatch_bytes(token, b"abc", false, false, 1, 3);
        dispatch_resize(token, 80, 24, None);
        dispatch_closed(token, -1);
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
            Some(reentrant_unregister_on_drop),
        );

        let dropped = Arc::new(AtomicUsize::new(0));
        let new_ctx = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            dropped: dropped.clone(),
        }));
        nyaterminal_register_stream_sink(
            token,
            new_ctx.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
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

        let dropped = Arc::new(AtomicUsize::new(0));
        let ctx = Box::into_raw(Box::new(TestCtx {
            received: Mutex::new(Vec::new()),
            resizes: Mutex::new(Vec::new()),
            closed_code: Mutex::new(None),
            dropped: dropped.clone(),
        }));
        nyaterminal_register_stream_sink(
            token,
            ctx.cast(),
            Some(on_bytes_cb),
            Some(on_resize_cb),
            Some(on_closed_cb),
            Some(on_drop_cb),
        );

        {
            let t = unsafe { &*ctx };
            assert!(t.received.lock().is_empty());
            assert_eq!(*t.closed_code.lock(), Some(42));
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
            Some(on_drop_unreg),
        );

        assert!(!*sink_ready_rx.borrow());
        assert_eq!(dropped.load(Ordering::Acquire), 1);
        lock_registry().controls.remove(&token);
    }
}

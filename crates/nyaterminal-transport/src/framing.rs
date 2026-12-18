use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::Notify;

pub const MAX_FRAME_LEN: usize = 8 * 1024 * 1024; // 8 MiB safety cap

/// Per-priority queue caps so bulk file transfers (P3) exert smooth async backpressure
/// instead of ballooning RAM, while control/keystrokes (P0) never stall behind uploads.
const PRIORITY_CAPS: [usize; 4] = [2048, 1024, 512, 64];

pub async fn write_length_prefixed<W: AsyncWrite + Unpin>(
    writer: &mut W,
    data: &[u8],
) -> std::io::Result<()> {
    if data.len() > MAX_FRAME_LEN {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!("frame too large: {}", data.len()),
        ));
    }
    let len = (data.len() as u32).to_be_bytes();
    writer.write_all(&len).await?;
    writer.write_all(data).await?;
    Ok(())
}

pub async fn read_length_prefixed<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> std::io::Result<Vec<u8>> {
    let mut len_buf = [0u8; 4];
    reader.read_exact(&mut len_buf).await?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > MAX_FRAME_LEN {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("incoming frame too large: {len}"),
        ));
    }
    let mut buf = vec![0u8; len];
    reader.read_exact(&mut buf).await?;
    Ok(buf)
}

struct QueueInner<T> {
    queues: [VecDeque<T>; 4],
    p1_streak: u8,
}

/// Bounded 4-level priority outbound queue (P0 > P1 > P2 > P3) with anti-starvation fairness
/// and race-free wakeup on `close()`.
pub struct PriorityQueue<T> {
    inner: std::sync::Mutex<QueueInner<T>>,
    closed: AtomicBool,
    item_notify: Notify,
    space_notify: Notify,
}

impl<T> PriorityQueue<T> {
    pub fn new() -> Self {
        Self {
            inner: std::sync::Mutex::new(QueueInner {
                queues: [
                    VecDeque::new(),
                    VecDeque::new(),
                    VecDeque::new(),
                    VecDeque::new(),
                ],
                p1_streak: 0,
            }),
            closed: AtomicBool::new(false),
            item_notify: Notify::new(),
            space_notify: Notify::new(),
        }
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    /// Non-blocking push (for synchronous / relay forwarding callers). Drops/returns `false` only
    /// if closed or P3 cap is severely exceeded (`4x` cap) to prevent unbounded OOM.
    pub fn push(&self, priority: u8, item: T) -> bool {
        if self.closed.load(Ordering::Acquire) {
            return false;
        }
        let idx = (priority.min(3)) as usize;
        {
            let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if self.closed.load(Ordering::Acquire) {
                return false;
            }
            let hard_cap = PRIORITY_CAPS[idx].saturating_mul(4);
            if inner.queues[idx].len() >= hard_cap {
                return false;
            }
            inner.queues[idx].push_back(item);
        }
        self.item_notify.notify_one();
        true
    }

    /// Backpressure-aware async push: waits when the priority bucket is at capacity (critical for
    /// streaming multi-GB P3 file transfers without exhausting memory).
    pub async fn push_async(&self, priority: u8, item: T) -> bool {
        let idx = (priority.min(3)) as usize;
        let cap = PRIORITY_CAPS[idx];
        let mut pending = Some(item);
        loop {
            let space = self.space_notify.notified();
            tokio::pin!(space);
            space.as_mut().enable();

            if self.closed.load(Ordering::Acquire) {
                return false;
            }
            {
                let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                if self.closed.load(Ordering::Acquire) {
                    return false;
                }
                if inner.queues[idx].len() < cap {
                    if let Some(it) = pending.take() {
                        inner.queues[idx].push_back(it);
                    }
                    drop(inner);
                    self.item_notify.notify_one();
                    return true;
                }
            }
            space.await;
        }
    }

    pub fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.item_notify.notify_waiters();
        self.space_notify.notify_waiters();
    }

    pub async fn pop(&self) -> Option<T> {
        loop {
            let notified = self.item_notify.notified();
            tokio::pin!(notified);
            // Register waiter BEFORE inspecting queues and `closed` to prevent lost wakeups!
            notified.as_mut().enable();

            let popped = {
                let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
                // P0 always preempts everything.
                if let Some(item) = inner.queues[0].pop_front() {
                    Some((0usize, item))
                } else if inner.p1_streak >= 8
                    && (!inner.queues[2].is_empty() || !inner.queues[3].is_empty())
                {
                    // Anti-starvation: after 8 consecutive P1 terminal chunks, grant 1 slot to P2/P3.
                    inner.p1_streak = 0;
                    if let Some(item) = inner.queues[2].pop_front() {
                        Some((2, item))
                    } else {
                        inner.queues[3].pop_front().map(|it| (3, it))
                    }
                } else if let Some(item) = inner.queues[1].pop_front() {
                    inner.p1_streak = inner.p1_streak.saturating_add(1);
                    Some((1, item))
                } else if let Some(item) = inner.queues[2].pop_front() {
                    inner.p1_streak = 0;
                    Some((2, item))
                } else if let Some(item) = inner.queues[3].pop_front() {
                    inner.p1_streak = 0;
                    Some((3, item))
                } else {
                    None
                }
            };

            if let Some((idx, item)) = popped {
                if idx >= 2 {
                    self.space_notify.notify_one();
                } else {
                    self.space_notify.notify_waiters();
                }
                return Some(item);
            }
            if self.closed.load(Ordering::Acquire) {
                return None;
            }
            notified.await;
        }
    }
}

impl<T> Default for PriorityQueue<T> {
    fn default() -> Self {
        Self::new()
    }
}

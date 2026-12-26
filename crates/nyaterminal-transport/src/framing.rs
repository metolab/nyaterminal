use nyaterminal_proto::LaneId;
use parking_lot::Mutex;
use std::collections::VecDeque;
use std::io::IoSlice;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::Notify;

pub const MAX_FRAME_LEN: usize = 8 * 1024 * 1024; // 8 MiB safety cap
pub const MAX_HANDSHAKE_FRAME_LEN: usize = 4 * 1024; // 4 KiB pre-auth handshake cap
const READ_PROGRESSIVE_CHUNK: usize = 64 * 1024;

/// Per-priority frame count caps for async backpressure.
const PRIORITY_CAPS: [usize; 4] = [2048, 1024, 512, 64];

/// Per-priority byte budgets (strictly independent per bucket so P3 never starves or
/// deadlocks P0 on `space_notify[0]`).
pub const DEFAULT_PRIORITY_BYTE_BUDGETS: [usize; 4] = [
    4 * 1024 * 1024, // P0: 4 MiB
    8 * 1024 * 1024, // P1: 8 MiB
    2 * 1024 * 1024, // P2: 2 MiB
    4 * 1024 * 1024, // P3: 4 MiB
];

/// Weighted round-robin quotas per cycle `[P0, P1, P2, P3]`.
/// Under 100% saturation of all four levels, every 29-frame cycle guarantees 16 P0, 8 P1, 4 P2,
/// and 1 P3 frame, making starvation of any lower level mathematically impossible while keeping
/// strict P0 > P1 > P2 > P3 priority ordering within every cycle.
const PRIORITY_WEIGHTS: [u8; 4] = [16, 8, 4, 1];

/// Reports the approximate heap byte footprint of a queued item for per-priority byte budgeting.
pub trait ByteSized {
    fn byte_len(&self) -> usize;
}

impl ByteSized for Vec<u8> {
    fn byte_len(&self) -> usize {
        self.len().max(1)
    }
}

impl ByteSized for Arc<Vec<u8>> {
    fn byte_len(&self) -> usize {
        self.len().max(1)
    }
}

impl ByteSized for (LaneId, Vec<u8>) {
    fn byte_len(&self) -> usize {
        2 + self.1.len()
    }
}

impl ByteSized for (LaneId, Arc<Vec<u8>>) {
    fn byte_len(&self) -> usize {
        2 + self.1.len()
    }
}

async fn write_all_vectored<W: AsyncWrite + Unpin>(
    writer: &mut W,
    header: &[u8],
    body: &[u8],
) -> std::io::Result<()> {
    let mut hdr_off = 0usize;
    let mut body_off = 0usize;
    while hdr_off < header.len() || body_off < body.len() {
        let mut slices = [IoSlice::new(&[]), IoSlice::new(&[])];
        let mut count = 0usize;
        if hdr_off < header.len() {
            slices[count] = IoSlice::new(&header[hdr_off..]);
            count += 1;
        }
        if body_off < body.len() {
            slices[count] = IoSlice::new(&body[body_off..]);
            count += 1;
        }
        let n = writer.write_vectored(&slices[..count]).await?;
        if n == 0 {
            return Err(std::io::Error::new(
                std::io::ErrorKind::WriteZero,
                "failed to write vectored frame",
            ));
        }
        let hdr_rem = header.len() - hdr_off;
        if n <= hdr_rem {
            hdr_off += n;
        } else {
            hdr_off = header.len();
            body_off += n - hdr_rem;
        }
    }
    Ok(())
}

/// Writes a length-prefixed frame in a single vectored write (avoids 2-packet splits under `TCP_NODELAY`).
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
    write_all_vectored(writer, &len, data).await
}

/// Writes `[len: u32][lane: u16][payload]` in a single vectored write with zero intermediate buffer copy.
pub async fn write_lane_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    lane: LaneId,
    payload: &[u8],
) -> std::io::Result<()> {
    let total = 2usize.checked_add(payload.len()).ok_or_else(|| {
        std::io::Error::new(std::io::ErrorKind::InvalidInput, "frame length overflow")
    })?;
    if total > MAX_FRAME_LEN {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!("lane frame too large: {total}"),
        ));
    }
    let mut header = [0u8; 6];
    header[0..4].copy_from_slice(&(total as u32).to_be_bytes());
    header[4..6].copy_from_slice(&lane.0.to_be_bytes());
    write_all_vectored(writer, &header, payload).await
}

pub async fn read_length_prefixed<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> std::io::Result<Vec<u8>> {
    read_length_prefixed_with_limit(reader, MAX_FRAME_LEN).await
}

/// Reads a length-prefixed frame bounded to `max_len`, allocating progressively in 64 KiB steps
/// so a slow/unauthenticated peer claiming a multi-MiB frame cannot force an upfront OOM allocation.
pub async fn read_length_prefixed_with_limit<R: AsyncRead + Unpin>(
    reader: &mut R,
    max_len: usize,
) -> std::io::Result<Vec<u8>> {
    let mut len_buf = [0u8; 4];
    reader.read_exact(&mut len_buf).await?;
    let len = u32::from_be_bytes(len_buf) as usize;
    if len > max_len {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("incoming frame too large: {len} > {max_len}"),
        ));
    }
    if len == 0 {
        return Ok(Vec::new());
    }
    if len <= READ_PROGRESSIVE_CHUNK {
        let mut buf = vec![0u8; len];
        reader.read_exact(&mut buf).await?;
        return Ok(buf);
    }

    let mut out = Vec::with_capacity(READ_PROGRESSIVE_CHUNK);
    let mut remaining = len;
    while remaining > 0 {
        let take = remaining.min(READ_PROGRESSIVE_CHUNK);
        let old_len = out.len();
        out.resize(old_len + take, 0);
        reader.read_exact(&mut out[old_len..]).await?;
        remaining -= take;
    }
    Ok(out)
}

struct QueueInner<T> {
    queues: [VecDeque<(T, usize)>; 4],
    bytes: [usize; 4],
    quotas: [u8; 4],
}

/// Bounded 4-level priority outbound queue (P0 > P1 > P2 > P3) with:
/// - Independent per-priority frame counts AND byte budgets (P3 can never block P0).
/// - Dedicated per-priority `space_notify[4]` eliminating cross-priority lost wakeups and thundering herds.
/// - Weighted round-robin quotas (`[16, 8, 4, 1]`) guaranteeing P3 never starves under P0/P1/P2 load.
pub struct PriorityQueue<T> {
    inner: Mutex<QueueInner<T>>,
    byte_budgets: [usize; 4],
    closed: AtomicBool,
    item_notify: Notify,
    space_notify: [Notify; 4],
}

impl<T: ByteSized> PriorityQueue<T> {
    pub fn new() -> Self {
        Self::with_byte_budgets(DEFAULT_PRIORITY_BYTE_BUDGETS)
    }

    pub fn with_byte_budgets(byte_budgets: [usize; 4]) -> Self {
        Self {
            inner: Mutex::new(QueueInner {
                queues: [
                    VecDeque::new(),
                    VecDeque::new(),
                    VecDeque::new(),
                    VecDeque::new(),
                ],
                bytes: [0; 4],
                quotas: PRIORITY_WEIGHTS,
            }),
            byte_budgets,
            closed: AtomicBool::new(false),
            item_notify: Notify::new(),
            space_notify: [Notify::new(), Notify::new(), Notify::new(), Notify::new()],
        }
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    pub fn queued_bytes(&self) -> usize {
        let inner = self.inner.lock();
        inner.bytes.iter().sum()
    }

    /// Non-blocking push (for synchronous / relay forwarding callers). Rejects when closed or
    /// when either the bucket's frame count (`4x` cap) or byte budget (`2x` budget for non-blocking
    /// bursts, always permitting at least 1 oversized frame into an empty bucket) is exceeded.
    pub fn push(&self, priority: u8, item: T) -> bool {
        if self.closed.load(Ordering::Acquire) {
            return false;
        }
        let idx = (priority.min(3)) as usize;
        let item_bytes = item.byte_len();
        {
            let mut inner = self.inner.lock();
            if self.closed.load(Ordering::Acquire) {
                return false;
            }
            let hard_cap = PRIORITY_CAPS[idx].saturating_mul(4);
            let hard_bytes = self.byte_budgets[idx].saturating_mul(2);
            if inner.queues[idx].len() >= hard_cap {
                return false;
            }
            if !inner.queues[idx].is_empty()
                && inner.bytes[idx].saturating_add(item_bytes) > hard_bytes
            {
                return false;
            }
            inner.bytes[idx] = inner.bytes[idx].saturating_add(item_bytes);
            inner.queues[idx].push_back((item, item_bytes));
        }
        self.item_notify.notify_one();
        true
    }

    /// Backpressure-aware async push waiting on the bucket's dedicated `space_notify[idx]`.
    pub async fn push_async(&self, priority: u8, item: T) -> bool {
        let idx = (priority.min(3)) as usize;
        let cap = PRIORITY_CAPS[idx];
        let budget = self.byte_budgets[idx];
        let item_bytes = item.byte_len();
        let mut pending = Some(item);
        loop {
            let space = self.space_notify[idx].notified();
            tokio::pin!(space);
            space.as_mut().enable();

            if self.closed.load(Ordering::Acquire) {
                return false;
            }
            {
                let mut inner = self.inner.lock();
                if self.closed.load(Ordering::Acquire) {
                    return false;
                }
                let count_ok = inner.queues[idx].len() < cap;
                let bytes_ok = inner.queues[idx].is_empty()
                    || inner.bytes[idx].saturating_add(item_bytes) <= budget;
                if count_ok && bytes_ok {
                    if let Some(it) = pending.take() {
                        inner.bytes[idx] = inner.bytes[idx].saturating_add(item_bytes);
                        inner.queues[idx].push_back((it, item_bytes));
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
        for n in &self.space_notify {
            n.notify_waiters();
        }
    }

    pub async fn pop(&self) -> Option<T> {
        loop {
            let notified = self.item_notify.notified();
            tokio::pin!(notified);
            // Register waiter BEFORE inspecting queues and `closed` to prevent lost wakeups.
            notified.as_mut().enable();

            let popped = {
                let mut inner = self.inner.lock();
                pick_next_bucket(&mut inner).and_then(|idx| {
                    inner.queues[idx].pop_front().map(|(item, sz)| {
                        inner.bytes[idx] = inner.bytes[idx].saturating_sub(sz);
                        (idx, item)
                    })
                })
            };

            if let Some((idx, item)) = popped {
                // Wake only producers waiting on the exact bucket where space freed up.
                self.space_notify[idx].notify_one();
                return Some(item);
            }
            if self.closed.load(Ordering::Acquire) {
                return None;
            }
            notified.await;
        }
    }
}

/// Weighted priority scheduler (`[16, 8, 4, 1]`): picks the highest non-empty bucket with
/// remaining quota; when all non-empty buckets have exhausted their cycle quota, replenishes
/// all quotas and picks the highest non-empty bucket.
fn pick_next_bucket<T>(inner: &mut QueueInner<T>) -> Option<usize> {
    if let Some(idx) = (0..4).find(|&i| !inner.queues[i].is_empty() && inner.quotas[i] > 0) {
        inner.quotas[idx] -= 1;
        return Some(idx);
    }
    if let Some(idx) = (0..4).find(|&i| !inner.queues[i].is_empty()) {
        inner.quotas = PRIORITY_WEIGHTS;
        inner.quotas[idx] -= 1;
        return Some(idx);
    }
    inner.quotas = PRIORITY_WEIGHTS;
    None
}

impl<T: ByteSized> Default for PriorityQueue<T> {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn priority_queue_prevents_p3_starvation_under_continuous_p0_p1_p2() {
        let q = PriorityQueue::<Vec<u8>>::new();
        for _ in 0..100 {
            assert!(q.push(0, vec![0u8; 8]));
            assert!(q.push(1, vec![1u8; 8]));
            assert!(q.push(2, vec![2u8; 8]));
            assert!(q.push(3, vec![3u8; 8]));
        }
        let mut seen = [0usize; 4];
        for _ in 0..120 {
            let item = q.pop().await.unwrap();
            seen[item[0] as usize] += 1;
        }
        assert!(seen[0] > seen[1] && seen[1] > 0);
        assert!(seen[2] > 0, "P2 must not starve under P0/P1 load");
        assert!(seen[3] > 0, "P3 must not starve under P0/P1/P2 load");
    }

    #[tokio::test]
    async fn full_p3_bucket_never_blocks_p0_producer() {
        let q = Arc::new(PriorityQueue::<Vec<u8>>::with_byte_budgets([
            1024, 1024, 1024, 64,
        ]));
        // Fill P3 byte budget completely.
        assert!(q.push_async(3, vec![3u8; 64]).await);
        // P0 must still push immediately without blocking.
        let p0_ok = tokio::time::timeout(
            std::time::Duration::from_millis(100),
            q.push_async(0, vec![0u8; 32]),
        )
        .await
        .expect("P0 must not deadlock when P3 is full");
        assert!(p0_ok);
    }
}

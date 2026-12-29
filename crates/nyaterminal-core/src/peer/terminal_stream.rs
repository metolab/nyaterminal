use super::{PeerClient, TerminalStreamEvent};
use anyhow::{Result, anyhow};
use nyaterminal_proto::{AppMessage, LaneId, WindowId};
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::sync::mpsc;

const TERMINAL_OP_RESERVE_TIMEOUT: Duration = Duration::from_secs(2);

impl PeerClient {
    pub async fn attach_terminal(
        &self,
        window_id: WindowId,
        cols: u16,
        rows: u16,
        last_seq: Option<u64>,
        resume_epoch: Option<u64>,
        take_control: bool,
    ) -> Result<mpsc::Receiver<TerminalStreamEvent>> {
        let (_id, rx) = self
            .attach_terminal_tracked(window_id, cols, rows, last_seq, resume_epoch, take_control)
            .await?;
        Ok(rx)
    }

    pub(crate) async fn attach_terminal_tracked(
        &self,
        window_id: WindowId,
        cols: u16,
        rows: u16,
        last_seq: Option<u64>,
        resume_epoch: Option<u64>,
        take_control: bool,
    ) -> Result<(u64, mpsc::Receiver<TerminalStreamEvent>)> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        let _op_guard = self.terminal_op_lock.lock().await;
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        let permit =
            match tokio::time::timeout(TERMINAL_OP_RESERVE_TIMEOUT, self.ctrl_tx.reserve()).await {
                Ok(Ok(permit)) => permit,
                Ok(Err(_)) => return Err(anyhow!("connection closed")),
                Err(_) => {
                    return Err(anyhow!(
                        "terminal attach timed out waiting for control channel capacity"
                    ));
                }
            };

        let attach_id = self.next_attach_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel(256);
        // Synchronously mutate `terminal_subs` and commit `permit.send(...)` with zero `.await`
        // points in between so cancellation can never leave a mismatched wire/local state.
        self.terminal_subs
            .lock()
            .insert(window_id.clone(), (attach_id, tx));
        permit.send((
            LaneId::CONTROL,
            AppMessage::TerminalAttach {
                window_id,
                cols,
                rows,
                last_seq,
                resume_epoch,
                take_control,
            },
        ));
        Ok((attach_id, rx))
    }

    /// Re-requests a fresh full snapshot on an already-attached stream (used when pre-sink buffer
    /// overflowed before Swift registered the C-ABI sink). Returns `true` if the resync request
    /// was enqueued for the still-owning `attach_id`.
    pub(crate) async fn request_terminal_resync(
        &self,
        window_id: WindowId,
        attach_id: u64,
        cols: u16,
        rows: u16,
    ) -> bool {
        if self.is_closed() {
            return false;
        }
        let _op_guard = self.terminal_op_lock.lock().await;
        if self.is_closed() {
            return false;
        }
        if self.terminal_subs.lock().get(&window_id).map(|(id, _)| *id) != Some(attach_id) {
            return false;
        }
        let Ok(Ok(permit)) =
            tokio::time::timeout(TERMINAL_OP_RESERVE_TIMEOUT, self.ctrl_tx.reserve()).await
        else {
            return false;
        };
        let still_owner =
            self.terminal_subs.lock().get(&window_id).map(|(id, _)| *id) == Some(attach_id);
        if !still_owner {
            return false;
        }
        permit.send((
            LaneId::CONTROL,
            AppMessage::TerminalAttach {
                window_id,
                cols,
                rows,
                last_seq: None,
                resume_epoch: None,
                take_control: false,
            },
        ));
        true
    }

    pub async fn detach_terminal(&self, window_id: &WindowId) {
        let _op_guard = self.terminal_op_lock.lock().await;
        let permit =
            tokio::time::timeout(TERMINAL_OP_RESERVE_TIMEOUT, self.ctrl_tx.reserve()).await;
        self.terminal_subs.lock().remove(window_id);
        let msg = (
            LaneId::CONTROL,
            AppMessage::TerminalDetach {
                window_id: window_id.clone(),
            },
        );
        match permit {
            Ok(Ok(p)) => p.send(msg),
            _ => {
                let _ = self.ctrl_tx.try_send(msg);
            }
        }
    }

    /// Detaches only if `attach_id` still owns `window_id`, preventing a torn-down stream from
    /// killing a newer reattached stream for the same window.
    pub(crate) async fn detach_terminal_tracked(&self, window_id: &WindowId, attach_id: u64) {
        let _op_guard = self.terminal_op_lock.lock().await;
        if self.terminal_subs.lock().get(window_id).map(|(id, _)| *id) != Some(attach_id) {
            return;
        }
        let permit =
            tokio::time::timeout(TERMINAL_OP_RESERVE_TIMEOUT, self.ctrl_tx.reserve()).await;
        let should_send = {
            let mut subs = self.terminal_subs.lock();
            if subs.get(window_id).map(|(id, _)| *id) == Some(attach_id) {
                subs.remove(window_id);
                true
            } else {
                false
            }
        };
        if should_send {
            let msg = (
                LaneId::CONTROL,
                AppMessage::TerminalDetach {
                    window_id: window_id.clone(),
                },
            );
            match permit {
                Ok(Ok(p)) => p.send(msg),
                _ => {
                    let _ = self.ctrl_tx.try_send(msg);
                }
            }
        }
    }

    pub fn try_send_input(&self, window_id: WindowId, data: Vec<u8>) -> bool {
        if self.is_closed() {
            return false;
        }
        self.ctrl_tx
            .try_send((
                LaneId::CONTROL,
                AppMessage::TerminalInput { window_id, data },
            ))
            .is_ok()
    }

    pub async fn send_input(&self, window_id: WindowId, data: Vec<u8>) -> Result<()> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        self.ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalInput { window_id, data },
            ))
            .await
            .map_err(|_| anyhow!("connection closed"))
    }

    pub fn try_send_resize(
        &self,
        window_id: WindowId,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> bool {
        if self.is_closed() {
            return false;
        }
        self.ctrl_tx
            .try_send((
                LaneId::CONTROL,
                AppMessage::TerminalResize {
                    window_id,
                    cols,
                    rows,
                    take_control,
                },
            ))
            .is_ok()
    }

    pub async fn send_resize(
        &self,
        window_id: WindowId,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> Result<()> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        self.ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalResize {
                    window_id,
                    cols,
                    rows,
                    take_control,
                },
            ))
            .await
            .map_err(|_| anyhow!("connection closed"))
    }

    pub fn try_send_credit(&self, window_id: WindowId, credits: u32) -> bool {
        if self.is_closed() {
            return false;
        }
        self.ctrl_tx
            .try_send((
                LaneId::CONTROL,
                AppMessage::TerminalCredit { window_id, credits },
            ))
            .is_ok()
    }

    pub async fn send_credit(&self, window_id: WindowId, credits: u32) -> Result<()> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        self.ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalCredit { window_id, credits },
            ))
            .await
            .map_err(|_| anyhow!("connection closed"))
    }
}

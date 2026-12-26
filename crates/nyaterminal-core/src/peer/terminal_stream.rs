use super::{PeerClient, TerminalStreamEvent};
use anyhow::{Result, anyhow};
use nyaterminal_proto::{AppMessage, LaneId, WindowId};
use std::sync::atomic::Ordering;
use tokio::sync::mpsc;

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
        let attach_id = self.next_attach_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel(256);
        self.terminal_subs
            .lock()
            .insert(window_id.clone(), (attach_id, tx));

        if self
            .ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalAttach {
                    window_id: window_id.clone(),
                    cols,
                    rows,
                    last_seq,
                    resume_epoch,
                    take_control,
                },
            ))
            .await
            .is_err()
        {
            let mut subs = self.terminal_subs.lock();
            if subs.get(&window_id).map(|(id, _)| *id) == Some(attach_id) {
                subs.remove(&window_id);
            }
            return Err(anyhow!("connection closed"));
        }
        Ok((attach_id, rx))
    }

    /// Re-requests a fresh full snapshot on an already-attached stream (used when pre-sink buffer
    /// overflowed before Swift registered the C-ABI sink).
    pub(crate) async fn request_terminal_resync(&self, window_id: WindowId, cols: u16, rows: u16) {
        if self.is_closed() {
            return;
        }
        let _ = self
            .ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalAttach {
                    window_id,
                    cols,
                    rows,
                    last_seq: None,
                    resume_epoch: None,
                    take_control: false,
                },
            ))
            .await;
    }

    pub async fn detach_terminal(&self, window_id: &WindowId) {
        self.terminal_subs.lock().remove(window_id);
        let _ = self
            .ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalDetach {
                    window_id: window_id.clone(),
                },
            ))
            .await;
    }

    /// Detaches only if `attach_id` still owns `window_id`, preventing a torn-down stream from
    /// killing a newer reattached stream for the same window.
    pub(crate) async fn detach_terminal_tracked(&self, window_id: &WindowId, attach_id: u64) {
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
            let _ = self
                .ctrl_tx
                .send((
                    LaneId::CONTROL,
                    AppMessage::TerminalDetach {
                        window_id: window_id.clone(),
                    },
                ))
                .await;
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

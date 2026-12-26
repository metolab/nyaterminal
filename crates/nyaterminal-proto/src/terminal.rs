use crate::{AgentInfo, NodeId, TerminalProgress};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fmt;

pub const MIN_TERMINAL_COLS: u16 = 10;
pub const MIN_TERMINAL_ROWS: u16 = 4;
pub const MAX_TERMINAL_COLS: u16 = 1000;
pub const MAX_TERMINAL_ROWS: u16 = 500;

/// Clamps terminal dimensions to safe bounds preventing pathological multi-GB VT grid allocations.
#[inline]
pub fn clamp_terminal_size(cols: u16, rows: u16) -> (u16, u16) {
    (
        cols.clamp(MIN_TERMINAL_COLS, MAX_TERMINAL_COLS),
        rows.clamp(MIN_TERMINAL_ROWS, MAX_TERMINAL_ROWS),
    )
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct WindowId(pub String);

impl WindowId {
    pub fn new() -> Self {
        Self(ulid::Ulid::new().to_string())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl Default for WindowId {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Display for WindowId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalSize {
    pub cols: u16,
    pub rows: u16,
}

impl Default for TerminalSize {
    fn default() -> Self {
        Self { cols: 80, rows: 24 }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowInfo {
    pub window_id: WindowId,
    pub node_id: NodeId,
    pub title: String,
    pub cwd: Option<String>,
    pub foreground_process: Option<String>,
    pub size: TerminalSize,
    pub active_controller: Option<NodeId>,
    pub agent: AgentInfo,
    #[serde(default)]
    pub progress: Option<TerminalProgress>,
    #[serde(default)]
    pub last_command_exit_code: Option<i32>,
    pub exited: bool,
    pub exit_code: Option<i32>,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: BTreeMap<String, String>,
}

use crate::osc::{OscNotification, ProgramStatusReport, ProgramStatusState, ShellMarker};
use chrono::Utc;
use nyaterminal_proto::{AgentInfo, AgentStatus, BlockedKind};
use std::collections::BTreeMap;

const MAX_PROGRAM_STATUS_RECORDS: usize = 32;

const KNOWN_AGENTS: &[(&str, &str)] = &[
    ("claude", "Claude Code"),
    ("codex", "Codex"),
    ("aider", "Aider"),
    ("opencode", "OpenCode"),
    ("gemini", "Gemini CLI"),
    ("goose", "Goose"),
    ("pi", "Pi"),
];

#[derive(Debug, Clone)]
struct ProgramStatusEntry {
    state: ProgramStatusState,
    kind: Option<BlockedKind>,
    progress: Option<u8>,
    app: Option<String>,
    title: Option<String>,
    msg: Option<String>,
    seq: u64,
}

/// 3-Layer Agent State Detector:
/// - L1: Native OSC 7501 Program Status Protocol, explicit IPC hook (`nyaterminald report`),
///       and desktop notifications (OSC 9 / 99 / 777)
/// - L2: OS foreground process inspection + OSC 133 shell integration markers
/// - L3: Output quietness + prompt heuristics while a legacy AI agent is running
pub struct AgentDetector {
    state: AgentInfo,
    explicit_hook_until: i64,
    last_output_unix: i64,
    saw_output_since_working: bool,
    current_agent: Option<String>,
    records: BTreeMap<String, ProgramStatusEntry>,
    next_record_seq: u64,
}

impl AgentDetector {
    pub fn new() -> Self {
        Self {
            state: AgentInfo::default(),
            explicit_hook_until: 0,
            last_output_unix: Utc::now().timestamp(),
            saw_output_since_working: false,
            current_agent: None,
            records: BTreeMap::new(),
            next_record_seq: 1,
        }
    }

    pub fn info(&self) -> &AgentInfo {
        &self.state
    }

    /// L1 (Highest Priority): Native OSC 7501 Program Status Protocol report.
    pub fn on_program_status(&mut self, report: ProgramStatusReport) -> bool {
        let now = Utc::now().timestamp();
        let prev_status = self.state.status;
        let prev_summary = self.state.summary.clone();
        let prev_kind = self.state.blocked_kind;

        if report.state == ProgramStatusState::Clear {
            if report.id.is_empty() {
                self.records.clear();
            } else {
                let prefix = format!("{}/", report.id);
                self.records
                    .retain(|k, _| k != &report.id && !k.starts_with(&prefix));
            }
            return self.reconcile_program_status(now, false);
        }

        if !self.records.contains_key(&report.id) && self.records.len() >= MAX_PROGRAM_STATUS_RECORDS
        {
            if let Some(oldest_key) = self
                .records
                .iter()
                .min_by_key(|(_, e)| e.seq)
                .map(|(k, _)| k.clone())
            {
                self.records.remove(&oldest_key);
            }
        }

        let seq = self.next_record_seq;
        self.next_record_seq = self.next_record_seq.wrapping_add(1);
        let app = report.app.as_deref().map(format_app_name);
        if let Some(ref name) = app {
            self.current_agent = Some(name.clone());
        }

        self.records.insert(
            report.id,
            ProgramStatusEntry {
                state: report.state,
                kind: report.kind,
                progress: report.progress,
                app,
                title: report.title,
                msg: report.msg,
                seq,
            },
        );

        let newly_noteworthy = matches!(
            report.state,
            ProgramStatusState::Blocked | ProgramStatusState::Done | ProgramStatusState::Error
        );
        let changed = self.reconcile_program_status(now, newly_noteworthy);
        changed
            || self.state.status != prev_status
            || self.state.summary != prev_summary
            || self.state.blocked_kind != prev_kind
    }

    fn reconcile_program_status(&mut self, now: i64, mark_unread_if_alertable: bool) -> bool {
        let Some((_, top)) = self
            .records
            .iter()
            .max_by_key(|(_, entry)| (program_state_priority(entry.state), entry.seq))
        else {
            let changed = self.state.status != AgentStatus::Idle
                || self.state.summary.is_some()
                || self.state.unread
                || self.state.blocked_kind.is_some()
                || self.state.progress.is_some();
            self.state.status = AgentStatus::Idle;
            self.state.summary = None;
            self.state.unread = false;
            self.state.blocked_kind = None;
            self.state.progress = None;
            if changed {
                self.state.updated_at = now;
            }
            return changed;
        };

        let status = match top.state {
            ProgramStatusState::Idle | ProgramStatusState::Clear => AgentStatus::Idle,
            ProgramStatusState::Working => AgentStatus::Working,
            ProgramStatusState::Blocked => AgentStatus::Waiting,
            ProgramStatusState::Done => AgentStatus::Done,
            ProgramStatusState::Error => AgentStatus::Error,
        };
        let blocked_kind = if status == AgentStatus::Waiting {
            top.kind
        } else {
            None
        };
        let progress = if matches!(status, AgentStatus::Working | AgentStatus::Waiting) {
            top.progress
        } else {
            None
        };
        let summary = format_status_summary(top.title.as_deref(), top.msg.as_deref());
        let agent_name = top
            .app
            .clone()
            .or_else(|| self.current_agent.clone())
            .or_else(|| self.state.agent_name.clone());

        let alertable = matches!(
            status,
            AgentStatus::Waiting | AgentStatus::Done | AgentStatus::Error
        );
        let unread = if !alertable {
            false
        } else if mark_unread_if_alertable
            || self.state.status != status
            || self.state.summary != summary
            || self.state.blocked_kind != blocked_kind
        {
            true
        } else {
            self.state.unread
        };

        let changed = self.state.status != status
            || self.state.agent_name != agent_name
            || self.state.summary != summary
            || self.state.unread != unread
            || self.state.blocked_kind != blocked_kind
            || self.state.progress != progress;

        self.state.status = status;
        self.state.agent_name = agent_name;
        self.state.summary = summary;
        self.state.unread = unread;
        self.state.blocked_kind = blocked_kind;
        self.state.progress = progress;
        if changed {
            self.state.updated_at = now;
        }
        changed
    }

    fn drop_transient_program_statuses(&mut self, now: i64) -> bool {
        if self.records.is_empty() {
            return false;
        }
        let before = self.records.len();
        self.records.retain(|_, entry| {
            !matches!(
                entry.state,
                ProgramStatusState::Working | ProgramStatusState::Blocked
            )
        });
        if self.records.len() != before {
            self.reconcile_program_status(now, false)
        } else {
            false
        }
    }

    /// L1: Explicit status reported via `nyaterminald report`.
    pub fn on_explicit_report(
        &mut self,
        status: AgentStatus,
        agent_name: Option<String>,
        summary: Option<String>,
    ) -> bool {
        let now = Utc::now().timestamp();
        self.explicit_hook_until = now + 30;
        let unread = matches!(
            status,
            AgentStatus::Waiting | AgentStatus::Done | AgentStatus::Error
        );
        if let Some(name) = agent_name {
            self.current_agent = Some(name.clone());
            self.state.agent_name = Some(name);
        }
        let changed = self.state.status != status
            || self.state.summary != summary
            || self.state.unread != unread
            || self.state.blocked_kind.is_some()
            || self.state.progress.is_some();
        self.state.status = status;
        self.state.summary = summary;
        self.state.updated_at = now;
        self.state.unread = unread;
        self.state.blocked_kind = None;
        self.state.progress = None;
        changed
    }

    /// L1: Terminal OSC 9 / 99 / 777 notification emitted inside PTY.
    pub fn on_osc_notification(&mut self, notif: OscNotification) -> bool {
        // When OSC 7501 records are actively managing this window, avoid clobbering richer state.
        if !self.records.is_empty() {
            return false;
        }
        let Some(summary) = notif.formatted_summary() else {
            return false;
        };
        let lower = summary.to_lowercase();
        let status = if lower.contains("wait")
            || lower.contains("permission")
            || lower.contains("approve")
            || lower.contains("input")
            || lower.contains("question")
            || lower.contains("auth")
        {
            AgentStatus::Waiting
        } else if notif.urgency >= 2
            && (lower.contains("error") || lower.contains("failed") || lower.contains("fatal"))
        {
            AgentStatus::Error
        } else {
            AgentStatus::Done
        };
        self.on_explicit_report(status, self.current_agent.clone(), Some(summary))
    }

    /// L2: OSC 133 shell integration marker (`A`/`B` prompt, `C` command start, `D` command end).
    pub fn on_osc_133(&mut self, marker: ShellMarker) -> bool {
        let now = Utc::now().timestamp();
        if !self.records.is_empty() {
            // OSC 7501 spec: transient states (`working`, `blocked`) auto-clear on prompt return / command end.
            if matches!(
                marker,
                ShellMarker::PromptStart | ShellMarker::CommandEnd { .. }
            ) {
                return self.drop_transient_program_statuses(now);
            }
            return false;
        }

        if now < self.explicit_hook_until {
            return false;
        }
        match marker {
            ShellMarker::CommandStart => {
                self.saw_output_since_working = false;
                if self.current_agent.is_some() && self.state.status != AgentStatus::Working {
                    self.state.status = AgentStatus::Working;
                    self.state.unread = false;
                    self.state.blocked_kind = None;
                    self.state.updated_at = now;
                    return true;
                }
            }
            ShellMarker::CommandEnd { .. } | ShellMarker::PromptStart => {
                if matches!(self.state.status, AgentStatus::Working | AgentStatus::Waiting) {
                    self.state.status = AgentStatus::Done;
                    self.state.unread = true;
                    self.state.blocked_kind = None;
                    self.state.progress = None;
                    self.state.updated_at = now;
                    return true;
                }
            }
            ShellMarker::PromptEnd => {}
        }
        false
    }

    /// Called when PTY produces fresh bytes.
    pub fn on_pty_output(&mut self) -> bool {
        let now = Utc::now().timestamp();
        self.last_output_unix = now;
        self.saw_output_since_working = true;
        if !self.records.is_empty() || now < self.explicit_hook_until {
            return false;
        }
        if self.current_agent.is_some() && self.state.status != AgentStatus::Working {
            self.state.status = AgentStatus::Working;
            self.state.unread = false;
            self.state.summary = None;
            self.state.blocked_kind = None;
            self.state.progress = None;
            self.state.updated_at = now;
            return true;
        }
        false
    }

    /// Called when user types into the window (clears waiting/unread and resumes work).
    pub fn on_user_input(&mut self) -> bool {
        let now = Utc::now().timestamp();
        self.explicit_hook_until = 0;
        let mut changed = false;
        if self.state.unread {
            self.state.unread = false;
            self.state.updated_at = now;
            changed = true;
        }
        if self.records.is_empty() && self.state.status == AgentStatus::Waiting {
            self.state.status = if self.current_agent.is_some() {
                AgentStatus::Working
            } else {
                AgentStatus::Idle
            };
            self.state.summary = None;
            self.state.blocked_kind = None;
            self.state.updated_at = now;
            changed = true;
        }
        changed
    }

    /// Cross-client acknowledgement when a user views the window.
    pub fn acknowledge(&mut self) -> bool {
        if self.state.unread {
            let now = Utc::now().timestamp();
            self.state.unread = false;
            if self.state.status == AgentStatus::Done {
                self.state.status = AgentStatus::Idle;
                self.state.summary = None;
                self.records.retain(|_, e| e.state != ProgramStatusState::Done);
            }
            self.state.updated_at = now;
            true
        } else {
            false
        }
    }

    /// Periodic tick combining L2 OS foreground process + L3 quietness/prompt heuristic.
    pub fn on_poll_tick(&mut self, fg_process: Option<&str>, bottom_lines: &str) -> bool {
        let now = Utc::now().timestamp();
        let detected = fg_process.and_then(match_known_agent);

        let mut changed = false;
        if detected != self.current_agent {
            let prev = self.current_agent.take();
            self.current_agent = detected.clone();
            if let Some(name) = detected {
                self.state.agent_name = Some(name);
                if self.records.is_empty() && now >= self.explicit_hook_until {
                    self.state.status = AgentStatus::Working;
                    self.state.unread = false;
                    self.state.updated_at = now;
                    self.saw_output_since_working = false;
                    changed = true;
                }
            } else if prev.is_some() {
                if !self.records.is_empty() {
                    changed |= self.drop_transient_program_statuses(now);
                } else if now >= self.explicit_hook_until
                    && matches!(self.state.status, AgentStatus::Working | AgentStatus::Waiting)
                {
                    // Legacy agent exited back to shell
                    self.state.status = AgentStatus::Done;
                    self.state.unread = true;
                    self.state.updated_at = now;
                    changed = true;
                }
            }
        }

        // L3 quietness heuristic while a legacy (non-OSC 7501) agent is running
        if self.records.is_empty()
            && now >= self.explicit_hook_until
            && self.current_agent.is_some()
            && self.state.status == AgentStatus::Working
            && self.saw_output_since_working
            && (now - self.last_output_unix) >= 4
        {
            let lower = bottom_lines.to_lowercase();
            let looks_waiting = lower.contains("do you want to")
                || lower.contains("approve")
                || lower.contains("yes/no")
                || lower.contains("[y/n]")
                || lower.contains("(y/n)")
                || lower.contains("press enter")
                || lower.contains("permission");
            if looks_waiting {
                self.state.status = AgentStatus::Waiting;
                self.state.unread = true;
                self.state.summary = Some("Waiting for input".into());
                self.state.updated_at = now;
                changed = true;
            }
        }

        changed
    }

    /// Restores exact agent metadata across a zero-downtime hot upgrade without resetting `unread`.
    pub fn restore_state(&mut self, info: AgentInfo) {
        self.current_agent = info.agent_name.clone();
        self.state = info;
    }
}

impl Default for AgentDetector {
    fn default() -> Self {
        Self::new()
    }
}

fn program_state_priority(state: ProgramStatusState) -> u8 {
    match state {
        ProgramStatusState::Blocked => 4,
        ProgramStatusState::Error => 3,
        ProgramStatusState::Working => 2,
        ProgramStatusState::Done => 1,
        ProgramStatusState::Idle | ProgramStatusState::Clear => 0,
    }
}

fn format_app_name(raw: &str) -> String {
    let lower = raw.to_lowercase();
    for (needle, display) in KNOWN_AGENTS {
        if lower == *needle || lower.starts_with(&format!("{needle}-")) {
            return (*display).to_string();
        }
    }
    raw.to_string()
}

fn format_status_summary(title: Option<&str>, msg: Option<&str>) -> Option<String> {
    let t = title.map(str::trim).filter(|s| !s.is_empty());
    let m = msg.map(str::trim).filter(|s| !s.is_empty());
    match (t, m) {
        (Some(t), Some(m)) if t != m => Some(format!("{t}: {m}")),
        (Some(t), _) => Some(t.to_string()),
        (None, Some(m)) => Some(m.to_string()),
        (None, None) => None,
    }
}

/// Matches known coding agents by executable basename (or interpreter script target),
/// avoiding false positives from filenames like `vim claude.md`.
pub fn match_known_agent(proc_cmdline: &str) -> Option<String> {
    let tokens: Vec<&str> = proc_cmdline.split_whitespace().collect();
    let first = tokens.first()?;
    let bin = std::path::Path::new(first)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(first)
        .to_lowercase();

    let is_interpreter = matches!(
        bin.as_str(),
        "node" | "nodejs" | "bun" | "deno" | "python" | "python3" | "uv" | "npx" | "tsx" | "env"
    );

    let mut candidates = vec![bin];
    if is_interpreter {
        for tok in tokens.iter().skip(1).take(3) {
            if tok.starts_with('-') {
                continue;
            }
            let base = std::path::Path::new(tok)
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or(tok)
                .to_lowercase();
            candidates.push(base);
        }
    }

    for cand in &candidates {
        for (needle, display) in KNOWN_AGENTS {
            if cand == needle
                || cand.starts_with(&format!("{needle}-"))
                || cand.ends_with(&format!("-{needle}"))
            {
                return Some((*display).to_string());
            }
        }
    }
    None
}

/// Inspects the foreground process command line of a child shell PID.
pub fn inspect_foreground_process(root_pid: u32) -> (Option<String>, Option<String>) {
    #[cfg(target_os = "linux")]
    {
        inspect_linux_fg(root_pid)
    }
    #[cfg(target_os = "macos")]
    {
        inspect_macos_fg(root_pid)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = root_pid;
        (None, None)
    }
}

#[cfg(target_os = "linux")]
fn inspect_linux_fg(root_pid: u32) -> (Option<String>, Option<String>) {
    // Read tpgid from /proc/<root_pid>/stat
    let stat = match std::fs::read_to_string(format!("/proc/{root_pid}/stat")) {
        Ok(s) => s,
        Err(_) => return (None, None),
    };
    let Some(rparen) = stat.rfind(')') else {
        return (None, None);
    };
    let fields: Vec<&str> = stat[rparen + 2..].split_whitespace().collect();
    // field index 5 after ')' is tpgid (field 8 in proc(5): state(0), ppid(1), pgrp(2), session(3), tty_nr(4), tpgid(5))
    let tpgid: i32 = fields
        .get(5)
        .and_then(|s| s.parse().ok())
        .unwrap_or(root_pid as i32);
    let target_pid = if tpgid > 0 { tpgid as u32 } else { root_pid };

    let comm = std::fs::read_to_string(format!("/proc/{target_pid}/comm"))
        .ok()
        .map(|s| s.trim().to_string());
    let cmdline = std::fs::read(format!("/proc/{target_pid}/cmdline"))
        .ok()
        .map(|b| {
            String::from_utf8_lossy(&b)
                .replace('\0', " ")
                .trim()
                .to_string()
        })
        .filter(|s| !s.is_empty());
    let cwd = std::fs::read_link(format!("/proc/{target_pid}/cwd"))
        .ok()
        .map(|p| p.to_string_lossy().to_string());
    (cmdline.or(comm), cwd)
}

#[cfg(target_os = "macos")]
fn inspect_macos_fg(root_pid: u32) -> (Option<String>, Option<String>) {
    // Find direct/descendant child of shell using fast non-blocking `pgrep`/`ps` fallback
    let out = std::process::Command::new("ps")
        .args(["-axo", "pid=,ppid=,command="])
        .output();
    let Ok(out) = out else {
        return (None, None);
    };
    let text = String::from_utf8_lossy(&out.stdout);
    let mut children: std::collections::HashMap<u32, Vec<(u32, String)>> =
        std::collections::HashMap::new();
    let mut root_cmd = None;
    for line in text.lines() {
        // macOS `ps -axo pid=,ppid=,command=` right-aligns pid/ppid with multiple spaces!
        // Parse the first two whitespace-delimited integers robustly, then keep the full command tail.
        let trimmed = line.trim_start();
        let Some(sp1) = trimmed.find(char::is_whitespace) else {
            continue;
        };
        let Ok(pid) = trimmed[..sp1].parse::<u32>() else {
            continue;
        };
        let after_pid = trimmed[sp1..].trim_start();
        let Some(sp2) = after_pid.find(char::is_whitespace) else {
            continue;
        };
        let Ok(ppid) = after_pid[..sp2].parse::<u32>() else {
            continue;
        };
        let cmd = after_pid[sp2..].trim().to_string();
        if cmd.is_empty() {
            continue;
        }
        if pid == root_pid {
            root_cmd = Some(cmd.clone());
        }
        children.entry(ppid).or_default().push((pid, cmd));
    }
    // Walk down deepest child of root_pid
    let mut cur = root_pid;
    let mut best = root_cmd;
    for _ in 0..8 {
        if let Some(kids) = children.get(&cur) {
            if let Some((kpid, kcmd)) = kids.last() {
                cur = *kpid;
                best = Some(kcmd.clone());
                continue;
            }
        }
        break;
    }
    (best, None)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn osc7501_hierarchy_priority_and_clear_semantics() {
        let mut det = AgentDetector::new();

        // Root starts working at 30%
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Working,
            kind: None,
            progress: Some(30),
            app: Some("claude".into()),
            title: None,
            msg: Some("Indexing repo".into()),
        }));
        assert_eq!(det.info().status, AgentStatus::Working);
        assert_eq!(det.info().agent_name.as_deref(), Some("Claude Code"));
        assert_eq!(det.info().progress, Some(30));
        assert!(!det.info().unread);

        // Nested subtask becomes blocked on permission -> wins over working!
        assert!(det.on_program_status(ProgramStatusReport {
            id: "tools/bash".into(),
            state: ProgramStatusState::Blocked,
            kind: Some(BlockedKind::Permission),
            progress: None,
            app: Some("claude".into()),
            title: None,
            msg: Some("Run cargo test?".into()),
        }));
        assert_eq!(det.info().status, AgentStatus::Waiting);
        assert_eq!(det.info().blocked_kind, Some(BlockedKind::Permission));
        assert_eq!(det.info().summary.as_deref(), Some("Run cargo test?"));
        assert!(det.info().unread);

        // Clearing prefix `tools` removes `tools/bash` -> falls back to root Working(30%)!
        assert!(det.on_program_status(ProgramStatusReport {
            id: "tools".into(),
            state: ProgramStatusState::Clear,
            kind: None,
            progress: None,
            app: None,
            title: None,
            msg: None,
        }));
        assert_eq!(det.info().status, AgentStatus::Working);
        assert_eq!(det.info().blocked_kind, None);
        assert_eq!(det.info().progress, Some(30));

        // Prompt return (`OSC 133;A`) automatically clears transient `working` state
        assert!(det.on_osc_133(ShellMarker::PromptStart));
        assert_eq!(det.info().status, AgentStatus::Idle);
    }

    #[test]
    fn osc7501_error_persists_across_prompt_return() {
        let mut det = AgentDetector::new();
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Error,
            kind: None,
            progress: None,
            app: Some("codex".into()),
            title: Some("Build failed".into()),
            msg: Some("2 compile errors".into()),
        }));
        assert_eq!(det.info().status, AgentStatus::Error);
        assert_eq!(det.info().summary.as_deref(), Some("Build failed: 2 compile errors"));
        assert!(det.info().unread);

        // Prompt return does NOT clear persistent `error` completion state
        assert!(!det.on_osc_133(ShellMarker::PromptStart));
        assert_eq!(det.info().status, AgentStatus::Error);

        // Explicit clear resets everything
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Clear,
            kind: None,
            progress: None,
            app: None,
            title: None,
            msg: None,
        }));
        assert_eq!(det.info().status, AgentStatus::Idle);
    }
}

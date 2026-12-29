use crate::osc::{
    OscEvent, OscNotification, ProgramStatusReport, ProgramStatusState, ShellMarker, StreamScanner,
};
use crate::upgrade::{HandoffAgentState, HandoffProgramStatusRecord};
use chrono::Utc;
use nyaterminal_proto::{AgentInfo, AgentStatus, BlockedKind};
use std::collections::BTreeMap;
use std::os::fd::RawFd;
use std::time::{Duration, Instant};

const MAX_PROGRAM_STATUS_RECORDS: usize = 32;
const EXPLICIT_HOOK_TTL: Duration = Duration::from_secs(30);
const L3_QUIET_THRESHOLD: Duration = Duration::from_secs(4);

const KNOWN_AGENTS: &[(&str, &str)] = &[
    ("claude", "Claude Code"),
    ("codex", "Codex"),
    ("cursor-agent", "Cursor"),
    ("aider", "Aider"),
    ("opencode", "OpenCode"),
    ("gemini", "Gemini CLI"),
    ("goose", "Goose"),
    ("pi", "Pi"),
    ("agy", "Antigravity"),
    ("antigravity", "Antigravity"),
];

const INTERACTIVE_SHELLS: &[&str] = &[
    "sh", "bash", "zsh", "fish", "dash", "ash", "ksh", "mksh", "tcsh", "csh", "nu", "elvish",
    "pwsh", "xonsh",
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
///   and desktop notifications (OSC 9 / 99 / 777)
/// - L2: OS foreground process inspection (tcgetpgrp + libproc/sysctl on macOS, /proc on Linux)
///   + OSC 133 shell integration markers
/// - L3: Monotonic quietness + prompt heuristics with automatic bounce-back on fresh PTY output
pub struct AgentDetector {
    state: AgentInfo,
    title: Option<String>,
    explicit_hook_until: Option<Instant>,
    last_output_at: Instant,
    saw_output_since_working: bool,
    l3_inferred_waiting: bool,
    l2_known_agent: Option<String>,
    awaiting_user_input_for_l2_resume: bool,
    saw_non_shell_with_records: bool,
    /// True after an OSC 7501 program exited back to an interactive shell leaving only persistent
    /// `Done`/`Error` records; cleared on acknowledge, next `OSC 133;C`, or next non-shell process.
    exited_records_pending_cleanup: bool,
    osc7501_last_record_at: Option<Instant>,
    osc7501_shell_ticks: u8,
    records: BTreeMap<String, ProgramStatusEntry>,
    next_record_seq: u64,
}

impl AgentDetector {
    pub fn new() -> Self {
        Self {
            state: AgentInfo::default(),
            title: None,
            explicit_hook_until: None,
            last_output_at: Instant::now(),
            saw_output_since_working: false,
            l3_inferred_waiting: false,
            l2_known_agent: None,
            awaiting_user_input_for_l2_resume: false,
            saw_non_shell_with_records: false,
            exited_records_pending_cleanup: false,
            osc7501_last_record_at: None,
            osc7501_shell_ticks: 0,
            records: BTreeMap::new(),
            next_record_seq: 1,
        }
    }

    pub fn info(&self) -> &AgentInfo {
        &self.state
    }

    pub fn title(&self) -> Option<&str> {
        self.title.as_deref()
    }

    pub fn has_active_l2_agent(&self) -> bool {
        self.l2_known_agent.is_some()
    }

    fn explicit_hook_active(&self) -> bool {
        self.explicit_hook_until
            .is_some_and(|until| Instant::now() < until)
    }

    /// L1 (Highest Priority): Native OSC 7501 Program Status Protocol report.
    pub fn on_program_status(&mut self, report: ProgramStatusReport) -> bool {
        let now = Utc::now().timestamp();
        self.exited_records_pending_cleanup = false;
        self.l3_inferred_waiting = false;
        let prev_status = self.state.status;
        let prev_summary = self.state.summary.clone();
        let prev_title = self.title.clone();
        let prev_kind = self.state.blocked_kind;
        let prev_agent_name = self.state.agent_name.clone();
        let prev_progress = self.state.progress;

        if report.state == ProgramStatusState::Clear {
            if report.id.is_empty() {
                self.records.clear();
            } else {
                let prefix = format!("{}/", report.id);
                self.records
                    .retain(|k, _| k != &report.id && !k.starts_with(&prefix));
            }
            if self.records.is_empty() {
                self.saw_non_shell_with_records = false;
                self.osc7501_last_record_at = None;
                self.osc7501_shell_ticks = 0;
            } else {
                self.osc7501_last_record_at = Some(Instant::now());
                self.osc7501_shell_ticks = 0;
            }
            return self.reconcile_program_status(now, false)
                || self.title != prev_title
                || self.state.agent_name != prev_agent_name;
        }

        self.osc7501_last_record_at = Some(Instant::now());
        self.osc7501_shell_ticks = 0;

        if !self.records.contains_key(&report.id)
            && self.records.len() >= MAX_PROGRAM_STATUS_RECORDS
        {
            // Never evict the root record (`""`); evict the oldest subtask record instead!
            if let Some(oldest_key) = self
                .records
                .iter()
                .filter(|(k, _)| !k.is_empty())
                .min_by_key(|(_, e)| e.seq)
                .map(|(k, _)| k.clone())
            {
                self.records.remove(&oldest_key);
            }
        }

        let seq = self.next_record_seq;
        self.next_record_seq = self.next_record_seq.wrapping_add(1);
        let app = report.app.as_deref().map(format_app_name);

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
            || self.title != prev_title
            || self.state.blocked_kind != prev_kind
            || self.state.agent_name != prev_agent_name
            || self.state.progress != prev_progress
    }

    fn reconcile_program_status(&mut self, now: i64, mark_unread_if_alertable: bool) -> bool {
        let Some((_, top)) = self
            .records
            .iter()
            .max_by_key(|(_, entry)| (program_state_priority(entry.state), entry.seq))
        else {
            let next_agent_name = self.l2_known_agent.clone();
            let changed = self.state.status != AgentStatus::Idle
                || self.state.summary.is_some()
                || self.title.is_some()
                || self.state.agent_name != next_agent_name
                || self.state.unread
                || self.state.blocked_kind.is_some()
                || self.state.progress.is_some();
            self.state.status = AgentStatus::Idle;
            self.state.summary = None;
            self.title = None;
            self.state.agent_name = next_agent_name;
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
        let title = top
            .title
            .clone()
            .or_else(|| self.records.get("").and_then(|root| root.title.clone()));
        let summary = format_status_summary(title.as_deref(), top.msg.as_deref());
        let agent_name = top
            .app
            .clone()
            .or_else(|| self.records.get("").and_then(|root| root.app.clone()))
            .or_else(|| self.l2_known_agent.clone())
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
            || self.title != title
            || self.state.unread != unread
            || self.state.blocked_kind != blocked_kind
            || self.state.progress != progress;

        self.state.status = status;
        self.state.agent_name = agent_name;
        self.state.summary = summary;
        self.title = title;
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
        if self.records.is_empty() {
            self.saw_non_shell_with_records = false;
            self.exited_records_pending_cleanup = false;
            self.osc7501_last_record_at = None;
            self.osc7501_shell_ticks = 0;
        }
        if self.records.len() != before {
            self.reconcile_program_status(now, false)
        } else {
            false
        }
    }

    fn drop_exited_program_statuses(&mut self, now: i64) -> bool {
        if self.records.is_empty() {
            return false;
        }
        let before = self.records.len();
        self.records.retain(|_, entry| {
            matches!(
                entry.state,
                ProgramStatusState::Done | ProgramStatusState::Error
            )
        });
        self.saw_non_shell_with_records = false;
        self.exited_records_pending_cleanup = !self.records.is_empty();
        if self.records.is_empty() {
            self.osc7501_last_record_at = None;
            self.osc7501_shell_ticks = 0;
        }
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
        self.explicit_hook_until = Some(Instant::now() + EXPLICIT_HOOK_TTL);
        self.l3_inferred_waiting = false;
        if status == AgentStatus::Working {
            self.awaiting_user_input_for_l2_resume = false;
        }
        let unread = matches!(
            status,
            AgentStatus::Waiting | AgentStatus::Done | AgentStatus::Error
        );
        if let Some(name) = agent_name {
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
        if !self.records.is_empty() && !self.exited_records_pending_cleanup {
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
        let agent = self
            .l2_known_agent
            .clone()
            .or_else(|| self.state.agent_name.clone());
        self.on_explicit_report(status, agent, Some(summary))
    }

    /// L2: OSC 133 shell integration marker (`A`/`B` prompt, `C` command start, `D` command end).
    pub fn on_osc_133(&mut self, marker: ShellMarker) -> bool {
        let now = Utc::now().timestamp();
        if !self.records.is_empty() {
            if self.exited_records_pending_cleanup && matches!(marker, ShellMarker::CommandStart) {
                // User launched a new command after an OSC 7501 program already exited:
                // clear leftover exited `Done`/`Error` records so L2/L3 works for the new command!
                self.records.clear();
                self.exited_records_pending_cleanup = false;
                self.osc7501_last_record_at = None;
                self.osc7501_shell_ticks = 0;
                self.reconcile_program_status(now, false);
                return true;
            }
            if matches!(
                marker,
                ShellMarker::PromptStart | ShellMarker::CommandEnd { .. }
            ) && self.l2_known_agent.is_none()
            {
                return self.drop_transient_program_statuses(now);
            }
            return false;
        }

        if self.explicit_hook_active() {
            return false;
        }
        match marker {
            ShellMarker::CommandStart => {
                self.saw_output_since_working = false;
                self.awaiting_user_input_for_l2_resume = false;
                self.l3_inferred_waiting = false;
                if self.l2_known_agent.is_some() && self.state.status != AgentStatus::Working {
                    self.state.status = AgentStatus::Working;
                    self.state.unread = false;
                    self.state.blocked_kind = None;
                    self.state.updated_at = now;
                    return true;
                }
            }
            ShellMarker::CommandEnd { .. } | ShellMarker::PromptStart => {
                if self.l2_known_agent.is_some() {
                    return false;
                }
                self.l3_inferred_waiting = false;
                if matches!(
                    self.state.status,
                    AgentStatus::Working | AgentStatus::Waiting
                ) {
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
        self.last_output_at = Instant::now();
        self.saw_output_since_working = true;
        if !self.records.is_empty() || self.explicit_hook_active() {
            return false;
        }
        // Bounce back from L3 false-positive Waiting when the agent resumes streaming output!
        if self.l3_inferred_waiting
            && self.l2_known_agent.is_some()
            && self.state.status == AgentStatus::Waiting
        {
            self.l3_inferred_waiting = false;
            self.state.status = AgentStatus::Working;
            self.state.unread = false;
            self.state.summary = None;
            self.state.blocked_kind = None;
            self.state.updated_at = now;
            return true;
        }
        if self.l2_known_agent.is_some()
            && self.state.status == AgentStatus::Idle
            && !self.awaiting_user_input_for_l2_resume
        {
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

    /// Called when user types into the window (clears done/waiting/unread and resumes work).
    pub fn on_user_input(&mut self) -> bool {
        let now = Utc::now().timestamp();
        self.explicit_hook_until = None;
        self.l3_inferred_waiting = false;
        if self.state.status == AgentStatus::Done {
            let changed = self.acknowledge();
            self.awaiting_user_input_for_l2_resume = false;
            return changed;
        }
        self.awaiting_user_input_for_l2_resume = false;
        let mut changed = false;
        if self.state.unread {
            self.state.unread = false;
            self.state.updated_at = now;
            changed = true;
        }
        if self.records.is_empty() && self.state.status == AgentStatus::Waiting {
            self.state.status = if self.l2_known_agent.is_some() {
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

    /// Cross-client acknowledgement when a user views/switches to the window.
    pub fn acknowledge(&mut self) -> bool {
        if !self.state.unread && self.state.status != AgentStatus::Done {
            return false;
        }
        let now = Utc::now().timestamp();
        self.state.unread = false;
        if self.exited_records_pending_cleanup {
            // Program already exited back to shell; clear residual exited Done/Error records so
            // subsequent legacy agents in this shell are never blocked!
            self.records.clear();
            self.exited_records_pending_cleanup = false;
            self.osc7501_last_record_at = None;
            self.osc7501_shell_ticks = 0;
            self.reconcile_program_status(now, false);
            return true;
        }
        if self.state.status == AgentStatus::Done {
            let mut converted_osc7501 = false;
            for entry in self.records.values_mut() {
                if entry.state == ProgramStatusState::Done {
                    entry.state = ProgramStatusState::Idle;
                    entry.msg = None;
                    converted_osc7501 = true;
                }
            }
            if converted_osc7501 {
                self.reconcile_program_status(now, false);
            } else {
                self.state.status = AgentStatus::Idle;
                self.state.summary = None;
                self.title = None;
                self.state.agent_name = self.l2_known_agent.clone();
                self.state.updated_at = now;
                self.awaiting_user_input_for_l2_resume = true;
            }
        } else {
            self.state.updated_at = now;
        }
        true
    }

    /// Periodic tick combining L2 OS foreground process + L3 quietness/prompt heuristic.
    pub fn on_poll_tick(&mut self, fg_process: Option<&str>, bottom_lines: &str) -> bool {
        self.on_poll_tick_with_agent(
            fg_process,
            fg_process.and_then(match_known_agent),
            bottom_lines,
        )
    }

    /// Richer tick accepting a pre-computed ancestor-chain known-agent match alongside the
    /// immediate foreground command string (so `claude -> bash -> rg` still recognizes `Claude Code`).
    pub fn on_poll_tick_with_agent(
        &mut self,
        fg_process: Option<&str>,
        detected_agent: Option<String>,
        bottom_lines: &str,
    ) -> bool {
        let now = Utc::now().timestamp();
        let fg_is_shell = fg_process.map(is_interactive_shell).unwrap_or(true);

        if !self.records.is_empty() {
            if self.exited_records_pending_cleanup && !fg_is_shell {
                // A brand-new non-shell process started after the previous OSC 7501 program exited:
                // clear leftover exited Done/Error records and hand over to L2 detection!
                self.records.clear();
                self.exited_records_pending_cleanup = false;
                self.osc7501_last_record_at = None;
                self.osc7501_shell_ticks = 0;
                self.reconcile_program_status(now, false);
            } else {
                self.l2_known_agent = detected_agent;
                if !fg_is_shell {
                    self.saw_non_shell_with_records = true;
                    self.osc7501_shell_ticks = 0;
                    return false;
                }
                if self.saw_non_shell_with_records {
                    self.osc7501_shell_ticks = 0;
                    return self.drop_exited_program_statuses(now);
                }
                // Fast (<1.2s) SIGKILLed OSC 7501 processes that exited before a poll tick ever
                // observed `!fg_is_shell`: clean up after >= 2 consecutive `fg_is_shell` ticks
                // AND >= 3s since `osc7501_last_record_at` (never flaking fast `printf` tests).
                self.osc7501_shell_ticks = self.osc7501_shell_ticks.saturating_add(1);
                if self.osc7501_shell_ticks >= 2
                    && self
                        .osc7501_last_record_at
                        .is_none_or(|t| t.elapsed() >= Duration::from_secs(3))
                {
                    self.osc7501_shell_ticks = 0;
                    return self.drop_exited_program_statuses(now);
                }
                // Even if a fast (<1.2s) OSC 7501 program exited before a poll tick observed
                // `!fg_is_shell`, mark exited Done/Error records as pending cleanup so the next
                // launched agent isn't blocked from L2 detection!
                if self.records.values().all(|e| {
                    matches!(
                        e.state,
                        ProgramStatusState::Done | ProgramStatusState::Error
                    )
                }) {
                    self.exited_records_pending_cleanup = true;
                }
                return false;
            }
        }

        let mut changed = false;
        if detected_agent != self.l2_known_agent {
            let prev = self.l2_known_agent.take();
            self.l2_known_agent = detected_agent.clone();
            if let Some(name) = detected_agent {
                self.state.agent_name = Some(name);
                self.awaiting_user_input_for_l2_resume = false;
                self.l3_inferred_waiting = false;
                if !self.explicit_hook_active() {
                    self.state.status = AgentStatus::Working;
                    self.state.unread = false;
                    self.state.updated_at = now;
                    self.saw_output_since_working = false;
                    changed = true;
                }
            } else if prev.is_some() {
                self.awaiting_user_input_for_l2_resume = false;
                self.l3_inferred_waiting = false;
                if !self.explicit_hook_active()
                    && matches!(
                        self.state.status,
                        AgentStatus::Working | AgentStatus::Waiting
                    )
                {
                    self.state.status = AgentStatus::Done;
                    self.state.unread = true;
                    self.state.updated_at = now;
                    changed = true;
                } else if self.state.status == AgentStatus::Idle && self.state.agent_name.is_some()
                {
                    self.state.agent_name = None;
                    self.state.updated_at = now;
                    changed = true;
                }
            }
        }

        // L3 monotonic quietness heuristic while a legacy (non-OSC 7501) agent is running
        if !self.explicit_hook_active()
            && self.l2_known_agent.is_some()
            && self.state.status == AgentStatus::Working
            && self.saw_output_since_working
            && self.last_output_at.elapsed() >= L3_QUIET_THRESHOLD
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
                self.l3_inferred_waiting = true;
                self.state.status = AgentStatus::Waiting;
                self.state.unread = true;
                self.state.summary = Some("Waiting for input".into());
                self.state.updated_at = now;
                changed = true;
            }
        }

        changed
    }

    pub fn export_handoff_state(&self) -> HandoffAgentState {
        let records = self
            .records
            .iter()
            .filter_map(|(id, e)| {
                let state = match e.state {
                    ProgramStatusState::Idle => "idle",
                    ProgramStatusState::Working => "working",
                    ProgramStatusState::Blocked => "blocked",
                    ProgramStatusState::Done => "done",
                    ProgramStatusState::Error => "error",
                    ProgramStatusState::Clear => return None,
                };
                Some(HandoffProgramStatusRecord {
                    id: id.clone(),
                    state: state.to_string(),
                    kind: e.kind,
                    progress: e.progress,
                    app: e.app.clone(),
                    title: e.title.clone(),
                    msg: e.msg.clone(),
                    seq: e.seq,
                })
            })
            .collect();
        HandoffAgentState {
            title: self.title.clone(),
            records,
            saw_non_shell_with_records: self.saw_non_shell_with_records,
            awaiting_user_input_for_l2_resume: self.awaiting_user_input_for_l2_resume,
            exited_records_pending_cleanup: self.exited_records_pending_cleanup,
        }
    }

    pub fn restore_from_handoff(
        &mut self,
        info: AgentInfo,
        saved_title: Option<String>,
        fg_process: Option<&str>,
        handoff: Option<HandoffAgentState>,
        ring_bytes: &[u8],
    ) {
        let fg_is_shell = fg_process.map(is_interactive_shell).unwrap_or(true);
        self.l2_known_agent = fg_process.and_then(match_known_agent);

        if let Some(h) = handoff {
            self.records.clear();
            let mut max_seq = 0u64;
            for rec in h.records {
                let pstate = match rec.state.as_str() {
                    "idle" => ProgramStatusState::Idle,
                    "working" => ProgramStatusState::Working,
                    "blocked" => ProgramStatusState::Blocked,
                    "done" => ProgramStatusState::Done,
                    "error" => ProgramStatusState::Error,
                    _ => continue,
                };
                max_seq = max_seq.max(rec.seq);
                self.records.insert(
                    rec.id,
                    ProgramStatusEntry {
                        state: pstate,
                        kind: rec.kind,
                        progress: rec.progress,
                        app: rec.app,
                        title: rec.title,
                        msg: rec.msg,
                        seq: rec.seq,
                    },
                );
            }
            self.next_record_seq = max_seq.saturating_add(1).max(1);
            self.saw_non_shell_with_records =
                h.saw_non_shell_with_records || (!self.records.is_empty() && !fg_is_shell);
            self.awaiting_user_input_for_l2_resume = h.awaiting_user_input_for_l2_resume
                || (self.records.is_empty() && info.status == AgentStatus::Idle);
            self.exited_records_pending_cleanup = h.exited_records_pending_cleanup;
            self.osc7501_last_record_at = (!self.records.is_empty()).then(Instant::now);
            self.osc7501_shell_ticks = 0;
            self.title = h.title.or(saved_title);
            self.state = info;
            return;
        }

        let plain_idle_shell =
            fg_is_shell && info.status == AgentStatus::Idle && info.agent_name.is_none();
        if !ring_bytes.is_empty() && !plain_idle_shell {
            let mut scanner = StreamScanner::new();
            let events = scanner.feed(ring_bytes);
            let mut replayed = AgentDetector::new();
            replayed.l2_known_agent = self.l2_known_agent.clone();
            let mut saw_any_7501 = false;
            for ev in events {
                match ev {
                    OscEvent::ProgramStatus(report) => {
                        saw_any_7501 = true;
                        replayed.on_program_status(report);
                    }
                    OscEvent::ShellIntegration(marker) => {
                        replayed.on_osc_133(marker);
                    }
                    _ => {}
                }
            }
            if saw_any_7501 && !replayed.records.is_empty() {
                if replayed.state.status == AgentStatus::Done && info.status == AgentStatus::Idle {
                    replayed.acknowledge();
                }
                if fg_is_shell
                    && !matches!(info.status, AgentStatus::Working | AgentStatus::Waiting)
                {
                    replayed.drop_exited_program_statuses(info.updated_at);
                }
                if !replayed.records.is_empty() {
                    if replayed.title.is_none()
                        && let Some(ref t) = saved_title
                    {
                        if let Some(root) = replayed.records.get_mut("")
                            && root.title.is_none()
                        {
                            root.title = Some(t.clone());
                        }
                        replayed.reconcile_program_status(info.updated_at, false);
                        if replayed.title.is_none() {
                            replayed.title = Some(t.clone());
                        }
                    }
                    if replayed.state.status == info.status {
                        replayed.state.unread = info.unread;
                        replayed.state.updated_at = info.updated_at;
                    } else if !info.unread {
                        replayed.state.unread = false;
                    }
                    self.records = replayed.records;
                    self.next_record_seq = replayed.next_record_seq;
                    self.title = replayed.title;
                    self.state = replayed.state;
                    self.saw_non_shell_with_records = !fg_is_shell;
                    self.exited_records_pending_cleanup = replayed.exited_records_pending_cleanup;
                    self.osc7501_last_record_at = (!self.records.is_empty()).then(Instant::now);
                    self.osc7501_shell_ticks = 0;
                    self.awaiting_user_input_for_l2_resume = false;
                    return;
                }
            }
        }

        self.restore_state(info, saved_title, fg_process);
    }

    pub fn restore_state(
        &mut self,
        info: AgentInfo,
        title: Option<String>,
        fg_process: Option<&str>,
    ) {
        let inferred_title = title.or_else(|| {
            if info.status == AgentStatus::Idle && info.agent_name.is_some() {
                info.summary.clone()
            } else {
                None
            }
        });
        self.l2_known_agent = fg_process.and_then(match_known_agent);
        self.title = inferred_title.clone();
        let likely_osc7501 = inferred_title.is_some()
            || info.blocked_kind.is_some()
            || info.progress.is_some()
            || (info.agent_name.is_some() && self.l2_known_agent.is_none());
        if likely_osc7501 {
            let pstate = match info.status {
                AgentStatus::Idle => ProgramStatusState::Idle,
                AgentStatus::Working => ProgramStatusState::Working,
                AgentStatus::Waiting => ProgramStatusState::Blocked,
                AgentStatus::Done => ProgramStatusState::Done,
                AgentStatus::Error => ProgramStatusState::Error,
            };
            self.records.insert(
                String::new(),
                ProgramStatusEntry {
                    state: pstate,
                    kind: info.blocked_kind,
                    progress: info.progress,
                    app: info.agent_name.clone(),
                    title: inferred_title,
                    msg: None,
                    seq: self.next_record_seq,
                },
            );
            self.next_record_seq = self.next_record_seq.wrapping_add(1);
            self.saw_non_shell_with_records = fg_process
                .map(|p| !is_interactive_shell(p))
                .unwrap_or(false);
            self.osc7501_last_record_at = Some(Instant::now());
            self.osc7501_shell_ticks = 0;
        }
        self.awaiting_user_input_for_l2_resume =
            self.records.is_empty() && info.status == AgentStatus::Idle;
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
    if lower == "cursor" {
        return "Cursor".to_string();
    }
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

/// Matches known coding agents directly from an exact `argv` slice (preserving paths with spaces!).
pub fn match_known_agent_argv(argv: &[String]) -> Option<String> {
    let first = argv.first()?;
    let bin = std::path::Path::new(first)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(first)
        .to_lowercase();

    let is_interpreter = matches!(
        bin.as_str(),
        "node" | "nodejs" | "bun" | "deno" | "python" | "python3" | "uv" | "npx" | "tsx" | "env"
    );

    if bin == "cursor"
        && argv
            .iter()
            .skip(1)
            .find(|tok| !tok.starts_with('-'))
            .is_some_and(|tok| tok.eq_ignore_ascii_case("agent"))
    {
        return Some("Cursor".to_string());
    }

    let mut candidates = vec![bin.clone()];
    if is_interpreter || bin == "agent" {
        for tok in argv
            .iter()
            .skip(1)
            .filter(|tok| !tok.starts_with('-'))
            .take(3)
        {
            let path = std::path::Path::new(tok);
            if path.components().any(|c| {
                let s = c.as_os_str().to_string_lossy().to_lowercase();
                s == "cursor-agent" || s.starts_with("cursor-agent-")
            }) {
                return Some("Cursor".to_string());
            }
            if is_interpreter {
                let base = path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or(tok)
                    .to_lowercase();
                candidates.push(base);
            }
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

/// Matches known coding agents by whitespace-delimited command line string.
pub fn match_known_agent(proc_cmdline: &str) -> Option<String> {
    let argv: Vec<String> = proc_cmdline.split_whitespace().map(String::from).collect();
    match_known_agent_argv(&argv)
}

/// Returns `true` if `proc_cmdline` looks like an interactive shell at its prompt.
pub fn is_interactive_shell(proc_cmdline: &str) -> bool {
    let tokens: Vec<&str> = proc_cmdline.split_whitespace().collect();
    let Some(first) = tokens.first() else {
        return true;
    };
    let raw_bin = std::path::Path::new(first)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(first);
    let bin = raw_bin.trim_start_matches('-').to_lowercase();
    if !INTERACTIVE_SHELLS.contains(&bin.as_str()) {
        return false;
    }
    for tok in tokens.iter().skip(1) {
        if *tok == "-c" || *tok == "-lc" || *tok == "-ic" || !tok.starts_with('-') {
            return false;
        }
    }
    true
}

/// Fast pure-Rust Git branch detector reading `.git/HEAD` directly (zero subprocess forks).
pub fn detect_git_branch(cwd: &str) -> Option<String> {
    let start = std::path::Path::new(cwd);
    if !start.is_absolute() {
        return None;
    }
    let mut cur = Some(start);
    let mut git_dir = None;
    for _ in 0..32 {
        let dir = cur?;
        let dot_git = dir.join(".git");
        if dot_git.is_dir() {
            git_dir = Some(dot_git);
            break;
        }
        if dot_git.is_file() {
            let content = std::fs::read_to_string(&dot_git).ok()?;
            let first_line = content.lines().next()?.trim();
            if let Some(rest) = first_line.strip_prefix("gitdir:") {
                let raw = rest.trim();
                if !raw.is_empty() {
                    let p = std::path::Path::new(raw);
                    git_dir = Some(if p.is_absolute() {
                        p.to_path_buf()
                    } else {
                        dir.join(p)
                    });
                    break;
                }
            }
        }
        cur = dir.parent();
    }
    let git_dir = git_dir?;
    let head = std::fs::read_to_string(git_dir.join("HEAD")).ok()?;
    let trimmed = head.trim();
    if let Some(branch) = trimmed.strip_prefix("ref: refs/heads/") {
        let b = branch.trim();
        return if b.is_empty() {
            None
        } else {
            Some(b.to_string())
        };
    }
    if let Some(ref_path) = trimmed.strip_prefix("ref:") {
        let r = ref_path.trim();
        let short = r.rsplit('/').next().unwrap_or(r).trim();
        return if short.is_empty() {
            None
        } else {
            Some(short.to_string())
        };
    }
    for rebase_file in ["rebase-merge/head-name", "rebase-apply/head-name"] {
        if let Ok(raw) = std::fs::read_to_string(git_dir.join(rebase_file)) {
            let t = raw.trim();
            if let Some(b) = t.strip_prefix("refs/heads/")
                && !b.is_empty()
            {
                return Some(b.to_string());
            }
        }
    }
    if trimmed.len() >= 7 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Some(format!("@{}", &trimmed[..7]));
    }
    None
}

/// Foreground process snapshot returned by OS inspection (zero `ps` forks!).
#[derive(Debug, Clone, Default)]
pub struct ForegroundProcessInfo {
    pub cmdline: Option<String>,
    pub cwd: Option<String>,
    /// Known AI agent matched along the foreground process -> root shell ancestor chain.
    pub detected_agent: Option<String>,
}

/// Inspects the foreground process group and ancestor chain of a PTY window without forking `ps`.
pub fn inspect_foreground_process_pty(
    root_pid: u32,
    pty_master_fd: Option<RawFd>,
) -> ForegroundProcessInfo {
    #[cfg(target_os = "linux")]
    {
        inspect_linux_fg(root_pid, pty_master_fd)
    }
    #[cfg(target_os = "macos")]
    {
        inspect_macos_fg(root_pid, pty_master_fd)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (root_pid, pty_master_fd);
        ForegroundProcessInfo::default()
    }
}

/// Legacy signature preserved for callers without a PTY master FD.
pub fn inspect_foreground_process(root_pid: u32) -> (Option<String>, Option<String>) {
    let info = inspect_foreground_process_pty(root_pid, None);
    (info.cmdline, info.cwd)
}

#[cfg(target_os = "linux")]
fn linux_read_argv(pid: u32) -> Vec<String> {
    if let Ok(raw) = std::fs::read(format!("/proc/{pid}/cmdline")) {
        let argv: Vec<String> = raw
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .map(|s| String::from_utf8_lossy(s).to_string())
            .collect();
        if !argv.is_empty() {
            return argv;
        }
    }
    if let Ok(comm) = std::fs::read_to_string(format!("/proc/{pid}/comm")) {
        let t = comm.trim();
        if !t.is_empty() {
            return vec![t.to_string()];
        }
    }
    Vec::new()
}

#[cfg(target_os = "linux")]
fn linux_read_stat_ppid_tpgid(pid: u32) -> (Option<u32>, Option<i32>) {
    let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else {
        return (None, None);
    };
    let Some(rparen) = stat.rfind(')') else {
        return (None, None);
    };
    let Some(tail) = stat.get(rparen + 2..) else {
        return (None, None);
    };
    let mut fields = tail.split_whitespace();
    let _state = fields.next();
    let ppid = fields.next().and_then(|s| s.parse::<u32>().ok());
    let _pgrp = fields.next();
    let _session = fields.next();
    let _tty = fields.next();
    let tpgid = fields.next().and_then(|s| s.parse::<i32>().ok());
    (ppid, tpgid)
}

#[cfg(target_os = "linux")]
fn inspect_linux_fg(root_pid: u32, pty_master_fd: Option<RawFd>) -> ForegroundProcessInfo {
    let pgrp_from_fd = pty_master_fd.and_then(|fd| {
        let pg = unsafe { libc::tcgetpgrp(fd) };
        (pg > 0).then_some(pg as u32)
    });
    let target_pid = pgrp_from_fd.unwrap_or_else(|| {
        let (_, tpgid) = linux_read_stat_ppid_tpgid(root_pid);
        tpgid
            .filter(|&p| p > 0)
            .map(|p| p as u32)
            .unwrap_or(root_pid)
    });

    let fg_argv = linux_read_argv(target_pid);
    let cmdline = (!fg_argv.is_empty()).then(|| fg_argv.join(" "));
    let cwd = std::fs::read_link(format!("/proc/{target_pid}/cwd"))
        .ok()
        .or_else(|| {
            if target_pid != root_pid {
                std::fs::read_link(format!("/proc/{root_pid}/cwd")).ok()
            } else {
                None
            }
        })
        .map(|p| p.to_string_lossy().to_string());

    // Walk ancestor chain from target_pid up to root_pid to detect parent coding agents.
    let mut detected_agent = match_known_agent_argv(&fg_argv);
    if detected_agent.is_none() {
        let mut cur = target_pid;
        for _ in 0..8 {
            if cur == root_pid || cur <= 1 {
                break;
            }
            let (Some(ppid), _) = linux_read_stat_ppid_tpgid(cur) else {
                break;
            };
            if ppid == cur || ppid <= 1 {
                break;
            }
            let p_argv = linux_read_argv(ppid);
            if let Some(matched) = match_known_agent_argv(&p_argv) {
                detected_agent = Some(matched);
                break;
            }
            cur = ppid;
        }
    }

    ForegroundProcessInfo {
        cmdline,
        cwd,
        detected_agent,
    }
}

#[cfg(target_os = "macos")]
fn macos_bsdinfo(pid: u32) -> Option<libc::proc_bsdinfo> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
    let ret = unsafe {
        libc::proc_pidinfo(
            pid as libc::c_int,
            libc::PROC_PIDTBSDINFO,
            0,
            (&mut info as *mut libc::proc_bsdinfo).cast::<libc::c_void>(),
            size,
        )
    };
    if ret == size { Some(info) } else { None }
}

#[cfg(target_os = "macos")]
fn c_char_buf_to_string(buf: &[libc::c_char]) -> Option<String> {
    let bytes = unsafe { std::slice::from_raw_parts(buf.as_ptr().cast::<u8>(), buf.len()) };
    let nul = bytes.iter().position(|&b| b == 0).unwrap_or(bytes.len());
    if nul == 0 {
        return None;
    }
    let s = String::from_utf8_lossy(&bytes[..nul]).trim().to_string();
    (!s.is_empty()).then_some(s)
}

/// Reads exact `argv` on macOS via `sysctl(CTL_KERN, KERN_PROCARGS2, pid)` (zero process forks!),
/// skipping trailing NUL alignment padding after `exec_path`, falling back to `pbi_name`/`pbi_comm`.
#[cfg(target_os = "macos")]
fn macos_pid_argv(pid: u32, bsd_fallback: Option<&libc::proc_bsdinfo>) -> Vec<String> {
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as libc::c_int];
    let mut size: libc::size_t = 0;
    let rc = unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            mib.len() as libc::c_uint,
            std::ptr::null_mut(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    };
    if rc == 0 && size > 4 && size <= 1024 * 1024 {
        let mut buf = vec![0u8; size];
        let rc2 = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                mib.len() as libc::c_uint,
                buf.as_mut_ptr().cast::<libc::c_void>(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if rc2 == 0 && size > 4 {
            let data = &buf[..size.min(buf.len())];
            let argc = i32::from_ne_bytes([data[0], data[1], data[2], data[3]]);
            if argc > 0 && argc <= 4096 {
                let mut pos = 4usize;
                // 1. Skip `exec_path` up to its terminating NUL.
                while pos < data.len() && data[pos] != 0 {
                    pos += 1;
                }
                // 2. Skip ALL NUL alignment padding bytes between `exec_path` and `argv[0]`!
                while pos < data.len() && data[pos] == 0 {
                    pos += 1;
                }
                // 3. Extract `argc` NUL-terminated arguments.
                let mut argv = Vec::with_capacity((argc as usize).min(32));
                for _ in 0..argc {
                    if pos >= data.len() {
                        break;
                    }
                    let start = pos;
                    while pos < data.len() && data[pos] != 0 {
                        pos += 1;
                    }
                    argv.push(String::from_utf8_lossy(&data[start..pos]).to_string());
                    if pos < data.len() {
                        pos += 1; // skip NUL separator
                    }
                }
                if !argv.is_empty() {
                    return argv;
                }
            }
        }
    }

    // Fallback when `KERN_PROCARGS2` returns `EPERM` (e.g. SIP/different uid): use `pbi_name`/`pbi_comm`.
    let owned_bsd;
    let bsd = match bsd_fallback {
        Some(b) => Some(b),
        None => {
            owned_bsd = macos_bsdinfo(pid);
            owned_bsd.as_ref()
        }
    };
    if let Some(info) = bsd
        && let Some(name) =
            c_char_buf_to_string(&info.pbi_name).or_else(|| c_char_buf_to_string(&info.pbi_comm))
    {
        return vec![name];
    }
    Vec::new()
}

#[cfg(target_os = "macos")]
fn macos_pgrp_pids(pgrp: libc::pid_t) -> Vec<u32> {
    if pgrp <= 0 {
        return Vec::new();
    }
    let mut pids = vec![0 as libc::pid_t; 128];
    let byte_len = (pids.len() * std::mem::size_of::<libc::pid_t>()) as libc::c_int;
    let ret = unsafe {
        libc::proc_listpgrppids(pgrp, pids.as_mut_ptr().cast::<libc::c_void>(), byte_len)
    };
    if ret <= 0 {
        return Vec::new();
    }
    let count = (ret as usize) / std::mem::size_of::<libc::pid_t>();
    pids.truncate(count);
    pids.into_iter()
        .filter(|&p| p > 0)
        .map(|p| p as u32)
        .collect()
}

#[cfg(target_os = "macos")]
fn inspect_macos_fg(root_pid: u32, pty_master_fd: Option<RawFd>) -> ForegroundProcessInfo {
    let pgrp = pty_master_fd
        .map(|fd| unsafe { libc::tcgetpgrp(fd) })
        .filter(|&pg| pg > 0)
        .unwrap_or(root_pid as libc::pid_t);

    let mut group_pids = macos_pgrp_pids(pgrp);
    if group_pids.is_empty() {
        group_pids.push(pgrp.max(1) as u32);
    }

    // Inspect BSD info for all PIDs in the foreground process group and pick the deepest leaf
    // (a PID in the group that has no children inside the group, preferring non-root/highest PID).
    let mut infos: std::collections::HashMap<u32, libc::proc_bsdinfo> =
        std::collections::HashMap::with_capacity(group_pids.len());
    let mut parents_in_group: std::collections::HashSet<u32> = std::collections::HashSet::new();
    for &pid in &group_pids {
        if let Some(bi) = macos_bsdinfo(pid) {
            parents_in_group.insert(bi.pbi_ppid);
            infos.insert(pid, bi);
        }
    }

    let fg_pid = group_pids
        .iter()
        .copied()
        .filter(|pid| !parents_in_group.contains(pid))
        .max()
        .or_else(|| group_pids.iter().copied().max())
        .unwrap_or(root_pid);

    let fg_argv = macos_pid_argv(fg_pid, infos.get(&fg_pid));
    let cmdline = (!fg_argv.is_empty()).then(|| fg_argv.join(" "));
    let cwd = macos_pid_cwd(fg_pid).or_else(|| {
        if fg_pid != root_pid {
            macos_pid_cwd(root_pid)
        } else {
            None
        }
    });

    // Walk ancestor chain from `fg_pid` up to `root_pid` (plus check all foreground group members)
    // so e.g. `claude -> sh -> rg` still matches `Claude Code` cleanly!
    let mut detected_agent = match_known_agent_argv(&fg_argv);
    if detected_agent.is_none() {
        let mut cur = fg_pid;
        for _ in 0..8 {
            if cur == root_pid || cur <= 1 {
                break;
            }
            let ppid = infos
                .get(&cur)
                .map(|b| b.pbi_ppid)
                .or_else(|| macos_bsdinfo(cur).map(|b| b.pbi_ppid));
            let Some(ppid) = ppid else {
                break;
            };
            if ppid == cur || ppid <= 1 {
                break;
            }
            let p_argv = macos_pid_argv(ppid, infos.get(&ppid));
            if let Some(matched) = match_known_agent_argv(&p_argv) {
                detected_agent = Some(matched);
                break;
            }
            cur = ppid;
        }
    }

    ForegroundProcessInfo {
        cmdline,
        cwd,
        detected_agent,
    }
}

#[cfg(target_os = "macos")]
fn macos_pid_cwd(pid: u32) -> Option<String> {
    let mut vpi: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as libc::c_int;
    let ret = unsafe {
        libc::proc_pidinfo(
            pid as libc::c_int,
            libc::PROC_PIDVNODEPATHINFO,
            0,
            (&mut vpi as *mut libc::proc_vnodepathinfo).cast::<libc::c_void>(),
            size,
        )
    };
    if ret != size {
        return None;
    }
    let total_len = std::mem::size_of_val(&vpi.pvi_cdir.vip_path);
    let raw_slice = unsafe {
        std::slice::from_raw_parts(vpi.pvi_cdir.vip_path.as_ptr().cast::<u8>(), total_len)
    };
    let nul_pos = raw_slice.iter().position(|&b| b == 0).unwrap_or(total_len);
    if nul_pos == 0 {
        return None;
    }
    let path = std::str::from_utf8(&raw_slice[..nul_pos]).ok()?;
    if path.is_empty() {
        None
    } else {
        Some(path.to_string())
    }
}

/// Verified OS identity of a live, non-zombie process belonging to a PTY window.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProcessIdentity {
    pub pid: u32,
    /// Monotonic OS process start timestamp used to detect PID reuse.
    pub start_token: Option<u64>,
}

/// Reads the live current working directory of `pid` directly from the OS (without spawning `lsof`/`pwdx`).
pub fn read_process_cwd(pid: u32) -> Option<String> {
    if pid == 0 {
        return None;
    }
    #[cfg(target_os = "linux")]
    {
        std::fs::read_link(format!("/proc/{pid}/cwd"))
            .ok()
            .map(|p| crate::upgrade::strip_deleted_suffix(&p))
            .map(|p| p.to_string_lossy().to_string())
            .filter(|s| !s.is_empty())
    }
    #[cfg(target_os = "macos")]
    {
        macos_pid_cwd(pid)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        None
    }
}

/// Verifies that `target_pid` is currently alive (non-zombie), owned by our effective UID, and
/// belongs to `root_pid`'s PTY session or descendant tree (up to 32 hops).
pub fn inspect_process_in_subtree(root_pid: u32, target_pid: u32) -> Option<ProcessIdentity> {
    if root_pid == 0 || target_pid == 0 {
        return None;
    }
    #[cfg(target_os = "linux")]
    {
        linux_inspect_process_in_subtree(root_pid, target_pid)
    }
    #[cfg(target_os = "macos")]
    {
        macos_inspect_process_in_subtree(root_pid, target_pid)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (root_pid, target_pid);
        None
    }
}

/// Returns `true` iff `pid` is still alive (non-zombie), owned by our effective UID, and
/// matches `expected_start_token` when known (defeating PID reuse).
pub fn is_process_alive_with_start_token(pid: u32, expected_start_token: Option<u64>) -> bool {
    if pid == 0 {
        return false;
    }
    #[cfg(target_os = "linux")]
    {
        linux_is_process_alive(pid, expected_start_token)
    }
    #[cfg(target_os = "macos")]
    {
        macos_is_process_alive(pid, expected_start_token)
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    {
        let _ = (pid, expected_start_token);
        false
    }
}

#[cfg(target_os = "linux")]
struct LinuxProcStat {
    state: char,
    ppid: u32,
    sid: u32,
    start_time: u64,
}

#[cfg(target_os = "linux")]
fn linux_read_proc_stat(pid: u32) -> Option<LinuxProcStat> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let rparen = stat.rfind(')')?;
    let tail = stat.get(rparen + 2..)?;
    let mut fields = tail.split_whitespace();
    let state = fields.next()?.chars().next()?;
    let ppid = fields.next()?.parse::<u32>().ok()?;
    let _pgrp = fields.next()?;
    let sid = fields.next()?.parse::<u32>().ok()?;
    // Fields after `) `: index 0=state(3), 1=ppid(4), 2=pgrp(5), 3=session(6), ..., 19=starttime(22).
    // We have already consumed 4 fields (indices 0..=3), so skip 15 to land on index 19.
    let start_time = fields.nth(15)?.parse::<u64>().ok()?;
    Some(LinuxProcStat {
        state,
        ppid,
        sid,
        start_time,
    })
}

#[cfg(target_os = "linux")]
fn linux_pid_owned_by_euid(pid: u32) -> bool {
    use std::os::unix::fs::MetadataExt;
    let euid = unsafe { libc::geteuid() };
    std::fs::metadata(format!("/proc/{pid}"))
        .map(|m| m.uid() == euid)
        .unwrap_or(false)
}

#[cfg(target_os = "linux")]
fn linux_is_dead_state(state: char) -> bool {
    matches!(state, 'Z' | 'X' | 'x')
}

#[cfg(target_os = "linux")]
fn linux_inspect_process_in_subtree(root_pid: u32, target_pid: u32) -> Option<ProcessIdentity> {
    if !linux_pid_owned_by_euid(target_pid) {
        return None;
    }
    let st = linux_read_proc_stat(target_pid)?;
    if linux_is_dead_state(st.state) {
        return None;
    }

    let in_subtree = if target_pid == root_pid || st.sid == root_pid {
        true
    } else {
        let mut cur = st.ppid;
        let mut matched = false;
        for _ in 0..32 {
            if cur == root_pid {
                matched = true;
                break;
            }
            if cur <= 1 {
                break;
            }
            let Some(parent) = linux_read_proc_stat(cur) else {
                break;
            };
            if parent.sid == root_pid {
                matched = true;
                break;
            }
            if parent.ppid == cur {
                break;
            }
            cur = parent.ppid;
        }
        matched
    };

    in_subtree.then_some(ProcessIdentity {
        pid: target_pid,
        start_token: Some(st.start_time),
    })
}

#[cfg(target_os = "linux")]
fn linux_is_process_alive(pid: u32, expected_start_token: Option<u64>) -> bool {
    if !linux_pid_owned_by_euid(pid) {
        return false;
    }
    let Some(st) = linux_read_proc_stat(pid) else {
        return false;
    };
    if linux_is_dead_state(st.state) {
        return false;
    }
    if let Some(expected) = expected_start_token
        && st.start_time != expected
    {
        return false;
    }
    true
}

#[cfg(target_os = "macos")]
const MACOS_SZOMB: u32 = 5;

#[cfg(target_os = "macos")]
fn macos_start_token(info: &libc::proc_bsdinfo) -> u64 {
    info.pbi_start_tvsec
        .saturating_mul(1_000_000)
        .saturating_add(info.pbi_start_tvusec)
}

#[cfg(target_os = "macos")]
fn macos_inspect_process_in_subtree(root_pid: u32, target_pid: u32) -> Option<ProcessIdentity> {
    let euid = unsafe { libc::geteuid() };
    let info = macos_bsdinfo(target_pid)?;
    if info.pbi_status == MACOS_SZOMB || info.pbi_uid != euid {
        return None;
    }
    let sid = unsafe { libc::getsid(target_pid as libc::pid_t) };
    let in_subtree = if target_pid == root_pid || (sid > 0 && sid as u32 == root_pid) {
        true
    } else {
        let mut cur = info.pbi_ppid;
        let mut matched = false;
        for _ in 0..32 {
            if cur == root_pid {
                matched = true;
                break;
            }
            if cur <= 1 {
                break;
            }
            let cur_sid = unsafe { libc::getsid(cur as libc::pid_t) };
            if cur_sid > 0 && cur_sid as u32 == root_pid {
                matched = true;
                break;
            }
            let Some(parent) = macos_bsdinfo(cur) else {
                break;
            };
            if parent.pbi_ppid == cur {
                break;
            }
            cur = parent.pbi_ppid;
        }
        matched
    };

    in_subtree.then_some(ProcessIdentity {
        pid: target_pid,
        start_token: Some(macos_start_token(&info)),
    })
}

#[cfg(target_os = "macos")]
fn macos_is_process_alive(pid: u32, expected_start_token: Option<u64>) -> bool {
    let euid = unsafe { libc::geteuid() };
    let Some(info) = macos_bsdinfo(pid) else {
        return false;
    };
    if info.pbi_status == MACOS_SZOMB || info.pbi_uid != euid {
        return false;
    }
    if let Some(expected) = expected_start_token
        && macos_start_token(&info) != expected
    {
        return false;
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn osc7501_exited_error_does_not_permanently_block_next_agent() {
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
        assert!(!det.on_poll_tick(Some("codex"), ""));
        // Program exits back to shell: Error stays visible until acknowledged or new command starts!
        let _ = det.on_poll_tick(Some("/bin/zsh -l"), "");
        assert_eq!(det.info().status, AgentStatus::Error);

        // Launching a new legacy agent (`claude`) clears the stale exited Error record!
        assert!(det.on_poll_tick(Some("node /usr/local/bin/claude"), ""));
        assert_eq!(det.info().status, AgentStatus::Working);
        assert_eq!(det.info().agent_name.as_deref(), Some("Claude Code"));
    }

    #[test]
    fn l3_inferred_waiting_bounces_back_to_working_on_fresh_pty_output() {
        let mut det = AgentDetector::new();
        assert!(det.on_poll_tick(Some("node /usr/local/bin/claude"), ""));
        det.on_pty_output();
        // Backdate last_output_at beyond L3_QUIET_THRESHOLD
        det.last_output_at = Instant::now() - Duration::from_secs(10);
        assert!(det.on_poll_tick(
            Some("node /usr/local/bin/claude"),
            "permission denied reading file"
        ));
        assert_eq!(det.info().status, AgentStatus::Waiting);
        assert!(det.l3_inferred_waiting);

        // Agent keeps streaming output -> bounces cleanly back to Working!
        assert!(det.on_pty_output());
        assert_eq!(det.info().status, AgentStatus::Working);
        assert!(!det.l3_inferred_waiting);
    }

    #[test]
    fn osc7501_root_record_never_evicted_when_subtask_limit_reached() {
        let mut det = AgentDetector::new();
        det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Working,
            kind: None,
            progress: Some(10),
            app: Some("claude".into()),
            title: Some("Root Task".into()),
            msg: None,
        });
        for i in 0..40 {
            det.on_program_status(ProgramStatusReport {
                id: format!("sub/{i}"),
                state: ProgramStatusState::Idle,
                kind: None,
                progress: None,
                app: None,
                title: None,
                msg: None,
            });
        }
        assert!(det.records.contains_key(""));
        assert_eq!(det.title(), Some("Root Task"));
    }

    #[test]
    fn argv_matching_handles_paths_with_spaces() {
        let argv = vec![
            "/Users/my user/bin/node".into(),
            "/Users/my user/node_modules/.bin/claude".into(),
        ];
        assert_eq!(
            match_known_agent_argv(&argv).as_deref(),
            Some("Claude Code")
        );
    }

    #[test]
    fn macos_or_linux_self_process_inspection_works_without_forking_ps() {
        let info = inspect_foreground_process_pty(std::process::id(), None);
        assert!(info.cmdline.is_some());
    }

    #[test]
    fn osc133_guarded_while_l2_agent_active() {
        let mut det = AgentDetector::new();
        assert!(!det.has_active_l2_agent());
        assert!(det.on_poll_tick(Some("node /usr/local/bin/claude"), ""));
        assert!(det.has_active_l2_agent());
        assert_eq!(det.info().status, AgentStatus::Working);

        // Nested subshell OSC 133;D / 133;A must NOT falsely mark active L2 agent as Done
        assert!(!det.on_osc_133(ShellMarker::CommandEnd { exit_code: Some(0) }));
        assert!(!det.on_osc_133(ShellMarker::PromptStart));
        assert_eq!(det.info().status, AgentStatus::Working);

        // Same guard applies to OSC 7501 transient records while L2 agent is still alive
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Working,
            kind: None,
            progress: Some(50),
            app: Some("claude".into()),
            title: None,
            msg: Some("Running tool".into()),
        }));
        assert!(!det.on_osc_133(ShellMarker::PromptStart));
        assert_eq!(det.info().status, AgentStatus::Working);
    }

    #[test]
    fn fast_sigkilled_osc7501_cleans_up_after_two_shell_ticks_and_3s() {
        let mut det = AgentDetector::new();
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Working,
            kind: None,
            progress: None,
            app: Some("mytool".into()),
            title: None,
            msg: Some("Compiling".into()),
        }));
        // Backdate last record > 3s, but 1st shell tick alone must NOT clear yet
        det.osc7501_last_record_at = Some(Instant::now() - Duration::from_secs(4));
        assert!(!det.on_poll_tick(Some("/bin/zsh -l"), ""));
        assert_eq!(det.info().status, AgentStatus::Working);

        // 2nd consecutive shell tick with >= 3s elapsed cleans up stale Working record
        assert!(det.on_poll_tick(Some("/bin/zsh -l"), ""));
        assert_eq!(det.info().status, AgentStatus::Idle);
    }
}

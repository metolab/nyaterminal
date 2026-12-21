use crate::osc::{
    OscEvent, OscNotification, ProgramStatusReport, ProgramStatusState, ShellMarker, StreamScanner,
};
use crate::upgrade::{HandoffAgentState, HandoffProgramStatusRecord};
use chrono::Utc;
use nyaterminal_proto::{AgentInfo, AgentStatus, BlockedKind};
use std::collections::BTreeMap;

const MAX_PROGRAM_STATUS_RECORDS: usize = 32;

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
///       and desktop notifications (OSC 9 / 99 / 777)
/// - L2: OS foreground process inspection + OSC 133 shell integration markers
/// - L3: Output quietness + prompt heuristics while a legacy AI agent is running
pub struct AgentDetector {
    state: AgentInfo,
    /// Pure conversation / program title reported via OSC 7501 `title` (distinct from `summary` which may append `msg`).
    title: Option<String>,
    explicit_hook_until: i64,
    last_output_unix: i64,
    saw_output_since_working: bool,
    /// Foreground known-agent detected via L2 OS process inspection (never overwritten by OSC 7501 `app`).
    l2_known_agent: Option<String>,
    /// Set after acknowledging a legacy (non-OSC-7501) `Done` state so passive redraws (e.g.
    /// `SIGWINCH` on device switch) do not falsely flip `Idle` back to `Working` before user input.
    awaiting_user_input_for_l2_resume: bool,
    /// Tracks whether a non-shell foreground process was observed while OSC 7501 records were active.
    saw_non_shell_with_records: bool,
    records: BTreeMap<String, ProgramStatusEntry>,
    next_record_seq: u64,
}

impl AgentDetector {
    pub fn new() -> Self {
        Self {
            state: AgentInfo::default(),
            title: None,
            explicit_hook_until: 0,
            last_output_unix: Utc::now().timestamp(),
            saw_output_since_working: false,
            l2_known_agent: None,
            awaiting_user_input_for_l2_resume: false,
            saw_non_shell_with_records: false,
            records: BTreeMap::new(),
            next_record_seq: 1,
        }
    }

    pub fn info(&self) -> &AgentInfo {
        &self.state
    }

    /// Active OSC 7501 conversation/program title (e.g. `"Casual Greeting"`), if any.
    pub fn title(&self) -> Option<&str> {
        self.title.as_deref()
    }

    /// L1 (Highest Priority): Native OSC 7501 Program Status Protocol report.
    pub fn on_program_status(&mut self, report: ProgramStatusReport) -> bool {
        let now = Utc::now().timestamp();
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
            }
            return self.reconcile_program_status(now, false)
                || self.title != prev_title
                || self.state.agent_name != prev_agent_name;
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
        if self.records.is_empty() {
            self.saw_non_shell_with_records = false;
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
        self.explicit_hook_until = now + 30;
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
                self.awaiting_user_input_for_l2_resume = false;
                if self.l2_known_agent.is_some() && self.state.status != AgentStatus::Working {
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
        // Only resume `Idle -> Working` after genuine user activity; never let passive TUI
        // redraws, status-bar ticks, or `SIGWINCH` clobber `Done`/`Waiting`/`Error` or a freshly
        // acknowledged `Idle` prompt back into `Working`.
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
        self.explicit_hook_until = 0;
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
    /// Clears `unread` and transitions `Done` back to `Idle` while preserving any active
    /// OSC 7501 conversation `title` (clearing the transient completion `msg`).
    pub fn acknowledge(&mut self) -> bool {
        if !self.state.unread && self.state.status != AgentStatus::Done {
            return false;
        }
        let now = Utc::now().timestamp();
        self.state.unread = false;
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
        let now = Utc::now().timestamp();
        let detected = fg_process.and_then(match_known_agent);
        let fg_is_shell = fg_process.map(is_interactive_shell).unwrap_or(true);

        // When OSC 7501 is actively managing this window, never drop working/blocked records
        // simply because the foreground executable isn't in `KNOWN_AGENTS`. Only clear them
        // when a previously observed non-shell foreground process has actually exited back to
        // an interactive shell prompt.
        if !self.records.is_empty() {
            self.l2_known_agent = detected;
            if !fg_is_shell {
                self.saw_non_shell_with_records = true;
                return false;
            }
            if self.saw_non_shell_with_records {
                self.saw_non_shell_with_records = false;
                return self.drop_exited_program_statuses(now);
            }
            return false;
        }

        let mut changed = false;
        if detected != self.l2_known_agent {
            let prev = self.l2_known_agent.take();
            self.l2_known_agent = detected.clone();
            if let Some(name) = detected {
                self.state.agent_name = Some(name);
                self.awaiting_user_input_for_l2_resume = false;
                if now >= self.explicit_hook_until {
                    self.state.status = AgentStatus::Working;
                    self.state.unread = false;
                    self.state.updated_at = now;
                    self.saw_output_since_working = false;
                    changed = true;
                }
            } else if prev.is_some() {
                self.awaiting_user_input_for_l2_resume = false;
                if now >= self.explicit_hook_until
                    && matches!(self.state.status, AgentStatus::Working | AgentStatus::Waiting)
                {
                    // Legacy agent exited back to shell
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

        // L3 quietness heuristic while a legacy (non-OSC 7501) agent is running
        if now >= self.explicit_hook_until
            && self.l2_known_agent.is_some()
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

    /// Exports full internal detector state for lossless zero-downtime hot upgrade handoff.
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
        }
    }

    /// Restores full agent detector state across a zero-downtime hot upgrade.
    ///
    /// - When `handoff` is `Some` (daemon >= v0.3.2), restores the exact OSC 7501 records table
    ///   (including untitled sessions like Codex) and L2 resume guards losslessly.
    /// - When `handoff` is `None` (upgrading from an older daemon <= v0.3.1), replays any recent
    ///   OSC 7501 sequences from `ring_bytes` to recover missing records (and self-heal idle
    ///   untitled OSC 7501 sessions that were falsely flipped to `Working`), falling back to
    ///   `restore_state` with safe L2 idle resume protection.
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
            self.title = h.title.or(saved_title);
            self.state = info;
            return;
        }

        // Legacy handoff path (upgrading from daemon <= v0.3.1 without `agent_handoff`):
        // Replay OSC 7501 / OSC 133 from the preserved raw PTY ring buffer when a program
        // (or persistent Done/Error status) is active so untitled OSC 7501 sessions like Codex
        // recover their authoritative `records` and never degrade into L2 redraw false positives.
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
                    if replayed.title.is_none() {
                        if let Some(ref t) = saved_title {
                            if let Some(root) = replayed.records.get_mut("") {
                                if root.title.is_none() {
                                    root.title = Some(t.clone());
                                }
                            }
                            replayed.reconcile_program_status(info.updated_at, false);
                            if replayed.title.is_none() {
                                replayed.title = Some(t.clone());
                            }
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
                    self.awaiting_user_input_for_l2_resume = false;
                    return;
                }
            }
        }

        self.restore_state(info, saved_title, fg_process);
    }

    /// Restores exact agent metadata across a zero-downtime hot upgrade without resetting `unread`.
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
            self.saw_non_shell_with_records =
                fg_process.map(|p| !is_interactive_shell(p)).unwrap_or(false);
        }
        // Prevent passive post-upgrade TUI redraws or SIGWINCH bytes from falsely flipping a
        // restored `Idle` window back to `Working` before genuine user input arrives.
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

    if bin == "cursor" {
        if tokens
            .iter()
            .skip(1)
            .find(|tok| !tok.starts_with('-'))
            .is_some_and(|tok| tok.eq_ignore_ascii_case("agent"))
        {
            return Some("Cursor".to_string());
        }
    }

    let mut candidates = vec![bin.clone()];
    if is_interpreter || bin == "agent" {
        for tok in tokens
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

/// Returns `true` if `proc_cmdline` looks like an interactive shell at its prompt
/// (e.g. `bash`, `-zsh`, `/bin/bash -l`), rather than a non-shell executable or shell script (`bash foo.sh`).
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
    // Flags like `-l`, `-i`, `--login` are interactive; `-c` or positional script args are not.
    for tok in tokens.iter().skip(1) {
        if *tok == "-c" || *tok == "-lc" || *tok == "-ic" || !tok.starts_with('-') {
            return false;
        }
    }
    true
}

/// Fast pure-Rust Git branch detector reading `.git/HEAD` directly (zero subprocess forks).
/// Supports regular repos, nested subdirectories, worktrees/submodules (`.git` file with `gitdir:`),
/// in-progress rebases, and detached HEAD short SHAs (`@abc1234`).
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
        return if b.is_empty() { None } else { Some(b.to_string()) };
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
    // Check in-progress rebase branch name before falling back to short detached SHA.
    for rebase_file in ["rebase-merge/head-name", "rebase-apply/head-name"] {
        if let Ok(raw) = std::fs::read_to_string(git_dir.join(rebase_file)) {
            let t = raw.trim();
            if let Some(b) = t.strip_prefix("refs/heads/") {
                if !b.is_empty() {
                    return Some(b.to_string());
                }
            }
        }
    }
    if trimmed.len() >= 7 && trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Some(format!("@{}", &trimmed[..7]));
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
    // Use absolute `/bin/ps` when present so LaunchAgent stripped PATHs never break process inspection.
    let ps_bin = if std::path::Path::new("/bin/ps").is_file() {
        "/bin/ps"
    } else {
        "ps"
    };
    let out = std::process::Command::new(ps_bin)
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
    let cwd = macos_pid_cwd(cur).or_else(|| {
        if cur != root_pid {
            macos_pid_cwd(root_pid)
        } else {
            None
        }
    });
    (best, cwd)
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
    if ret <= 0 {
        return None;
    }
    let total_len = std::mem::size_of_val(&vpi.pvi_cdir.vip_path);
    let raw_slice = unsafe {
        std::slice::from_raw_parts(
            vpi.pvi_cdir.vip_path.as_ptr().cast::<u8>(),
            total_len,
        )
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
        assert_eq!(det.title(), None);
        assert_eq!(det.info().agent_name, None);
    }

    #[test]
    fn osc7501_working_and_blocked_survive_poll_tick_for_any_program_and_clear_on_shell_return() {
        let mut det = AgentDetector::new();

        // Arbitrary OSC 7501 program (not in KNOWN_AGENTS, e.g. `terraform`) reports working with title
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Working,
            kind: None,
            progress: Some(50),
            app: Some("terraform".into()),
            title: Some("Prod Deploy".into()),
            msg: None,
        }));
        assert_eq!(det.info().status, AgentStatus::Working);
        assert_eq!(det.title(), Some("Prod Deploy"));

        // Repeated poll ticks while `terraform` is foreground must NOT wipe working or title!
        assert!(!det.on_poll_tick(Some("terraform apply"), ""));
        assert!(!det.on_poll_tick(Some("terraform apply"), ""));
        assert_eq!(det.info().status, AgentStatus::Working);
        assert_eq!(det.title(), Some("Prod Deploy"));

        // Also test `agy` (Antigravity)
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Working,
            kind: None,
            progress: None,
            app: Some("antigravity".into()),
            title: Some("Casual Greeting".into()),
            msg: None,
        }));
        assert_eq!(det.info().agent_name.as_deref(), Some("Antigravity"));
        assert!(!det.on_poll_tick(Some("agy"), ""));
        assert_eq!(det.info().status, AgentStatus::Working);
        assert_eq!(det.title(), Some("Casual Greeting"));

        // Once foreground returns to interactive shell, transient/idle OSC 7501 records clear cleanly
        assert!(det.on_poll_tick(Some("/bin/bash -l"), ""));
        assert_eq!(det.info().status, AgentStatus::Idle);
        assert_eq!(det.title(), None);
        assert_eq!(det.info().agent_name, None);
    }

    #[test]
    fn osc7501_done_acknowledge_clears_done_and_preserves_conversation_title() {
        let mut det = AgentDetector::new();
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Done,
            kind: None,
            progress: None,
            app: Some("antigravity".into()),
            title: Some("Casual Greeting".into()),
            msg: Some("Hi! How can I help you today?".into()),
        }));
        assert_eq!(det.info().status, AgentStatus::Done);
        assert!(det.info().unread);
        assert_eq!(det.title(), Some("Casual Greeting"));

        // Switching to the window acknowledges `done` -> transitions to Idle, unread=false,
        // clears completion `msg`, and keeps conversation title intact!
        assert!(det.acknowledge());
        assert_eq!(det.info().status, AgentStatus::Idle);
        assert!(!det.info().unread);
        assert_eq!(det.title(), Some("Casual Greeting"));
        assert_eq!(det.info().summary.as_deref(), Some("Casual Greeting"));
        assert_eq!(det.info().agent_name.as_deref(), Some("Antigravity"));

        // Subsequent acknowledge is a no-op
        assert!(!det.acknowledge());

        // User input also clears a fresh `done` state while keeping title
        assert!(det.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Done,
            kind: None,
            progress: None,
            app: Some("antigravity".into()),
            title: Some("Casual Greeting".into()),
            msg: Some("Second reply".into()),
        }));
        assert_eq!(det.info().status, AgentStatus::Done);
        assert!(det.on_user_input());
        assert_eq!(det.info().status, AgentStatus::Idle);
        assert!(!det.info().unread);
        assert_eq!(det.title(), Some("Casual Greeting"));
    }

    #[test]
    fn detect_git_branch_handles_regular_subdir_worktree_detached_and_non_git() {
        let base = std::env::temp_dir().join(format!(
            "nyaterminal-git-test-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let repo = base.join("repo");
        let sub = repo.join("src/nested");
        std::fs::create_dir_all(repo.join(".git")).unwrap();
        std::fs::create_dir_all(&sub).unwrap();
        std::fs::write(repo.join(".git/HEAD"), "ref: refs/heads/feat/sidebar-ui\n").unwrap();

        assert_eq!(
            detect_git_branch(repo.to_str().unwrap()).as_deref(),
            Some("feat/sidebar-ui")
        );
        assert_eq!(
            detect_git_branch(sub.to_str().unwrap()).as_deref(),
            Some("feat/sidebar-ui")
        );

        // Worktree `.git` file pointing to external gitdir
        let wt_gitdir = base.join("wt-gitdir");
        let wt_dir = base.join("worktree-a");
        std::fs::create_dir_all(&wt_gitdir).unwrap();
        std::fs::create_dir_all(&wt_dir).unwrap();
        std::fs::write(wt_gitdir.join("HEAD"), "ref: refs/heads/fix/osc7501\n").unwrap();
        std::fs::write(
            wt_dir.join(".git"),
            format!("gitdir: {}\n", wt_gitdir.display()),
        )
        .unwrap();
        assert_eq!(
            detect_git_branch(wt_dir.to_str().unwrap()).as_deref(),
            Some("fix/osc7501")
        );

        // Detached HEAD falls back to short SHA
        std::fs::write(
            wt_gitdir.join("HEAD"),
            "5e9a0e21234567890abcdef1234567890abcdef1\n",
        )
        .unwrap();
        assert_eq!(
            detect_git_branch(wt_dir.to_str().unwrap()).as_deref(),
            Some("@5e9a0e2")
        );

        // Non-git directory returns None
        let non_git = base.join("plain");
        std::fs::create_dir_all(&non_git).unwrap();
        assert_eq!(detect_git_branch(non_git.to_str().unwrap()), None);

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn interactive_shell_classification() {
        assert!(is_interactive_shell("/bin/bash -l"));
        assert!(is_interactive_shell("-zsh"));
        assert!(is_interactive_shell("fish"));
        assert!(!is_interactive_shell("bash deploy.sh"));
        assert!(!is_interactive_shell("sh -c 'sleep 5'"));
        assert!(!is_interactive_shell("agy"));
        assert!(!is_interactive_shell("terraform apply"));
    }

    #[test]
    fn legacy_agent_done_survives_passive_pty_output_and_post_ack_sigwinch() {
        let mut det = AgentDetector::new();

        // Legacy agent (Claude Code without OSC 7501) starts running
        assert!(det.on_poll_tick(Some("node /usr/local/bin/claude"), ""));
        assert_eq!(det.info().status, AgentStatus::Working);

        // Agent finishes and emits OSC 9 notification
        assert!(det.on_explicit_report(
            AgentStatus::Done,
            Some("Claude Code".into()),
            Some("Task complete".into()),
        ));
        assert_eq!(det.info().status, AgentStatus::Done);
        assert!(det.info().unread);

        // Even after the 30s explicit_hook_until grace window expires, passive PTY output
        // (TUI cursor blink, clock update, resize redraw) must NOT clobber Done back to Working!
        det.explicit_hook_until = 0;
        assert!(!det.on_pty_output());
        assert_eq!(det.info().status, AgentStatus::Done);
        assert!(det.info().unread);

        // User views/clicks the window (acknowledge without typing yet) -> Idle, unread=false
        assert!(det.acknowledge());
        assert_eq!(det.info().status, AgentStatus::Idle);
        assert!(!det.info().unread);

        // Clicking on another device triggers SIGWINCH redraw bytes -> must stay Idle (not Working!)
        assert!(!det.on_pty_output());
        assert_eq!(det.info().status, AgentStatus::Idle);

        // Once user actually sends input and the agent emits output, resumes Working cleanly
        assert!(!det.on_user_input());
        assert!(det.on_pty_output());
        assert_eq!(det.info().status, AgentStatus::Working);
        assert!(!det.info().unread);
    }

    #[test]
    fn hot_upgrade_preserves_untitled_osc7501_idle_codex_across_passive_redraws() {
        let mut before = AgentDetector::new();
        assert!(before.on_program_status(ProgramStatusReport {
            id: String::new(),
            state: ProgramStatusState::Idle,
            kind: None,
            progress: None,
            app: Some("codex".into()),
            title: None,
            msg: None,
        }));
        assert!(!before.on_poll_tick(Some("codex --yolo"), ""));
        assert_eq!(before.info().status, AgentStatus::Idle);
        assert_eq!(before.info().agent_name.as_deref(), Some("Codex"));

        // Export & restore across v0.3.2+ hot upgrade
        let handoff = before.export_handoff_state();
        let mut after = AgentDetector::new();
        after.restore_from_handoff(
            before.info().clone(),
            None,
            Some("codex --yolo"),
            Some(handoff),
            &[],
        );

        // Passive Codex welcome-screen cursor redraws must NOT flip Idle -> Working!
        assert!(!after.on_pty_output());
        assert!(!after.on_poll_tick(Some("codex --yolo"), ""));
        assert_eq!(after.info().status, AgentStatus::Idle);
        assert_eq!(after.info().agent_name.as_deref(), Some("Codex"));

        // Exiting Codex back to bash clears the restored OSC 7501 record cleanly
        assert!(after.on_poll_tick(Some("/bin/bash -l"), ""));
        assert_eq!(after.info().status, AgentStatus::Idle);
        assert_eq!(after.info().agent_name, None);
    }

    #[test]
    fn legacy_v031_handoff_self_heals_idle_codex_and_preserves_working_and_waiting_from_ring() {
        // 1. Idle Codex whose v0.3.1 state was corrupted to Working after an earlier hot upgrade
        let corrupted_info = AgentInfo {
            status: AgentStatus::Working,
            agent_name: Some("Codex".into()),
            summary: None,
            updated_at: 1797770299,
            unread: false,
            blocked_kind: None,
            progress: None,
        };
        let idle_codex_ring = b"\x1b]7501;state=clear\x1b\\\x1b]7501;state=idle:app=codex\x1b\\\x1b[?2026h\x1b[55;3H\x1b[?2026l";
        let mut det_idle = AgentDetector::new();
        det_idle.restore_from_handoff(
            corrupted_info,
            None,
            Some("codex --yolo"),
            None,
            idle_codex_ring,
        );
        assert_eq!(det_idle.info().status, AgentStatus::Idle);
        assert_eq!(det_idle.info().agent_name.as_deref(), Some("Codex"));
        assert!(!det_idle.on_pty_output());
        assert_eq!(det_idle.info().status, AgentStatus::Idle);

        // 2. Genuinely working Codex stays Working and recovers its OSC 7501 record
        let working_info = AgentInfo {
            status: AgentStatus::Working,
            agent_name: Some("Codex".into()),
            summary: None,
            updated_at: 1797771622,
            unread: false,
            blocked_kind: None,
            progress: None,
        };
        let working_codex_ring = b"\x1b]7501;state=idle:app=codex\x1b\\\x1b]7501;state=working:app=codex\x1b\\";
        let mut det_working = AgentDetector::new();
        det_working.restore_from_handoff(
            working_info,
            None,
            Some("codex --yolo"),
            None,
            working_codex_ring,
        );
        assert_eq!(det_working.info().status, AgentStatus::Working);
        assert_eq!(det_working.info().agent_name.as_deref(), Some("Codex"));

        // 3. Acknowledged Done Antigravity stays Idle with conversation title intact
        let acked_info = AgentInfo {
            status: AgentStatus::Idle,
            agent_name: Some("Antigravity".into()),
            summary: Some("RK3399".into()),
            updated_at: 1797765557,
            unread: false,
            blocked_kind: None,
            progress: None,
        };
        let done_agy_ring =
            b"\x1b]7501;state=done:app=antigravity:title=UkszMzk5:msg=RG9uZQ==\x1b\\";
        let mut det_acked = AgentDetector::new();
        det_acked.restore_from_handoff(
            acked_info,
            Some("RK3399".into()),
            Some("agy"),
            None,
            done_agy_ring,
        );
        assert_eq!(det_acked.info().status, AgentStatus::Idle);
        assert!(!det_acked.info().unread);
        assert_eq!(det_acked.title(), Some("RK3399"));
        assert!(!det_acked.on_pty_output());

        // 4. Already-viewed Waiting Antigravity stays Waiting with unread=false (no re-alert)
        let waiting_info = AgentInfo {
            status: AgentStatus::Waiting,
            agent_name: Some("Antigravity".into()),
            summary: Some("Plan: Approve plan".into()),
            updated_at: 1797770497,
            unread: false,
            blocked_kind: Some(BlockedKind::Permission),
            progress: None,
        };
        let waiting_agy_ring =
            b"\x1b]7501;state=blocked:kind=permission:app=antigravity:title=UGxhbg==:msg=QXBwcm92ZSBwbGFu\x1b\\";
        let mut det_waiting = AgentDetector::new();
        det_waiting.restore_from_handoff(
            waiting_info,
            Some("Plan".into()),
            Some("agy"),
            None,
            waiting_agy_ring,
        );
        assert_eq!(det_waiting.info().status, AgentStatus::Waiting);
        assert_eq!(det_waiting.info().blocked_kind, Some(BlockedKind::Permission));
        assert!(!det_waiting.info().unread);
        assert_eq!(det_waiting.info().updated_at, 1797770497);
    }

    #[test]
    fn legacy_non_osc7501_idle_agent_survives_hot_upgrade_and_passive_redraws() {
        let idle_info = AgentInfo {
            status: AgentStatus::Idle,
            agent_name: Some("Claude Code".into()),
            summary: None,
            updated_at: 1797770000,
            unread: false,
            blocked_kind: None,
            progress: None,
        };
        let mut det = AgentDetector::new();
        det.restore_from_handoff(idle_info, None, Some("node /usr/local/bin/claude"), None, &[]);
        // Passive redraws after hot upgrade must stay Idle until user input arrives
        assert!(!det.on_pty_output());
        assert!(!det.on_poll_tick(Some("node /usr/local/bin/claude"), ""));
        assert_eq!(det.info().status, AgentStatus::Idle);
        // Real user input + output resumes Working cleanly
        assert!(!det.on_user_input());
        assert!(det.on_pty_output());
        assert_eq!(det.info().status, AgentStatus::Working);
    }

    #[test]
    fn matches_cursor_agent_invocations_without_false_positives() {
        assert_eq!(
            match_known_agent(
                "/root/.local/bin/cursor-agent --disable-sigusr1 --use-system-ca /root/.local/share/cursor-agent/versions/2026.12.15-99da7c2/index.js"
            )
            .as_deref(),
            Some("Cursor")
        );
        assert_eq!(
            match_known_agent(
                "/root/.local/bin/agent --disable-sigusr1 --use-system-ca /root/.local/share/cursor-agent/versions/2026.12.15-99da7c2/index.js"
            )
            .as_deref(),
            Some("Cursor")
        );
        assert_eq!(
            match_known_agent(
                "/root/.local/share/cursor-agent/versions/2026.12.15-99da7c2/node --disable-sigusr1 --use-system-ca /root/.local/share/cursor-agent/versions/2026.12.15-99da7c2/index.js"
            )
            .as_deref(),
            Some("Cursor")
        );
        assert_eq!(
            match_known_agent("cursor agent --resume").as_deref(),
            Some("Cursor")
        );
        assert_eq!(match_known_agent("cursor-agent-sea").as_deref(), Some("Cursor"));

        // Must NOT false-positive on unrelated tools or editors opening cursor files.
        assert_eq!(match_known_agent("vim cursor-agent.md"), None);
        assert_eq!(match_known_agent("ssh-agent"), None);
        assert_eq!(
            match_known_agent("/usr/local/tencent/tmp_agent/agent -c /etc/client.conf"),
            None
        );
        assert_eq!(match_known_agent("cursor ."), None);

        // L2 poll tick picks up Cursor as Working and clears on shell return.
        let mut det = AgentDetector::new();
        assert!(det.on_poll_tick(
            Some("/root/.local/bin/cursor-agent --disable-sigusr1 /root/.local/share/cursor-agent/versions/2026.12.15/index.js"),
            ""
        ));
        assert_eq!(det.info().agent_name.as_deref(), Some("Cursor"));
        assert_eq!(det.info().status, AgentStatus::Working);
    }
}

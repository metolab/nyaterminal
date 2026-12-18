use chrono::Utc;
use nyaterminal_proto::{AgentInfo, AgentStatus};

const KNOWN_AGENTS: &[(&str, &str)] = &[
    ("claude", "Claude Code"),
    ("codex", "Codex"),
    ("aider", "Aider"),
    ("opencode", "OpenCode"),
    ("gemini", "Gemini CLI"),
    ("goose", "Goose"),
];

/// 3-Layer Agent State Detector:
/// - L1: Explicit hook (`nyaterminald report`) & terminal notifications (OSC 9/99/777)
/// - L2: OS foreground process inspection + OSC 133 shell command markers
/// - L3: Output quietness + prompt heuristics while an AI agent is running
pub struct AgentDetector {
    state: AgentInfo,
    explicit_hook_until: i64,
    last_output_unix: i64,
    saw_output_since_working: bool,
    current_agent: Option<String>,
}

impl AgentDetector {
    pub fn new() -> Self {
        Self {
            state: AgentInfo::default(),
            explicit_hook_until: 0,
            last_output_unix: Utc::now().timestamp(),
            saw_output_since_working: false,
            current_agent: None,
        }
    }

    pub fn info(&self) -> &AgentInfo {
        &self.state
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
        let unread = matches!(status, AgentStatus::Waiting | AgentStatus::Done);
        if let Some(name) = agent_name {
            self.current_agent = Some(name.clone());
            self.state.agent_name = Some(name);
        }
        let changed = self.state.status != status
            || self.state.summary != summary
            || self.state.unread != unread;
        self.state.status = status;
        self.state.summary = summary;
        self.state.updated_at = now;
        self.state.unread = unread;
        changed
    }

    /// L1: Terminal OSC 9 / 99 / 777 notification emitted inside PTY.
    pub fn on_osc_notification(&mut self, summary: String) -> bool {
        let lower = summary.to_lowercase();
        let status = if lower.contains("wait")
            || lower.contains("permission")
            || lower.contains("approve")
            || lower.contains("input")
            || lower.contains("question")
        {
            AgentStatus::Waiting
        } else {
            AgentStatus::Done
        };
        self.on_explicit_report(status, self.current_agent.clone(), Some(summary))
    }

    /// L2: OSC 133 shell integration marker (`A`/`B` prompt, `C` command start, `D` command end).
    pub fn on_osc_133(&mut self, marker: char) -> bool {
        let now = Utc::now().timestamp();
        if now < self.explicit_hook_until {
            return false;
        }
        match marker {
            'C' => {
                self.saw_output_since_working = false;
                if self.current_agent.is_some() && self.state.status != AgentStatus::Working {
                    self.state.status = AgentStatus::Working;
                    self.state.unread = false;
                    self.state.updated_at = now;
                    return true;
                }
            }
            'D' | 'A' => {
                if matches!(self.state.status, AgentStatus::Working | AgentStatus::Waiting) {
                    self.state.status = AgentStatus::Done;
                    self.state.unread = true;
                    self.state.updated_at = now;
                    return true;
                }
            }
            _ => {}
        }
        false
    }

    /// Called when PTY produces fresh bytes.
    pub fn on_pty_output(&mut self) -> bool {
        let now = Utc::now().timestamp();
        self.last_output_unix = now;
        self.saw_output_since_working = true;
        if now < self.explicit_hook_until {
            return false;
        }
        if self.current_agent.is_some() && self.state.status != AgentStatus::Working {
            self.state.status = AgentStatus::Working;
            self.state.unread = false;
            self.state.summary = None;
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
            changed = true;
        }
        if self.state.status == AgentStatus::Waiting {
            self.state.status = if self.current_agent.is_some() {
                AgentStatus::Working
            } else {
                AgentStatus::Idle
            };
            self.state.summary = None;
            self.state.updated_at = now;
            changed = true;
        }
        changed
    }

    /// Cross-client acknowledgement when a user views the window.
    pub fn acknowledge(&mut self) -> bool {
        if self.state.unread {
            self.state.unread = false;
            if self.state.status == AgentStatus::Done {
                self.state.status = AgentStatus::Idle;
            }
            self.state.updated_at = Utc::now().timestamp();
            true
        } else {
            false
        }
    }

    /// Periodic tick combining L2 OS foreground process + L3 quietness/prompt heuristic.
    pub fn on_poll_tick(
        &mut self,
        fg_process: Option<&str>,
        bottom_lines: &str,
    ) -> bool {
        let now = Utc::now().timestamp();
        let detected = fg_process.and_then(match_known_agent);

        let mut changed = false;
        if detected != self.current_agent {
            let prev = self.current_agent.take();
            self.current_agent = detected.clone();
            if let Some(name) = detected {
                self.state.agent_name = Some(name);
                if now >= self.explicit_hook_until {
                    self.state.status = AgentStatus::Working;
                    self.state.unread = false;
                    self.state.updated_at = now;
                    self.saw_output_since_working = false;
                    changed = true;
                }
            } else if prev.is_some() && now >= self.explicit_hook_until {
                // Agent exited back to shell
                if matches!(self.state.status, AgentStatus::Working | AgentStatus::Waiting) {
                    self.state.status = AgentStatus::Done;
                    self.state.unread = true;
                    self.state.updated_at = now;
                    changed = true;
                }
            }
        }

        // L3 quietness heuristic while agent is running
        if now >= self.explicit_hook_until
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

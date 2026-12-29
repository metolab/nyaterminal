//! Google Antigravity (`agy`) account quota query & parser (`agy usage --json`).

use anyhow::{Context, Result, anyhow};
use chrono::Utc;
use nyaterminal_proto::{AgentQuotaState, QuotaBucket};
use serde_json::Value;
use std::path::Path;
use std::process::Stdio;
use std::time::Duration;
use tokio::process::Command;

const QUOTA_CMD_TIMEOUT: Duration = Duration::from_secs(15);

/// Executes `<bin> usage --json` (timeout 15s) and parses the canonical [`AgentQuotaState`].
pub async fn fetch_agy_quota(bin: &Path) -> Result<AgentQuotaState> {
    let output = tokio::time::timeout(
        QUOTA_CMD_TIMEOUT,
        Command::new(bin)
            .args(["usage", "--json"])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .output(),
    )
    .await
    .map_err(|_| anyhow!("`{} usage --json` timed out after 15s", bin.display()))?
    .with_context(|| format!("failed to execute `{} usage --json`", bin.display()))?;

    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    if !output.status.success() {
        let detail = if !stderr.trim().is_empty() {
            stderr.trim()
        } else {
            stdout.trim()
        };
        return Err(anyhow!(
            "`agy usage --json` exited with {}: {}",
            output.status,
            detail
        ));
    }

    parse_agy_usage_json(&stdout)
}

/// Pure parser for the JSON payload returned by `agy usage --json`.
///
/// Verified `agy` 1.6.5 schema:
/// `command.data.groups[]`:
/// `{ name, description, buckets: [{ id, name, description?, window, remaining_fraction, reset_time? }] }`
pub fn parse_agy_usage_json(raw: &str) -> Result<AgentQuotaState> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("empty output from `agy usage --json`"));
    }

    let root: Value = serde_json::from_str(trimmed)
        .or_else(|first_err| {
            // Tolerate any leading diagnostic lines before the JSON object.
            let start = trimmed.find('{').ok_or(first_err)?;
            serde_json::from_str(&trimmed[start..])
        })
        .context("failed to parse `agy usage --json` payload")?;

    let data = root
        .get("command")
        .and_then(|c| c.get("data"))
        .unwrap_or(&root);

    let Some(groups) = data.get("groups").and_then(Value::as_array) else {
        if let Some(status) = root.get("status").and_then(Value::as_str)
            && !status.eq_ignore_ascii_case("SUCCESS")
        {
            let msg = root
                .get("error")
                .or_else(|| root.get("response"))
                .and_then(Value::as_str)
                .unwrap_or(status);
            return Err(anyhow!(
                "`agy usage --json` returned status {status}: {msg}"
            ));
        }
        return Err(anyhow!(
            "`agy usage --json` response missing `command.data.groups`"
        ));
    };

    let mut buckets = Vec::new();
    for group in groups {
        let group_name = group
            .get("name")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Default")
            .to_string();

        let Some(raw_buckets) = group.get("buckets").and_then(Value::as_array) else {
            continue;
        };

        for bucket in raw_buckets {
            let window = bucket
                .get("window")
                .and_then(Value::as_str)
                .map(str::trim)
                .unwrap_or("")
                .to_string();
            let id = bucket
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| format!("{group_name}-{window}"));
            let name = bucket
                .get("name")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| id.clone());

            let used_fraction =
                if let Some(rem) = bucket.get("remaining_fraction").and_then(Value::as_f64) {
                    (1.0 - rem).clamp(0.0, 1.0)
                } else if let Some(used) = bucket.get("used_fraction").and_then(Value::as_f64) {
                    used.clamp(0.0, 1.0)
                } else {
                    0.0
                };

            let reset_time = bucket
                .get("reset_time")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            let detail = bucket
                .get("description")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);

            buckets.push(QuotaBucket {
                id,
                group: group_name.clone(),
                name,
                window,
                used_fraction,
                reset_time,
                detail,
            });
        }
    }

    let credits_summary = data
        .get("credits_summary")
        .or_else(|| data.get("creditsSummary"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    Ok(AgentQuotaState {
        buckets,
        credits_summary,
        updated_at: Utc::now().timestamp(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const REAL_AGY_165_USAGE_JSON: &str = r#"{
      "conversation_id": "",
      "status": "SUCCESS",
      "response": "Gemini Models\tWeekly Limit Remaining\t91%\t2027-01-03T01:20:47Z\n",
      "duration_seconds": 0,
      "num_turns": 0,
      "command": {
        "name": "usage",
        "data": {
          "description": "Within each group, models share a weekly limit and a 5-hour limit.",
          "groups": [
            {
              "name": "Gemini Models",
              "description": "Models within this group: Gemini Neon, Gemini Carbon",
              "buckets": [
                {
                  "id": "gemini-weekly",
                  "name": "Weekly Limit Remaining",
                  "description": "You have used some of your weekly limit, it will fully refresh in 4 days, 20 hours.",
                  "window": "weekly",
                  "remaining_fraction": 0.9113127589225769,
                  "reset_time": "2027-01-03T01:20:47Z"
                },
                {
                  "id": "gemini-5h",
                  "name": "Five Hour Limit Remaining",
                  "description": "You have used some of your 5-hour limit, it will fully refresh in 2 hours, 55 minutes.",
                  "window": "5h",
                  "remaining_fraction": 0.808759868144989,
                  "reset_time": "2026-12-29T07:20:39Z"
                }
              ]
            },
            {
              "name": "Claude and GPT models",
              "description": "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
              "buckets": [
                {
                  "id": "3p-weekly",
                  "name": "Weekly Limit Remaining",
                  "window": "weekly",
                  "remaining_fraction": 1
                },
                {
                  "id": "3p-5h",
                  "name": "Five Hour Limit Remaining",
                  "window": "5h",
                  "remaining_fraction": 1
                }
              ]
            }
          ]
        }
      }
    }"#;

    #[test]
    fn parses_real_agy_165_usage_payload() {
        let quota = parse_agy_usage_json(REAL_AGY_165_USAGE_JSON).expect("valid agy usage JSON");
        assert_eq!(quota.buckets.len(), 4);

        let b0 = &quota.buckets[0];
        assert_eq!(b0.id, "gemini-weekly");
        assert_eq!(b0.group, "Gemini Models");
        assert_eq!(b0.name, "Weekly Limit Remaining");
        assert_eq!(b0.window, "weekly");
        assert!((b0.used_fraction - (1.0 - 0.9113127589225769)).abs() < 1e-9);
        assert_eq!(b0.reset_time.as_deref(), Some("2027-01-03T01:20:47Z"));
        assert!(b0.detail.as_deref().unwrap().contains("4 days, 20 hours"));

        let b1 = &quota.buckets[1];
        assert_eq!(b1.id, "gemini-5h");
        assert!((b1.used_fraction - (1.0 - 0.808759868144989)).abs() < 1e-9);

        let b2 = &quota.buckets[2];
        assert_eq!(b2.id, "3p-weekly");
        assert_eq!(b2.group, "Claude and GPT models");
        assert_eq!(b2.used_fraction, 0.0);
        assert_eq!(b2.reset_time, None);
        assert_eq!(b2.detail, None);
    }

    #[test]
    fn clamps_out_of_range_remaining_fraction_and_handles_errors() {
        let clamped = parse_agy_usage_json(
            r#"{"command":{"data":{"groups":[{"name":"G","buckets":[
                {"id":"a","name":"A","window":"5h","remaining_fraction":-0.2},
                {"id":"b","name":"B","window":"weekly","remaining_fraction":1.5}
            ]}]}}}"#,
        )
        .unwrap();
        assert_eq!(clamped.buckets[0].used_fraction, 1.0);
        assert_eq!(clamped.buckets[1].used_fraction, 0.0);

        assert!(parse_agy_usage_json("").is_err());
        assert!(parse_agy_usage_json(r#"{"status":"ERROR","error":"auth expired"}"#).is_err());
    }
}

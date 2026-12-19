//! Transcription settings shared through the server by the Mac, the iPhone app, and the Shortcut. The rest
//! of the config stays local. A sync merges per key: a key changed only locally since the last sync goes to
//! the server, every other key takes the server's value.

use std::path::PathBuf;
use std::time::Duration;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::config::{non_empty, Config, Merger};
use crate::error::{Error, Result};

pub const KEYS: [&str; 10] = [
    "models",
    "language",
    "prompt",
    "context",
    "mergeInstructions",
    "merger",
    "codexModel",
    "codexEffort",
    "claudeModel",
    "claudeEffort",
];

/// Unset strings serialize as `null`, which clears them on the server.
#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SharedSettings {
    pub models: Vec<String>,
    pub language: Option<String>,
    pub prompt: Option<String>,
    pub context: Option<String>,
    pub merge_instructions: Option<String>,
    pub merger: Merger,
    pub codex_model: String,
    pub codex_effort: String,
    pub claude_model: String,
    pub claude_effort: String,
}

impl SharedSettings {
    pub fn from_config(config: &Config) -> SharedSettings {
        SharedSettings {
            models: config.models.clone(),
            language: non_empty(&config.language),
            prompt: non_empty(&config.prompt),
            context: non_empty(&config.context),
            merge_instructions: non_empty(&config.merge_instructions),
            merger: config.merger,
            codex_model: config.codex_model.clone(),
            codex_effort: config.codex_effort.clone(),
            claude_model: config.claude_model.clone(),
            claude_effort: config.claude_effort.clone(),
        }
    }

    pub fn apply(&self, config: &mut Config) {
        config.models = self.models.clone();
        config.language = self.language.clone();
        config.prompt = self.prompt.clone();
        config.context = self.context.clone();
        config.merge_instructions = self.merge_instructions.clone();
        config.merger = self.merger;
        config.codex_model = self.codex_model.clone();
        config.codex_effort = self.codex_effort.clone();
        config.claude_model = self.claude_model.clone();
        config.claude_effort = self.claude_effort.clone();
    }

    /// Missing keys get the defaults and empty strings count as unset, so clients that omit or blank a key agree.
    pub fn from_json(value: &Value) -> std::result::Result<SharedSettings, String> {
        let mut settings = SharedSettings::from_config(&Config::default());
        let object = value.as_object().ok_or("settings must be an object")?;
        settings.patch(object)?;
        Ok(settings)
    }

    fn patch(&mut self, object: &Map<String, Value>) -> std::result::Result<(), String> {
        let optional = |v: &Value| v.as_str().filter(|s| !s.is_empty()).map(String::from);
        for (key, value) in object {
            if value.is_null()
                && !matches!(
                    key.as_str(),
                    "language" | "prompt" | "context" | "mergeInstructions"
                )
            {
                continue;
            }
            match key.as_str() {
                "models" => {
                    self.models = serde_json::from_value(value.clone())
                        .map_err(|e| format!("models: {e}"))?;
                }
                "language" => self.language = optional(value),
                "prompt" => self.prompt = optional(value),
                "context" => self.context = optional(value),
                "mergeInstructions" => self.merge_instructions = optional(value),
                "merger" => {
                    self.merger = value
                        .as_str()
                        .and_then(Merger::parse)
                        .ok_or("merger must be codex, claude, or off")?;
                }
                "codexModel" => self.codex_model = value.as_str().unwrap_or_default().to_string(),
                "codexEffort" => self.codex_effort = value.as_str().unwrap_or_default().to_string(),
                "claudeModel" => self.claude_model = value.as_str().unwrap_or_default().to_string(),
                "claudeEffort" => {
                    self.claude_effort = value.as_str().unwrap_or_default().to_string()
                }
                _ => {}
            }
        }
        Ok(())
    }

    fn field(&self, key: &str) -> Value {
        serde_json::to_value(self)
            .ok()
            .and_then(|v| v.get(key).cloned())
            .unwrap_or(Value::Null)
    }

    /// Names of the keys whose values differ.
    pub fn differences(&self, other: &SharedSettings) -> Vec<String> {
        KEYS.iter()
            .filter(|k| self.field(k) != other.field(k))
            .map(|k| k.to_string())
            .collect()
    }

    /// Per-key three-way merge: a key changed only locally since `base` keeps the local value, every other
    /// key takes the remote one.
    pub fn merge(
        local: &SharedSettings,
        remote: &SharedSettings,
        base: &SharedSettings,
    ) -> SharedSettings {
        let mut result = serde_json::to_value(remote).expect("settings serialize");
        for key in KEYS {
            let local_value = local.field(key);
            if local_value != base.field(key) && remote.field(key) == base.field(key) {
                result[key] = local_value;
            }
        }
        SharedSettings::from_json(&result).expect("merged settings are valid")
    }
}

pub struct Report {
    /// Keys whose local values changed to the server's.
    pub pulled: Vec<String>,
    /// Keys sent to the server.
    pub pushed: Vec<String>,
    pub settings: SharedSettings,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct State {
    settings: SharedSettings,
    #[serde(with = "crate::pipeline::iso8601")]
    synced_at: DateTime<Utc>,
}

/// Last synced settings, the base of the three-way merge. Lives next to config.json.
pub fn state_path() -> PathBuf {
    Config::path().with_file_name("sync-state.json")
}

pub fn last_synced() -> Option<DateTime<Utc>> {
    load_state().map(|s| s.synced_at)
}

fn load_state() -> Option<State> {
    serde_json::from_slice(&std::fs::read(state_path()).ok()?).ok()
}

fn save_state(state: &State) {
    if let Ok(text) = serde_json::to_string_pretty(&serde_json::to_value(state).unwrap_or_default())
    {
        let temp = state_path().with_extension("json.tmp");
        if std::fs::write(&temp, text).is_ok() {
            let _ = std::fs::rename(temp, state_path());
        }
    }
}

/// `<syncURL>/settings` and the token, or `None` when sync is off.
pub fn endpoint(config: &Config) -> Option<(String, String)> {
    let url = non_empty(&config.sync_url)?;
    let token = non_empty(&config.sync_token)?;
    Some((format!("{}/settings", url.trim_end_matches('/')), token))
}

/// Runs one sync. Returns `None` when `syncURL` or `syncToken` is not set.
pub async fn run() -> Result<Option<Report>> {
    let initial = Config::load()?;
    let Some((url, token)) = endpoint(&initial) else {
        return Ok(None);
    };
    let remote = request(&url, &token, None).await?;

    // Reload right before merging, so a change made during the request is not lost.
    let mut config = Config::load()?;
    let local = SharedSettings::from_config(&config);
    // Without a snapshot, as on the first sync, the server wins.
    let merged = match load_state() {
        Some(state) => SharedSettings::merge(&local, &remote, &state.settings),
        None => remote.clone(),
    };
    if merged != local {
        merged.apply(&mut config);
        config.save()?;
    }
    let mut settings = remote.clone();
    let pushed = merged.differences(&remote);
    if !pushed.is_empty() {
        let all = serde_json::to_value(&merged).expect("settings serialize");
        let changes: Map<String, Value> = pushed
            .iter()
            .map(|k| (k.clone(), all[k.as_str()].clone()))
            .collect();
        settings = request(&url, &token, Some(changes)).await?;
        // The server may normalize what it stores; keep the same values locally so the next sync is a no-op.
        let mut config = Config::load()?;
        let current = SharedSettings::from_config(&config);
        if current != settings && current == merged {
            settings.apply(&mut config);
            config.save()?;
        }
    }
    save_state(&State {
        settings: settings.clone(),
        synced_at: Utc::now(),
    });
    Ok(Some(Report {
        pulled: merged.differences(&local),
        pushed,
        settings,
    }))
}

/// GETs the server's settings, or PUTs only the changed keys, which keeps a change another client made in
/// the meantime.
async fn request(
    url: &str,
    token: &str,
    changes: Option<Map<String, Value>>,
) -> Result<SharedSettings> {
    let host = url.split('/').nth(2).unwrap_or(url).to_string();
    let mut request = match &changes {
        Some(changes) => crate::http().put(url).json(changes),
        None => crate::http().get(url),
    };
    request = request
        .bearer_auth(token)
        .header("Accept", "application/json")
        .timeout(Duration::from_secs(5));
    let response = request
        .send()
        .await
        .map_err(|e| Error::Sync(format!("{host}: {e}")))?;
    let status = response.status().as_u16();
    let body = response
        .bytes()
        .await
        .map_err(|e| Error::Sync(format!("{host}: {e}")))?;
    match status {
        200 => {
            let value: Value = serde_json::from_slice(&body)
                .map_err(|e| Error::Sync(format!("Unexpected response from {url}: {e}")))?;
            SharedSettings::from_json(&value["settings"])
                .map_err(|e| Error::Sync(format!("Unexpected response from {url}: {e}")))
        }
        401 => Err(Error::Sync("The server rejected syncToken.".into())),
        _ => {
            let message = String::from_utf8_lossy(&body[..body.len().min(300)])
                .trim()
                .to_string();
            Err(Error::Sync(format!("HTTP {status} from {url}: {message}")))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn settings(models: &[&str], merger: Merger) -> SharedSettings {
        let mut s = SharedSettings::from_config(&Config::default());
        s.models = models.iter().map(|m| m.to_string()).collect();
        s.merger = merger;
        s
    }

    #[test]
    fn a_local_change_survives_and_the_rest_comes_from_the_server() {
        let base = settings(&["a"], Merger::Codex);
        let local = settings(&["a", "b"], Merger::Codex);
        let remote = settings(&["a"], Merger::Claude);
        let merged = SharedSettings::merge(&local, &remote, &base);
        assert_eq!(merged.models, vec!["a", "b"]);
        assert_eq!(merged.merger, Merger::Claude);
        assert_eq!(merged.differences(&remote), vec!["models"]);
    }

    #[test]
    fn blank_strings_are_unset() {
        let value = serde_json::json!({"language": "", "context": "x", "merger": "off"});
        let s = SharedSettings::from_json(&value).unwrap();
        assert_eq!(s.language, None);
        assert_eq!(s.context.as_deref(), Some("x"));
        assert_eq!(serde_json::to_value(&s).unwrap()["language"], Value::Null);
    }
}

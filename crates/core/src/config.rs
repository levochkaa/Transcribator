//! `~/.config/transcribator/config.json`, shared by the CLI and the Mac menu bar app.

use std::collections::HashMap;
use std::path::PathBuf;

use chrono::{DateTime, TimeZone, Utc};
use serde::{Deserialize, Serialize};

use crate::error::{Error, Result};

/// Model that turns the raw transcripts into the final text.
#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
#[serde(rename_all = "lowercase")]
pub enum Merger {
    /// `codex exec`, billed to the ChatGPT subscription.
    #[default]
    Codex,
    /// `claude -p`, billed to the Claude subscription.
    Claude,
    /// Use the first model's transcript as is. Only that model runs.
    Off,
}

impl Merger {
    pub fn parse(name: &str) -> Option<Merger> {
        match name {
            "codex" => Some(Merger::Codex),
            "claude" => Some(Merger::Claude),
            "off" => Some(Merger::Off),
            _ => None,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Merger::Codex => "codex",
            Merger::Claude => "claude",
            Merger::Off => "off",
        }
    }
}

#[derive(Serialize, Deserialize, Clone, Copy, PartialEq, Eq, Debug, Default)]
#[serde(rename_all = "lowercase")]
pub enum Mode {
    /// Record, then transcribe with every enabled model and post-process.
    #[default]
    Batch,
    /// Stream to a live model and type the text while speaking.
    Live,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase", default)]
pub struct Config {
    pub mode: Mode,
    /// `.env` file with `OPENAI_API_KEY`. Used when the variable is not set in the environment.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub env_file: Option<String>,
    /// Enabled transcription models, queried in parallel. The first one is the fallback when the merge fails.
    pub models: Vec<String>,
    /// ISO-639-1 language hint, e.g. `ru`. `None` lets the models detect it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language: Option<String>,
    /// Hint sent to the transcription models. Vocabulary here can bias them toward wrong words; prefer `context`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub prompt: Option<String>,
    /// Vocabulary and context for the merge model only.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub context: Option<String>,
    pub live_model: String,
    /// `minimal`, `low`, `medium`, `high`, or `xhigh`. Higher waits for more audio before emitting text.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub live_delay: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub live_languages: Option<Vec<String>>,
    pub merger: Merger,
    pub codex_model: String,
    pub codex_effort: String,
    pub claude_model: String,
    pub claude_effort: String,
    /// Extra instructions appended to the merge prompt.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub merge_instructions: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub codex_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub claude_path: Option<String>,
    /// Global hotkey for the menu bar app, e.g. `opt+space`.
    pub hotkey: String,
    pub paste_result: bool,
    pub history_limit: i64,
    /// Transcribator server. With `syncToken`, the shared settings sync with it.
    #[serde(rename = "syncURL", skip_serializing_if = "Option::is_none")]
    pub sync_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sync_token: Option<String>,
    /// Keys this version does not know, kept so saving does not drop them.
    #[serde(flatten)]
    pub other: serde_json::Map<String, serde_json::Value>,
}

pub const DEFAULT_MODELS: [&str; 3] = ["gpt-transcribe", "gpt-4o-transcribe", "whisper-1"];
/// OpenAI API models offered as toggles, in the order they are queried.
const API_MODELS: [&str; 4] = [
    "gpt-transcribe",
    "gpt-4o-transcribe",
    "gpt-4o-mini-transcribe",
    "whisper-1",
];
/// Used when every enabled model is retired.
pub const FALLBACK_MODEL: &str = "gpt-transcribe";

impl Default for Config {
    fn default() -> Self {
        Config {
            mode: Mode::Batch,
            env_file: None,
            models: DEFAULT_MODELS.iter().map(|m| m.to_string()).collect(),
            language: None,
            prompt: None,
            context: None,
            live_model: "gpt-live-transcribe".into(),
            live_delay: Some("high".into()),
            live_languages: None,
            merger: Merger::Codex,
            codex_model: "gpt-6-luna".into(),
            codex_effort: "medium".into(),
            claude_model: "claude-haiku-5-5".into(),
            claude_effort: "low".into(),
            merge_instructions: None,
            codex_path: None,
            claude_path: None,
            hotkey: "opt+space".into(),
            paste_result: true,
            history_limit: 200,
            sync_url: None,
            sync_token: None,
            other: Default::default(),
        }
    }
}

/// Models OpenAI removes from the API, with the removal date. From that date they are skipped even when
/// enabled, so the config needs no edit. TODO: delete these models from the code after 2027-02-26.
pub fn retirement(model: &str) -> Option<DateTime<Utc>> {
    match model {
        "gpt-4o-transcribe" | "gpt-4o-mini-transcribe" | "whisper-1" => {
            Utc.with_ymd_and_hms(2027, 2, 26, 0, 0, 0).single()
        }
        _ => None,
    }
}

pub fn is_retired(model: &str) -> bool {
    retirement(model).is_some_and(|date| Utc::now() >= date)
}

/// Models offered as toggles, in the order they are queried; retired ones are left out.
pub fn known_models() -> Vec<String> {
    API_MODELS
        .iter()
        .map(|m| m.to_string())
        .chain(crate::extra::all().iter().map(|t| t.model().to_string()))
        .filter(|m| !is_retired(m))
        .collect()
}

/// Title of a model's toggle in the menu bar app.
pub fn title_of(model: &str) -> String {
    crate::extra::named(model)
        .and_then(|t| t.title())
        .unwrap_or(model)
        .to_string()
}

/// Enabled models that are not retired, or the fallback model when none remain.
pub fn active_models(models: &[String]) -> Vec<String> {
    let active: Vec<String> = models.iter().filter(|m| !is_retired(m)).cloned().collect();
    if active.is_empty() {
        vec![FALLBACK_MODEL.to_string()]
    } else {
        active
    }
}

impl Config {
    pub fn path() -> PathBuf {
        match std::env::var("TRANSCRIBATOR_CONFIG") {
            Ok(path) if !path.is_empty() => crate::expand_tilde(&path),
            _ => crate::home().join(".config/transcribator/config.json"),
        }
    }

    pub fn load() -> Result<Config> {
        let path = Self::path();
        let data = match std::fs::read(&path) {
            Ok(data) => data,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Config::default()),
            Err(e) => {
                return Err(Error::Config(format!(
                    "Cannot read {}: {e}",
                    path.display()
                )))
            }
        };
        Self::from_json(&data)
            .map_err(|e| Error::Config(format!("Cannot read {}: {e}", path.display())))
    }

    /// A `null` counts as a missing key, so it gets the default.
    pub fn from_json(data: &[u8]) -> serde_json::Result<Config> {
        let mut value: serde_json::Value = serde_json::from_slice(data)?;
        if let Some(object) = value.as_object_mut() {
            object.retain(|_, v| !v.is_null());
        }
        serde_json::from_value(value)
    }

    pub fn save(&self) -> Result<()> {
        let path = Self::path();
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        // Through a Value: its map is sorted, like the Mac app's encoder.
        let value = serde_json::to_value(self).map_err(|e| Error::Config(e.to_string()))?;
        let text =
            serde_json::to_string_pretty(&value).map_err(|e| Error::Config(e.to_string()))? + "\n";
        let temp = path.with_extension("json.tmp");
        std::fs::write(&temp, text)?;
        // The file can hold syncToken.
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&temp, std::fs::Permissions::from_mode(0o600))?;
        std::fs::rename(&temp, &path)?;
        Ok(())
    }

    pub fn active_models(&self) -> Vec<String> {
        active_models(&self.models)
    }

    /// The models a transcription queries: without a merge only the first transcript is used, so only the
    /// first model runs.
    pub fn queried_models(&self) -> Vec<String> {
        let mut models = self.active_models();
        if self.merger == Merger::Off {
            models.truncate(1);
        }
        models
    }

    pub fn merge_model(&self) -> &str {
        if self.merger == Merger::Claude {
            &self.claude_model
        } else {
            &self.codex_model
        }
    }

    pub fn set_merge_model(&mut self, model: String) {
        if self.merger == Merger::Claude {
            self.claude_model = model
        } else {
            self.codex_model = model
        }
    }

    pub fn set_merge_effort(&mut self, effort: String) {
        if self.merger == Merger::Claude {
            self.claude_effort = effort
        } else {
            self.codex_effort = effort
        }
    }

    pub fn api_key(&self) -> Result<String> {
        if let Ok(key) = std::env::var("OPENAI_API_KEY") {
            if !key.is_empty() {
                return Ok(key);
            }
        }
        let Some(env_file) = &self.env_file else {
            return Err(Error::Config(format!(
                "OPENAI_API_KEY is not set. Export it or set envFile in {}.",
                Self::path().display()
            )));
        };
        let path = crate::expand_tilde(env_file);
        let contents = std::fs::read_to_string(&path)
            .map_err(|_| Error::Config(format!("Cannot read envFile {}.", path.display())))?;
        match parse_env(&contents).remove("OPENAI_API_KEY") {
            Some(key) if !key.is_empty() => Ok(key),
            _ => Err(Error::Config(format!(
                "OPENAI_API_KEY is missing in {}.",
                path.display()
            ))),
        }
    }
}

pub fn parse_env(contents: &str) -> HashMap<String, String> {
    let mut result = HashMap::new();
    for raw in contents.lines() {
        let mut line = raw.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(rest) = line.strip_prefix("export ") {
            line = rest;
        }
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let mut value = value.trim();
        let bytes = value.as_bytes();
        if bytes.len() >= 2
            && bytes[0] == bytes[bytes.len() - 1]
            && (bytes[0] == b'"' || bytes[0] == b'\'')
        {
            value = &value[1..value.len() - 1];
        }
        result.insert(key.trim().to_string(), value.to_string());
    }
    result
}

/// `Some(s)` for a non-empty string, as the apps treat empty strings as unset.
pub fn non_empty(value: &Option<String>) -> Option<String> {
    value.as_ref().filter(|s| !s.is_empty()).cloned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_mac_apps_config_and_keeps_unknown_keys() {
        let json = br#"{"models":["gpt-transcribe","chatgpt-dictation"],"merger":"claude","syncURL":"https://x","syncToken":"t","liveDelay":null,"mode":"live","future":1}"#;
        let config = Config::from_json(json).unwrap();
        assert_eq!(config.merger, Merger::Claude);
        assert_eq!(config.mode, Mode::Live);
        assert_eq!(config.sync_url.as_deref(), Some("https://x"));
        assert_eq!(config.live_delay.as_deref(), Some("high"));
        assert_eq!(config.history_limit, 200);
        let back = serde_json::to_value(&config).unwrap();
        assert_eq!(back["future"], 1);
        assert_eq!(back["syncURL"], "https://x");
        assert!(back.get("language").is_none());
    }

    #[test]
    fn merge_off_queries_one_model() {
        let mut config = Config::default();
        assert_eq!(config.queried_models().len(), config.active_models().len());
        config.merger = Merger::Off;
        assert_eq!(
            config.queried_models(),
            vec![config.active_models()[0].clone()]
        );
    }

    #[test]
    fn env_values_lose_their_quotes() {
        let env = parse_env("# c\nexport OPENAI_API_KEY=\"sk-1\"\nB = 'x'\n");
        assert_eq!(env["OPENAI_API_KEY"], "sk-1");
        assert_eq!(env["B"], "x");
    }
}

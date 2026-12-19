//! Every enabled model transcribes the audio in parallel, then the merge builds the final text.

use std::path::Path;
use std::time::Instant;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

use crate::config::{Config, Merger};
use crate::error::{Error, Result};
use crate::merge::{MergeSettings, MergeUsage};

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq)]
pub struct Candidate {
    pub model: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub seconds: f64,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptionResult {
    pub source: String,
    pub text: String,
    pub candidates: Vec<Candidate>,
    /// Model that produced `text` from the candidates. `None` when the first candidate was used as is.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub merged_by: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub merge_error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub merge_seconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub merge_usage: Option<MergeUsage>,
    #[serde(with = "iso8601")]
    pub created_at: DateTime<Utc>,
}

/// ISO 8601 without fractions, as the Mac app's JSONEncoder writes dates.
pub mod iso8601 {
    use chrono::{DateTime, SecondsFormat, Utc};
    use serde::{Deserialize, Deserializer, Serializer};

    pub fn serialize<S: Serializer>(
        date: &DateTime<Utc>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&date.to_rfc3339_opts(SecondsFormat::Secs, true))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<DateTime<Utc>, D::Error> {
        let text = String::deserialize(deserializer)?;
        DateTime::parse_from_rfc3339(&text)
            .map(|d| d.with_timezone(&Utc))
            .map_err(serde::de::Error::custom)
    }
}

#[derive(Clone, Debug)]
pub enum Stage {
    Preparing,
    Transcribing { models: Vec<String> },
    Merging { model: String },
}

/// Transcribes `audio` with the config's models and merges the transcripts.
pub async fn run(
    config: &Config,
    audio: &Path,
    progress: &(dyn Fn(Stage) + Send + Sync),
) -> Result<TranscriptionResult> {
    let models = config.queried_models();
    // The API key is only needed when an API model runs.
    let api_key = if models.iter().any(|m| crate::extra::named(m).is_none()) {
        Some(config.api_key()?)
    } else {
        None
    };
    let work = WorkDir::new()?;

    progress(Stage::Preparing);
    let chunks = crate::audio::prepare(audio, &work.0).await?;

    progress(Stage::Transcribing {
        models: models.clone(),
    });
    let language = crate::config::non_empty(&config.language);
    let prompt = crate::config::non_empty(&config.prompt);
    let tasks = models.iter().map(|model| {
        let chunks = &chunks;
        let api_key = api_key.as_deref();
        let language = language.as_deref();
        let prompt = prompt.as_deref();
        let work_dir = work.0.join(model);
        async move {
            let start = Instant::now();
            let text = transcribe_chunks(model, chunks, api_key, language, prompt, &work_dir).await;
            let seconds = start.elapsed().as_secs_f64();
            match text {
                Ok(text) => Candidate {
                    model: model.clone(),
                    text: Some(text),
                    error: None,
                    seconds,
                },
                Err(error) => Candidate {
                    model: model.clone(),
                    text: None,
                    error: Some(error.to_string()),
                    seconds,
                },
            }
        }
    });
    let candidates = futures_util::future::join_all(tasks).await;
    if candidates.iter().all(|c| c.text.is_none()) {
        return Err(Error::AllModelsFailed(
            candidates.into_iter().filter_map(|c| c.error).collect(),
        ));
    }
    let result = TranscriptionResult {
        source: audio.display().to_string(),
        text: String::new(),
        candidates,
        merged_by: None,
        merge_error: None,
        merge_seconds: None,
        merge_usage: None,
        created_at: Utc::now(),
    };
    Ok(merge(&MergeSettings::from_config(config), result, progress).await)
}

async fn transcribe_chunks(
    model: &str,
    chunks: &[std::path::PathBuf],
    api_key: Option<&str>,
    language: Option<&str>,
    prompt: Option<&str>,
    work_dir: &Path,
) -> Result<String> {
    let mut parts = Vec::new();
    for chunk in chunks {
        let text = match crate::extra::named(model) {
            Some(extra) => extra.transcribe(chunk, language, work_dir).await?,
            None => {
                crate::openai::transcribe(
                    api_key.unwrap_or_default(),
                    chunk,
                    model,
                    language,
                    prompt,
                )
                .await?
            }
        };
        if !text.is_empty() {
            parts.push(text);
        }
    }
    Ok(parts.join("\n"))
}

/// Builds the final text from the candidates. Also re-merges a saved result with other settings.
pub async fn merge(
    settings: &MergeSettings,
    mut result: TranscriptionResult,
    progress: &(dyn Fn(Stage) + Send + Sync),
) -> TranscriptionResult {
    // Until the merge succeeds, the first model in the list with a non-empty transcript wins.
    result.text = result
        .candidates
        .iter()
        .find_map(|c| c.text.clone().filter(|t| !t.is_empty()))
        .unwrap_or_default();
    result.merged_by = None;
    result.merge_error = None;
    result.merge_seconds = None;
    result.merge_usage = None;
    if settings.merger == Merger::Off || result.text.is_empty() {
        return result;
    }
    progress(Stage::Merging {
        model: settings.model().to_string(),
    });
    let start = Instant::now();
    // Empty transcripts stay in: a model that heard nothing is evidence that the others hallucinated.
    let succeeded: Vec<Candidate> = result
        .candidates
        .iter()
        .filter(|c| c.text.is_some())
        .cloned()
        .collect();
    match crate::merge::run(settings, &succeeded).await {
        Ok(output) => {
            result.text = output.text;
            result.merge_usage = output.usage;
            result.merged_by = Some(settings.model().to_string());
        }
        Err(error) => result.merge_error = Some(error.to_string()),
    }
    result.merge_seconds = Some(start.elapsed().as_secs_f64());
    result
}

/// A temporary directory removed when dropped.
pub struct WorkDir(pub std::path::PathBuf);

impl WorkDir {
    pub fn new() -> Result<WorkDir> {
        let dir = std::env::temp_dir().join(format!("transcribator-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir)?;
        Ok(WorkDir(dir))
    }
}

impl Drop for WorkDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn results_round_trip_in_the_mac_apps_format() {
        let json = r#"{"candidates":[{"model":"gpt-transcribe","seconds":1.5,"text":"Привет"},{"error":"x: HTTP 500: y","model":"whisper-1","seconds":0.2}],"createdAt":"2026-12-19T15:30:00Z","mergeUsage":{"cachedInputTokens":1,"costUSD":0.001,"inputTokens":2,"outputTokens":3},"mergedBy":"claude-haiku-5-5","source":"/tmp/a.ogg","text":"Привет."}"#;
        let result: TranscriptionResult = serde_json::from_str(json).unwrap();
        assert_eq!(
            result.candidates[1].error.as_deref(),
            Some("x: HTTP 500: y")
        );
        let back = serde_json::to_value(&result).unwrap();
        assert_eq!(
            back,
            serde_json::from_str::<serde_json::Value>(json).unwrap()
        );
    }
}

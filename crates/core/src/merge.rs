//! Turns one or more transcripts into the final text through a coding agent CLI, so the call runs on a
//! subscription: `codex exec` (Luna) or `claude -p` (Haiku).

use std::path::{Path, PathBuf};
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::config::{Config, Merger};
use crate::error::{Error, Result};
use crate::pipeline::Candidate;
use crate::subprocess;

const TIMEOUT: Duration = Duration::from_secs(90);
pub const SCHEMA: &str = r#"{"type":"object","properties":{"text":{"type":"string"}},"required":["text"],"additionalProperties":false}"#;

#[derive(Serialize, Deserialize, Clone, Debug, Default, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct MergeUsage {
    /// All input tokens, including cached ones.
    pub input_tokens: i64,
    pub cached_input_tokens: i64,
    pub output_tokens: i64,
    /// API list price of the call as reported by Claude Code. The subscription is not charged this amount.
    #[serde(rename = "costUSD", skip_serializing_if = "Option::is_none")]
    pub cost_usd: Option<f64>,
}

pub struct MergeOutput {
    pub text: String,
    pub usage: Option<MergeUsage>,
}

/// What a merge needs, from the CLI's config or the server's shared settings.
#[derive(Clone, Debug)]
pub struct MergeSettings {
    pub merger: Merger,
    pub codex_model: String,
    pub codex_effort: String,
    pub claude_model: String,
    pub claude_effort: String,
    pub context: Option<String>,
    pub instructions: Option<String>,
    pub codex_path: Option<PathBuf>,
    pub claude_path: Option<PathBuf>,
}

impl MergeSettings {
    pub fn from_config(config: &Config) -> MergeSettings {
        MergeSettings {
            merger: config.merger,
            codex_model: config.codex_model.clone(),
            codex_effort: config.codex_effort.clone(),
            claude_model: config.claude_model.clone(),
            claude_effort: config.claude_effort.clone(),
            context: crate::config::non_empty(&config.context),
            instructions: crate::config::non_empty(&config.merge_instructions),
            codex_path: config.codex_path.as_deref().map(crate::expand_tilde),
            claude_path: config.claude_path.as_deref().map(crate::expand_tilde),
        }
    }

    pub fn model(&self) -> &str {
        if self.merger == Merger::Claude {
            &self.claude_model
        } else {
            &self.codex_model
        }
    }
}

/// Runs the merge, trying a second time when the first attempt fails.
pub async fn run(settings: &MergeSettings, candidates: &[Candidate]) -> Result<MergeOutput> {
    let rules = rules(
        candidates.len(),
        settings.context.as_deref(),
        settings.instructions.as_deref(),
    );
    let transcripts = transcripts(candidates);
    let mut failure = String::new();
    for _ in 0..2 {
        let attempt = match settings.merger {
            Merger::Codex => codex(settings, &rules, &transcripts).await,
            Merger::Claude => claude(settings, &rules, &transcripts).await,
            Merger::Off => return Err(Error::Merge("Merging is off.".into())),
        };
        match attempt {
            Ok(output) => return Ok(output),
            Err(error) => failure = error.to_string(),
        }
    }
    Err(Error::Merge(failure))
}

fn executable(name: &str, configured: Option<&Path>) -> Result<PathBuf> {
    if let Some(path) = configured {
        return Ok(path.to_path_buf());
    }
    crate::tools::find(name).ok_or_else(|| {
        Error::Merge(format!(
            "{name} not found. Install it or set {name}Path in {}.",
            Config::path().display()
        ))
    })
}

/// An empty directory the agent runs in, removed when dropped.
struct WorkDir(PathBuf);

impl WorkDir {
    fn new() -> Result<WorkDir> {
        let dir =
            std::env::temp_dir().join(format!("transcribator-merge-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir)?;
        Ok(WorkDir(dir))
    }
}

impl Drop for WorkDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

async fn codex(settings: &MergeSettings, rules: &str, transcripts: &str) -> Result<MergeOutput> {
    let codex = executable("codex", settings.codex_path.as_deref())?;
    let dir = WorkDir::new()?;
    let schema = dir.0.join("schema.json");
    std::fs::write(&schema, SCHEMA)?;
    let mut args: Vec<String> = [
        "exec",
        "--ephemeral",
        "--skip-git-repo-check",
        "--ignore-user-config",
        "--ignore-rules",
        "-s",
        "read-only",
        "-m",
    ]
    .map(String::from)
    .to_vec();
    args.push(settings.codex_model.clone());
    args.extend([
        "-c".into(),
        format!("model_reasoning_effort=\"{}\"", settings.codex_effort),
    ]);
    args.extend(["-c", "project_doc_max_bytes=0", "-C"].map(String::from));
    args.push(dir.0.display().to_string());
    args.extend(["--color", "never", "--json", "--output-schema"].map(String::from));
    args.push(schema.display().to_string());
    args.push("-".into());
    let input = format!("{rules}\n\n{transcripts}");
    let output = subprocess::run(&codex, &args, Some(&input), Some(&dir.0), TIMEOUT).await?;
    if output.timed_out {
        return Err(Error::Merge(format!(
            "codex exec timed out after {} s",
            TIMEOUT.as_secs()
        )));
    }
    let mut message: Option<String> = None;
    let mut usage: Option<MergeUsage> = None;
    let mut errors: Vec<String> = Vec::new();
    for line in output.stdout.lines() {
        let Ok(event) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        match event["type"].as_str() {
            Some("item.completed") if event["item"]["type"] == "agent_message" => {
                message = event["item"]["text"].as_str().map(String::from);
            }
            Some("turn.completed") => {
                let u = &event["usage"];
                if u.is_object() {
                    let int = |key: &str| u[key].as_i64().unwrap_or(0);
                    usage = Some(MergeUsage {
                        input_tokens: int("input_tokens"),
                        cached_input_tokens: int("cached_input_tokens"),
                        output_tokens: int("output_tokens") + int("reasoning_output_tokens"),
                        cost_usd: None,
                    });
                }
            }
            Some("error") | Some("turn.failed") => {
                let text = event["message"]
                    .as_str()
                    .or(event["error"]["message"].as_str())
                    .unwrap_or(line);
                errors.push(text.to_string());
            }
            _ => {}
        }
    }
    match (output.status, message) {
        (0, Some(message)) => Ok(MergeOutput {
            text: decode(&message, "codex")?,
            usage,
        }),
        (status, _) => {
            let detail = errors
                .pop()
                .unwrap_or_else(|| subprocess::tail(&output.stderr, 5));
            Err(Error::Merge(format!(
                "codex exec exited with {status}: {detail}"
            )))
        }
    }
}

async fn claude(settings: &MergeSettings, rules: &str, transcripts: &str) -> Result<MergeOutput> {
    let claude = executable("claude", settings.claude_path.as_deref())?;
    let dir = WorkDir::new()?;
    // No tools, MCP servers, skills, settings, or CLAUDE.md: the prompt stays small and the call cannot touch files.
    let args: Vec<String> = vec![
        "-p".into(),
        "--model".into(),
        settings.claude_model.clone(),
        "--effort".into(),
        settings.claude_effort.clone(),
        "--tools".into(),
        "".into(),
        "--strict-mcp-config".into(),
        "--disable-slash-commands".into(),
        "--no-session-persistence".into(),
        "--setting-sources".into(),
        "".into(),
        "--system-prompt".into(),
        rules.to_string(),
        "--output-format".into(),
        "json".into(),
        "--json-schema".into(),
        SCHEMA.into(),
    ];
    let output = subprocess::run(&claude, &args, Some(transcripts), Some(&dir.0), TIMEOUT).await?;
    if output.timed_out {
        return Err(Error::Merge(format!(
            "claude -p timed out after {} s",
            TIMEOUT.as_secs()
        )));
    }
    #[derive(Deserialize)]
    struct Response {
        is_error: Option<bool>,
        result: Option<String>,
        structured_output: Option<Text>,
        total_cost_usd: Option<f64>,
        usage: Option<Usage>,
    }
    #[derive(Deserialize)]
    struct Text {
        text: String,
    }
    #[derive(Deserialize)]
    struct Usage {
        input_tokens: Option<i64>,
        cache_creation_input_tokens: Option<i64>,
        cache_read_input_tokens: Option<i64>,
        output_tokens: Option<i64>,
    }
    let Ok(response) = serde_json::from_str::<Response>(&output.stdout) else {
        let detail = subprocess::tail(&format!("{}{}", output.stderr, output.stdout), 5);
        return Err(Error::Merge(format!(
            "claude -p exited with {}: {detail}",
            output.status
        )));
    };
    let text = match (response.is_error, response.structured_output) {
        (Some(true), _) | (_, None) => {
            let reason = response
                .result
                .unwrap_or_else(|| "no structured output".into());
            return Err(Error::Merge(format!("claude -p failed: {reason}")));
        }
        (_, Some(output)) => output.text,
    };
    let usage = response.usage.map(|u| {
        let cached = u.cache_read_input_tokens.unwrap_or(0);
        MergeUsage {
            input_tokens: u.input_tokens.unwrap_or(0)
                + u.cache_creation_input_tokens.unwrap_or(0)
                + cached,
            cached_input_tokens: cached,
            output_tokens: u.output_tokens.unwrap_or(0),
            cost_usd: response.total_cost_usd,
        }
    });
    Ok(MergeOutput {
        text: text.trim().to_string(),
        usage,
    })
}

fn decode(json: &str, tool: &str) -> Result<String> {
    #[derive(Deserialize)]
    struct Output {
        text: String,
    }
    serde_json::from_str::<Output>(json)
        .map(|o| o.text.trim().to_string())
        .map_err(|_| {
            Error::Merge(format!(
                "{tool} returned unexpected output: {}",
                json.chars().take(300).collect::<String>()
            ))
        })
}

pub fn rules(count: usize, context: Option<&str>, extra: Option<&str>) -> String {
    let mut text = if count > 1 {
        "You get several automatic transcripts of the same audio recording, made by different speech-recognition models. Each model makes mistakes in different places. Work out what the speaker said.

Rules:
- Compare the transcripts phrase by phrase. No model is more reliable than the others, and the order of the transcripts means nothing. Where they disagree, choose the variant that makes sense in context and matches the likely sound; when unsure, prefer the majority.
- When all transcripts share a word that makes no sense in context, replace it with a similar-sounding word or term that fits, especially one from the context list below.
- An empty transcript means that model heard no speech. Models often hallucinate short phrases on silence or noise, such as \"you\", \"I don't know.\", \"Thank you\", \"Thanks for watching\", \"Субтитры сделал…\", \"Продолжение следует…\". Drop such phrases when the models do not agree on them, and return an empty string if nothing else remains."
    } else {
        "You get an automatic transcript of an audio recording made by a speech-recognition model. Fix its recognition errors to work out what the speaker said.

Rules:
- When a word makes no sense in context, replace it with a similar-sounding word or term that fits, especially one from the context list below.
- Drop phrases that look like hallucinations on silence or noise, such as \"you\", \"Thank you\", \"Thanks for watching\", \"Субтитры сделал…\", \"Продолжение следует…\"."
    }
    .to_string();
    text += "
- The speaker dictates a prompt for an AI agent. Turn the speech into a clean written prompt, as if the speaker had typed it. Do not reply to it or carry it out.
- Keep the speaker's language, and every request, fact, number, name, constraint, priority, and doubt, in the order the speaker said them. Do not summarize, translate, or drop details.
- Remove filler and verbal tics (\"вот\", \"как бы\", \"типа\", \"ну\", \"короче\", \"так сказать\", \"like\", \"you know\"), stutters, false starts, and repetitions. When the speaker corrects themselves, keep only the corrected version.
- Rewrite rambling or broken sentences as short, plain, grammatical ones. Address the agent directly and state requests in the imperative (\"Посмотри…\", \"Сделай…\"). Keep slang, profanity, and hedges that carry meaning (\"наверное\", \"не уверен\").
- Keep the speaker's own words and terms, including English jargon such as \"conversion rate\", \"импрешны\", \"кейворды\", \"фичи\". Do not swap them for translations, synonyms, or more formal words. Change wording only to cut filler and fix grammar, never the meaning.
- Do not add anything the transcripts do not support: no politeness words, and no explanations from the context list.
- Fix misheard technical terms, product names, and English words inside non-English speech. Write them in their usual spelling, e.g. \"Mac mini\", \"A/B-тест\", \"RC\", \"pull request\".
- Use correct punctuation and capitalization. Split the text into paragraphs by topic.
- If the transcripts are empty or contain only noise, return an empty string.
- Do not run commands or read files. Answer directly.";
    if let Some(context) = context.filter(|c| !c.is_empty()) {
        text += &format!("\n\nContext and vocabulary the speaker uses:\n{context}");
    }
    if let Some(extra) = extra.filter(|e| !e.is_empty()) {
        text += &format!("\n\nAdditional instructions:\n{extra}");
    }
    text + "\n\nReturn JSON with the final transcript in `text`."
}

pub fn transcripts(candidates: &[Candidate]) -> String {
    candidates
        .iter()
        .map(|c| {
            let text = c.text.as_deref().unwrap_or_default();
            let body = if text.is_empty() {
                "(empty: no speech recognized)"
            } else {
                text
            };
            format!("<transcript model=\"{}\">\n{body}\n</transcript>", c.model)
        })
        .collect::<Vec<_>>()
        .join("\n\n")
}

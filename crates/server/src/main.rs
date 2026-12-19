//! HTTP server for Transcribator on a VPS: POST /transcribe with audio, get the final text back.
//! It runs the same pipeline as the CLI: transcription models in parallel, then post-processing through
//! `codex exec` (Luna) or `claude -p` (Haiku) on the server's subscription login. The shared settings live in
//! a JSON file that the Mac app and the iPhone app read and change through /settings.

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Instant;

use axum::body::Body;
use axum::extract::{Request, State};
use axum::http::{header, HeaderMap, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use serde::Serialize;
use serde_json::{json, Map, Value};
use tokio::sync::Mutex;
use transcribator_core::config::{self, Merger};
use transcribator_core::merge::MergeSettings;
use transcribator_core::pipeline::WorkDir;
use transcribator_core::sync::SharedSettings;
use transcribator_core::{audio, extra, openai, Candidate};

/// The transcription API rejects files over 25 MB, and there is no ffmpeg here to split them.
const MAX_BYTES: usize = 25 * 1024 * 1024;

struct ServerConfig {
    token: String,
    /// Optional: only the OpenAI API models need it.
    api_key: Option<String>,
    codex_path: PathBuf,
    codex_auth_file: PathBuf,
    claude_path: PathBuf,
    settings_file: PathBuf,
    history_dir: PathBuf,
    history_limit: usize,
}

fn tool(name: &str, configured: Option<String>) -> PathBuf {
    if let Some(path) = configured.filter(|p| !p.is_empty()) {
        return path.into();
    }
    let home = transcribator_core::home();
    [
        home.join(".local/bin").join(name),
        PathBuf::from("/usr/local/bin").join(name),
        PathBuf::from("/usr/bin").join(name),
    ]
    .into_iter()
    .find(|p| p.exists())
    .unwrap_or_else(|| name.into())
}

impl ServerConfig {
    fn from_env() -> ServerConfig {
        let env = |key: &str| std::env::var(key).ok().filter(|v| !v.is_empty());
        let Some(token) = env("TRANSCRIBATOR_TOKEN") else {
            eprintln!("TRANSCRIBATOR_TOKEN must be set.");
            std::process::exit(1);
        };
        let codex_home = env("CODEX_HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| transcribator_core::home().join(".codex"));
        ServerConfig {
            token,
            api_key: env("OPENAI_API_KEY"),
            codex_path: tool("codex", env("CODEX_PATH")),
            codex_auth_file: codex_home.join("auth.json"),
            claude_path: tool("claude", env("CLAUDE_PATH")),
            settings_file: env("SETTINGS_FILE")
                .unwrap_or_else(|| "/var/lib/transcribator/settings.json".into())
                .into(),
            history_dir: env("HISTORY_DIR")
                .unwrap_or_else(|| "/var/lib/transcribator/history".into())
                .into(),
            history_limit: env("HISTORY_LIMIT")
                .and_then(|v| v.parse().ok())
                .unwrap_or(200),
        }
    }
}

struct Stored {
    settings: SharedSettings,
    updated_at: Option<String>,
}

struct AppState {
    config: ServerConfig,
    stored: Mutex<Stored>,
    claude_login: Mutex<Option<(Instant, bool)>>,
}

struct HttpError(StatusCode, String);

impl HttpError {
    fn new(status: u16, message: impl Into<String>) -> HttpError {
        HttpError(
            StatusCode::from_u16(status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR),
            message.into(),
        )
    }
}

impl IntoResponse for HttpError {
    fn into_response(self) -> Response {
        send(self.0, self.1, "text/plain; charset=utf-8")
    }
}

fn send(status: StatusCode, body: impl Into<Body>, content_type: &str) -> Response {
    Response::builder()
        .status(status)
        .header(header::CONTENT_TYPE, content_type)
        .header(header::CACHE_CONTROL, "no-store")
        .body(body.into())
        .expect("response")
}

fn send_json(value: &impl Serialize) -> Response {
    send(
        StatusCode::OK,
        serde_json::to_string(value).expect("JSON"),
        "application/json; charset=utf-8",
    )
}

// MARK: - Settings shared with the Mac and iPhone apps

fn default_settings() -> SharedSettings {
    let mut settings = SharedSettings::from_config(&config::Config::default());
    settings.models = extra::server_default_models();
    settings
}

const OPTIONAL_KEYS: [&str; 4] = ["language", "prompt", "context", "mergeInstructions"];
const REQUIRED_KEYS: [&str; 4] = ["codexModel", "codexEffort", "claudeModel", "claudeEffort"];

/// Checks a partial settings object and returns only the known keys, normalized.
fn valid_settings(input: &Value) -> Result<Map<String, Value>, HttpError> {
    let Some(object) = input.as_object() else {
        return Err(HttpError::new(400, "Settings must be a JSON object."));
    };
    let mut result = Map::new();
    for (key, value) in object {
        if key == "models" {
            let models: Option<Vec<String>> =
                value.as_array().filter(|a| !a.is_empty()).and_then(|a| {
                    a.iter()
                        .map(|m| {
                            m.as_str()
                                .map(str::trim)
                                .filter(|m| !m.is_empty())
                                .map(String::from)
                        })
                        .collect()
                });
            let Some(models) = models else {
                return Err(HttpError::new(
                    400,
                    "models must be a non-empty array of model names.",
                ));
            };
            let mut unique: Vec<String> = Vec::new();
            for model in models {
                if !unique.contains(&model) {
                    unique.push(model);
                }
            }
            result.insert(key.clone(), json!(unique));
        } else if key == "merger" {
            if !matches!(value.as_str(), Some("codex" | "claude" | "off")) {
                return Err(HttpError::new(400, "merger must be codex, claude, or off."));
            }
            result.insert(key.clone(), value.clone());
        } else if OPTIONAL_KEYS.contains(&key.as_str()) {
            if !value.is_null() && !value.is_string() {
                return Err(HttpError::new(
                    400,
                    format!("{key} must be a string or null."),
                ));
            }
            let text = value.as_str().map(str::trim).filter(|s| !s.is_empty());
            result.insert(key.clone(), text.map(|t| json!(t)).unwrap_or(Value::Null));
        } else if REQUIRED_KEYS.contains(&key.as_str()) {
            let Some(text) = value.as_str().map(str::trim).filter(|s| !s.is_empty()) else {
                return Err(HttpError::new(
                    400,
                    format!("{key} must be a non-empty string."),
                ));
            };
            result.insert(key.clone(), json!(text));
        }
    }
    Ok(result)
}

fn apply(settings: &SharedSettings, changes: &Map<String, Value>) -> SharedSettings {
    let mut value = serde_json::to_value(settings).expect("settings serialize");
    for (key, change) in changes {
        value[key] = change.clone();
    }
    SharedSettings::from_json(&value).expect("valid settings")
}

async fn load_settings(config: &ServerConfig) -> Stored {
    let mut stored = Stored {
        settings: default_settings(),
        updated_at: None,
    };
    match tokio::fs::read(&config.settings_file).await {
        Ok(data) => {
            let parsed: Result<Value, String> =
                serde_json::from_slice(&data).map_err(|e| e.to_string());
            match parsed.and_then(|v| {
                valid_settings(&v["settings"])
                    .map(|c| (c, v))
                    .map_err(|e| e.1)
            }) {
                Ok((changes, value)) => {
                    stored.settings = apply(&stored.settings, &changes);
                    stored.updated_at = value["updatedAt"].as_str().map(String::from);
                }
                Err(error) => eprintln!("settings: {error}; using defaults"),
            }
        }
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
            eprintln!("settings: {error}; using defaults")
        }
        Err(_) => {}
    }
    stored
}

async fn save_settings(state: &AppState, changes: &Map<String, Value>) -> Result<(), HttpError> {
    let mut stored = state.stored.lock().await;
    stored.settings = apply(&stored.settings, changes);
    stored.updated_at =
        Some(chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true));
    let file = &state.config.settings_file;
    if let Some(dir) = file.parent() {
        tokio::fs::create_dir_all(dir)
            .await
            .map_err(|e| HttpError::new(500, e.to_string()))?;
    }
    let body = serde_json::to_string_pretty(
        &json!({ "settings": stored.settings, "updatedAt": stored.updated_at }),
    )
    .expect("JSON");
    let temp = file.with_extension("json.tmp");
    tokio::fs::write(&temp, body)
        .await
        .map_err(|e| HttpError::new(500, e.to_string()))?;
    tokio::fs::rename(&temp, file)
        .await
        .map_err(|e| HttpError::new(500, e.to_string()))?;
    Ok(())
}

/// `claude auth status` takes a second or two, so its answer is cached for five minutes.
async fn claude_logged_in(state: &AppState) -> bool {
    let mut cache = state.claude_login.lock().await;
    if let Some((checked, logged_in)) = *cache {
        if checked.elapsed().as_secs() < 300 {
            return logged_in;
        }
    }
    let args = vec!["auth".to_string(), "status".to_string()];
    let result = transcribator_core::subprocess::run(
        &state.config.claude_path,
        &args,
        Some(""),
        Some(&std::env::temp_dir()),
        std::time::Duration::from_secs(20),
    )
    .await;
    let logged_in = result
        .ok()
        .and_then(|o| serde_json::from_str::<Value>(&o.stdout).ok())
        .is_some_and(|v| v["loggedIn"] == true);
    *cache = Some((Instant::now(), logged_in));
    logged_in
}

fn option(id: &str, available: bool, note: Option<String>) -> Value {
    json!({ "id": id, "available": available, "note": if available { None } else { note } })
}

async fn settings_response(state: &AppState) -> Value {
    let (settings, updated_at) = {
        let stored = state.stored.lock().await;
        (stored.settings.clone(), stored.updated_at.clone())
    };
    let known = config::known_models();
    let active = config::active_models(&settings.models);
    let models: Vec<Value> = known
        .iter()
        .chain(active.iter().filter(|m| !known.contains(m)))
        .map(|id| match extra::named(id) {
            Some(extra) => {
                let note = extra.unavailable();
                option(id, note.is_none(), note)
            }
            None => option(
                id,
                state.config.api_key.is_some(),
                Some("OPENAI_API_KEY is not set on the server.".into()),
            ),
        })
        .collect();
    let codex = state.config.codex_auth_file.exists() && state.config.codex_path.exists();
    let mergers = vec![
        option("codex", codex, Some("No Codex login on the server.".into())),
        option(
            "claude",
            claude_logged_in(state).await,
            Some("Claude Code is not logged in on the server.".into()),
        ),
        option("off", true, None),
    ];
    // The apps see the models actually queried, so a retired one drops out of the settings on their next change.
    let mut shown = serde_json::to_value(&settings).expect("settings serialize");
    shown["models"] = json!(active);
    json!({ "settings": shown, "updatedAt": updated_at, "options": { "models": models, "mergers": mergers } })
}

// MARK: - Audio

async fn read_body(body: Body, limit: usize) -> Result<bytes::Bytes, HttpError> {
    axum::body::to_bytes(body, limit).await.map_err(|_| {
        let mb = (limit as f64 / 1024.0 / 1024.0).round().max(1.0);
        HttpError::new(413, format!("The request body is larger than {mb} MB."))
    })
}

struct Audio {
    data: bytes::Bytes,
    ext: &'static str,
}

async fn read_audio(headers: &HeaderMap, body: Body) -> Result<Audio, HttpError> {
    let mut data = read_body(body, MAX_BYTES).await?;
    let mut content_type = headers
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or_default()
        .to_string();
    // Accept multipart forms too: Shortcuts sends them when the request body type is Form.
    if content_type.starts_with("multipart/form-data") {
        let boundary = multer::parse_boundary(&content_type)
            .map_err(|_| HttpError::new(400, "The form has no boundary."))?;
        let stream = futures_util::stream::once(async move { Ok::<_, std::io::Error>(data) });
        let mut form = multer::Multipart::new(stream, boundary);
        let mut found = None;
        while let Some(field) = form
            .next_field()
            .await
            .map_err(|e| HttpError::new(400, format!("Bad form: {e}")))?
        {
            let is_file = field.file_name().is_some() || field.name() == Some("file");
            let named_file = field.name() == Some("file");
            let field_type = field
                .content_type()
                .map(|m| m.to_string())
                .unwrap_or_default();
            if is_file {
                let bytes = field
                    .bytes()
                    .await
                    .map_err(|e| HttpError::new(400, format!("Bad form: {e}")))?;
                if named_file || found.is_none() {
                    found = Some((bytes, field_type));
                }
                if named_file {
                    break;
                }
            }
        }
        let Some((bytes, field_type)) = found else {
            return Err(HttpError::new(400, "The form has no audio file."));
        };
        data = bytes;
        content_type = field_type;
    }
    if data.len() < 16 {
        return Err(HttpError::new(400, "No audio in the request body."));
    }
    let ext = audio::detect_extension(&data, &content_type).map_err(|m| HttpError::new(415, m))?;
    Ok(Audio { data, ext })
}

// MARK: - Pipeline

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Transcript {
    model: String,
    text: Option<String>,
    error: Option<String>,
    ms: u128,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Outcome {
    text: String,
    merged: bool,
    merger: Option<String>,
    merge_ms: Option<u128>,
    merge_error: Option<String>,
    transcripts: Vec<Transcript>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ms: Option<u128>,
}

async fn transcribe_one(
    state: &AppState,
    file: &Path,
    work: &Path,
    model: &str,
    language: Option<&str>,
    prompt: Option<&str>,
) -> Transcript {
    let start = Instant::now();
    let text = match extra::named(model) {
        Some(extra) => extra
            .transcribe(file, language, &work.join(model))
            .await
            .map_err(|e| e.to_string()),
        None => match &state.config.api_key {
            None => Err(format!("{model}: OPENAI_API_KEY is not set on the server.")),
            Some(key) => openai::transcribe(key, file, model, language, prompt)
                .await
                .map_err(|e| e.to_string()),
        },
    };
    let ms = start.elapsed().as_millis();
    match text {
        Ok(text) => Transcript {
            model: model.into(),
            text: Some(text),
            error: None,
            ms,
        },
        Err(error) => Transcript {
            model: model.into(),
            text: None,
            error: Some(error),
            ms,
        },
    }
}

async fn pipeline(
    state: &AppState,
    audio: &Audio,
    language: Option<String>,
    merge_enabled: bool,
) -> Result<Outcome, HttpError> {
    let settings = state.stored.lock().await.settings.clone();
    let merging = merge_enabled && settings.merger != Merger::Off;
    let mut models = config::active_models(&settings.models);
    // Without a merge only the first transcript is used, so only the first model runs.
    if !merging {
        models.truncate(1);
    }
    let work = WorkDir::new().map_err(|e| HttpError::new(500, e.to_string()))?;
    let file = work.0.join(format!("audio.{}", audio.ext));
    tokio::fs::write(&file, &audio.data)
        .await
        .map_err(|e| HttpError::new(500, e.to_string()))?;
    let language = language.as_deref();
    let prompt = settings.prompt.as_deref();
    let transcripts: Vec<Transcript> = futures_util::future::join_all(
        models
            .iter()
            .map(|m| transcribe_one(state, &file, &work.0, m, language, prompt)),
    )
    .await;
    if transcripts.iter().all(|t| t.text.is_none()) {
        let errors: Vec<String> = transcripts.iter().filter_map(|t| t.error.clone()).collect();
        return Err(HttpError::new(
            502,
            format!("All transcription models failed:\n{}", errors.join("\n")),
        ));
    }
    // Until the merge succeeds, the first model in the list with a non-empty transcript wins.
    let first = transcripts
        .iter()
        .find_map(|t| t.text.clone().filter(|t| !t.is_empty()))
        .unwrap_or_default();
    let mut outcome = Outcome {
        text: first,
        merged: false,
        merger: None,
        merge_ms: None,
        merge_error: None,
        transcripts,
        ms: None,
    };
    if !merging || outcome.text.is_empty() {
        return Ok(outcome);
    }
    let merge_settings = MergeSettings {
        merger: settings.merger,
        codex_model: settings.codex_model.clone(),
        codex_effort: settings.codex_effort.clone(),
        claude_model: settings.claude_model.clone(),
        claude_effort: settings.claude_effort.clone(),
        context: settings.context.clone(),
        instructions: settings.merge_instructions.clone(),
        codex_path: Some(state.config.codex_path.clone()),
        claude_path: Some(state.config.claude_path.clone()),
    };
    // Empty transcripts stay in: a model that heard nothing is evidence that the others hallucinated.
    let candidates: Vec<Candidate> = outcome
        .transcripts
        .iter()
        .filter(|t| t.text.is_some())
        .map(|t| Candidate {
            model: t.model.clone(),
            text: t.text.clone(),
            error: None,
            seconds: t.ms as f64 / 1000.0,
        })
        .collect();
    let start = Instant::now();
    match transcribator_core::merge::run(&merge_settings, &candidates).await {
        Ok(output) => {
            outcome.text = output.text;
            outcome.merged = true;
            outcome.merger = Some(merge_settings.model().to_string());
        }
        Err(error) => outcome.merge_error = Some(error.to_string()),
    }
    outcome.merge_ms = Some(start.elapsed().as_millis());
    Ok(outcome)
}

async fn save_history(state: &AppState, audio: &Audio, outcome: &Outcome) {
    let dir = &state.config.history_dir;
    let stamp = chrono::Utc::now()
        .to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
        .replace([':', '.'], "-");
    let entry = dir.join(format!(
        "{stamp}-{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let result = async {
        tokio::fs::create_dir_all(&entry).await?;
        tokio::fs::write(entry.join(format!("audio.{}", audio.ext)), &audio.data).await?;
        tokio::fs::write(
            entry.join("result.json"),
            serde_json::to_string_pretty(outcome).expect("JSON"),
        )
        .await?;
        let mut names = Vec::new();
        let mut entries = tokio::fs::read_dir(dir).await?;
        while let Some(e) = entries.next_entry().await? {
            names.push(e.file_name());
        }
        names.sort();
        names.reverse();
        for old in names.into_iter().skip(state.config.history_limit) {
            let _ = tokio::fs::remove_dir_all(dir.join(old)).await;
        }
        std::io::Result::Ok(())
    };
    if let Err(error) = result.await {
        eprintln!("history: {error}");
    }
}

// MARK: - HTTP

fn authorized(state: &AppState, headers: &HeaderMap) -> bool {
    use subtle::ConstantTimeEq;
    let given = headers
        .get(header::AUTHORIZATION)
        .map(|v| v.as_bytes())
        .unwrap_or_default();
    let expected = format!("Bearer {}", state.config.token);
    given.len() == expected.len() && bool::from(given.ct_eq(expected.as_bytes()))
}

async fn handle(State(state): State<Arc<AppState>>, request: Request) -> Response {
    match route(&state, request).await {
        Ok(response) => response,
        Err(HttpError(status, message)) => {
            if status.is_server_error() {
                eprintln!("{status}: {message}");
            }
            send(status, message, "text/plain; charset=utf-8")
        }
    }
}

async fn route(state: &AppState, request: Request) -> Result<Response, HttpError> {
    let (parts, body) = request.into_parts();
    let path = parts.uri.path();
    let query: Map<String, Value> = parts
        .uri
        .query()
        .map(|q| {
            q.split('&')
                .filter_map(|pair| pair.split_once('=').or(Some((pair, ""))))
                .map(|(k, v)| (decode(k), json!(decode(v))))
                .collect()
        })
        .unwrap_or_default();
    let param = |key: &str| query.get(key).and_then(|v| v.as_str()).map(String::from);

    if parts.method == Method::GET && path == "/health" {
        return Ok(send(StatusCode::OK, "ok", "text/plain; charset=utf-8"));
    }
    if path == "/settings" {
        if !authorized(state, &parts.headers) {
            return Err(HttpError::new(401, "Unauthorized."));
        }
        if parts.method == Method::PUT {
            let data = read_body(body, 64 * 1024).await?;
            let changes: Value = serde_json::from_slice(&data)
                .map_err(|_| HttpError::new(400, "Body must be JSON."))?;
            let changes = valid_settings(&changes)?;
            save_settings(state, &changes).await?;
            let keys: Vec<&str> = changes.keys().map(String::as_str).collect();
            println!("settings: {} changed", keys.join(", "));
        } else if parts.method != Method::GET {
            return Err(HttpError::new(405, "Use GET or PUT."));
        }
        return Ok(send_json(&settings_response(state).await));
    }
    if path != "/transcribe" {
        return Err(HttpError::new(404, "Not found."));
    }
    if parts.method != Method::POST {
        return Err(HttpError::new(405, "Use POST."));
    }
    if !authorized(state, &parts.headers) {
        return Err(HttpError::new(401, "Unauthorized."));
    }
    let audio = read_audio(&parts.headers, body).await?;
    let language = match param("language").filter(|l| !l.is_empty()) {
        Some(language) => Some(language),
        None => state.stored.lock().await.settings.language.clone(),
    };
    let merge_enabled =
        param("merge").is_none_or(|flag| !["0", "false", "off"].contains(&flag.as_str()));
    let start = Instant::now();
    let mut outcome = pipeline(state, &audio, language, merge_enabled).await?;
    outcome.ms = Some(start.elapsed().as_millis());
    let summary: Vec<String> = outcome
        .transcripts
        .iter()
        .map(|t| {
            format!(
                "{} {} ms{}",
                t.model,
                t.ms,
                if t.error.is_some() { " failed" } else { "" }
            )
        })
        .collect();
    let merge = if outcome.merged {
        format!("{} ms", outcome.merge_ms.unwrap_or_default())
    } else {
        outcome
            .merge_error
            .clone()
            .unwrap_or_else(|| "skipped".into())
    };
    println!(
        "{} B {}: {}; merge {merge}; total {} ms",
        audio.data.len(),
        audio.ext,
        summary.join(", "),
        outcome.ms.unwrap_or_default()
    );
    save_history(state, &audio, &outcome).await;

    let accept = parts
        .headers
        .get(header::ACCEPT)
        .and_then(|v| v.to_str().ok())
        .unwrap_or_default();
    if param("format").as_deref() == Some("json") || accept.contains("application/json") {
        Ok(send_json(&outcome))
    } else {
        Ok(send(
            StatusCode::OK,
            outcome.text,
            "text/plain; charset=utf-8",
        ))
    }
}

/// Percent-decoding for query parameters, with `+` as a space.
fn decode(text: &str) -> String {
    let bytes = text.replace('+', " ").into_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(byte) =
                u8::from_str_radix(std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or(""), 16)
            {
                out.push(byte);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[tokio::main]
async fn main() {
    let config = ServerConfig::from_env();
    let host = std::env::var("HOST")
        .ok()
        .filter(|h| !h.is_empty())
        .unwrap_or_else(|| "127.0.0.1".into());
    let port: u16 = std::env::var("PORT")
        .ok()
        .and_then(|p| p.parse().ok())
        .unwrap_or(8796);
    let stored = load_settings(&config).await;
    let models = config::active_models(&stored.settings.models).join(", ");
    let merger = stored.settings.merger.name();
    let state = Arc::new(AppState {
        config,
        stored: Mutex::new(stored),
        claude_login: Mutex::new(None),
    });
    let app = axum::Router::new().fallback(handle).with_state(state);
    let address: SocketAddr = format!("{host}:{port}").parse().unwrap_or_else(|e| {
        eprintln!("bad HOST/PORT: {e}");
        std::process::exit(1);
    });
    let listener = tokio::net::TcpListener::bind(address)
        .await
        .unwrap_or_else(|e| {
            eprintln!("cannot listen on {address}: {e}");
            std::process::exit(1);
        });
    println!("Listening on {address}; models {models}; merger {merger}");
    axum::serve(listener, app).await.expect("server");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn settings_are_checked_like_the_node_server() {
        let ok = valid_settings(
            &json!({"models": [" a ", "a", "b"], "language": "  ", "codexModel": " m ", "x": 1}),
        )
        .ok()
        .unwrap();
        assert_eq!(ok["models"], json!(["a", "b"]));
        assert_eq!(ok["language"], Value::Null);
        assert_eq!(ok["codexModel"], "m");
        assert!(!ok.contains_key("x"));
        assert!(valid_settings(&json!({"models": []})).is_err());
        assert!(valid_settings(&json!({"merger": "x"})).is_err());
        assert!(valid_settings(&json!({"claudeEffort": ""})).is_err());
        assert!(valid_settings(&json!([1])).is_err());
    }

    #[test]
    fn query_values_are_decoded() {
        assert_eq!(decode("ru%2Den+x"), "ru-en x");
    }
}

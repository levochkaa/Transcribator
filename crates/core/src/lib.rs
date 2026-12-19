//! Transcribator's pipeline, shared by the CLI and the server: every enabled transcription model runs in
//! parallel, then `codex exec` (Luna) or `claude -p` (Haiku) turns the transcripts into the final text on the
//! user's subscription.

pub mod audio;
pub mod config;
pub mod error;
pub mod extra;
pub mod history;
pub mod live;
pub mod merge;
pub mod openai;
pub mod pipeline;
pub mod subprocess;
pub mod sync;
pub mod tools;

#[cfg(transcribator_private)]
mod private;

pub use config::{Config, Merger, Mode};
pub use error::{Error, Result};
pub use pipeline::{Candidate, Stage, TranscriptionResult};

/// One HTTP client for every request, so connections are reused.
pub fn http() -> &'static reqwest::Client {
    static CLIENT: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();
    CLIENT.get_or_init(|| {
        reqwest::Client::builder()
            .user_agent(concat!("transcribator/", env!("CARGO_PKG_VERSION")))
            .build()
            .expect("HTTP client")
    })
}

/// `~/…` to an absolute path.
pub fn expand_tilde(path: &str) -> std::path::PathBuf {
    match path.strip_prefix("~/") {
        Some(rest) => home().join(rest),
        None if path == "~" => home(),
        None => std::path::PathBuf::from(path),
    }
}

pub fn home() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(Into::into)
        .unwrap_or_else(|| "/".into())
}

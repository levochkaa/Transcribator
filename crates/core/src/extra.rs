//! Transcription models that are not OpenAI API models and need no API key.
//!
//! The public repo has none. A git-ignored `src/private/mod.rs` (a symlink to `private/rust`) can add some
//! through `private::transcribers()`; build.rs compiles it in when it exists.

use std::future::Future;
use std::path::Path;
use std::pin::Pin;

use crate::error::Result;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

pub trait ExtraTranscriber: Send + Sync {
    fn model(&self) -> &str;
    /// Title of the model's toggle in the menu bar app. The model name when `None`.
    fn title(&self) -> Option<&str> {
        None
    }
    /// A note for the apps when the model cannot run here (no login), else `None`.
    fn unavailable(&self) -> Option<String> {
        None
    }
    /// Transcribes one audio file; temporary files go to `work_dir`.
    fn transcribe<'a>(
        &'a self,
        file: &'a Path,
        language: Option<&'a str>,
        work_dir: &'a Path,
    ) -> BoxFuture<'a, Result<String>>;
}

pub fn all() -> &'static [Box<dyn ExtraTranscriber>] {
    static ALL: std::sync::OnceLock<Vec<Box<dyn ExtraTranscriber>>> = std::sync::OnceLock::new();
    ALL.get_or_init(|| {
        #[cfg(transcribator_private)]
        {
            crate::private::transcribers()
        }
        #[cfg(not(transcribator_private))]
        {
            Vec::new()
        }
    })
}

pub fn named(model: &str) -> Option<&'static dyn ExtraTranscriber> {
    all()
        .iter()
        .find(|t| t.model() == model)
        .map(|t| t.as_ref())
}

/// Models the server enables before anyone changes its settings.
pub fn server_default_models() -> Vec<String> {
    #[cfg(transcribator_private)]
    {
        crate::private::server_default_models()
    }
    #[cfg(not(transcribator_private))]
    {
        vec![crate::config::FALLBACK_MODEL.to_string()]
    }
}

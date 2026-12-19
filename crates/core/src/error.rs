#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Config(String),
    #[error("{model}: HTTP {status}: {message}")]
    Api {
        model: String,
        status: u16,
        message: String,
    },
    /// A request that never got an HTTP answer: DNS, connection, timeout.
    #[error("{model}: {message}")]
    Network { model: String, message: String },
    #[error("{0}")]
    Merge(String),
    #[error("{0}")]
    Audio(String),
    #[error("Sync: {0}")]
    Sync(String),
    #[error("All transcription models failed:\n{}", .0.join("\n"))]
    AllModelsFailed(Vec<String>),
    #[error("{0}")]
    Io(#[from] std::io::Error),
}

impl Error {
    /// Server-side failures, rate limits and network errors are worth one more try.
    pub fn is_retryable(&self) -> bool {
        match self {
            Error::Api { status, .. } => *status == 429 || *status >= 500,
            Error::Network { .. } => true,
            _ => false,
        }
    }
}

pub type Result<T> = std::result::Result<T, Error>;

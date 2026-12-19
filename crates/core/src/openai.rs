//! OpenAI's `/v1/audio/transcriptions`.

use std::path::Path;
use std::time::Duration;

use serde::Deserialize;

use crate::error::{Error, Result};

const ENDPOINT: &str = "https://api.openai.com/v1/audio/transcriptions";

/// Transcribes one file, retrying once on a server error, a rate limit or a network error.
pub async fn transcribe(
    api_key: &str,
    file: &Path,
    model: &str,
    language: Option<&str>,
    prompt: Option<&str>,
) -> Result<String> {
    let data = tokio::fs::read(file).await?;
    let name = file
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("audio.m4a")
        .to_string();
    let mut attempt = 0;
    loop {
        match request(api_key, &data, &name, model, language, prompt).await {
            Err(error) if attempt == 0 && error.is_retryable() => {
                attempt += 1;
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
            result => return result,
        }
    }
}

async fn request(
    api_key: &str,
    data: &[u8],
    name: &str,
    model: &str,
    language: Option<&str>,
    prompt: Option<&str>,
) -> Result<String> {
    let mut form = reqwest::multipart::Form::new()
        .text("model", model.to_string())
        .text("response_format", "json")
        .text("temperature", "0");
    if let Some(language) = language.filter(|l| !l.is_empty()) {
        form = form.text("language", language.to_string());
    }
    if let Some(prompt) = prompt.filter(|p| !p.is_empty()) {
        form = form.text("prompt", prompt.to_string());
    }
    let part = reqwest::multipart::Part::bytes(data.to_vec())
        .file_name(name.to_string())
        .mime_str("application/octet-stream")
        .expect("valid MIME type");
    form = form.part("file", part);
    let response = crate::http()
        .post(ENDPOINT)
        .bearer_auth(api_key)
        .multipart(form)
        .timeout(Duration::from_secs(300))
        .send()
        .await
        .map_err(|e| Error::Network {
            model: model.to_string(),
            message: e.to_string(),
        })?;
    let status = response.status().as_u16();
    let body = response.bytes().await.map_err(|e| Error::Network {
        model: model.to_string(),
        message: e.to_string(),
    })?;
    if status != 200 {
        #[derive(Deserialize)]
        struct Body {
            error: Message,
        }
        #[derive(Deserialize)]
        struct Message {
            message: String,
        }
        let message = serde_json::from_slice::<Body>(&body)
            .map(|b| b.error.message)
            .unwrap_or_else(|_| String::from_utf8_lossy(&body[..body.len().min(500)]).into_owned());
        return Err(Error::Api {
            model: model.to_string(),
            status,
            message,
        });
    }
    #[derive(Deserialize)]
    struct Text {
        text: String,
    }
    let text: Text = serde_json::from_slice(&body).map_err(|e| Error::Api {
        model: model.to_string(),
        status,
        message: format!("Unexpected response: {e}"),
    })?;
    Ok(text.text.trim().to_string())
}

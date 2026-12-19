//! Streams PCM16 24 kHz mono audio to an OpenAI Realtime transcription session and reports text as it is
//! recognized. The whole recording is one turn: deltas only append, and their concatenation equals the
//! final transcript.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::sync::{mpsc, oneshot};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

use crate::config::{non_empty, Config};
use crate::error::{Error, Result};

pub const SAMPLE_RATE: u32 = 24_000;
const URL: &str = "wss://api.openai.com/v1/realtime?intent=transcription";

type Waiter = Arc<Mutex<Option<oneshot::Sender<Result<String>>>>>;

pub struct LiveSession {
    outgoing: mpsc::UnboundedSender<Message>,
    result: oneshot::Receiver<Result<String>>,
    model: String,
}

impl LiveSession {
    /// Opens the socket and configures the session. `on_delta` gets each piece of text in order.
    pub async fn start(
        config: &Config,
        on_delta: impl Fn(&str) + Send + Sync + 'static,
    ) -> Result<LiveSession> {
        let api_key = config.api_key()?;
        let model = config.live_model.clone();
        let network = |e: &dyn std::fmt::Display| Error::Network {
            model: model.clone(),
            message: e.to_string(),
        };
        let mut request = URL.into_client_request().map_err(|e| network(&e))?;
        request.headers_mut().insert(
            "Authorization",
            format!("Bearer {api_key}")
                .parse()
                .map_err(|e| network(&e))?,
        );
        let (socket, _) = tokio_tungstenite::connect_async(request)
            .await
            .map_err(|e| network(&e))?;
        let (mut sink, mut stream) = socket.split();

        let mut transcription = json!({ "model": config.live_model });
        if let Some(languages) = config.live_languages.as_ref().filter(|l| !l.is_empty()) {
            transcription["languages"] = json!(languages);
        }
        if let Some(delay) = &config.live_delay {
            transcription["delay"] = json!(delay);
        }
        if let Some(prompt) = non_empty(&config.prompt) {
            transcription["prompt"] = json!(prompt);
        }
        let session = json!({
            "type": "session.update",
            "session": {
                "type": "transcription",
                "audio": { "input": {
                    "format": { "type": "audio/pcm", "rate": SAMPLE_RATE },
                    "transcription": transcription,
                    // The live models do not support server VAD; the client commits the turn.
                    "turn_detection": null,
                }},
            },
        });

        let (outgoing, mut queue) = mpsc::unbounded_channel::<Message>();
        outgoing.send(Message::text(session.to_string())).ok();
        let (done, result) = oneshot::channel();
        let waiter: Waiter = Arc::new(Mutex::new(Some(done)));

        let writer_waiter = waiter.clone();
        let writer_model = model.clone();
        tokio::spawn(async move {
            while let Some(message) = queue.recv().await {
                if let Err(error) = sink.send(message).await {
                    resolve(
                        &writer_waiter,
                        Err(Error::Network {
                            model: writer_model,
                            message: error.to_string(),
                        }),
                    );
                    return;
                }
            }
            let _ = sink.close().await;
        });

        let reader_model = model.clone();
        tokio::spawn(async move {
            let mut transcript = String::new();
            while let Some(message) = stream.next().await {
                let text = match message {
                    Ok(Message::Text(text)) => text.to_string(),
                    Ok(Message::Close(_)) => break,
                    Ok(_) => continue,
                    Err(error) => {
                        resolve(
                            &waiter,
                            Err(Error::Network {
                                model: reader_model.clone(),
                                message: error.to_string(),
                            }),
                        );
                        return;
                    }
                };
                let Ok(event) = serde_json::from_str::<Value>(&text) else {
                    continue;
                };
                match event["type"].as_str() {
                    Some("conversation.item.input_audio_transcription.delta") => {
                        if let Some(delta) = event["delta"].as_str().filter(|d| !d.is_empty()) {
                            transcript.push_str(delta);
                            on_delta(delta);
                        }
                    }
                    Some("conversation.item.input_audio_transcription.completed") => {
                        let value = event["transcript"]
                            .as_str()
                            .unwrap_or(&transcript)
                            .trim()
                            .to_string();
                        resolve(&waiter, Ok(value));
                        return;
                    }
                    Some("conversation.item.input_audio_transcription.failed") | Some("error") => {
                        let message = event["error"]["message"]
                            .as_str()
                            .map(String::from)
                            .unwrap_or(text);
                        resolve(
                            &waiter,
                            Err(Error::Api {
                                model: reader_model.clone(),
                                status: 0,
                                message,
                            }),
                        );
                        return;
                    }
                    _ => {}
                }
            }
            resolve(
                &waiter,
                Err(Error::Network {
                    model: reader_model,
                    message: "The live session closed early.".into(),
                }),
            );
        });

        Ok(LiveSession {
            outgoing,
            result,
            model,
        })
    }

    /// Queues PCM16 little-endian 24 kHz mono samples.
    pub fn append(&self, pcm16: &[u8]) {
        if pcm16.is_empty() {
            return;
        }
        let audio = base64::engine::general_purpose::STANDARD.encode(pcm16);
        let event = json!({ "type": "input_audio_buffer.append", "audio": audio });
        let _ = self.outgoing.send(Message::text(event.to_string()));
    }

    /// Commits the turn and waits for the final transcript.
    pub async fn finish(self, timeout: Duration) -> Result<String> {
        let _ = self.outgoing.send(Message::text(
            json!({ "type": "input_audio_buffer.commit" }).to_string(),
        ));
        let result = match tokio::time::timeout(timeout, self.result).await {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err(Error::Network {
                model: self.model.clone(),
                message: "The live session ended without a transcript.".into(),
            }),
            Err(_) => Err(Error::Api {
                model: self.model.clone(),
                status: 0,
                message: format!("No final transcript after {} s", timeout.as_secs()),
            }),
        };
        let _ = self.outgoing.send(Message::Close(None));
        result
    }
}

fn resolve(waiter: &Waiter, result: Result<String>) {
    if let Some(sender) = waiter.lock().expect("waiter lock").take() {
        let _ = sender.send(result);
    }
}

/// Converts interleaved f32 samples with `channels` to PCM16 mono at another rate, by averaging channels and
/// linear interpolation. `position` carries the fractional read position between calls.
pub struct Resampler {
    ratio: f64,
    position: f64,
    last: f32,
}

impl Resampler {
    pub fn new(input_rate: u32, output_rate: u32) -> Resampler {
        Resampler {
            ratio: input_rate as f64 / output_rate as f64,
            position: 0.0,
            last: 0.0,
        }
    }

    pub fn process(&mut self, samples: &[f32], channels: usize) -> Vec<u8> {
        let channels = channels.max(1);
        let mono: Vec<f32> = samples
            .chunks(channels)
            .map(|frame| frame.iter().sum::<f32>() / frame.len() as f32)
            .collect();
        let mut out = Vec::with_capacity((mono.len() as f64 / self.ratio) as usize * 2 + 4);
        // Sample i of this block sits at index i + 1 in [last, mono...].
        while self.position < mono.len() as f64 {
            let index = self.position.floor() as usize;
            let fraction = (self.position - index as f64) as f32;
            let a = if index == 0 {
                self.last
            } else {
                mono[index - 1]
            };
            let b = mono[index];
            let value = (a + (b - a) * fraction).clamp(-1.0, 1.0);
            out.extend_from_slice(&((value * i16::MAX as f32) as i16).to_le_bytes());
            self.position += self.ratio;
        }
        self.position -= mono.len() as f64;
        if let Some(&last) = mono.last() {
            self.last = last;
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resampling_48k_stereo_halves_the_frames() {
        let mut resampler = Resampler::new(48_000, SAMPLE_RATE);
        let input = vec![0.5f32; 48_000 * 2 / 10];
        let out = resampler.process(&input, 2);
        assert_eq!(out.len() / 2, 2_400);
    }
}

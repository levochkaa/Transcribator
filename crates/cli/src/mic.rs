//! The default microphone, for `record` and `live` in a terminal. macOS only.

use std::sync::mpsc;

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};

pub struct Microphone {
    pub rate: u32,
    pub channels: usize,
    stop: mpsc::Sender<()>,
}

impl Microphone {
    /// Starts capturing on its own thread (cpal streams are not Send) and hands f32 sample blocks to `on_samples`.
    pub fn start(on_samples: impl FnMut(&[f32]) + Send + 'static) -> Result<Microphone, String> {
        let (ready_tx, ready_rx) = mpsc::channel::<Result<(u32, usize), String>>();
        let (stop_tx, stop_rx) = mpsc::channel::<()>();
        std::thread::spawn(move || {
            let stream = match open(on_samples) {
                Ok((stream, rate, channels)) => {
                    let _ = ready_tx.send(Ok((rate, channels)));
                    stream
                }
                Err(error) => {
                    let _ = ready_tx.send(Err(error));
                    return;
                }
            };
            let _ = stop_rx.recv();
            drop(stream);
        });
        let (rate, channels) = ready_rx
            .recv()
            .map_err(|_| "the microphone thread ended".to_string())??;
        Ok(Microphone {
            rate,
            channels,
            stop: stop_tx,
        })
    }

    pub fn stop(self) {
        let _ = self.stop.send(());
    }
}

fn open(
    mut on_samples: impl FnMut(&[f32]) + Send + 'static,
) -> Result<(cpal::Stream, u32, usize), String> {
    let device = cpal::default_host()
        .default_input_device()
        .ok_or("no microphone")?;
    let config = device
        .default_input_config()
        .map_err(|e| format!("microphone: {e}"))?;
    let rate = config.sample_rate().0;
    let channels = config.channels() as usize;
    let error = |e| eprintln!("transcribator: microphone: {e}");
    let stream = match config.sample_format() {
        cpal::SampleFormat::F32 => device.build_input_stream(&config.into(), move |data: &[f32], _| on_samples(data), error, None),
        cpal::SampleFormat::I16 => device.build_input_stream(
            &config.into(),
            move |data: &[i16], _| on_samples(&data.iter().map(|s| *s as f32 / i16::MAX as f32).collect::<Vec<_>>()),
            error,
            None,
        ),
        format => return Err(format!("unsupported microphone format {format:?}")),
    }
    .map_err(|e| format!("microphone: {e}. Allow your terminal in System Settings → Privacy & Security → Microphone."))?;
    stream.play().map_err(|e| format!("microphone: {e}"))?;
    Ok((stream, rate, channels))
}

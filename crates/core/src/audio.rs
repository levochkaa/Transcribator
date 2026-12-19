//! Converts files the API does not accept and splits long recordings into chunks the models can take.

use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::error::{Error, Result};
use crate::subprocess;
use crate::tools;

pub const SUPPORTED_EXTENSIONS: [&str; 9] = [
    "flac", "mp3", "mp4", "mpeg", "mpga", "m4a", "ogg", "wav", "webm",
];
/// `gpt-4o-transcribe` rejects audio longer than 1500 s; uploads are capped at 25 MB.
const MAX_DURATION: f64 = 1400.0;
const MAX_BYTES: u64 = 24 * 1024 * 1024;
const CHUNK_SECONDS: u32 = 600;

fn extension(path: &Path) -> String {
    path.extension()
        .and_then(|e| e.to_str())
        .unwrap_or_default()
        .to_lowercase()
}

/// Returns the files to upload, in order. Temporary files go to `work_dir`.
pub async fn prepare(file: &Path, work_dir: &Path) -> Result<Vec<PathBuf>> {
    let ext = extension(file);
    let supported = SUPPORTED_EXTENSIONS.contains(&ext.as_str());
    let size = std::fs::metadata(file).map(|m| m.len()).unwrap_or(0);
    let duration = probe_duration(file).await;
    let needs_split = size > MAX_BYTES || duration.unwrap_or(0.0) > MAX_DURATION;
    if supported && !needs_split {
        return Ok(vec![file.to_path_buf()]);
    }
    let Some(ffmpeg) = tools::find("ffmpeg") else {
        if supported {
            return Ok(vec![file.to_path_buf()]);
        }
        return Err(Error::Audio(format!(
            "Unsupported format .{ext} and ffmpeg is not installed."
        )));
    };
    std::fs::create_dir_all(work_dir)?;
    let mut args: Vec<String> = ["-hide_banner", "-loglevel", "error", "-y", "-i"]
        .iter()
        .map(|s| s.to_string())
        .collect();
    args.push(file.display().to_string());
    args.extend(
        [
            "-vn", "-ac", "1", "-ar", "16000", "-c:a", "aac", "-b:a", "48k",
        ]
        .map(String::from),
    );
    let single = work_dir.join("audio.m4a");
    if needs_split {
        args.extend(["-f", "segment", "-segment_time"].map(String::from));
        args.push(CHUNK_SECONDS.to_string());
        args.extend(["-reset_timestamps", "1"].map(String::from));
        args.push(work_dir.join("chunk-%03d.m4a").display().to_string());
    } else {
        args.push(single.display().to_string());
    }
    let output = subprocess::run(&ffmpeg, &args, None, None, Duration::from_secs(600)).await?;
    if output.status != 0 {
        return Err(Error::Audio(format!(
            "ffmpeg failed: {}",
            output.stderr.trim()
        )));
    }
    if !needs_split {
        return Ok(vec![single]);
    }
    let mut chunks: Vec<PathBuf> = std::fs::read_dir(work_dir)?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| {
            p.file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with("chunk-"))
        })
        .collect();
    chunks.sort();
    if chunks.is_empty() {
        return Err(Error::Audio(format!(
            "ffmpeg produced no chunks for {}.",
            file.display()
        )));
    }
    Ok(chunks)
}

pub async fn probe_duration(file: &Path) -> Option<f64> {
    let ffprobe = tools::find("ffprobe")?;
    let args: Vec<String> = [
        "-v",
        "error",
        "-show_entries",
        "format=duration",
        "-of",
        "default=noprint_wrappers=1:nokey=1",
    ]
    .iter()
    .map(|s| s.to_string())
    .chain([file.display().to_string()])
    .collect();
    let output = subprocess::run(&ffprobe, &args, None, None, Duration::from_secs(30))
        .await
        .ok()?;
    if output.status != 0 {
        return None;
    }
    output.stdout.trim().parse().ok()
}

/// The container of uploaded audio, by its magic bytes, then by the Content-Type. The API picks the decoder
/// by file extension, so uploads are named after the actual container.
pub fn detect_extension(
    data: &[u8],
    content_type: &str,
) -> std::result::Result<&'static str, String> {
    let at = |start: usize, magic: &[u8]| data.get(start..start + magic.len()) == Some(magic);
    if at(4, b"ftyp") {
        return Ok("m4a");
    }
    if at(0, b"RIFF") {
        return Ok("wav");
    }
    if at(0, b"OggS") {
        return Ok("ogg");
    }
    if at(0, b"fLaC") {
        return Ok("flac");
    }
    if at(0, &[0x1a, 0x45, 0xdf, 0xa3]) {
        return Ok("webm");
    }
    if at(0, b"ID3") || (data.len() > 1 && data[0] == 0xff && data[1] & 0xe0 == 0xe0) {
        return Ok("mp3");
    }
    if at(0, b"caff") {
        return Err("CAF audio is not supported. Send m4a, mp3, wav, ogg, flac, or webm.".into());
    }
    Ok(
        match content_type.split(';').next().unwrap_or_default().trim() {
            "audio/mpeg" => "mp3",
            "audio/wav" => "wav",
            "audio/webm" => "webm",
            "audio/ogg" => "ogg",
            _ => "m4a",
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_containers() {
        assert_eq!(detect_extension(b"OggS\0\0\0\0", ""), Ok("ogg"));
        assert_eq!(detect_extension(b"\0\0\0\x20ftypM4A ", ""), Ok("m4a"));
        assert_eq!(detect_extension(b"\x1a\x45\xdf\xa3....", ""), Ok("webm"));
        assert_eq!(detect_extension(b"unknown!", "audio/mpeg; x=1"), Ok("mp3"));
        assert!(detect_extension(b"caff....", "").is_err());
    }
}

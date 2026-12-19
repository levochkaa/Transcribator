//! Saved recordings and results: `~/Library/Application Support/Transcribator/history` on the Mac,
//! `~/.local/share/Transcribator/history` elsewhere.

use std::path::PathBuf;

use crate::pipeline::TranscriptionResult;

pub fn directory() -> PathBuf {
    let base = if cfg!(target_os = "macos") {
        crate::home().join("Library/Application Support")
    } else {
        std::env::var_os("XDG_DATA_HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| crate::home().join(".local/share"))
    };
    base.join("Transcribator/history")
}

/// A new entry directory named after the local time, e.g. `2026-12-19_15-30-00-1a2b`.
pub fn new_entry() -> std::io::Result<PathBuf> {
    let stamp = chrono::Local::now().format("%Y-%m-%d_%H-%M-%S");
    let suffix = &uuid::Uuid::new_v4().simple().to_string()[..4];
    let entry = directory().join(format!("{stamp}-{}", suffix.to_uppercase()));
    std::fs::create_dir_all(&entry)?;
    Ok(entry)
}

pub fn save(result: &TranscriptionResult, entry: &std::path::Path) {
    if let Ok(value) = serde_json::to_value(result) {
        if let Ok(text) = serde_json::to_string_pretty(&value) {
            let _ = std::fs::write(entry.join("result.json"), text);
        }
    }
    let _ = std::fs::write(entry.join("text.txt"), &result.text);
}

/// Keeps the newest `limit` entries.
pub fn prune(limit: i64) {
    let Ok(limit) = usize::try_from(limit) else {
        return;
    };
    if limit == 0 {
        return;
    }
    let Ok(entries) = std::fs::read_dir(directory()) else {
        return;
    };
    let mut dirs: Vec<PathBuf> = entries
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.is_dir())
        .collect();
    dirs.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
    for old in dirs.into_iter().skip(limit) {
        let _ = std::fs::remove_dir_all(old);
    }
}

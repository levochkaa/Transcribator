//! Finding and running helper tools (ffmpeg, codex, claude) from GUI apps and services, whose PATH is minimal.

use std::path::{Path, PathBuf};

pub fn search_paths() -> Vec<PathBuf> {
    let home = crate::home();
    vec![
        home.join(".local/bin"),
        "/opt/homebrew/bin".into(),
        "/usr/local/bin".into(),
        "/usr/bin".into(),
        "/bin".into(),
    ]
}

/// PATH for child processes: the usual tool locations first, then the inherited PATH.
pub fn path_env() -> String {
    let mut dirs: Vec<String> = search_paths()
        .iter()
        .map(|p| p.display().to_string())
        .collect();
    if let Ok(current) = std::env::var("PATH") {
        for dir in current.split(':') {
            if !dir.is_empty() && !dirs.iter().any(|d| d == dir) {
                dirs.push(dir.to_string());
            }
        }
    }
    dirs.join(":")
}

pub fn find(name: &str) -> Option<PathBuf> {
    let inherited = std::env::var("PATH").unwrap_or_default();
    inherited
        .split(':')
        .filter(|d| !d.is_empty())
        .map(PathBuf::from)
        .chain(search_paths())
        .map(|dir| dir.join(name))
        .find(|candidate| is_executable(candidate))
}

fn is_executable(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .map(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

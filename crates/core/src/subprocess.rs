use std::path::Path;
use std::process::Stdio;
use std::time::Duration;

use tokio::io::AsyncWriteExt;
use tokio::process::Command;

pub struct Output {
    pub status: i32,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
}

/// Runs a tool with the usual tool locations on PATH and returns its output. The child is killed when the
/// timeout expires or the future is dropped (a cancelled transcription).
pub async fn run(
    executable: &Path,
    args: &[String],
    stdin: Option<&str>,
    cwd: Option<&Path>,
    timeout: Duration,
) -> std::io::Result<Output> {
    let mut command = Command::new(executable);
    command
        .args(args)
        .env("PATH", crate::tools::path_env())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    if let Some(cwd) = cwd {
        command.current_dir(cwd);
    }
    let mut child = command.spawn()?;
    let mut input = child.stdin.take();
    let data = stdin.unwrap_or_default().to_owned();
    // Writing in its own task: a child that answers before reading all input cannot deadlock us.
    let writer = tokio::spawn(async move {
        if let Some(input) = input.as_mut() {
            let _ = input.write_all(data.as_bytes()).await;
            let _ = input.shutdown().await;
        }
    });
    let result = tokio::time::timeout(timeout, child.wait_with_output()).await;
    writer.abort();
    match result {
        Ok(output) => {
            let output = output?;
            Ok(Output {
                status: output.status.code().unwrap_or(-1),
                stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
                stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
                timed_out: false,
            })
        }
        // `wait_with_output` owned the child; dropping it on timeout kills the process (kill_on_drop).
        Err(_) => Ok(Output {
            status: -1,
            stdout: String::new(),
            stderr: String::new(),
            timed_out: true,
        }),
    }
}

/// Last `n` non-empty lines, for error messages.
pub fn tail(text: &str, n: usize) -> String {
    let lines: Vec<&str> = text.lines().filter(|l| !l.trim().is_empty()).collect();
    lines[lines.len().saturating_sub(n)..].join("\n")
}

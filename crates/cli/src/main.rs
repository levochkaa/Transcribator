//! transcribator: voice to text. Each file goes to every enabled model in parallel, then Codex (Luna) or
//! Claude (Haiku) turns the transcripts into the final text.

#[cfg(target_os = "macos")]
mod mic;

use std::io::{IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use chrono::Utc;
use serde_json::json;
use transcribator_core::merge::MergeSettings;
use transcribator_core::{
    config, history, live, pipeline, sync, Candidate, Config, Merger, Stage, TranscriptionResult,
};

fn usage() -> String {
    format!(
        "Usage:
  transcribator [options] <audio>...   Transcribe audio files
  transcribator record [options]       Record from the microphone until Enter, then transcribe (macOS)
  transcribator live [--file AUDIO | --stdin]
                                       Stream the microphone to {live} and print text while you speak;
                                       Enter stops. --file streams a file at real-time speed instead, --stdin
                                       reads PCM16 24 kHz mono from stdin until it closes
  transcribator merge [options] <result.json|entry>...
                                       Merge the saved transcripts of a history entry again
  transcribator config                 Show the config path, effective settings, and sync status
  transcribator sync [--json]          Sync the shared settings with the server in syncURL
  transcribator models                 Known transcription models and their titles, as JSON

Each file goes to every enabled model in parallel. Then Codex (Luna) or Claude (Haiku)
turns the transcripts into the final text, also when only one model is enabled.

Options:
  -m, --models LIST    Comma-separated models (default: {models})
  -l, --language CODE  Language hint, e.g. ru
  -p, --prompt TEXT    Hint for the transcription models (can bias them toward wrong words)
  -x, --context TEXT   Vocabulary and context for the merge model only
      --merger NAME    codex, claude, or off (default: codex)
      --no-merge       Same as --merger off: run only the first enabled model, as is
      --merge-model M  Model for the selected merger (defaults: gpt-6-luna, claude-haiku-5-5)
      --effort LEVEL   Reasoning effort for the merge (default: medium)
  -v, --verbose        Print each model's transcript and timings to stderr
      --json           Print full results as JSON (live: one JSON object per line)
  -c, --copy           Copy the final text to the clipboard
      --entry DIR      Save the result in this history entry (one file only)
      --events         Print progress to stderr as JSON lines
  -h, --help           Show this help

Config: {config}
History: {history}",
        live = "gpt-live-transcribe",
        models = config::DEFAULT_MODELS.join(","),
        config = Config::path().display(),
        history = history::directory().display(),
    )
}

fn fail(message: impl std::fmt::Display) -> ! {
    eprintln!("transcribator: {message}");
    std::process::exit(1);
}

fn log(message: impl std::fmt::Display) {
    eprintln!("{message}");
}

#[derive(Clone)]
struct Options {
    config: Config,
    command: String,
    files: Vec<String>,
    live_file: Option<String>,
    live_stdin: bool,
    verbose: bool,
    json: bool,
    copy: bool,
    entry: Option<PathBuf>,
    events: bool,
}

fn parse_options() -> Options {
    let config = Config::load().unwrap_or_else(|e| fail(e));
    let mut options = Options {
        config,
        command: "transcribe".into(),
        files: Vec::new(),
        live_file: None,
        live_stdin: false,
        verbose: false,
        json: false,
        copy: false,
        entry: None,
        events: false,
    };
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(first) = args.first() {
        if ["record", "live", "merge", "config", "sync", "models"].contains(&first.as_str()) {
            options.command = args.remove(0);
        }
    }
    let mut args = args.into_iter();
    let mut merge_model = None;
    let mut merge_effort = None;
    while let Some(arg) = args.next() {
        let mut value = |option: &str| {
            args.next()
                .unwrap_or_else(|| fail(format!("{option} needs a value")))
        };
        match arg.as_str() {
            "-h" | "--help" => {
                println!("{}", usage());
                std::process::exit(0);
            }
            "-m" | "--models" => {
                options.config.models = value(&arg)
                    .split(',')
                    .map(|m| m.trim().to_string())
                    .filter(|m| !m.is_empty())
                    .collect()
            }
            "-l" | "--language" => options.config.language = Some(value(&arg)),
            "-p" | "--prompt" => options.config.prompt = Some(value(&arg)),
            "-x" | "--context" => options.config.context = Some(value(&arg)),
            "--merger" => {
                let name = value(&arg);
                options.config.merger = Merger::parse(&name).unwrap_or_else(|| {
                    fail(format!("unknown merger {name}, use codex, claude, or off"))
                });
            }
            "--no-merge" => options.config.merger = Merger::Off,
            "--merge-model" => merge_model = Some(value(&arg)),
            "--effort" => merge_effort = Some(value(&arg)),
            "-v" | "--verbose" => options.verbose = true,
            "--json" => options.json = true,
            "-c" | "--copy" => options.copy = true,
            "--file" => options.live_file = Some(value(&arg)),
            "--stdin" => options.live_stdin = true,
            "--entry" => options.entry = Some(transcribator_core::expand_tilde(&value(&arg))),
            "--events" => options.events = true,
            option if option.starts_with('-') && option.len() > 1 => {
                fail(format!("unknown option {option}\n\n{}", usage()))
            }
            _ => options.files.push(arg),
        }
    }
    // Model and effort apply to whichever merger is selected, regardless of option order.
    if let Some(model) = merge_model {
        options.config.set_merge_model(model);
    }
    if let Some(effort) = merge_effort {
        options.config.set_merge_effort(effort);
    }
    options
}

fn pretty(value: &impl serde::Serialize) -> String {
    // Through a Value: its map is sorted, like the Swift version's output.
    serde_json::to_string_pretty(&serde_json::to_value(value).expect("serializable")).expect("JSON")
}

#[tokio::main]
async fn main() {
    let options = parse_options();
    match options.command.as_str() {
        "config" => show_config(&options.config),
        "sync" => run_sync(&options).await,
        "models" => show_models(),
        "record" => record(&options).await,
        "live" => run_live(&options).await,
        "merge" => run_merge(&options).await,
        _ => run_transcribe(&options).await,
    }
}

fn show_config(config: &Config) {
    let mut shown = config.clone();
    if shown.sync_token.is_some() {
        shown.sync_token = Some("<set>".into());
    }
    println!("# {}", Config::path().display());
    match (&config.sync_url, sync::endpoint(config)) {
        (Some(url), Some(_)) => {
            let synced = sync::last_synced()
                .map(|d| {
                    format!(
                        "last synced {}",
                        d.with_timezone(&chrono::Local)
                            .format("%b %-d, %Y at %H:%M:%S")
                    )
                })
                .unwrap_or_else(|| "never synced".into());
            println!("# sync: {url}, {synced}");
        }
        _ => println!("# sync: off (set syncURL and syncToken)"),
    }
    println!("{}", pretty(&shown));
}

async fn run_sync(options: &Options) {
    match sync::run().await {
        Ok(None) => fail(format!(
            "sync is off. Set syncURL and syncToken in {}.",
            Config::path().display()
        )),
        Ok(Some(report)) => {
            if options.json {
                println!(
                    "{}",
                    pretty(
                        &json!({ "pulled": report.pulled, "pushed": report.pushed, "settings": report.settings })
                    )
                );
                return;
            }
            if report.pulled.is_empty() && report.pushed.is_empty() {
                log("Already in sync.");
            }
            if !report.pulled.is_empty() {
                log(format!("From the server: {}", report.pulled.join(", ")));
            }
            if !report.pushed.is_empty() {
                log(format!("To the server: {}", report.pushed.join(", ")));
            }
            println!("{}", pretty(&report.settings));
        }
        Err(error) => fail(error),
    }
}

fn show_models() {
    let models: Vec<_> = config::known_models()
        .into_iter()
        .map(|id| {
            let title = config::title_of(&id);
            json!({ "id": id, "title": title })
        })
        .collect();
    println!("{}", serde_json::to_string_pretty(&models).expect("JSON"));
}

fn progress_printer(options: &Options, name: String) -> impl Fn(Stage) + Send + Sync {
    let verbose = options.verbose;
    let events = options.events;
    move |stage| {
        if events {
            let event = match &stage {
                Stage::Preparing => json!({ "stage": "preparing" }),
                Stage::Transcribing { models } => {
                    json!({ "stage": "transcribing", "models": models })
                }
                Stage::Merging { model } => json!({ "stage": "merging", "model": model }),
            };
            log(event);
        }
        if verbose {
            match stage {
                Stage::Preparing => {}
                Stage::Transcribing { models } => {
                    log(format!("Transcribing {name} with {}…", models.join(", ")))
                }
                Stage::Merging { model } => log(format!("Merging {name} with {model}…")),
            }
        }
    }
}

fn report(result: &TranscriptionResult, verbose: bool) {
    if !verbose {
        return;
    }
    log(format!("--- {}", result.source));
    for c in &result.candidates {
        match (&c.text, &c.error) {
            (Some(text), _) => log(format!("[{}, {:.1}s] {text}", c.model, c.seconds)),
            (None, error) => log(format!(
                "[{}, {:.1}s] ERROR: {}",
                c.model,
                c.seconds,
                error.as_deref().unwrap_or_default()
            )),
        }
    }
    if let Some(model) = &result.merged_by {
        let mut line = format!(
            "[merged by {model}, {:.1}s",
            result.merge_seconds.unwrap_or(0.0)
        );
        if let Some(u) = &result.merge_usage {
            line += &format!(
                ", {} in ({} cached), {} out",
                u.input_tokens, u.cached_input_tokens, u.output_tokens
            );
            if let Some(cost) = u.cost_usd {
                line += &format!(", API price ${cost:.4}");
            }
        }
        log(line + "]");
    } else if let Some(error) = &result.merge_error {
        let model = result
            .candidates
            .iter()
            .find(|c| c.text.as_deref().is_some_and(|t| !t.is_empty()))
            .map(|c| c.model.as_str());
        log(format!(
            "[merge failed, using {}] {error}",
            model.unwrap_or("first model")
        ));
    }
}

async fn transcribe(
    path: &Path,
    entry: Option<PathBuf>,
    options: &Options,
) -> transcribator_core::Result<TranscriptionResult> {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let progress = progress_printer(options, name);
    let result = pipeline::run(&options.config, path, &progress).await?;
    if let Some(entry) = entry.or_else(|| history::new_entry().ok()) {
        history::save(&result, &entry);
        history::prune(options.config.history_limit);
    }
    if let (Some(error), false) = (&result.merge_error, options.verbose) {
        log(format!(
            "transcribator: merge failed, printing the first model's text: {error}"
        ));
    }
    Ok(result)
}

fn output(
    results: Vec<(String, transcribator_core::Result<TranscriptionResult>)>,
    options: &Options,
) -> ! {
    let mut failed = false;
    let mut texts = Vec::new();
    if options.json {
        let successes: Vec<&TranscriptionResult> = results
            .iter()
            .filter_map(|(_, r)| r.as_ref().ok())
            .collect();
        println!("{}", pretty(&successes));
        texts = successes.iter().map(|r| r.text.clone()).collect();
    }
    let count = results.len();
    for (name, result) in &results {
        match result {
            Ok(value) => {
                report(value, options.verbose);
                if options.json {
                    continue;
                }
                if count > 1 {
                    println!("==> {name} <==");
                }
                println!("{}", value.text);
                if count > 1 {
                    println!();
                }
                texts.push(value.text.clone());
            }
            Err(error) => {
                failed = true;
                log(format!("transcribator: {name}: {error}"));
            }
        }
    }
    if options.copy && !texts.is_empty() {
        copy_to_clipboard(&texts.join("\n\n"));
    }
    std::process::exit(if failed { 1 } else { 0 });
}

fn copy_to_clipboard(text: &str) {
    let tools: [(&str, &[&str]); 3] = [
        ("pbcopy", &[]),
        ("wl-copy", &[]),
        ("xclip", &["-selection", "clipboard"]),
    ];
    for (tool, args) in tools {
        let Some(path) = transcribator_core::tools::find(tool) else {
            continue;
        };
        if let Ok(mut child) = std::process::Command::new(path)
            .args(args)
            .stdin(std::process::Stdio::piped())
            .spawn()
        {
            if let Some(stdin) = child.stdin.as_mut() {
                let _ = stdin.write_all(text.as_bytes());
            }
            drop(child.stdin.take());
            let _ = child.wait();
            return;
        }
    }
    log("transcribator: --copy found no clipboard tool (pbcopy, wl-copy, xclip)");
}

async fn run_transcribe(options: &Options) {
    if options.files.is_empty() {
        println!("{}", usage());
        std::process::exit(1);
    }
    if options.entry.is_some() && options.files.len() > 1 {
        fail("--entry takes one file");
    }
    let paths: Vec<PathBuf> = options
        .files
        .iter()
        .map(|f| transcribator_core::expand_tilde(f))
        .collect();
    for path in &paths {
        if !path.exists() {
            fail(format!("no such file: {}", path.display()));
        }
    }
    let tasks = paths.iter().map(|path| async move {
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        (name, transcribe(path, options.entry.clone(), options).await)
    });
    let results = futures_util::future::join_all(tasks).await;
    output(results, options);
}

async fn run_merge(options: &Options) {
    if options.files.is_empty() {
        println!("{}", usage());
        std::process::exit(1);
    }
    let settings = MergeSettings::from_config(&options.config);
    let mut results = Vec::new();
    for file in &options.files {
        let mut path = transcribator_core::expand_tilde(file);
        if path.is_dir() {
            path.push("result.json");
        }
        let name = path
            .parent()
            .and_then(|p| p.file_name())
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        let saved = std::fs::read(&path)
            .map_err(transcribator_core::Error::from)
            .and_then(|data| {
                serde_json::from_slice::<TranscriptionResult>(&data).map_err(|e| {
                    transcribator_core::Error::Config(format!("{}: {e}", path.display()))
                })
            });
        match saved {
            Ok(saved) => {
                let progress = progress_printer(options, name.clone());
                results.push((name, Ok(pipeline::merge(&settings, saved, &progress).await)));
            }
            Err(error) => results.push((path.display().to_string(), Err(error))),
        }
    }
    output(results, options);
}

/// Waits for Enter (or the end of stdin) on a blocking thread.
async fn wait_for_enter() {
    let _ = tokio::task::spawn_blocking(|| {
        let mut line = String::new();
        let _ = std::io::stdin().read_line(&mut line);
    })
    .await;
}

#[cfg(not(target_os = "macos"))]
async fn record(_: &Options) {
    fail("record needs the microphone, which this build has only on macOS");
}

#[cfg(target_os = "macos")]
async fn record(options: &Options) {
    let entry = history::new_entry().unwrap_or_else(|e| fail(e));
    let path = entry.join("audio.wav");
    // 16 kHz mono, the rate the transcription models use.
    const RATE: u32 = 16_000;
    let spec = hound::WavSpec {
        channels: 1,
        sample_rate: RATE,
        bits_per_sample: 16,
        sample_format: hound::SampleFormat::Int,
    };
    let writer = Arc::new(Mutex::new(Some(
        hound::WavWriter::create(&path, spec).unwrap_or_else(|e| fail(e)),
    )));
    let sink = writer.clone();
    let resampler: Arc<Mutex<Option<live::Resampler>>> = Arc::new(Mutex::new(None));
    let channels = Arc::new(std::sync::atomic::AtomicUsize::new(1));
    let (rs, ch) = (resampler.clone(), channels.clone());
    let microphone = mic::Microphone::start(move |samples| {
        let mut guard = rs.lock().expect("lock");
        let Some(resampler) = guard.as_mut() else {
            return;
        };
        let pcm = resampler.process(samples, ch.load(std::sync::atomic::Ordering::Relaxed));
        if let Some(writer) = sink.lock().expect("lock").as_mut() {
            for pair in pcm.as_chunks::<2>().0 {
                let _ = writer.write_sample(i16::from_le_bytes(*pair));
            }
        }
    })
    .unwrap_or_else(|e| fail(e));
    channels.store(microphone.channels, std::sync::atomic::Ordering::Relaxed);
    *resampler.lock().expect("lock") = Some(live::Resampler::new(microphone.rate, RATE));
    let start = Instant::now();
    log("Recording… press Enter to stop.");
    wait_for_enter().await;
    microphone.stop();
    if let Some(writer) = writer.lock().expect("lock").take() {
        writer.finalize().unwrap_or_else(|e| fail(e));
    }
    log(format!("Recorded {:.1}s.", start.elapsed().as_secs_f64()));
    let result = transcribe(&path, Some(entry), options).await;
    output(vec![("audio.wav".into(), result)], options);
}

async fn run_live(options: &Options) {
    let config = &options.config;
    let json_lines = options.json;
    let typed = Arc::new(Mutex::new(false));
    let typed_in = typed.clone();
    let session = live::LiveSession::start(config, move |delta| {
        // The first delta starts with a space.
        let mut started = typed_in.lock().expect("lock");
        let text = if *started {
            delta.to_string()
        } else {
            delta.trim_start().to_string()
        };
        *started = true;
        let mut stdout = std::io::stdout().lock();
        if json_lines {
            let _ = writeln!(stdout, "{}", json!({ "delta": delta }));
        } else {
            let _ = write!(stdout, "{text}");
        }
        let _ = stdout.flush();
    })
    .await
    .unwrap_or_else(|e| fail(e));
    let start = Instant::now();
    let source;
    if options.live_stdin {
        source = "stdin".to_string();
        stream_stdin(&session).await;
    } else if let Some(file) = &options.live_file {
        source = file.clone();
        stream_file(&session, &transcribator_core::expand_tilde(file)).await;
    } else {
        source = "microphone".to_string();
        stream_microphone(&session).await;
    }
    match session.finish(Duration::from_secs(15)).await {
        Ok(text) => {
            if json_lines {
                println!("{}", json!({ "text": text }));
            } else {
                println!();
            }
            let candidate = Candidate {
                model: config.live_model.clone(),
                text: Some(text.clone()),
                error: None,
                seconds: start.elapsed().as_secs_f64(),
            };
            let result = TranscriptionResult {
                source,
                text,
                candidates: vec![candidate.clone()],
                merged_by: None,
                merge_error: None,
                merge_seconds: None,
                merge_usage: None,
                created_at: Utc::now(),
            };
            if let Some(entry) = options.entry.clone().or_else(|| history::new_entry().ok()) {
                history::save(&result, &entry);
                history::prune(config.history_limit);
            }
            if options.verbose {
                log(format!(
                    "[{}, {:.1}s] final: {}",
                    config.live_model, candidate.seconds, result.text
                ));
            }
        }
        Err(error) => {
            if !json_lines {
                println!();
            }
            fail(error);
        }
    }
}

/// PCM16 24 kHz mono from stdin, as the Mac app sends it, until stdin closes.
async fn stream_stdin(session: &live::LiveSession) {
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin().lock();
        let mut buffer = vec![0u8; 9600];
        let mut carry: Option<u8> = None;
        loop {
            let n = match stdin.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(n) => n,
            };
            // Keep whole 16-bit samples in each chunk.
            let mut chunk = Vec::with_capacity(n + 1);
            chunk.extend(carry.take());
            chunk.extend_from_slice(&buffer[..n]);
            if chunk.len() % 2 == 1 {
                carry = chunk.pop();
            }
            if tx.send(chunk).is_err() {
                break;
            }
        }
    });
    while let Some(chunk) = rx.recv().await {
        session.append(&chunk);
    }
}

/// Decodes a file to PCM16 24 kHz mono with ffmpeg and streams it at real-time speed.
async fn stream_file(session: &live::LiveSession, file: &Path) {
    let ffmpeg =
        transcribator_core::tools::find("ffmpeg").unwrap_or_else(|| fail("--file needs ffmpeg"));
    let output = std::process::Command::new(ffmpeg)
        .args(["-v", "error", "-i"])
        .arg(file)
        .args([
            "-f",
            "s16le",
            "-ac",
            "1",
            "-ar",
            &live::SAMPLE_RATE.to_string(),
            "-",
        ])
        .output()
        .unwrap_or_else(|e| fail(e));
    if !output.status.success() {
        fail(format!("cannot read {}", file.display()));
    }
    // 100 ms per chunk.
    let chunk = live::SAMPLE_RATE as usize / 10 * 2;
    for piece in output.stdout.chunks(chunk) {
        session.append(piece);
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[cfg(not(target_os = "macos"))]
async fn stream_microphone(_: &live::LiveSession) {
    fail("live needs --file or --stdin: this build has the microphone only on macOS");
}

#[cfg(target_os = "macos")]
async fn stream_microphone(session: &live::LiveSession) {
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<Vec<u8>>();
    let resampler: Arc<Mutex<Option<(live::Resampler, usize)>>> = Arc::new(Mutex::new(None));
    let rs = resampler.clone();
    let microphone = mic::Microphone::start(move |samples| {
        if let Some((resampler, channels)) = rs.lock().expect("lock").as_mut() {
            let _ = tx.send(resampler.process(samples, *channels));
        }
    })
    .unwrap_or_else(|e| fail(e));
    *resampler.lock().expect("lock") = Some((
        live::Resampler::new(microphone.rate, live::SAMPLE_RATE),
        microphone.channels,
    ));
    if std::io::stderr().is_terminal() {
        log("Listening… press Enter to stop.");
    }
    let enter = wait_for_enter();
    tokio::pin!(enter);
    loop {
        tokio::select! {
            _ = &mut enter => break,
            Some(chunk) = rx.recv() => session.append(&chunk),
        }
    }
    microphone.stop();
    while let Ok(chunk) = rx.try_recv() {
        session.append(&chunk);
    }
}

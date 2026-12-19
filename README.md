# Transcribator

Voice-to-text for macOS. Each recording goes in parallel to the enabled OpenAI transcription models (`gpt-transcribe`, `gpt-4o-transcribe`, `whisper-1` by default). Then a model on a subscription turns the transcripts into the final text: Luna (`gpt-6-luna` through `codex exec`) or Haiku (`claude-haiku-5-5` through `claude -p`). It picks the right variant where the models disagree, fixes misheard terms, and writes the speech as a clean prompt for an AI agent: no filler, plain sentences, requests in the imperative, with every detail and the speaker's own terms kept. This also runs when only one transcription model is enabled.

- `transcribator` is the CLI, in Rust (`crates/cli`). It runs on macOS and Linux and does all the work: transcription, post-processing, the live session, and the settings sync.
- `Transcribator.app` is a menu bar app in Swift that records, shows the menu, and pastes; it calls the CLI bundled in it for everything else. Press ⌥Space to start recording, press it again to stop. The text goes to the clipboard and is pasted into the active app. The menu toggles transcription models and switches post-processing between Luna, Haiku, and Off.
- `crates/server` runs the same pipeline (the shared crate `crates/core`) over HTTPS for the iPhone, with a shortcut for the Action Button. See [server/README.md](server/README.md).
- `iOS/` is an iPhone app for that server: the Action Button starts recording in a Live Activity, and the text goes to the clipboard and history. See [iOS/README.md](iOS/README.md).

The app has two modes, switched in the menu:
- **Batch** (default): record, then the model ensemble and post-processing. Most accurate; the text appears 5–10 s after you stop.
- **Live**: streams the microphone to `gpt-live-transcribe` and types words into the focused field as you speak, about 1–1.5 s behind speech. There is no ensemble or post-processing, so it makes more recognition errors. When you stop, the final text also goes to the clipboard, and Retry Last Recording runs the saved audio through Batch.

OpenAI is removing `whisper-1`, `gpt-4o-transcribe`, and `gpt-4o-mini-transcribe` from the API on 2027-02-26 and recommends `gpt-transcribe` or `gpt-live-transcribe` instead. From that date the Mac app, the CLI, and the server skip these models even when the config enables them and hide their toggles; if no other model is enabled, they use `gpt-transcribe`. The config needs no edit.

## Install

```sh
cp .env.example .env    # then put the key into OPENAI_API_KEY
./scripts/install.sh
```

It needs Rust (`rustup`) and Xcode. The script builds the CLI with `cargo` and the app with SwiftPM, signs the app, installs it to `~/Applications/Transcribator.app`, links the CLI to `~/.local/bin/transcribator`, and launches the app. Signing uses `SIGN_IDENTITY` (from the environment or `SIGN_IDENTITY=` in `.env`), falling back to the single `Apple Development` identity in the keychain or ad-hoc signing. On first install, it writes `~/.config/transcribator/config.json` with `envFile` set to this checkout's `.env`.

On first use macOS asks for:
- Microphone access, to record.
- Accessibility access, to paste with ⌘V. Without it the text only goes to the clipboard.

Requirements: Codex CLI logged in to ChatGPT for Luna, Claude Code logged in to Claude for Haiku, and `ffmpeg` for formats the API rejects and for recordings longer than ~23 minutes.

The Mac and iPhone apps share the icon `Resources/AppIcon.icon` (Icon Composer format). `scripts/make-icons.py` builds it from `Resources/AppIcon-source.png`; run it after changing the source.

## Linux

`scripts/install-linux.sh` builds the CLI with `cargo` and installs it to `~/.local/bin/transcribator`. Everything except the microphone works as on the Mac: `record` and `live` without `--file` or `--stdin` are macOS only. Install `ffmpeg` too: `chatgpt-dictation` uploads WebM like Codex Desktop, and its server answers 500 to a raw `.ogg`.

## CLI

```sh
transcribator voice.ogg                     # final text to stdout
transcribator -v a.ogg b.ogg c.ogg          # several files in parallel; -v prints each model's transcript and merge usage
transcribator --merger claude voice.ogg     # post-process with Haiku instead of Luna
transcribator --no-merge voice.ogg          # run only the first enabled model, no post-processing
transcribator -m gpt-transcribe voice.ogg   # one transcription model, still post-processed
transcribator --json voice.ogg              # all candidates, timings, and merge usage
transcribator merge -v --merger claude ~/Library/Application\ Support/Transcribator/history/<entry>
                                            # post-process saved transcripts again, without new API calls
transcribator record                        # record from the microphone until Enter
transcribator live                          # print text while you speak, Enter stops
transcribator live --file voice.ogg         # stream a file at real-time speed through the same path
transcribator live --stdin --json           # PCM16 24 kHz mono from stdin; deltas and the final text as JSON lines
transcribator config                        # effective settings and sync status
transcribator sync                          # sync the shared settings with the server now
transcribator models                        # known models and their menu titles, as JSON
```

## Config

`~/.config/transcribator/config.json`. Every key is optional:

| Key | Default | Meaning |
| --- | --- | --- |
| `envFile` | none | `.env` with `OPENAI_API_KEY`, used when the variable is not exported |
| `mode` | `batch` | `batch` or `live` |
| `liveModel` | `gpt-live-transcribe` | Realtime transcription model for Live |
| `liveDelay` | `high` | `minimal` to `xhigh`. `high` was slightly more accurate than `low` and only ~0.4 s later in testing |
| `liveLanguages` | auto | Language hints for Live, e.g. `["ru", "en"]` |
| `models` | `gpt-transcribe`, `gpt-4o-transcribe`, `whisper-1` | Enabled transcription models: any of these or `gpt-4o-mini-transcribe`. First model is the fallback if post-processing fails. Models retired by OpenAI are skipped from their removal date |
| `language` | auto | Language hint, e.g. `ru` |
| `prompt` | none | Hint for the transcription models. A vocabulary list here made `gpt-transcribe` invent terms in testing |
| `context` | none | Names and terms for the post-processing model only |
| `merger` | `codex` | `codex` (Luna), `claude` (Haiku), or `off` |
| `codexModel`, `codexEffort` | `gpt-6-luna`, `medium` | `low` left more recognition errors in testing |
| `claudeModel`, `claudeEffort` | `claude-haiku-5-5`, `low` | |
| `mergeInstructions` | none | Extra rules for the post-processing prompt |
| `codexPath`, `claudePath` | from `PATH` or `~/.local/bin` | CLI binaries |
| `hotkey` | `opt+space` | Menu bar hotkey: `ctrl`, `opt`, `shift`, `cmd` plus `space`, a letter, a digit, or `f1`–`f12` |
| `pasteResult` | `true` | Paste into the active app after copying |
| `historyLimit` | `200` | Saved entries to keep |
| `syncURL`, `syncToken` | none | Transcribator server and its `TRANSCRIBATOR_TOKEN`. With both set, the shared settings sync with the server |

The app rereads the config when its menu opens and when a recording starts.

## Settings sync

With `syncURL` and `syncToken`, the Mac shares `models`, `language`, `prompt`, `context`, `mergeInstructions`, `merger`, and the merge model and effort keys with the [server](server/README.md), so the iPhone app and the shortcut use the same settings. The other keys stay local.

The app syncs on launch, when its menu opens, after a menu change, and when a recording starts, in the background with a 5 s timeout; errors show in the menu. The CLI syncs only with `transcribator sync`. Each key is merged against the last synced values in `sync-state.json` next to the config: a key changed only on the Mac, also by hand in `config.json`, goes to the server, and every other key takes the server's value. On the first sync the server wins.

## History

Every run is saved to `~/Library/Application Support/Transcribator/history/<timestamp>/`: `result.json` with all candidates, timings, and merge token usage, `text.txt` with the final text, and `audio.m4a` for recordings. If the API or the merge fails, use Retry Last Recording in the menu.

## Live mode details

`gpt-live-transcribe` costs $0.017 per audio minute, about as much as the three batch models together ($0.0045 + $0.006 + $0.006). The app sends PCM16 24 kHz audio over `wss://api.openai.com/v1/realtime?intent=transcription` as one turn per recording and commits when you stop. Deltas only append, and their concatenation matched the final transcript in testing, so typed text never needs corrections. Typing uses Unicode key events and needs the same Accessibility permission as pasting.

## Luna vs Haiku

Measured on 11 saved recordings (8 dictations of 10–40 s and 3 voice messages of 30 s–2 min), same transcripts for every variant:

| Variant | Avg time | Max time | Input tokens per call | Output tokens per call |
| --- | --- | --- | --- | --- |
| Luna, `medium` | 6.8 s | 9.5 s | ~17,000 (Codex system prompt) | ~100 |
| Haiku, `medium` | 5.4 s | 11.3 s | ~2,100 | ~660 (with thinking) |
| Haiku, `low` | 4.3 s | 7.2 s | ~2,100 | ~420 (with thinking) |

Claude Code reported $0.0005–0.0008 per call at API list price for Haiku. Quality was close. Luna normalized terms more often ("Claude", "env-файл"), but once wrote "Loon" for "Луна". Haiku kept more of the raw wording ("на Клоде"), and at `medium` once replaced "Луны" with "LLM" and once changed "Попробуй сравни" to "Попробую сравнить".

Transcription itself takes 1–2 s for short dictation, so post-processing is most of the wait.

## License

MIT. See [LICENSE](LICENSE).

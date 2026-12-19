# Transcribator server

Runs the same pipeline as the Mac app over HTTPS for the iPhone: enabled transcription models in parallel, then post-processing with Luna (`codex exec`) or Haiku (`claude -p`) using the server's subscription login. Defaults to `gpt-transcribe`, then Luna. A Rust binary (`crates/server`) sharing the pipeline crate with the CLI.

The server keeps the shared settings: models, post-processing, language, prompt, and context. The Mac app, the iPhone app, and the shortcut all use them, and the apps change them through `/settings`.

## API

`POST /transcribe` with `Authorization: Bearer <TRANSCRIBATOR_TOKEN>` and the audio as the raw request body: m4a, mp3, wav, ogg, flac, or webm, up to 25 MB. A multipart form with a `file` field also works.

| Query | Meaning |
| --- | --- |
| `merge=0` | Skip post-processing: only the first model runs, and its transcript is returned |
| `language=ru` | Language hint for the transcription models, instead of the one in the settings |
| `format=json` | JSON instead of plain text, also with `Accept: application/json` |

The response is the final text as `text/plain`. JSON has `text`, `merged`, `merger`, `mergeMs`, `mergeError`, `ms`, and `transcripts` with each model's `text`, `error`, and `ms`. When post-processing fails, `text` is the first model's transcript and `mergeError` says why. Errors come back as plain text with 400, 401, 413, 415, or 502.

`GET /settings` returns `{"settings", "updatedAt", "options"}`. `settings` has the Mac config's shared keys: `models`, `language`, `prompt`, `context`, `mergeInstructions`, `merger`, `codexModel`, `codexEffort`, `claudeModel`, `claudeEffort`. `options` lists the known models and the mergers with `available` and a `note` when the server cannot run one, e.g. Claude Code is not logged in. `PUT /settings` takes any subset of `settings` (`null` clears an optional string) and returns the same shape. Both need the token. The settings are stored in `/var/lib/transcribator/settings.json`.

`GET /health` returns `ok` without auth.

In testing, `gpt-transcribe` took 0.8–2.6 s; Luna added ~6 s, mostly `codex exec` startup.

## Setup

1. Create `/etc/transcribator/server.env` from `server.env.example`, `chmod 600`.
2. Deploy: `TRANSCRIBATOR_SERVER=root@host ./scripts/deploy-server.sh` (`TRANSCRIBATOR_SSH_KEY` for a key file). It builds the server for Linux x86_64 (here on Linux; on a Mac on `TRANSCRIBATOR_BUILD_HOST`, an SSH host with `rustup`, default `wsl`), installs it to `/opt/transcribator/transcribator-server`, the unit to `/etc/systemd/system/transcribator.service`, and restarts it.
3. Add a Caddy site that proxies `/transcribe`, `/settings`, and `/health` to `127.0.0.1:8796`, with `request_body { max_size 26MB }`.

The service runs as root because it uses root's Codex login in `/root/.codex`. For Haiku, install Claude Code as root (`curl -fsSL https://claude.ai/install.sh | bash`), run `claude setup-token` on any machine with a browser, put the token into `server.env` as `CLAUDE_CODE_OAUTH_TOKEN`, and restart the service. The token is valid for a year. Then pick Haiku in either app.

Each request is saved to `/var/lib/transcribator/history/<time>-<id>/` with the audio and `result.json`. The newest `HISTORY_LIMIT` entries are kept. Logs: `journalctl -u transcribator`.

## iPhone shortcut

```sh
TRANSCRIBATOR_TOKEN=... ./scripts/make-shortcut.py https://host/transcribe Транскрибатор.shortcut
```

It builds a shortcut that records audio, sends it to the server, copies the text, and shows it in a notification, then signs it with `shortcuts sign` because iOS imports only signed files. The token is inside the file, so share it only through a private, short-lived link. Assign the shortcut to the Action Button in Settings → Action Button → Shortcut.

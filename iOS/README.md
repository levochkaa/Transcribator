# Transcribator for iPhone

The Action Button starts a recording with a Live Activity in the Dynamic Island and on the Lock Screen. The next press, or Stop in the Live Activity, uploads the audio to the Transcribator server, copies the text, and shows it in the Live Activity for a few seconds. The app keeps the history: tap an entry to copy it, swipe right to transcribe it again, swipe left to delete it.

## Build

```sh
cd iOS
xcodegen generate
open Transcribator.xcodeproj
```

Select your iPhone and run the `Transcribator` scheme. Signing uses `DEVELOPMENT_TEAM` from `Local.xcconfig` (see `Config.xcconfig`). To build under your own team, also change `bundleIdPrefix` and the App Group `group.com.levochkaa.Transcribator` in `project.yml` and `App/AppSettings.swift`. From the command line:

```sh
xcodebuild -project Transcribator.xcodeproj -scheme Transcribator -destination 'generic/platform=iOS' \
  -derivedDataPath DerivedData -allowProvisioningUpdates build
xcrun devicectl device install app --device <device-id> DerivedData/Build/Products/Debug-iphoneos/Transcribator.app
```

## Set up

1. Open the app once and allow the microphone.
2. Open `transcribator://configure?url=<server>&token=<token>` on the phone, or enter both in Settings.
3. Settings → Action Button → Shortcut → Transcribator → Транскрибировать.

The first recording asks to allow Live Activities. Without them iOS doesn't allow recording in the background, so the Action Button shows an error instead of recording.

## Keyboard

`TranscribatorKeyboard` is a dictation-only keyboard. A tap starts recording; the next tap stops it, inserts the text at the cursor, and switches to the next keyboard in the list. It does not record on its own, so it can sit last in the list and the globe passes through it harmlessly. Add it in Settings → General → Keyboard → Keyboards and turn on Full Access: without it the keyboard has no network and cannot read the server address and token, which the app keeps in the App Group `group.com.levochkaa.Transcribator`.

iOS gives keyboards no microphone through AVAudioSession, so the keyboard records with `getUserMedia()` and `MediaRecorder` in a hidden `WKWebView`; WebKit captures the audio in its own process. Apple can close this at any time. The recording stops when the keyboard goes away, and password and phone-number fields always show the system keyboard.

## Settings

Settings → Распознавание, Постобработка, Язык, and Контекст edit the transcription settings stored on the server through `GET`/`PUT /settings`. They are shared with the Mac app and the shortcut: the same model toggles and Luna/Haiku/Off choice as the Mac menu. Toggles save at once, text fields a second after you stop typing or when Settings closes. Options the server cannot run, e.g. Haiku without a Claude Code login there, are disabled with the server's note. The app keeps only the server address and token.

## Server API

`POST <server>/transcribe`, header `Authorization: Bearer <token>`, body: the m4a file. The server applies its settings, and the answer is the text as `text/plain`. See [server/README.md](../server/README.md).

## Debug

In Debug builds, `transcribator://debug/transcribe?file=<name>` runs a file from the app's Documents folder through the same path as a recording. `transcribator://debug/record` starts a recording and `transcribator://debug/cancel` drops it, to look at the Live Activity on a device without the Action Button:

```sh
xcrun devicectl device process launch --device <id> --payload-url transcribator://debug/record com.levochkaa.Transcribator.iOS
xcrun devicectl device process launch --device <id> com.apple.Preferences   # moves the app to the background
xcrun devicectl device capture screenshot --device <id> --destination island.png
```

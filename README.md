<div align="center">

<img src="App/Assets.xcassets/AppIcon.appiconset/icon_256.png" alt="Jarvis Simple" width="128" />

# Jarvis Simple

**Voice transcription for your Mac. Speak, and the text appears at your cursor, in any app,
including the terminal. On-device, free, no account.**

[![macOS](https://img.shields.io/badge/macOS-26+-000000?style=for-the-badge&logo=apple&logoColor=white)](#install)
[![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-Neural_Engine-1d1d1f?style=for-the-badge&logo=apple&logoColor=white)](#how-it-works)
[![100% on-device](https://img.shields.io/badge/100%25-on--device-36a41d?style=for-the-badge)](#privacy)
[![License: MIT](https://img.shields.io/badge/License-MIT-38b6ff?style=for-the-badge)](LICENSE)

</div>

## What it is

Jarvis Simple turns your voice into text, and that is all it does. Put the cursor anywhere, press a
shortcut, talk, and the text lands there.

I use it to talk to AI tools instead of typing to them: coding agents in the terminal, chat
windows, Slack, notes. Speaking is several times faster than typing, so I can get a whole thought
and its context out quickly, check the answer, and keep going. A small recognition error rarely
matters when the reader is an AI model.

## Features

- **Text at the cursor, in any app.** Native apps, browsers, Electron apps (VS Code, Slack) and
  terminals. Your clipboard is restored afterwards. A clipboard-only mode is available too.
- **Mixed languages.** The language is detected for each phrase, so you can switch between, say,
  Czech and English mid-sentence without changing any setting. Supported: Czech, English, Slovak,
  German, Spanish, French, Italian, Polish, Portuguese, Russian, Ukrainian.
- **Fast.** Speech is transcribed while you are still talking; the text is in place about a second
  after you stop.
- **Pause and take it back.** Pause a recording (the microphone turns off) and continue the same
  text later. A dictation you cancelled by mistake, or the last one you made, can be copied again
  from the menu.
- **Private.** Recognition runs on your Mac's Neural Engine (Whisper large-v3-turbo). No audio or
  text ever leaves the computer.
- **Free.** No subscription, no word limit, no account, open source.

## Install

Apple Silicon Mac (M1 or newer) with macOS 26 or newer.

**Homebrew**

```bash
brew install --cask ladronix/tap/jarvis-simple
```

**Or download** `JarvisSimple-<version>-arm64.dmg` from
[Releases](https://github.com/ladronix/jarvis-simple/releases/latest), open it and drag
**Jarvis** to Applications. The app is signed and notarized by Apple.

On first launch, allow **Microphone** and **Accessibility** when asked
(System Settings → Privacy & Security). The speech model (about 1.6 GB) downloads once; the
first start takes a minute or two while macOS prepares it, later starts take seconds.

Updates: `brew upgrade --cask jarvis-simple`, or download the new disk image and replace the app.

<details>
<summary>Build from source</summary>

Needs Xcode 26 and `brew install xcodegen`.

```bash
git clone https://github.com/ladronix/jarvis-simple.git && cd jarvis-simple
scripts/make-dev-cert.sh          # once per Mac: local signing certificate, keeps permissions across rebuilds
scripts/package.sh --install      # builds the app and installs it to /Applications
```

</details>

## Use

| | |
|---|---|
| Start recording | **⌘ ;** — or hold **⌃ ⌥ Space** while you speak |
| Stop and insert | **⌘ '** — or release **⌃ ⌥ Space** |
| Pause / resume | **⌘ /** — while paused, **⌘ ;** resumes too |
| Cancel | **⌘ .** |

1. Click where the text should go (a terminal, a chat box, a document).
2. Start recording and speak.
3. Stop. A sound confirms the text was inserted.

**Pause.** While you record, **⌘ /** turns the microphone off (the menu-bar icon shows a yellow
pause sign). Nothing is heard while paused. Press **⌘ /** or **⌘ ;** to continue; Stop inserts
everything you said before and after the pause as one text. The pause shortcut is active only
during a recording, so **⌘ /** keeps its normal meaning in your apps the rest of the time.

**Cancelled by mistake?** Cancel inserts nothing, but the text is not lost: open the menu and
choose **Copy cancelled dictation**. The same place offers **Copy last dictation** after a normal
one, for when the text went into the wrong window. The text is kept in memory only, until the
next dictation or until you quit Jarvis; **Forget last dictation** removes it at once.

Shortcuts, microphone, languages, a vocabulary list (names and terms the model should spell
correctly) and launch at login are in Settings, from the menu-bar icon.

## Uninstall

1. Settings → Privacy → **Delete Models…** (removes the downloaded models and quits), or delete
   `~/Library/Application Support/Jarvis` (and `~/Library/Application Support/FluidAudio` if a
   version before 0.1.1 created it).
2. Move **Jarvis** from Applications to the Trash (or `brew uninstall --cask --zap jarvis-simple`,
   which also removes the models and settings).
3. Optional: remove Jarvis from System Settings → Privacy & Security → Microphone and
   Accessibility, and from General → Login Items.

## Troubleshooting

- **Nothing is inserted, the text is only on the clipboard.** Accessibility is missing or stale.
  In System Settings → Privacy & Security → Accessibility, remove Jarvis with **−**, add it again,
  then choose **Restart Jarvis to apply permissions** in the menu (or quit and reopen Jarvis). This is needed once after switching from a build you
  made yourself to a release, because macOS ties the permission to the signature.
- **The microphone indicator flickers, or music in AirPods drops in quality while recording.**
  That is macOS switching a Bluetooth headset to its call profile when its microphone opens.
  Turn on Settings → Audio → **Prefer the built-in microphone over Bluetooth headsets** to record
  from the Mac's own microphone instead; it also gives better recognition.
- **"No audio from the microphone".** Pick another input in Settings → Audio, and check
  System Settings → Privacy & Security → Microphone.
- **The model download fails.** Jarvis resumes when you are back online. If it keeps failing,
  use **Re-download** in Settings → Models; every file is checked before use, so a damaged
  download is never loaded.
- **The first start after an update takes longer.** macOS prepares the model for the Neural
  Engine again; later starts take seconds.

## Privacy

Audio stays in memory and is discarded after each recording. Transcripts are never stored or
logged. The only network access is the one-time model download from huggingface.co, from fixed
versions whose checksums are built into the app. No analytics, no accounts. Details in
[PRIVACY.md](PRIVACY.md) and [SECURITY.md](SECURITY.md).

## How it works

```
microphone ─► voice activity detection ─► Whisper on the Neural Engine ─► text at the cursor
              (splits speech at pauses)     (language detected per chunk)   (Accessibility or ⌘V)
```

Built with Swift and SwiftUI on [WhisperKit](https://github.com/argmaxinc/argmax-oss-swift) and
[FluidAudio](https://github.com/FluidInference/FluidAudio) (Silero VAD).

## Development

```bash
cd Core && swift build && swift test    # core library, CLI and tests
scripts/lint.sh                         # swift-format
scripts/build.sh Debug --open           # Debug build of the app
```

See [AGENTS.md](AGENTS.md) for the code layout and runtime notes.

## Feedback

Found a problem? Use **Report an Issue…** in the menu, or open an
[issue](https://github.com/ladronix/jarvis-simple/issues). Security problems: see
[SECURITY.md](SECURITY.md). Contributions: [CONTRIBUTING.md](CONTRIBUTING.md). Changes per
version: [CHANGELOG.md](CHANGELOG.md).

## License

[MIT](LICENSE)

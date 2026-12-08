# Changelog

All notable changes to Jarvis Simple. Versions follow [Semantic Versioning](https://semver.org).

## [0.2.0] - 2026-12-07

### Added
- **Pause and resume.** A new shortcut (⌘/ by default, changeable in Settings → Hotkeys) turns the
  microphone off in the middle of a recording and keeps what was said. Press it again, or press
  the start shortcut, to continue; Stop inserts everything as one text. The shortcut is registered
  only while a recording is active, so ⌘/ stays free for other apps otherwise. The menu-bar icon
  shows a yellow pause sign while paused.
- **Recover a cancelled dictation.** Cancel still inserts nothing, but the speech is transcribed
  in the background and the menu offers "Copy cancelled dictation". After a normal dictation the
  same place offers "Copy last dictation". The text is held in memory only, until the next
  dictation or until the app quits; "Forget last dictation" removes it immediately.

### Changed
- FluidAudio updated from 0.18.4 to 0.18.5 (upstream changes reviewed; voice-activity detection
  is unchanged).

### Fixed
- Local builds failed after a dependency update because Xcode was not allowed to fetch the newly
  pinned version. Builds still use only the versions in `Core/Package.resolved`.

## [0.1.1] - 2026-11-28

### Security
- Speech and voice-activity models are downloaded from fixed Hugging Face commits and every file
  is checked against its recorded SHA-256 before use. Files that do not match are downloaded
  again. Existing downloads are verified once on the first launch (a few seconds), not fetched
  again.
- Builds use exactly the dependency versions in `Core/Package.resolved`.

### Changed
- Smaller app: unused parts of FluidAudio (a prebuilt text-normalization library, text-to-speech
  and speaker diarization) are no longer included. The app binary went from 25.7 MB to 10.4 MB.
- The voice-activity model now lives with the speech models in
  `~/Library/Application Support/Jarvis/Models`.

### Removed
- One-time import of settings from an earlier prototype (`~/.jarvis_config.json`).

## [0.1.0] - 2026-11-27

First public release: on-device dictation into any app, mixed-language detection, push-to-talk,
Developer ID signed and notarized, Homebrew cask.

[0.2.0]: https://github.com/ladronix/jarvis-simple/releases/tag/v0.2.0
[0.1.1]: https://github.com/ladronix/jarvis-simple/releases/tag/v0.1.1
[0.1.0]: https://github.com/ladronix/jarvis-simple/releases/tag/v0.1.0

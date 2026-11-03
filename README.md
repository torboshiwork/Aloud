# Aloud

A macOS menu-bar dictation app — hold **Fn**, speak, release, and the AI-corrected text is pasted into whatever you're typing. Think Wispr Flow, powered by Groq with a single free API key.

**Website:** https://torboshiwork.github.io/Aloud/

![Aloud](assets/logo.png)

> Forked from [Gamezxz/WhisperApp](https://github.com/Gamezxz/WhisperApp) and rebranded to **Aloud** at v2.0.0.

## Features

- 🎙️ **Global hotkey** — default is the **Fn key alone**, hold-to-talk; toggle mode: double-tap to start, single tap to stop. Fully configurable in Settings.
- ⚡ **One key, one provider** — a single Groq API key powers both transcription (`whisper-large-v3`) and AI correction (`qwen/qwen3.8-27b`)
- ✨ **AI text correction** — fixes misheard words only; a correction that changes more than 15% is discarded
- 🔇 **No ghost text** — takes with no speech are never sent, so a mis-press pastes nothing
- 📋 **Auto-paste** into the app you started in (simulates ⌘V); if you switched apps, the text waits on the clipboard
- 🛟 **Nothing lost to a bad connection** — a take that fails to transcribe is kept locally (`~/.aloud/failed/`, newest 5, deleted after 24 h) and can be retried or discarded from the menu
- 🕘 **Recent Text** in the menu holds your last 5 results, in memory only
- 🚀 **Launch at Login**, on from the first run; switch it off in the menu or Settings
- ⎋ **Esc** cancels the take you're recording
- 🎙️ The mic stays open for 5 minutes after a dictation so the next one keeps its first word; audio stays in a 0.75 s buffer in memory until you press the key
- 🌊 Live waveform + status overlay (recording → transcribing → fixing → done)
- 🔒 Key stored locally (`~/.aloud/` or `GROQ_API_KEY` in your shell), never bundled or shipped
- ⚠️ Signed with an Apple Development certificate, **not notarized** — the first launch on any other Mac needs System Settings › Privacy & Security › Open Anyway

## Requirements

- macOS 13+
- **Permissions:** Microphone + Accessibility (for auto-paste)
- A free Groq API key from [console.groq.com](https://console.groq.com)

## Install

1. Download `Aloud-x.x.dmg` from [Releases](../../releases) (or the [website](https://torboshiwork.github.io/Aloud/))
2. Drag **Aloud** to **Applications**
3. Open it — a mic icon appears in the menu bar
4. **System Settings → Privacy & Security:** enable **Microphone** and **Accessibility**
5. Click the mic icon → **Settings…** → paste your Groq API key
6. Hold **Fn** and speak

To start it at login, drop a LaunchAgent in `~/Library/LaunchAgents/com.torboshi.aloud.plist`
pointing `ProgramArguments` at `/Applications/Aloud.app/Contents/MacOS/Aloud`
with `RunAtLoad` set, then `launchctl bootstrap gui/$(id -u) <that plist>`.

Building from source: `./make_app.sh` builds, signs, and installs straight over
`/Applications/Aloud.app`, so there is never a second copy at a different version.

## Configure the key

The key is read from (in order): the Settings UI (saved to `~/.aloud/`) → shell env (`~/.zshrc`).

```sh
# optional: put the key in ~/.zshrc instead of the Settings UI
export GROQ_API_KEY="gsk_..."
```

## Build from source

```bash
git clone https://github.com/torboshiwork/Aloud
cd Aloud
./run.sh             # dev loop: build + launch the app
./make_dmg.sh        # build → sign → .dmg (notarize+staple only with a Developer ID)
```

Notarization in `make_dmg.sh` expects a keychain profile named `aloud-notary`
(`xcrun notarytool store-credentials`). For a stable signature (so macOS remembers
permissions across rebuilds), sign with your own **Developer ID Application**
certificate — the build scripts auto-detect it.

### Release checklist

1. Bump version in `Info.plist`
2. `./make_dmg.sh`
3. `gh release create vX.Y *.dmg`
4. Update the download link + version badge + JSON-LD (`softwareVersion`, `downloadUrl`) in `docs/index.html`

## Architecture

- SwiftUI menu-bar app (`LSUIElement`), `NSEvent` global hotkey (`HotkeyManager.swift`)
- `AVAudioEngine` → 16 kHz mono Int16 WAV recording
- STT + LLM correction via Groq's OpenAI-compatible API
- Floating `NSPanel` + SwiftUI status overlay
- Provider registries (`STTProvider.swift`, `LLMProvider.swift`) still support other
  OpenAI/Anthropic-compatible endpoints internally, but the Settings UI is Groq-only
- Promo site lives in `docs/` (GitHub Pages, cream/clay theme, full SEO meta)

## License

None yet — and that matters.

The upstream project this is forked from, [Gamezxz/WhisperApp](https://github.com/Gamezxz/WhisperApp),
ships no licence, so by default all rights are reserved to its author. This fork inherits that:
you may read and fork it here, but nobody has been granted the right to redistribute it.
The "MIT" that used to sit here was never backed by a LICENSE file in either repo.

Ask upstream for a licence before publishing builds.

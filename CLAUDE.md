# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

> A detailed contributor guide already exists in `AGENTS.md` (code style, git/PR workflow, macOS pitfalls, worktree rules). Read it for conventions. This file covers build/test commands and the big-picture architecture.

## Commands

```bash
make build          # Build VocaMac.app in repo root (fast dev iteration) → scripts/build.sh
make install        # Build + install to /Applications
make install-cli    # Install `vocamac` / `vocamac-build` CLIs to ~/.local/bin
make setup-signing  # One-time per machine: create local signing identity (see "Signing & permissions")
make run            # Launch the locally built VocaMac.app
make dmg            # Build distributable DMG (dist/) → scripts/dist.sh
make test           # swift test
make clean          # swift package clean + remove VocaMac.app, .build, dist

swift test                                   # run all tests (what CI runs)
swift test --filter VocaMacTests/<testName>  # run a single test
```

macOS-only build (needs AppKit/CoreML/AVFoundation). CI runs on `macos-15` via `.github/workflows/ci.yml` (`swift build` + `swift test`). Website deploys on release via `.github/workflows/deploy-website.yml`.

### Building without Xcode (Command Line Tools only)

Recent macOS SDKs implement SwiftUI `@State` and `#Preview` as compiler macros whose plugins ship **only with Xcode**. With just Command Line Tools they fail with `plugin for module 'SwiftUIMacros' not found`. So:

- **Never use `@State`** in views — use `@ViewState private var …` (`Views/ViewState.swift`, a `DynamicProperty` wrapping a plain `SwiftUI.State`; identical behavior, including `$binding`).
- **`#Preview` must stay behind `#if DEBUG && ENABLE_PREVIEWS`.**
- **`swift test` doesn't run locally** without Xcode: the tests use `XCTest`, which Command Line Tools don't ship (`Testing.framework` is available). CI (macos-15 + Xcode) runs them.
- `build.sh` sets the bundle minimum (`MIN_MACOS`, Info.plist + asset catalog) — keep it equal to `platforms` in `Package.swift`.

### Build output location

Swift 6.4+'s build system puts products in `.build/out/Products/<Config>/`, not `.build/arm64-apple-macosx/<config>/` (which may still hold a stale binary from an older toolchain). Scripts must resolve it with `swift build -c <config> --show-bin-path`; `build.sh` also refuses to package a binary older than `Sources/`. To confirm an install contains a change, grep the installed binary for a new string literal: `LC_ALL=C grep -a -c "<literal>" /Applications/VocaMac.app/Contents/MacOS/VocaMac`.

### Signing & permissions

macOS (TCC) keys Accessibility / Input Monitoring grants to the app's *designated requirement*. Ad-hoc signing makes that the cdhash, which changes every build → permissions reset on every rebuild. `scripts/setup-signing.sh` creates a self-signed "VocaMac Local Signing" identity in the login keychain; `build.sh` uses it automatically when present (falls back to ad-hoc otherwise, or force ad-hoc with `VOCAMAC_ADHOC=1`). The requirement then becomes `identifier "com.vocamac.app" and certificate leaf = H"…"`, stable across builds. Check with `codesign -d -r- VocaMac.app`.

When switching from ad-hoc to the local identity, stale TCC entries from old builds can show "on" but not apply — clear them once with `tccutil reset Accessibility com.vocamac.app && tccutil reset ListenEvent com.vocamac.app`, then re-grant and restart the app.

## Architecture

Native macOS **menu bar app** (SwiftUI, SPM, Swift 5.9+, macOS 14+) for local push-to-talk dictation. Dependencies: **WhisperKit** (Whisper, CoreML), **FluidAudio** (Parakeet ASR + Silero VAD), **ten-vad** (dynamic framework embedded by `build.sh`).

The end-to-end flow: **hotkey → capture audio → transcribe → inject text at cursor**.

- `App/VocaMacApp.swift` — entry point, `MenuBarExtra`, wires services together, owns `AppState`.
- `Models/AppState.swift` — **single source of truth** (`ObservableObject`, `@MainActor`). Central reactive state (`isRecording`, `appStatus`, `audioLevel`, settings). Views observe it; services mutate it. This is the largest/most important file (~1,150 lines) — start here to understand app behavior.
- `Services/` — all business logic:
  - `HotKeyManager` — `CGEventTap` global key interception (push-to-talk + double-tap toggle).
  - `AudioEngine` — `AVAudioEngine` mic capture + audio level metering.
  - `WhisperService` — WhisperKit transcription; uses `ModelManager` for download/load/hardware-based model selection. Decoding uses temperature fallback (2 retries, compression-ratio 2.4 / log-prob -1.0), `noSpeechThreshold` 0.6, `suppressBlank`, VAD chunking for clips >30 s, and an optional `contextPrompt` (tail of previously injected live text → `promptTokens`, max 64 tokens).
  - `ParakeetAsrService` — alternative ASR backend (NVIDIA Parakeet via FluidAudio); output passes through `TextNormalizer` (spoken numbers → digits).
  - `SpeechSegmenter` (Silero) / `TenVadSegmenter` (ten-vad) — neural VAD for live mode, behind the `SpeechSegmenting` protocol; `AudioEngine` has an energy-VAD fallback.
  - `TranscriptFilter` — strips non-speech annotations (`[coughing]`, `(door closes)`, `{…}`, `<…>`, `*laughs*`) before injection; applied on every output path (live, normal, file).
  - `TextInjector` — inserts transcribed text via `NSPasteboard` + synthetic `CGEvent` paste.
  - `CursorOverlayManager` — floating mic indicator near the text cursor.
  - `SystemInfo` / `SoundManager` / `Logger` — hardware detection, sound cues, logging.
- `Views/` — thin SwiftUI views (`MenuBarView`, `SettingsView`, `OnboardingView`; local view state via `@ViewState`). No business logic; observe `AppState`, dispatch actions.

### Live segmentation (how continuous dictation is chunked)

Policy lives in `SegmentationPolicy` (`Services/SpeechSegmenting.swift`) and is shared by Silero, ten-vad and the energy fallback:

- A phrase is transcribed when the speaker **pauses**; the required pause **shrinks as the phrase grows** (`requiredPause`): <8 s → 2.0 s, 8–15 s → 1.0 s, 15–22 s → 0.5 s, ≥22 s → 0.25 s. Long monologues are thus cut at natural breaths and transcribed progressively.
- Fallback hard cap `maxSegmentDuration` = 28 s (under Whisper's 30 s window): cut at the quietest 100 ms in the last 4 s (`splitIndex`); remainder stays buffered — no audio dropped.
- Pre-roll holds audio from *before* the onset chunk (Silero 0.6 s, ten-vad 0.4 s) — the onset chunk must not be in the pre-roll (that previously duplicated audio and clipped word starts). Trailing hangover silence is trimmed to 0.4 s before transcription (long silence makes Whisper hallucinate).
- Live chunks are transcribed strictly in order via `liveChunkTail` in `AppState`.

### Recording limits

**Auto Mic Off** (Settings → General; `autoMicOffEnabled` / `autoMicOffSeconds`, 5–1800 s) is a *silence* timeout: `AudioEngine` fires `onIdleTimeout` when no speech has been detected (adaptive energy VAD, `lastSoundTime`) for that long, then `AppState` stops and transcribes. Continuous speech keeps resetting it, so it never cuts an active speaker. Separately, `maxRecordingSeconds` (1800 s) is a hard safety backstop on total length (`onMaxDurationReached`).

Key macOS constraints (see AGENTS.md "Common Pitfalls"): `MenuBarExtra` labels ignore SwiftUI colors — use `NSImage` with `isTemplate = false` for colored icons; heavy work (transcription, model load) runs off-main, UI updates dispatch to `@MainActor`.

## Website

`web/` is pure static HTML/CSS/JS (no build tooling). Test locally: `cd web && python3 -m http.server 8080`. Custom domain `vocamac.com` via `web/CNAME`.

## Docs

`docs/ARCHITECTURE.md`, `docs/DATA_MODEL.md`, `docs/PRD.md` hold deeper design context.



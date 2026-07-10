# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

> A detailed contributor guide already exists in `AGENTS.md` (code style, git/PR workflow, macOS pitfalls, worktree rules). Read it for conventions. This file covers build/test commands and the big-picture architecture.

## Commands

```bash
make build          # Build VocaMac.app in repo root (fast dev iteration) → scripts/build.sh
make install        # Build + install to /Applications
make install-cli    # Install `vocamac` / `vocamac-build` CLIs to ~/.local/bin
make run            # Launch the locally built VocaMac.app
make dmg            # Build distributable DMG (dist/) → scripts/dist.sh
make test           # swift test
make clean          # swift package clean + remove VocaMac.app, .build, dist

swift test                                   # run all tests (what CI runs)
swift test --filter VocaMacTests/<testName>  # run a single test
```

macOS-only build (needs AppKit/CoreML/AVFoundation). CI runs on `macos-15` via `.github/workflows/ci.yml` (`swift build` + `swift test`). Website deploys on release via `.github/workflows/deploy-website.yml`.

`make build` re-applies ad-hoc code signing and entitlements each time — this **resets Accessibility & Input Monitoring permissions** on every rebuild (expected with ad-hoc signing).

## Architecture

Native macOS **menu bar app** (SwiftUI, SPM, Swift 5.9+, macOS 13+) for local push-to-talk dictation. Only dependency is **WhisperKit** (CoreML on-device STT).

The end-to-end flow: **hotkey → capture audio → transcribe → inject text at cursor**.

- `App/VocaMacApp.swift` — entry point, `MenuBarExtra`, wires services together, owns `AppState`.
- `Models/AppState.swift` — **single source of truth** (`@Observable`). Central reactive state (`isRecording`, `appStatus`, `audioLevel`, settings). Views observe it; services mutate it. This is the largest/most important file (~760 lines) — start here to understand app behavior.
- `Services/` — all business logic:
  - `HotKeyManager` — `CGEventTap` global key interception (push-to-talk + double-tap toggle).
  - `AudioEngine` — `AVAudioEngine` mic capture + audio level metering.
  - `WhisperService` — WhisperKit transcription; uses `ModelManager` for download/load/hardware-based model selection.
  - `Qwen3AsrService` — alternative ASR backend (newer, untracked in git — in active development).
  - `TextInjector` — inserts transcribed text via `NSPasteboard` + synthetic `CGEvent` paste.
  - `CursorOverlayManager` — floating mic indicator near the text cursor.
  - `SystemInfo` / `SoundManager` / `Logger` — hardware detection, sound cues, logging.
- `Views/` — thin SwiftUI views (`MenuBarView`, `SettingsView`, `OnboardingView`). No business logic; observe `AppState`, dispatch actions.

Key macOS constraints (see AGENTS.md "Common Pitfalls"): `MenuBarExtra` labels ignore SwiftUI colors — use `NSImage` with `isTemplate = false` for colored icons; heavy work (transcription, model load) runs off-main, UI updates dispatch to `@MainActor`.

## Website

`web/` is pure static HTML/CSS/JS (no build tooling). Test locally: `cd web && python3 -m http.server 8080`. Custom domain `vocamac.com` via `web/CNAME`.

## Docs

`docs/ARCHITECTURE.md`, `docs/DATA_MODEL.md`, `docs/PRD.md` hold deeper design context.



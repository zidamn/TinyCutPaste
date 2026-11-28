# TinyCutPaste

Native macOS Finder Cut/Paste (`⌘X` / `⌘V` + right-click menu) and lightweight in-memory clipboard history for Apple Silicon.

## Features

- **Native Finder Cut & Paste**: Use `⌘X` / `⌘V` or Finder's right-click **Cut** / **Paste** menu. Moves are performed directly by Finder's own *Move Item Here* action, preserving Finder's native progress window, conflict dialogs, and Undo/Redo stack.
- **File Identity Safeguards**: Validates device/inode before moving so renamed or replaced files fail closed without data loss. Copying (`⌘C`) or explicit native Move (`⌥⌘V`) cancels any pending Cut.
- **In-Memory Clipboard History (`⌃⌘V`)**:
  - Captures UTF-8 text and lossless PNG/TIFF images (preserving transparency, Display P3 profiles, multi-page TIFFs, EXIF orientation, and multi-item boundaries).
  - Strictly in RAM only (up to 200 items / 128 MB, 24-hour TTL) — **nothing is written to disk**, and history clears automatically when you quit TinyCutPaste.
  - Instant search, app exclusions, Pause/Clear controls, and automatic filtering of password-manager markers (`ConcealedType` / `TransientType`) and Finder file copies.
  - Selecting an entry copies it back to the clipboard and returns focus to your previous app (never auto-pastes).
- **Minimal Native Architecture**: Just two binaries (`TinyCutPaste.app` menu-bar app + sandboxed `TinyCutPasteFinder.appex` extension over `CFMessagePort`), zero background `launchd` helpers, zero third-party dependencies.

## Requirements

- macOS 13.0+ on Apple Silicon (`arm64`)
- Xcode Command Line Tools (`xcode-select --install`) to build from source

## Shortcuts

- **Finder Cut / Paste**: `⌘X` / `⌘V` (or right-click → **Cut** / **Paste**)
- **Toggle Clipboard History**: `⌃⌘V` (Control + Command + V) from any app

## Build & Test

```bash
# Run curated unit tests (Finder safety, AX move outcomes, privacy markers, image fidelity, in-memory history)
bash test.sh

# Build and ad-hoc sign (Apple Silicon)
bash build.sh

# Optional: sign with a local code-signing certificate SHA-1 so macOS keeps Accessibility/Automation grants across rebuilds
bash build.sh build/TinyCutPaste.app <CERT_SHA1>
```

## First Launch & Permissions

1. Open `TinyCutPaste.app` (if downloaded from Releases, right-click → **Open** or allow it in **System Settings → Privacy & Security** since release builds are ad-hoc signed without Apple notarization).
2. Click the scissors menu-bar icon → **Setup & Permissions…**:
   - Enable **TinyCutPaste** in **Finder Extensions…** for right-click Cut/Paste.
   - Approve **Accessibility** and **Finder Automation** in **Shortcut & Finder Permissions…** for `⌘X`/`⌘V` and native Finder moves.
   - Optionally enable **Start at login**.

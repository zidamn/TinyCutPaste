# TinyCutPaste

Native macOS Finder Cut/Paste (`⌘X` / `⌘V` + right-click menu) and ultra-lightweight in-memory clipboard history for Apple Silicon (~18 MiB footprint, zero external dependencies).

## Features

- **Native Finder Cut & Paste**: Use `⌘X` / `⌘V` or Finder's right-click **Cut** / **Paste** menu. Moves are performed directly by Finder's own *Move Item Here* action via Accessibility (`⌥⌘V` attribute match + localized fallback), preserving Finder's native progress window, conflict dialogs, and Undo/Redo stack.
- **File Identity Safeguards**: Validates device/inode before moving so renamed or replaced files fail closed without data loss. Copying (`⌘C`) or explicit native Move (`⌥⌘V`) cancels any pending Cut.
- **Floating In-Memory Clipboard History (`⌃⌘V`)**:
  - Opens a translucent cursor-anchored popup panel that auto-dismisses on clicking outside or pressing `Esc` (and releases all UI thumbnail caches immediately when hidden).
  - **Instant keyboard selection**: Press **`Enter`**, **`1`–`9`**, **`⌘1`–`⌘9`**, or click any item to copy and auto-paste straight into your active app.
  - **Single-item delete**: Press **`⌫`** (or `⌘⌫` / right-click → **Delete**) to remove an individual entry, or **Clear** to wipe all items while keeping capture running.
  - Captures UTF-8 text and lossless PNG/TIFF images (preserving transparency, Display P3 profiles, multi-page TIFFs, EXIF orientation, and multi-item boundaries).
  - Strictly in RAM only (up to 200 items / 128 MB, 24-hour TTL) — **nothing is written to disk**, and history clears automatically when you quit TinyCutPaste.
  - Automatically skips password-manager markers (`ConcealedType` / `TransientType`) and Finder file copies, plus per-app exclusions and Pause toggle.
- **Minimal Native Architecture**: Just two binaries (`TinyCutPaste.app` menu-bar app + sandboxed `TinyCutPasteFinder.appex` extension over `CFMessagePort`), native `com.apple.accessibility.api` notifications (no idle polling), zero background `launchd` helpers, zero third-party dependencies.

## Requirements

- macOS 13.0+ on Apple Silicon (`arm64`)
- Xcode Command Line Tools (`xcode-select --install`) to build from source

## Shortcuts

- **Finder Cut / Paste**: `⌘X` / `⌘V` (or right-click → **Cut** / **Paste**)
- **Toggle Clipboard History**: `⌃⌘V` (Control + Command + V) from any app
  - `Enter` / `1`–`9` / `⌘1`–`⌘9` / click: Copy & paste into active app
  - `⌫` / `⌘⌫` / right-click → Delete: Delete single entry
  - `Esc` / click outside: Close popup

## Build, Test & Install

```bash
# Run curated unit tests (Finder safety, AX move outcomes, privacy markers, image fidelity, in-memory history)
bash test.sh

# Build and ad-hoc sign (Apple Silicon)
bash build.sh

# Optional: sign with a local code-signing certificate SHA-1 so macOS keeps permissions across rebuilds
bash build.sh build/TinyCutPaste.app <CERT_SHA1>

# Install to /Applications and point Finder's extension there
ditto build/TinyCutPaste.app /Applications/TinyCutPaste.app
pluginkit -a /Applications/TinyCutPaste.app/Contents/PlugIns/TinyCutPasteFinder.appex
pluginkit -e use -i local.TinyCutPaste.Finder
open /Applications/TinyCutPaste.app
```

## First Launch & Permissions

1. Open `/Applications/TinyCutPaste.app` (if downloaded from Releases, right-click → **Open** or approve it in **System Settings → Privacy & Security** since release builds are ad-hoc signed without Apple notarization).
2. Click the scissors menu-bar icon → **Setup & Permissions…**:
   - Enable **TinyCutPaste** in **Finder Extensions…** for right-click Cut/Paste.
   - Approve **Accessibility / Device Control & Data Access** and **Automation → Finder** in **Shortcut & Finder Permissions…** for Finder `⌘X`/`⌘V`, native moves, and History auto-paste.
   - Optionally enable **Start at login**.

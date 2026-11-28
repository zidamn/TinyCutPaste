#!/bin/bash
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "$0")" && pwd)"
DESTINATION="${1:-$SOURCE_ROOT/build/TinyCutPaste.app}"
SIGNING_IDENTITY="${2:--}"
BUILD_VERSION="${3:-406}"

WORK_DIR="$SOURCE_ROOT/build/work"
MODULE_CACHE="$WORK_DIR/module-cache"
mkdir -p "$WORK_DIR" "$MODULE_CACHE"

EXTENSION="$DESTINATION/Contents/PlugIns/TinyCutPasteFinder.appex"
mkdir -p "$DESTINATION/Contents/MacOS" "$EXTENSION/Contents/MacOS"

FLAGS=(
    -O -whole-module-optimization -warnings-as-errors -swift-version 5
    -target arm64-apple-macos13.0
    -module-cache-path "$MODULE_CACHE"
    -module-name TinyCutPaste
    -parse-as-library
)

SHARED=(
    "$SOURCE_ROOT/Sources/CutState.swift"
    "$SOURCE_ROOT/Sources/FinderMenuBridge.swift"
)

APP_SOURCES=(
    "${SHARED[@]}"
    "$SOURCE_ROOT/Sources/FinderScripting.swift"
    "$SOURCE_ROOT/Sources/FinderAccess.swift"
    "$SOURCE_ROOT/Sources/ClipboardCoordinator.swift"
    "$SOURCE_ROOT/Sources/NativeCoordinator.swift"
    "$SOURCE_ROOT/Sources/FinderKeyboard.swift"
    "$SOURCE_ROOT/Sources/HistoryTypes.swift"
    "$SOURCE_ROOT/Sources/HistoryCodec.swift"
    "$SOURCE_ROOT/Sources/HistoryCaptureReader.swift"
    "$SOURCE_ROOT/Sources/HistoryPasteboard.swift"
    "$SOURCE_ROOT/Sources/InMemoryHistory.swift"
    "$SOURCE_ROOT/Sources/HistoryHotKey.swift"
    "$SOURCE_ROOT/Sources/HistoryView.swift"
    "$SOURCE_ROOT/Sources/App.swift"
)

xcrun clang -target arm64-apple-macos13.0 -c "$SOURCE_ROOT/Resources/ExtensionMain.c" -o "$WORK_DIR/extension-main.o"
xcrun swiftc "${FLAGS[@]}" "${APP_SOURCES[@]}" -framework Carbon -o "$DESTINATION/Contents/MacOS/TinyCutPaste"
xcrun swiftc "${FLAGS[@]}" "${SHARED[@]}" "$SOURCE_ROOT/Sources/FinderExtension.swift" "$WORK_DIR/extension-main.o" -o "$EXTENSION/Contents/MacOS/TinyCutPasteFinder"

/usr/bin/python3 - "$DESTINATION" "$EXTENSION" "$WORK_DIR" "$BUILD_VERSION" <<'PLISTS'
from pathlib import Path
import plistlib, sys

app, ext, work = map(Path, sys.argv[1:4])
build = sys.argv[4]
base = dict(
    CFBundleInfoDictionaryVersion='6.0',
    CFBundleShortVersionString='4.1.0',
    CFBundleVersion=build,
    LSMinimumSystemVersion='13.0',
)

(app / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(
    base,
    CFBundleIdentifier='local.TinyCutPaste',
    CFBundleName='TinyCutPaste',
    CFBundleExecutable='TinyCutPaste',
    CFBundlePackageType='APPL',
    LSUIElement=True,
    NSAppleEventsUsageDescription='Read selected Finder files and destinations so Finder can perform Cut and Paste.',
)))

(ext / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(
    base,
    CFBundleIdentifier='local.TinyCutPaste.Finder',
    CFBundleName='TinyCutPaste',
    CFBundleExecutable='TinyCutPasteFinder',
    CFBundlePackageType='XPC!',
    NSExtension=dict(
        NSExtensionPointIdentifier='com.apple.FinderSync',
        NSExtensionPrincipalClass='TinyCutPasteFinder',
    ),
)))

(work / 'app.entitlements').write_bytes(plistlib.dumps({
    'com.apple.security.automation.apple-events': True,
}))

(work / 'extension.entitlements').write_bytes(plistlib.dumps({
    'com.apple.security.app-sandbox': True,
    'com.apple.security.files.user-selected.read-only': True,
    'com.apple.security.temporary-exception.mach-lookup.global-name': ['local.TinyCutPaste.menu.v1'],
}))
PLISTS

if [ "${TCP_COMPILE_ONLY:-0}" = "1" ]; then
    echo "Compiled (unsigned): $DESTINATION"
    exit 0
fi

/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none --options runtime --entitlements "$WORK_DIR/extension.entitlements" "$EXTENSION"
/usr/bin/codesign --force --sign "$SIGNING_IDENTITY" --timestamp=none --options runtime --entitlements "$WORK_DIR/app.entitlements" "$DESTINATION"
/usr/bin/codesign --verify --deep --strict "$DESTINATION"
echo "Built and signed: $DESTINATION"

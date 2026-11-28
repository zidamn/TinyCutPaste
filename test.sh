#!/bin/bash
set -euo pipefail

SOURCE_ROOT="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$SOURCE_ROOT/build/test-work"
MODULE_CACHE="$WORK_DIR/module-cache"
mkdir -p "$WORK_DIR" "$MODULE_CACHE"

SOURCES=(
    "$SOURCE_ROOT/Sources/CutState.swift"
    "$SOURCE_ROOT/Sources/FinderMenuBridge.swift"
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
    "$SOURCE_ROOT/Tests/Tests.swift"
    "$SOURCE_ROOT/Tests/FinderTests.swift"
    "$SOURCE_ROOT/Tests/HistoryTests.swift"
)

xcrun swiftc -O -warnings-as-errors -swift-version 5 \
    -target arm64-apple-macos13.0 \
    -module-cache-path "$MODULE_CACHE" \
    -parse-as-library \
    "${SOURCES[@]}" \
    -o "$WORK_DIR/tinycutpaste-tests"

if [ "${TCP_COMPILE_ONLY:-0}" = "1" ]; then
    echo "Compiled test binary: $WORK_DIR/tinycutpaste-tests"
    exit 0
fi

"$WORK_DIR/tinycutpaste-tests"

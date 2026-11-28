#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
swift test

BUILD_ARGS=(-c release)
if [[ "${1:-}" == "--universal" ]]; then
    BUILD_ARGS+=(--arch arm64 --arch x86_64)
fi

swift build "${BUILD_ARGS[@]}"
BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"

APP="StorageViewer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"
cp "$BIN_DIR/StorageViewer" "$APP/Contents/MacOS/StorageViewer"
cp packaging/Info.plist "$APP/Contents/Info.plist"
cp packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
chmod +x "$APP/Contents/MacOS/StorageViewer"
codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"

#!/bin/bash
# Builds Stillpost.app: the Rust core as a static library, the Swift app
# linked against it, bundled with an Info.plist. Run from client-macos/.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== core (cargo, release) =="
cargo build --release --manifest-path ../protocol/Cargo.toml
cp ../protocol/target/release/libstillpost_core.a Sources/SPCore/libstillpost_core.a

echo "== app (swift build, release) =="
swift build -c release 2>&1 | tail -1

APP=build/Stillpost.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
BIN=$(swift build -c release --show-bin-path)
cp "$BIN/Stillpost" "$APP/Contents/MacOS/Stillpost"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Stillpost</string>
    <key>CFBundleDisplayName</key><string>Stillpost</string>
    <key>CFBundleIdentifier</key><string>dev.stillpost.mac</string>
    <key>CFBundleVersion</key><string>0.1.0</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>Stillpost</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHumanReadableCopyright</key><string>Apache License 2.0</string>
    <key>NSCameraUsageDescription</key><string>Video calls need the camera. Frames are encrypted before they leave this device.</string>
    <key>NSMicrophoneUsageDescription</key><string>Calls need the microphone. Audio is encrypted before it leaves this device.</string>
</dict>
</plist>
PLIST

echo "== smoke (headless round trip) =="
"$APP/Contents/MacOS/Stillpost" --smoke "${1:-127.0.0.1:8443}" | tail -3

echo "Built $APP"

#!/bin/bash
# Builds Stillpost.app: the Rust core as a static library, the Swift app
# linked against it, bundled with an Info.plist. Run from client-macos/.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== core (cargo, release) =="
# Build the cores at the app's deployment target (macOS 14), so the
# linker never warns about objects built for a newer macOS.
export MACOSX_DEPLOYMENT_TARGET=14.0
# Build libopus from audiopus_sys's bundled source via cmake, not from a
# system Homebrew install: hermetic builds (CI has no Homebrew opus at a
# pinned version) and objects carry the app's deployment target.
export OPUS_NO_PKG_CONFIG=1
export CMAKE_POLICY_VERSION_MINIMUM=3.5
cargo build --release --manifest-path ../protocol/Cargo.toml
mkdir -p Libs
cp ../protocol/target/release/libstillpost.a Libs/libstillpost.a

echo "== client-core (cargo, release) =="
cargo build --release --manifest-path ../client-core/Cargo.toml
# The crate was renamed stillpost-client-core, so its static library is
# libstillpost_client_core.a. Copying the old name silently picked up a
# stale file left from before the rename.
cp ../client-core/target/release/libstillpost_client_core.a Libs/libstillpost_client_core.a

echo "== app (swift build, release) =="
swift build -c release

APP=build/Stillpost.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# The icon comes from the protocol repo's logo assets (app-icon.svg, built by
# protocol/assets/logo/build.py) and is rendered into an icns once. Delete
# AppIcon.icns to regenerate it. Needs resvg for crisp small sizes.
if [ ! -f AppIcon.icns ]; then
  rm -rf AppIcon.iconset && mkdir AppIcon.iconset
  L=../protocol/assets/logo
  for spec in 16:icon_16x16 32:icon_16x16@2x 32:icon_32x32 64:icon_32x32@2x 128:icon_128x128 256:icon_128x128@2x 256:icon_256x256 512:icon_256x256@2x 512:icon_512x512 1024:icon_512x512@2x; do
    resvg "$L/app-icon.svg" "AppIcon.iconset/${spec#*:}.png" -w "${spec%%:*}"
  done
  iconutil -c icns AppIcon.iconset -o AppIcon.icns && rm -rf AppIcon.iconset
fi
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# macOS 26+ draws the icon itself (light, dark and tinted looks) from the
# layered Icon Composer bundle; the flat .icns above stays as the fallback
# for older systems. The layer artwork lives with the logo.
ICON=../protocol/assets/logo/Stillpost.icon
ICON_KEYS=""
rm -f "$APP/Contents/Resources/Assets.car"   # never ship a stale compiled icon
if [ -d "$ICON" ] && xcrun --find actool >/dev/null 2>&1; then
  ICTMP=$(mktemp -d)
  # actool's icon export fails on some volumes; compile from a local copy.
  cp -R "$ICON" "$ICTMP/Stillpost.icon" && mkdir -p "$ICTMP/out"
  if (cd "$ICTMP" && xcrun actool Stillpost.icon --compile "$ICTMP/out" --platform macosx --minimum-deployment-target 14.0 \
       --app-icon Stillpost --output-partial-info-plist "$ICTMP/p.plist") >/dev/null 2>&1 && [ -f "$ICTMP/out/Assets.car" ]; then
    cp "$ICTMP/out/Assets.car" "$APP/Contents/Resources/Assets.car"
    ICON_KEYS="<key>CFBundleIconName</key><string>Stillpost</string>"
  else
    echo "WARNING: actool could not compile Stillpost.icon; the app ships the flat AppIcon.icns only." >&2
    echo "         (a stale ibtoold helper is the usual cause: pkill -f ibtoold, then rebuild)" >&2
  fi
  rm -rf "$ICTMP"
fi
BIN=$(swift build -c release --show-bin-path)
cp "$BIN/Stillpost" "$APP/Contents/MacOS/Stillpost"

# The brand mark comes from the protocol repo - the one tree every
# client already vendors. Nobody redraws it locally.
MARK=../protocol/assets/logo/stillpost-mark-512.png
if [ -f "$MARK" ]; then
  sips -z 128 128 "$MARK" --out "$APP/Contents/Resources/stillpost-mark.png" >/dev/null
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Stillpost</string>
    <key>CFBundleDisplayName</key><string>Stillpost</string>
    <key>CFBundleIdentifier</key><string>dev.stillpost.client</string>
    <key>CFBundleVersion</key><string>${SP_VERSION:-0.0.0}</string>
    <key>CFBundleShortVersionString</key><string>${SP_VERSION:-0.0.0}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleExecutable</key><string>Stillpost</string>
    <!-- Without CFBundleIconFile the .icns in Resources is never used and
         Finder shows the generic app icon. The value is the file name
         without the .icns extension. -->
    <key>CFBundleIconFile</key><string>AppIcon</string>
    ${ICON_KEYS}
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHumanReadableCopyright</key><string>Apache License 2.0</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key><string>dev.stillpost.pair</string>
            <key>CFBundleURLSchemes</key>
            <array><string>stillpost</string></array>
        </dict>
    </array>
    <key>NSCameraUsageDescription</key><string>Video calls need the camera. Frames are encrypted before they leave this device.</string>
    <key>NSMicrophoneUsageDescription</key><string>Calls need the microphone. Audio is encrypted before it leaves this device.</string>
</dict>
</plist>
PLIST

# The Shiro volume renames still-open binaries to .fuse_hidden*; those
# break the code seal, so sweep them before signing.
find "$APP" -name '.fuse_hidden*' -delete

# Sign with a STABLE identity. An ad-hoc signature changes with every build,
# and the Keychain item holding the vault is bound to the signature that
# created it, so each rebuild could not read it and showed onboarding.
# SP_SIGN_IDENTITY overrides; otherwise the first Apple Development identity.
IDENT="${SP_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' | head -1)}"
if [ -n "$IDENT" ]; then
  codesign --force --deep --sign "$IDENT" "$APP"
else
  echo "warning: no signing identity; the Keychain vault will not survive rebuilds" >&2
fi

echo "== smoke (headless round trip) =="
"$APP/Contents/MacOS/Stillpost" --smoke "${1:-127.0.0.1:8443}"

echo "Built $APP"

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_PATH="$DIST_DIR/CM170Monitor.app"
ZIP_PATH="$DIST_DIR/CM170Monitor-macOS.zip"
APP_VERSION="${APP_VERSION:-0.2.0}"
BUILD_NUMBER="${GITHUB_RUN_NUMBER:-1}"

cd "$ROOT_DIR"

for tool in swift codesign ditto plutil lipo; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Missing required macOS build tool: $tool" >&2
    exit 1
  fi
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "This script must run on macOS because the app uses AppKit and IOKit." >&2
  exit 1
fi

echo "==> Running isolated protocol tests"
bash "$ROOT_DIR/Scripts/test-protocol-core.sh"

echo "==> Building release executable"
swift build -c release
BINARY="$ROOT_DIR/.build/release/CM170Monitor"
if [[ ! -x "$BINARY" ]]; then
  echo "Release executable was not produced at $BINARY" >&2
  exit 1
fi

if [[ "$(uname -m)" == "arm64" ]]; then
  echo "==> Verifying Apple Silicon executable"
  lipo -verify_arch arm64 "$BINARY"
else
  echo "WARNING: Building on $(uname -m); this will not be a native Apple Silicon build." >&2
fi

echo "==> Packaging app bundle"
rm -rf "$APP_PATH" "$ZIP_PATH"
mkdir -p "$APP_PATH/Contents/MacOS" "$APP_PATH/Contents/Resources"
cp "$BINARY" "$APP_PATH/Contents/MacOS/CM170Monitor"

cat > "$APP_PATH/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>CM170 Monitor</string>
  <key>CFBundleDisplayName</key><string>CM170 Monitor</string>
  <key>CFBundleIdentifier</key><string>com.howens1333.cm170monitor</string>
  <key>CFBundleExecutable</key><string>CM170Monitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$APP_VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP_PATH/Contents/PkgInfo"
plutil -lint "$APP_PATH/Contents/Info.plist"

echo "==> Applying ad-hoc signature"
codesign --force --deep --sign - "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"

echo "==> Creating ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"
unzip -t "$ZIP_PATH"

echo
echo "Build complete:"
echo "  App: $APP_PATH"
echo "  ZIP: $ZIP_PATH"

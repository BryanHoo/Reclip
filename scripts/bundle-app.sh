#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIG="release"

if [[ "${1:-}" == "--debug" ]]; then
  CONFIG="debug"
elif [[ "${1:-}" == "--release" || -z "${1:-}" ]]; then
  CONFIG="release"
else
  echo "Usage: $0 [--release|--debug]" >&2
  exit 1
fi

echo "==> Building Reclip ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG"

BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/Reclip"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

APP_DIR="$ROOT_DIR/build/Reclip.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

# 保留框架的版本符号链接及安装助手，确保应用移出构建目录后也能更新。
ditto "$(dirname "$BIN_PATH")/Sparkle.framework" "$CONTENTS_DIR/Frameworks/Sparkle.framework"
cp "$BIN_PATH" "$MACOS_DIR/Reclip"
chmod +x "$MACOS_DIR/Reclip"
cp "$ROOT_DIR/LICENSE" "$RESOURCES_DIR/LICENSE"

if [[ -f "$ROOT_DIR/Assets/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Assets/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>Reclip</string>
    <key>CFBundleExecutable</key>
    <string>Reclip</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.clio.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Reclip</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.8.0</string>
    <key>CFBundleVersion</key>
    <string>16</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>SUFeedURL</key>
    <string>https://github.com/BryanHoo/Reclip/releases/latest/download/appcast.xml</string>
    <key>SUPublicEDKey</key>
    <string>YsA2h6wKjB9Xn2ae81UK6KnkZe2sndSFG3j5vAkz4Pw=</string>
    <key>SUEnableAutomaticChecks</key>
    <false/>
    <key>SUAllowsAutomaticUpdates</key>
    <false/>
    <key>SUVerifyUpdateBeforeExtraction</key>
    <true/>
    <key>SURequireSignedFeed</key>
    <true/>
</dict>
</plist>
PLIST

SIGN_IDENTITY="${RECLIP_SIGN_IDENTITY:-${CLIO_SIGN_IDENTITY:-Reclip Local Dev}}"
if security find-identity -p codesigning 2>/dev/null | grep -Fq "\"$SIGN_IDENTITY\""; then
  echo "==> Code signing $APP_DIR with fixed identity \"$SIGN_IDENTITY\" (preserves Accessibility TCC across rebuilds)..."
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
else
  echo "==> Identity \"$SIGN_IDENTITY\" not found; falling back to ad-hoc signing $APP_DIR..."
  codesign --force --deep --sign - "$APP_DIR"
fi

echo "==> Verifying code signature..."
codesign --verify --deep --strict "$APP_DIR"

echo "✅ Built and signed: $APP_DIR"

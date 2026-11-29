#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/udiff.app"
INSTALL=false

for arg in "$@"; do
  case "$arg" in
    --install) INSTALL=true ;;
  esac
done

echo "Building udiff (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/udiff"

echo "Bundling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/udiff"
chmod +x "$APP_DIR/Contents/MacOS/udiff"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>udiff</string>
    <key>CFBundleIdentifier</key>
    <string>com.udiff.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>udiff</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSEnvironment</key>
    <dict>
        <key>UDIFF_LS_LAUNCH</key>
        <string>1</string>
    </dict>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Patch / Diff File</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>diff</string>
                <string>patch</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

echo "Built $APP_DIR"

if [ "$INSTALL" = true ]; then
  echo "Installing /Applications/udiff.app..."
  rm -rf /Applications/udiff.app
  cp -R "$APP_DIR" /Applications/udiff.app

  echo "Installing CLI symlink at ~/.local/bin/udiff..."
  mkdir -p "$HOME/.local/bin"
  ln -sf /Applications/udiff.app/Contents/MacOS/udiff "$HOME/.local/bin/udiff"

  echo "Installing agent skill for Antigravity & Claude Code..."
  mkdir -p "$HOME/.gemini/config/skills/udiff" "$HOME/.claude/skills/udiff"
  cp "$ROOT_DIR/skills/udiff/SKILL.md" "$HOME/.gemini/config/skills/udiff/SKILL.md"
  cp "$ROOT_DIR/skills/udiff/SKILL.md" "$HOME/.claude/skills/udiff/SKILL.md"

  echo "Installed!"
fi

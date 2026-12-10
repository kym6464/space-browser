#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="SpaceBrowser.app"
BUILD_APP="$REPO_DIR/build/$APP_NAME"
INSTALL_DIR="$HOME/Applications"
INSTALL_APP="$INSTALL_DIR/$APP_NAME"

mkdir -p "$BUILD_APP/Contents/MacOS" "$BUILD_APP/Contents/Resources" "$INSTALL_DIR"

echo "Compiling SpaceBrowser..."
swiftc -O -framework AppKit -framework CoreGraphics \
  "$REPO_DIR/src/main.swift" \
  -o "$BUILD_APP/Contents/MacOS/SpaceBrowser"

cp "$REPO_DIR/Info.plist" "$BUILD_APP/Contents/Info.plist"
if [[ -f "$REPO_DIR/assets/AppIcon.icns" ]]; then
  cp "$REPO_DIR/assets/AppIcon.icns" "$BUILD_APP/Contents/Resources/AppIcon.icns"
fi

echo "Signing ad-hoc..."
codesign --force --deep --sign - "$BUILD_APP"

echo "Installing to $INSTALL_APP..."
rm -rf "$INSTALL_APP"
cp -R "$BUILD_APP" "$INSTALL_APP"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
  echo "Registering with LaunchServices..."
  "$LSREGISTER" -f "$INSTALL_APP"
fi

chmod +x "$REPO_DIR/bin/space-browser"
mkdir -p "$HOME/scripts"
ln -sf "$REPO_DIR/bin/space-browser" "$HOME/scripts/space-browser"

echo "Done! Select 'SpaceBrowser' in System Settings → Desktop & Dock → Default web browser."

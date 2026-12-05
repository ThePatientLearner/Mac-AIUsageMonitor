#!/bin/bash
# Builds AIUsageMonitor.app. Needs only the Xcode Command Line Tools, not Xcode.
set -euo pipefail

cd "$(dirname "$0")"

NAME="AIUsageMonitor"
APP="build/$NAME.app"
TARGET="$(uname -m)-apple-macos13.0"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target "$TARGET" \
	-o "$APP/Contents/MacOS/$NAME" \
	Sources/*.swift

cp Info.plist "$APP/Contents/Info.plist"

# Icon (optional: the app works without it).
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
if swift Tools/make-icon.swift "$ICONSET" 2>/dev/null && iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null; then
	:
else
	echo "Aviso: no se pudo generar el icono; la app funciona igual."
fi
rm -rf "$ICONSET"

codesign --force --sign - "$APP"

echo "Listo: $APP"
echo "Para instalarla: cp -R \"$APP\" \"/Applications/AI Usage Monitor.app\" && open \"/Applications/AI Usage Monitor.app\""

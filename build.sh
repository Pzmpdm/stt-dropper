#!/bin/sh
# Build the app bundle and ad-hoc sign it.
set -eu
cd "$(dirname "$0")"
OUT="${APP_OUT:-$HOME/Applications/视频转文字.app}"
TARGET="arm64-apple-macos14.0"

mkdir -p build
swiftc -target "$TARGET" -O -swift-version 5 -parse-as-library -o build/STTDropper app/main.swift
swiftc -O -o build/makeicon app/makeicon.swift
rm -rf build/AppIcon.iconset
./build/makeicon build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp build/STTDropper "$OUT/Contents/MacOS/STTDropper"
cp build/AppIcon.icns "$OUT/Contents/Resources/AppIcon.icns"
cp app/Info.plist "$OUT/Contents/Info.plist"
codesign --force --deep --sign - "$OUT"

echo "built $OUT"

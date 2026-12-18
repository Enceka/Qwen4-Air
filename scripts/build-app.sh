#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${1:-$ROOT_DIR/build}"
APP_DIR="$OUT_DIR/Qwen4 Air.app"

mkdir -p "$APP_DIR/Contents/MacOS"
cp "$ROOT_DIR/Info.plist" "$APP_DIR/Contents/Info.plist"

echo "Compiling Qwen4 Air..."
xcrun swiftc -O -parse-as-library \
  "$ROOT_DIR/Sources/Qwen4AirApp.swift" \
  -o "$APP_DIR/Contents/MacOS/Qwen4Air"

echo "Signing app bundle (ad-hoc)..."
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --verbose "$APP_DIR"

echo "Done: $APP_DIR"

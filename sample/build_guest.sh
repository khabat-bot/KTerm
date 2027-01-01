#!/usr/bin/env bash
# Build a small arm64 iOS guest app IPA for testing KTerm's IPA launcher.
# Needs Xcode command line tools on a Mac (iPhoneOS SDK).
# Usage: sample/build_guest.sh [output.ipa]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/build/SampleGuest.ipa}"
BUILD_DIR="$(mktemp -d)"
trap 'rm -rf "$BUILD_DIR"' EXIT

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  echo "error: iPhoneOS SDK not found. Install Xcode and its iOS platform on a Mac." >&2
  exit 1
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos -f clang)"
APP="$BUILD_DIR/Payload/SampleGuest.app"
mkdir -p "$APP"

"$CC" \
  -arch arm64 \
  -target arm64-apple-ios16.0 \
  -isysroot "$SDK" \
  -O2 \
  -fobjc-arc \
  -framework UIKit \
  -framework Foundation \
  -o "$APP/SampleGuest" \
  "$ROOT/sample/guest/main.m"

cp "$ROOT/sample/guest/Info.plist" "$APP/Info.plist"
cp "$ROOT/sample/guest/Greeting.txt" "$APP/Greeting.txt"
codesign --force --sign - "$APP/SampleGuest" >/dev/null 2>&1 || true

mkdir -p "$(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
rm -f "$OUT"
(cd "$BUILD_DIR" && zip -qry "$OUT" Payload)
echo "Built $OUT"

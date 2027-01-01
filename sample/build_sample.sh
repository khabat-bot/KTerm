#!/usr/bin/env bash
# Build sample/hello.c into an arm64 iOS dylib.
# Needs Xcode command line tools on a Mac (iPhoneOS SDK).
# Usage: sample/build_sample.sh [output.dylib]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:-$ROOT/build/hello.dylib}"
mkdir -p "$(dirname "$OUT")"

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  echo "error: iPhoneOS SDK not found. Install Xcode and its iOS platform on a Mac." >&2
  exit 1
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos -f clang)"

"$CC" \
  -arch arm64 \
  -target arm64-apple-ios16.0 \
  -isysroot "$SDK" \
  -dynamiclib \
  -O2 \
  -fPIC \
  -fvisibility=hidden \
  -o "$OUT" \
  "$ROOT/sample/hello.c"

echo "Built $OUT"
echo "Exported symbols:"
xcrun nm -gU "$OUT" | grep -E 'kterm_main' || true

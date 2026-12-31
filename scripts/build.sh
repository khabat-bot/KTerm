#!/usr/bin/env bash
# Build KTerm.app (arm64, iOS) and package it as an ad-hoc signed unsigned IPA.
# Needs Xcode command line tools on a Mac (iPhoneOS SDK).
# Output: build/KTerm.ipa
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
CACHE_DIR="$ROOT/.build-cache"
APP_NAME="KTerm"
MIN_IOS="16.0"
ARCH="arm64"

if ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
  echo "error: iPhoneOS SDK not found. Install Xcode and its iOS platform on a Mac." >&2
  exit 1
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos -f clang)"
SWIFTC="$(xcrun --sdk iphoneos -f swiftc)"

APP="$BUILD_DIR/$APP_NAME.app"
OBJ="$BUILD_DIR/obj"
mkdir -p "$APP" "$OBJ" "$CACHE_DIR/module-cache"

echo "==> Building zsign and OpenSSL for iOS"
bash "$ROOT/scripts/build_zsign.sh"
ZSIGN_OUT="$CACHE_DIR/zsign/ios"
ZSIGN_INC="$ZSIGN_OUT/include/zsign"

echo "==> Compiling C crash guard"
"$CC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -O2 \
  -c "$ROOT/app/KTerm/crash_guard.c" \
  -o "$OBJ/crash_guard.o"

echo "==> Compiling zsign shim"
"$CC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -std=c++11 \
  -O2 \
  -w \
  -I"$ZSIGN_INC" \
  -I"$ZSIGN_INC/common" \
  -I"$ZSIGN_OUT/openssl/include" \
  -c "$ROOT/app/KTerm/signer_shim.cpp" \
  -o "$OBJ/signer_shim.o"

echo "==> Compiling Swift app"
"$SWIFTC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -sdk "$SDK" \
  -O \
  -whole-module-optimization \
  -module-name "$APP_NAME" \
  -module-cache-path "$CACHE_DIR/module-cache" \
  -parse-as-library \
  -o "$APP/$APP_NAME" \
  "$ROOT/app/KTerm/AppDelegate.swift" \
  "$ROOT/app/KTerm/Runner.swift" \
  "$ROOT/app/KTerm/ZSigner.swift" \
  "$ROOT/app/KTerm/TerminalViewController.swift" \
  "$OBJ/crash_guard.o" \
  "$OBJ/signer_shim.o" \
  "$ZSIGN_OUT/libzsign.a" \
  "$ZSIGN_OUT/openssl/lib/libcrypto.a" \
  -lc++ \
  -framework UIKit \
  -framework Security

echo "==> Copying Info.plist"
cp "$ROOT/app/KTerm/Info.plist" "$APP/Info.plist"

echo "==> Ad-hoc signing the app bundle (no Apple ID certificate)"
codesign --force --sign - "$APP"

echo "==> Packaging unsigned IPA"
IPA_DIR="$BUILD_DIR/ipa"
IPA="$BUILD_DIR/$APP_NAME.ipa"
rm -rf "$IPA_DIR" "$IPA"
mkdir -p "$IPA_DIR/Payload"
cp -R "$APP" "$IPA_DIR/Payload/"
(cd "$IPA_DIR" && zip -qry "$IPA" Payload)

echo "==> Built $IPA"

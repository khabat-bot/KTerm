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

BASE_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/app/KTerm/Info.plist")"
BUILD_COMMIT="$(git -C "$ROOT" rev-parse --short=7 HEAD 2>/dev/null || echo nogit)"
if [ -n "${KTERM_BUILD_NUMBER:-}" ]; then
  BUILD_NUMBER="$KTERM_BUILD_NUMBER"
  if [ -n "${KTERM_BUILD_ATTEMPT:-}" ] && [ "$KTERM_BUILD_ATTEMPT" != "1" ]; then
    BUILD_NUMBER="$BUILD_NUMBER.$KTERM_BUILD_ATTEMPT"
  fi
else
  BUILD_NUMBER="$(date -u +%y%m%d%H%M%S)"
fi
BUILD_VERSION="$BASE_VERSION (build $BUILD_NUMBER, $BUILD_COMMIT)"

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

echo "==> Building tinycc for iOS"
bash "$ROOT/scripts/build_tcc.sh"
TCC_OUT="$CACHE_DIR/tcc/ios"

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

echo "==> Compiling tcc shim"
"$CC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -O2 \
  -I"$TCC_OUT/headers" \
  -c "$ROOT/app/KTerm/tcc_shim.c" \
  -o "$OBJ/tcc_shim.o"

echo "==> Compiling guest app runtime hooks"
"$CC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -fobjc-arc \
  -O2 \
  -I"$ROOT/app/KTerm" \
  -c "$ROOT/app/KTerm/GuestHooks.m" \
  -o "$OBJ/GuestHooks.o"
"$CC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -O2 \
  -I"$ROOT/app/KTerm" \
  -c "$ROOT/app/KTerm/litehook.c" \
  -o "$OBJ/litehook.o"

echo "==> Compiling bundled zstd decoder"
"$CC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -O2 \
  -c "$ROOT/app/KTerm/zstddeclib.c" \
  -o "$OBJ/zstddeclib.o"
"$CC" \
  -target "$ARCH-apple-ios$MIN_IOS" \
  -isysroot "$SDK" \
  -O2 \
  -c "$ROOT/app/KTerm/km_zstd.c" \
  -o "$OBJ/km_zstd.o"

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
  "$ROOT/app/KTerm/MachOProgram.swift" \
  "$ROOT/app/KTerm/AnsiText.swift" \
  "$ROOT/app/KTerm/KmDeb.swift" \
  "$ROOT/app/KTerm/Km.swift" \
  "$ROOT/app/KTerm/IpaArchive.swift" \
  "$ROOT/app/KTerm/IpaLauncher.swift" \
  "$ROOT/app/KTerm/ZSigner.swift" \
  "$ROOT/app/KTerm/Tcc.swift" \
  "$ROOT/app/KTerm/Shell.swift" \
  "$ROOT/app/KTerm/CurlDownloader.swift" \
  "$ROOT/app/KTerm/EditorViewController.swift" \
  "$ROOT/app/KTerm/SettingsViewController.swift" \
  "$ROOT/app/KTerm/TerminalViewController.swift" \
  "$ROOT/app/KTerm/TerminalEmulator.swift" \
  "$OBJ/crash_guard.o" \
  "$OBJ/GuestHooks.o" \
  "$OBJ/litehook.o" \
  "$OBJ/signer_shim.o" \
  "$OBJ/tcc_shim.o" \
  "$OBJ/zstddeclib.o" \
  "$OBJ/km_zstd.o" \
  "$ZSIGN_OUT/libzsign.a" \
  "$ZSIGN_OUT/openssl/lib/libcrypto.a" \
  "$TCC_OUT/libtcc.a" \
  -larchive \
  -lc++ \
  -framework UIKit \
  -framework CoreText \
  -framework Security \
  -framework CryptoKit

echo "==> Copying tcc runtime files into the app bundle"
TCC_APP="$APP/tcc"
rm -rf "$TCC_APP"
mkdir -p "$TCC_APP/include"
cp -R "$TCC_OUT/include/." "$TCC_APP/include/"
cp "$TCC_OUT/libtcc1.a" "$TCC_OUT/runmain.o" "$TCC_OUT/libc.tbd" "$TCC_APP/"

if [ ! -f "$TCC_APP/include/libtcc.h" ] || [ ! -f "$TCC_APP/include/stdio.h" ] \
   || [ ! -f "$TCC_APP/include/sys/stat.h" ] \
   || [ ! -f "$TCC_APP/libtcc1.a" ] || [ ! -f "$TCC_APP/runmain.o" ] \
   || [ ! -f "$TCC_APP/libc.tbd" ]; then
  echo "error: tcc runtime files are missing from $TCC_APP" >&2
  exit 1
fi

echo "==> Building a clang-built probe dylib"
"$CC" \
  -arch arm64 \
  -target arm64-apple-ios16.0 \
  -isysroot "$SDK" \
  -dynamiclib \
  -O2 \
  -fPIC \
  -o "$APP/kterm-probe.dylib" \
  "$ROOT/sample/tcc/phone_hello.c"

echo "==> Copying Info.plist"
cp "$ROOT/app/KTerm/Info.plist" "$APP/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Info.plist"
plutil -replace KTermBuildVersion -string "$BUILD_VERSION" "$APP/Info.plist"
printf '%s\n' "$BUILD_VERSION" > "$BUILD_DIR/VERSION"
echo "==> Version: $BUILD_VERSION"

echo "==> Building app icon asset catalog"
CATALOG="$BUILD_DIR/Assets.xcassets"
rm -rf "$CATALOG"
cp -R "$ROOT/app/KTerm/Assets.xcassets" "$CATALOG"
ICON="$CATALOG/AppIcon.appiconset/KTerm.png"
WIDTH=$(sips -g pixelWidth "$ICON" | awk '/pixelWidth:/ {print $2}')
HEIGHT=$(sips -g pixelHeight "$ICON" | awk '/pixelHeight:/ {print $2}')
if [ "$WIDTH" != "$HEIGHT" ]; then
  SIDE=$WIDTH
  if [ "$HEIGHT" -gt "$SIDE" ]; then SIDE=$HEIGHT; fi
  sips --padToHeightWidth "$SIDE" "$SIDE" --padColor 000000 "$ICON" >/dev/null
fi
if [ "$WIDTH" != "1024" ] || [ "$HEIGHT" != "1024" ]; then
  sips -z 1024 1024 "$ICON" >/dev/null
fi
ICON_SIZE=$(sips -g pixelWidth -g pixelHeight "$ICON" | awk '/pixel/ {print $2}' | tr '\n' 'x')
if [ "$ICON_SIZE" != "1024x1024x" ]; then
  echo "error: app icon is $ICON_SIZE, not 1024x1024" >&2
  exit 1
fi
xcrun actool "$CATALOG" \
  --compile "$APP" \
  --platform iphoneos \
  --minimum-deployment-target "$MIN_IOS" \
  --app-icon AppIcon \
  --output-partial-info-plist "$OBJ/assetcatalog_info.plist" \
  --output-format human-readable-text >/dev/null
if [ ! -f "$APP/Assets.car" ]; then
  echo "error: actool did not produce Assets.car" >&2
  exit 1
fi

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

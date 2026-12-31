#!/usr/bin/env bash
# Build the on-device signer used by KTerm: zsign (MIT) with our patch, and
# OpenSSL 3.5 (Apache-2.0, libcrypto only, providers built in) for arm64 iOS.
#
# Only zsign's single-Mach-O signer sources are built (no zip, bundle, or OCSP code).
#
# Output (all under .build-cache/zsign/):
#   src/zsign/, src/openssl/   source at the pinned commits (zsign patched)
#   ios/libzsign.a
#   ios/openssl/include/, ios/openssl/lib/libcrypto.a
#   BUILD.txt                  pins and a skip marker
#
# Needs Xcode command line tools on a Mac (iPhoneOS SDK), git, perl, make.
# If the outputs already exist (for example from the CI cache), nothing is rebuilt.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/.build-cache/zsign"

ZSIGN_REPO=https://github.com/zhlynn/zsign
ZSIGN_COMMIT=9299685bab7ef99827e06e5dfda93af747386590
OPENSSL_REPO=https://github.com/openssl/openssl
OPENSSL_TAG=openssl-3.5.9
OPENSSL_COMMIT=45e844fa2a14ec92d146bd8f5778ac130b6625fb
PATCH="$ROOT/scripts/zsign.patch"
IOS_TARGET="arm64-apple-ios16.0"
MARKER="zsign=$ZSIGN_COMMIT openssl=$OPENSSL_COMMIT target=$IOS_TARGET patch=$(shasum -a 256 "$PATCH" | cut -d' ' -f1)"

if [ -f "$OUT/BUILD.txt" ] && grep -qxF "$MARKER" "$OUT/BUILD.txt" \
  && [ -f "$OUT/ios/libzsign.a" ] && [ -f "$OUT/ios/openssl/lib/libcrypto.a" ]; then
  echo "==> Using cached zsign and OpenSSL in $OUT/ios"
  exit 0
fi

die() { echo "build_zsign: $*" >&2; exit 1; }
command -v xcrun >/dev/null || die "xcrun not found. Install Xcode on a Mac."
command -v perl >/dev/null || die "perl not found (OpenSSL's Configure needs it)."

mkdir -p "$OUT/src"

if [ ! -d "$OUT/src/zsign/.git" ]; then
  git clone --quiet "$ZSIGN_REPO" "$OUT/src/zsign" || die "could not clone zsign"
fi
git -C "$OUT/src/zsign" cat-file -e "$ZSIGN_COMMIT^{commit}" 2>/dev/null ||
  git -C "$OUT/src/zsign" fetch --quiet origin || die "could not fetch zsign"
git -C "$OUT/src/zsign" -c advice.detachedHead=false checkout --quiet --force "$ZSIGN_COMMIT" ||
  die "zsign has no commit $ZSIGN_COMMIT"
if ! git -C "$OUT/src/zsign" apply --reverse --check "$PATCH" 2>/dev/null; then
  git -C "$OUT/src/zsign" apply "$PATCH" || die "zsign.patch does not apply at $ZSIGN_COMMIT"
fi

if [ ! -d "$OUT/src/openssl/.git" ]; then
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$OPENSSL_TAG" "$OPENSSL_REPO" "$OUT/src/openssl" ||
    die "could not clone OpenSSL $OPENSSL_TAG"
fi
got="$(git -C "$OUT/src/openssl" rev-parse HEAD)"
[ "$got" = "$OPENSSL_COMMIT" ] || die "$OPENSSL_TAG is $got, not the pinned $OPENSSL_COMMIT"

CC="xcrun --sdk iphoneos clang -target $IOS_TARGET"
CXX="xcrun --sdk iphoneos clang++ -target $IOS_TARGET"
DEST="$OUT/ios"
BUILD="$OUT/build-ios"
rm -rf "$DEST" "$BUILD"
mkdir -p "$DEST" "$BUILD"

echo "==> Building OpenSSL $OPENSSL_TAG for iOS"
(
  cd "$BUILD" && CC="$CC" "$OUT/src/openssl/Configure" darwin64-arm64-cc \
    no-shared no-module no-tests no-apps no-docs no-ui-console no-engine no-dso no-async \
    --prefix=/nonexistent/kterm-zsign --openssldir=/nonexistent/kterm-zsign \
    >"$BUILD/configure.log" 2>&1
) || die "OpenSSL Configure failed (see $BUILD/configure.log)"
(
  cd "$BUILD" && make -j"$(sysctl -n hw.ncpu)" build_libs >"$BUILD/make.log" 2>&1 &&
    make install_dev DESTDIR="$BUILD/stage" >>"$BUILD/make.log" 2>&1
) || die "OpenSSL build failed (see $BUILD/make.log)"
mv "$BUILD/stage/nonexistent/kterm-zsign" "$DEST/openssl"
rm -f "$DEST/openssl/lib/libssl.a"
rm -rf "$DEST/openssl/lib/pkgconfig" "$DEST/openssl/lib/cmake"

echo "==> Building zsign for iOS"
ZSRC="$OUT/src/zsign/src"
SOURCES="archo.cpp macho.cpp signing.cpp openssl.cpp common/json.cpp common/sha.cpp common/fs.cpp common/log.cpp common/util.cpp"
OBJS=()
for f in $SOURCES; do
  o="$BUILD/zsign-$(echo "$f" | tr / -).o"
  # shellcheck disable=SC2086
  $CXX -std=c++11 -O2 -w -ffile-prefix-map="$ROOT/"= \
    -I"$ZSRC" -I"$ZSRC/common" -I"$DEST/openssl/include" \
    -c "$ZSRC/$f" -o "$o" || die "zsign's $f did not compile"
  OBJS+=("$o")
done
xcrun --sdk iphoneos libtool -static -o "$DEST/libzsign.a" "${OBJS[@]}" 2>/dev/null ||
  die "libtool failed for libzsign.a"

# Keep zsign's headers with the library so the CI cache is enough to build the shim.
mkdir -p "$DEST/include/zsign/common"
cp "$ZSRC"/*.h "$DEST/include/zsign/"
cp "$ZSRC"/common/*.h "$DEST/include/zsign/common/"

{
  echo "$MARKER"
  echo "ios: libzsign.a $(stat -f %z "$DEST/libzsign.a") bytes"
  echo "ios: libcrypto.a $(stat -f %z "$DEST/openssl/lib/libcrypto.a") bytes"
} > "$OUT/BUILD.txt"

echo "==> Built zsign and OpenSSL in $DEST"

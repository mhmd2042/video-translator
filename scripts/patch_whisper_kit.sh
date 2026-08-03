#!/usr/bin/env bash
# Applies the two required fixes to the whisper_kit 0.3.1 package.
# Run from the repo root after `flutter pub get`.
set -euo pipefail

PKG_DIR="$HOME/.pub-cache/hosted/pub.dev/whisper_kit-0.3.1"
NDK_OK="28.2.13676358"
APP_GRADLE="app/android/app/build.gradle.kts"

if [ ! -d "$PKG_DIR" ]; then
  echo "ERROR: whisper_kit not found in pub-cache ($PKG_DIR)"
  exit 1
fi

echo "==> Fix 1: NDK version (28.0.13004108 is broken) in $PKG_DIR/android/build.gradle.kts"
sed -i "s/ndkVersion = \"[^\"]*\"/ndkVersion = \"$NDK_OK\"/" \
  "$PKG_DIR/android/build.gradle.kts" || true

echo "==> Fix 1b: NDK version in $APP_GRADLE (if present)"
if [ -f "$APP_GRADLE" ]; then
  sed -i "s/ndkVersion = \"[^\"]*\"/ndkVersion = \"$NDK_OK\"/" "$APP_GRADLE" || true
fi

echo "==> Fix 2: language auto-detect bug in $PKG_DIR/src/main.cpp"
grep -q 'wparams.detect_language = false;' "$PKG_DIR/src/main.cpp" \
  || sed -i 's/wparams.detect_language = params.language == "auto";/wparams.detect_language = false;/' \
       "$PKG_DIR/src/main.cpp"

echo "==> Verifying..."
grep -n 'ndkVersion' "$PKG_DIR/android/build.gradle.kts" | head -1
grep -n 'detect_language' "$PKG_DIR/src/main.cpp" | head -2
echo "DONE — rebuild the app with: flutter build apk --debug"

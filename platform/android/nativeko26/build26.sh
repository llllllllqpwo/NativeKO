#!/usr/bin/env bash
# Build the side-by-side KOReader 2026 package (com.nativeko26).
#
# It reuses platform/android/nativeko/build.sh (same launcher, same scripts,
# same signing key) and only changes the package identity, the device profile
# and the KO-tree overlay. The resulting app installs next to com.nativeko and
# keeps its user data in /sdcard/koreader26 + /sdcard/Books26.
#
# Requires the 2026 stage tarball; create it once with
#   platform/android/nativeko26/stage26.sh /path/to/koreader-android-arm-v*.apk
#
# Usage:
#   STAGE_TARBALL=/path/nativeko26-stage.tar ./build26.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"

export PROFILE_ID="${PROFILE_ID:-shine4-26}"
export PKG="com.nativeko26"
export APP_LABEL="NativeKO 2026"
export APK_OUT="${APK_OUT:-$HERE/NativeKO26.apk}"
export ASSET_VERSION="2026"
export OVERLAY="$HERE/overlay.sh"
export NATIVE_BIN_NAME="koreader-native26"
export STAGE_TARBALL="${STAGE_TARBALL:-$REPO/nativeko26-stage.tar}"

if [ ! -f "$STAGE_TARBALL" ]; then
    echo "missing 2026 stage tarball: $STAGE_TARBALL" >&2
    echo "create it with platform/android/nativeko26/stage26.sh <official apk>" >&2
    exit 1
fi

echo "== building NativeKO 2026 (pkg=$PKG profile=$PROFILE_ID) =="
exec bash "$REPO/platform/android/nativeko/build.sh"

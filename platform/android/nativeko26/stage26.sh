#!/usr/bin/env bash
# Assemble the KOReader 2026 stage tarball (ko/ tree + native libs).
#
# The 2026 Android release ships its Lua module as assets/module/koreader.7z
# and its native code as a single merged library (libkoreader-monolibtic.so).
# Both are taken verbatim from the official APK, so the packaged reader is
# byte-for-byte upstream apart from the two patched files applied later by
# build.sh's overlay step.
#
# The evdev input module is not part of the Android build (its launcher uses
# JNI input); libkoreader-input.so from platform/native-harness is added here.
#
# Usage:
#   ./stage26.sh <koreader-android-arm-vYYYY.MM.P.apk> [out.tar]
set -euo pipefail

APK="${1:?path to koreader-android-arm apk}"
OUT="${2:-$(cd "$(dirname "$0")/../../.." && pwd)/nativeko26-stage.tar}"
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== unpacking $APK =="
mkdir -p "$WORK/apk" "$WORK/stage"
unzip -q "$APK" "assets/module/*" "lib/armeabi-v7a/*" -d "$WORK/apk"

python3 - "$WORK" <<'PY'
import sys, py7zr, os
work = sys.argv[1]
src = os.path.join(work, "apk/assets/module/koreader.7z")
dst = os.path.join(work, "stage/ko")
with py7zr.SevenZipFile(src) as z:
    z.extractall(path=dst)
print("module extracted")
PY

KO="$WORK/stage/ko"
mkdir -p "$KO/libs"

echo "== native libraries from the official APK =="
for so in libkoreader-monolibtic.so libluajit.so libioctl.so libsdcv.so; do
    cp -f "$WORK/apk/lib/armeabi-v7a/$so" "$KO/libs/$so"
    printf "  %-28s %s bytes\n" "$so" "$(stat -c%s "$KO/libs/$so")"
done

echo "== evdev input module from the repo =="
cp -f "$REPO/platform/native-harness/libkoreader-input.so" "$KO/libs/libkoreader-input.so"
printf "  %-28s %s bytes\n" libkoreader-input.so \
    "$(stat -c%s "$KO/libs/libkoreader-input.so")"

# Android's sdcv lookup path: the launcher does this too, but keep the stage
# self-contained so the tarball alone is a complete module.
if [ -f "$KO/libs/libsdcv.so" ]; then
    cp -p "$KO/libs/libsdcv.so" "$KO/sdcv"
    chmod 755 "$KO/sdcv"
fi

echo "== tree summary =="
echo "  files: $(find "$KO" -type f | wc -l)"
echo "  size:  $(du -sh "$KO" | cut -f1)"
echo "  rev:   $(cat "$KO/git-rev" 2>/dev/null)"

tar cf "$OUT" -C "$WORK/stage" ko
echo "built: $OUT ($(stat -c%s "$OUT") bytes)"

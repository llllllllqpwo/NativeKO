#!/usr/bin/env bash
# Overlay for the side-by-side KOReader 2026 package (com.nativeko26).
#
# Unlike the 2024 build (which owns frontend/device.lua and datastorage.lua
# outright), this package keeps every upstream file except the two that must
# change, and changes those through patch_ko26.py. That way a future upstream
# bump surfaces as a failed anchor instead of silent drift.
#
# Usage (called by build.sh): overlay.sh STAGE_DIR REPO_ROOT
set -eu

STAGE="${1:?stage dir}"
ROOT="${2:?repo root}"
KO="$STAGE/ko"

echo "== 2026 overlay: native device layer =="
mkdir -p "$KO/frontend/device/native/suspend"
cp -f "$ROOT/frontend/device/native/device.lua" \
      "$ROOT/frontend/device/native/powerd.lua" \
      "$ROOT/frontend/device/native/ko_compat.lua" \
      "$KO/frontend/device/native/"
cp -f "$ROOT/frontend/device/native/suspend/"*.lua \
      "$KO/frontend/device/native/suspend/"

echo "== 2026 overlay: sunxi display backend (upstream has no such file) =="
cp -f "$ROOT/base/ffi/framebuffer_sunxi.lua" \
      "$ROOT/base/ffi/framebuffer_ion.lua" \
      "$ROOT/base/ffi/sunxi_kobo_h.lua" \
      "$ROOT/base/ffi/ion_kobo_h.lua" \
      "$KO/ffi/"

echo "== 2026 overlay: wpa_supplicant ctrl client =="
mkdir -p "$KO/common/lj-wpaclient"
cp -f "$ROOT/platform/native/common/lj-wpaclient/"*.lua "$KO/common/lj-wpaclient/"

echo "== 2026 overlay: patching the two touched upstream files =="
python3 "$ROOT/platform/android/nativeko26/patch_ko26.py" "$KO"

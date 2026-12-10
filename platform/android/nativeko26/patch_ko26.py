#!/usr/bin/env python3
"""Prepare the KOReader 2026 tree for the NativeKO native backend.

Two jobs, both deliberately loud:

 1. Preflight: assert that the symbols the native device layer depends on
    still exist in this upstream tree. A missing symbol means an upstream
    refactor, and the build must stop here rather than ship a broken APK.

 2. Patch exactly the two upstream files that need a change, by anchoring on
    their text (not on line numbers), and fail if an anchor is missing:
      * frontend/device.lua : select device/native/device when
        KO_NATIVE_PROFILE is exported (before any platform probing).
      * datastorage.lua     : honour KO_DATA_DIR (user data outside KO_HOME).

Idempotent: re-running on an already patched tree is a no-op.

Usage: patch_ko26.py KO_DIR
"""

import os
import re
import sys

REQUIRED_SYMBOLS = {
    "ffi/blitbuffer.lua": [
        "function BB_mt.__index:getPhysicalRect",
        "function BB_mt.__index:viewport",
        "function BB_mt.__index:setInverse",
    ],
    "ffi/framebuffer.lua": [
        "function fb:refreshFull",
        "function fb:refreshFullImp",
        "function fb:refreshPartialImp",
        "function fb:refreshNoMergePartialImp",
        "function fb:refreshUIImp",
        "function fb:refreshNoMergeUIImp",
        "function fb:setViewport",
        "function fb:getRawSize",
    ],
    "frontend/device/input.lua": [
        "function Input:open",
        "function Input:teardown",
        "event_map_adapter",
    ],
    "frontend/device/generic/device.lua": [
        "function Device:init",
        "function Device:rescheduleSuspend",
    ],
    "frontend/ui/screensaver.lua": [
        "function Screensaver:setup",
        "function Screensaver:show",
        "function Screensaver:close",
    ],
}

NATIVE_HOOK = """    -- NativeKO: the profile-driven native (framebuffer/evdev) build exports
    -- KO_NATIVE_PROFILE. Select the native device before probing any platform.
    local native_profile = os.getenv("KO_NATIVE_PROFILE")
    if native_profile and native_profile ~= "" then
        return require("device/native/device")
    end
"""

DATASTORAGE_OLD = """    if os.getenv("KO_HOME") then
        data_dir = os.getenv("KO_HOME")
"""

DATASTORAGE_NEW = """    -- NativeKO: keep user data (settings, plugins, patches, caches) on
    -- shared storage, like the Android KOReader, while the program itself
    -- still runs from KO_HOME.
    if os.getenv("KO_DATA_DIR") then
        data_dir = os.getenv("KO_DATA_DIR")
    elseif os.getenv("KO_HOME") then
        data_dir = os.getenv("KO_HOME")
"""

errors = []


def read(path):
    with open(path, "r", encoding="utf-8") as f:
        return f.read()


def write(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def preflight(ko):
    print("== preflight: required symbols ==")
    for rel, symbols in REQUIRED_SYMBOLS.items():
        path = os.path.join(ko, rel)
        if not os.path.isfile(path):
            errors.append("missing file: %s" % rel)
            continue
        text = read(path)
        missing = [s for s in symbols if s not in text]
        if missing:
            errors.append("%s: missing %s" % (rel, ", ".join(missing)))
        else:
            print("  ok  %s (%d symbols)" % (rel, len(symbols)))

    # monolibtic support: 2026 ships the Android build as one merged library
    # and resolves modules through ffi/loadlib.lua.
    loadlib = os.path.join(ko, "ffi/loadlib.lua")
    if not os.path.isfile(loadlib):
        errors.append("missing ffi/loadlib.lua (no monolibtic support)")
    elif "libkoreader-monolibtic" not in read(loadlib):
        errors.append("ffi/loadlib.lua does not know libkoreader-monolibtic")
    else:
        print("  ok  ffi/loadlib.lua (monolibtic aware)")

    mon = os.path.join(ko, "libs/libkoreader-monolibtic.so")
    if not os.path.isfile(mon):
        errors.append("missing libs/libkoreader-monolibtic.so")
    else:
        print("  ok  libs/libkoreader-monolibtic.so (%d bytes)" % os.path.getsize(mon))

    rev = os.path.join(ko, "git-rev")
    if os.path.isfile(rev):
        print("  io  git-rev: %s" % read(rev).strip())
    else:
        errors.append("missing git-rev (reader.lua refuses to start)")

    if not os.path.isfile(os.path.join(ko, "libs/libkoreader-input.so")):
        errors.append("missing libs/libkoreader-input.so (evdev module)")
    else:
        print("  ok  libs/libkoreader-input.so")


def patch_device(ko):
    path = os.path.join(ko, "frontend/device.lua")
    text = read(path)
    if "KO_NATIVE_PROFILE" in text:
        print("  skip frontend/device.lua (already patched)")
        return
    anchor = "local function probeDevice()\n"
    if anchor not in text:
        errors.append("frontend/device.lua: anchor 'local function probeDevice()' not found")
        return
    text = text.replace(anchor, anchor + NATIVE_HOOK, 1)
    write(path, text)
    print("  patched frontend/device.lua (+%d lines)" % len(NATIVE_HOOK.splitlines()))


def patch_datastorage(ko):
    path = os.path.join(ko, "datastorage.lua")
    text = read(path)
    if 'os.getenv("KO_DATA_DIR")' in text:
        print("  skip datastorage.lua (already patched)")
        return
    if DATASTORAGE_OLD not in text:
        errors.append("datastorage.lua: KO_HOME branch anchor not found")
        return
    text = text.replace(DATASTORAGE_OLD, DATASTORAGE_NEW, 1)
    write(path, text)
    print("  patched datastorage.lua (KO_DATA_DIR precedence)")


def main():
    if len(sys.argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    ko = sys.argv[1]
    if not os.path.isdir(os.path.join(ko, "frontend")):
        print("not a KOReader tree: %s" % ko, file=sys.stderr)
        return 2

    preflight(ko)
    print("== patching ==")
    if not errors:
        patch_device(ko)
        patch_datastorage(ko)

    if errors:
        print("\nPREFLIGHT FAILED:", file=sys.stderr)
        for e in errors:
            print("  - %s" % e, file=sys.stderr)
        return 1
    print("== 2026 tree ready ==")
    return 0


if __name__ == "__main__":
    sys.exit(main())

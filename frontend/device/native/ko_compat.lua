--[[--
KOReader API drift shims for the native (framebuffer/evdev) backend.

The native device layer ships in two trees at once: the 2024.07 build that
runs on the Shine 4 today, and a 2026.07 tree for the side-by-side package.
Upstream changed a handful of call conventions between them, so the call
shape is detected at runtime instead of forking the sources.

Known drift:

  * ``Input.open`` / ``Input.teardown`` were static functions (dot calls)
    in 2024 and normal methods (colon calls) in 2026.

@module device/native/ko_compat
--]]

local M = {}

--- True when a Lua function declared as ``function Tbl:name(...)``
--- (i.e. it takes an implicit ``self`` as its first parameter).
--- Falls back to the packaged revision when debug info is unavailable.
local function takes_self(fn, min_params)
    if type(fn) ~= "function" then
        return nil
    end
    local info = debug.getinfo and debug.getinfo(fn, "u")
    if info and info.nparams and info.nparams > 0 then
        return info.nparams >= min_params
    end
    return nil
end

local _is26

--- True for KOReader >= 2026.01 (the release that reworked device/input).
function M.is_ko26()
    if _is26 == nil then
        local ok, Version = pcall(require, "version")
        local v
        if ok and Version and Version.getNormalizedCurrentVersion then
            v = Version:getNormalizedCurrentVersion()
        end
        _is26 = (v or 0) >= 202601000000
    end
    return _is26
end

--- Open one evdev node through the device/input class.
--- @param Input the device/input module (or an instance)
function M.input_open(Input, path)
    local is_method = takes_self(Input.open, 3)
    if is_method == nil then
        is_method = M.is_ko26()
    end
    if is_method then
        return Input:open(path)
    end
    return Input.open(path)
end

--- Close every evdev node the device/input class still holds.
function M.input_teardown(Input)
    local is_method = takes_self(Input.teardown, 1)
    if is_method == nil then
        is_method = M.is_ko26()
    end
    if is_method then
        return Input:teardown()
    end
    return Input.teardown()
end

return M

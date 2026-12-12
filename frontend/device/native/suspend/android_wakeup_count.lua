-- Android 6 wakelock / wakeup_count suspend driver.
--
-- Unlike the legacy early-suspend model, this kernel has no
-- /sys/power/wait_for_fb_* and no earlysuspend module.  Suspend is requested
-- by writing "mem" to /sys/power/state; the write blocks until the system
-- resumes.  The wakelock interface rejects suspend while a lock is held, so
-- the session lock is released last and re-acquired immediately on wake.
--
-- Profile fields (power.*):
--   suspend_state        "mem" (default), fallback "standby"/"freeze"
--   suspend_fallback     state to try if the primary write fails
--   suspend_wait_timeout delay before suspending after the screensaver
--   rtc_alarm            RTC alarm node; stale alarms are cleared before
--                        sleeping (the driver does not arm a wake alarm)
--   suspend_unbind       "driver:device" platform devices to unbind before
--                        suspend and bind again after resume
--   wake_lock_name       base session-lock name
--   wake_unlock          extra lock names to release before suspend

local ffiUtil = require("ffi/util")
local logger = require("logger")

local M = {}

local native_dir = os.getenv("KO_NATIVE_DIR") or "/data/local/tmp/nativeko"
local profile_id = os.getenv("KO_NATIVE_PROFILE_ID") or "notesl"
local log_path = native_dir .. "/suspend.log"

-- Keep the trace file bounded: a page-interval standby writes a couple of
-- lines every few seconds while reading, so an unbounded append-only log grows
-- without limit.  Rotate once at 256 KiB and keep a single previous file.
local LOG_MAX_BYTES = 256 * 1024

local function log(msg)
    local f = io.open(log_path, "a")
    if f then
        local size = f:seek("end")
        if size and size > LOG_MAX_BYTES then
            f:close()
            f = nil
            os.remove(log_path .. ".1")
            os.rename(log_path, log_path .. ".1")
            f = io.open(log_path, "a")
        end
        if f then
            f:write(os.date("%Y-%m-%d %H:%M:%S"), " ", msg, "\n")
            f:close()
        end
    end
    -- dbg, not info: this must not also go to session.log (the app's stdout)
    -- on every standby cycle.
    logger.dbg("device/native suspend: " .. msg)
end

-- Verbose tracing (lock bookkeeping, wakeup source dumps, unbind chatter) is
-- opt-in; create /sdcard/koreader26/diag to enable it.
local diag_next, diag_on
local DIAG_RECHECK_SECONDS = 60
local function diag()
    -- Re-check at most once a minute rather than caching for the life of the
    -- process: the flag can then be toggled without restarting the session.
    local now = os.time()
    if diag_next == nil or now >= diag_next then
        diag_next = now + DIAG_RECHECK_SECONDS
        local f = io.open("/sdcard/koreader26/diag", "r")
        diag_on = f ~= nil
        if f then f:close() end
    end
    return diag_on
end

local function vlog(msg)
    if diag() then log(msg) end
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = f:read("*l")
    f:close()
    return v
end

local function read_all(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = f:read("*a")
    f:close()
    return v
end

local function log_wakeup_sources(tag)
    local text = read_all("/sys/kernel/debug/wakeup_sources")
    if not text then return end
    for line in text:gmatch("[^\n]+") do
        if line:match("^rk808%-rtc")
            or line:match("^alarmtimer")
            or line:match("^rk29%-keypad")
            or line:match("^wlan_")
            or line:match("^usb")
            or line:match("^ac")
        then
            log(tag .. " " .. line)
        end
    end
end

local function write_sysfs(path, value)
    if not path or path == "" then return false end
    return ffiUtil.writeToSysfs(tostring(value), path)
end

-- Same write, but never complains.  ffiUtil.writeToSysfs prints
-- "Cannot write `x` to file `y`" on failure, and releasing a stale wake lock
-- is speculative: the name is listed in /sys/power/wake_lock but the wakeup
-- source behind it may already be gone, and the kernel then answers EINVAL
-- ("KeyEvents" does exactly that here, once per sleep).  A lock that is not
-- there needs no release, so stay quiet about it.
local function write_sysfs_quiet(path, value)
    if not path or path == "" then return false end
    local f = io.open(path, "w")
    if not f then return false end
    local ok = f:write(tostring(value))
    f:close()
    return ok ~= nil
end

-- Status LED.  Nothing in the stopped Android framework turns it off, and the
-- kernel keeps the LED classdev enabled across mem, so the power light stays
-- lit for the whole sleep unless we clear it ourselves.  Read the current
-- value first so a deliberately disabled LED is restored as-is.
local led_saved = nil

local function led_node(pw)
    return pw.led_node or "/sys/class/leds/on_led/brightness"
end

local function led_off(pw)
    local node = led_node(pw)
    local cur = read_file(node)
    if not cur then return end
    led_saved = cur
    write_sysfs(node, "0")
end

local function led_restore(pw)
    local node = led_node(pw)
    local v = led_saved or "1"
    led_saved = nil
    write_sysfs(node, v)
end

local function session_lock(pw)
    local name = os.getenv("KO_NATIVE_WAKE_LOCK")
    if not name or name == "" then
        name = pw.wake_lock_name or "nativeko"
    end
    return name
end

local function active_locks()
    local locks = {}
    local line = read_file("/sys/power/wake_lock") or ""
    for name in line:gmatch("%S+") do
        locks[name] = true
    end
    return locks
end

-- Release framework/session locks except the current session lock.  Stale
-- PowerManagerService.* locks survive a stopped system_server and would make
-- the wakelock driver refuse late suspend.
local function release_other_locks(pw, keep)
    local names = {}
    for _, name in ipairs(pw.wake_unlock or {}) do
        names[name] = true
    end
    local base = pw.wake_lock_name
    for name in pairs(active_locks()) do
        if name ~= keep then
            if name:match("^PowerManagerService%.") or name == "KeyEvents" then
                names[name] = true
            elseif base and base ~= ""
                and (name == base or name:sub(1, #base + 1) == base .. "-")
            then
                -- A session lock leaked by an older core; not ours.
                names[name] = true
            end
        end
    end
    for name in pairs(names) do
        if name ~= keep then
            if write_sysfs_quiet("/sys/power/wake_unlock", name) then
                vlog("released lock " .. name)
            end
        end
    end
end

local function clear_alarm(pw)
    if pw.rtc_alarm and pw.rtc_alarm ~= "" then
        write_sysfs(pw.rtc_alarm, "0")
    end
end



-- Some boards have a probe/resume path that times out for hardware that is
-- not fitted (e.g. the NoteSL has no SD slot, but mmc1 still spends ~10s in
-- resume timeouts).  Unbind those platform devices before sleeping and bind
-- them again after resume.  Profile format: "driver:device".
local function for_each_unbind(pw, action)
    for _, spec in ipairs(pw.suspend_unbind or {}) do
        local driver, dev = spec:match("^([^:]+):(.+)$")
        if driver and dev then
            local path = "/sys/bus/platform/drivers/" .. driver .. "/" .. action
            if write_sysfs(path, dev) then
                vlog(action .. " " .. driver .. " " .. dev)
            else
                log(action .. " failed for " .. driver .. " " .. dev)
            end
        end
    end
end


-- Why a refused write is worth retrying: the jd9930 PMIC (i2c bus 1, addr
-- 0x18, last_failed_dev 1-0018) refuses to suspend until the panel's XON rail
-- is low, and says so in dmesg:
--   PMIC0: enter to sleep
--   waiting for XON off timing ,please retry suspend later !!!
--   dpm_run_callback(): i2c_device_pm_suspend+0x0/0x48 returns -1
-- One driver refusing aborts the whole transition, so the write fails with
-- -EBUSY and nothing sleeps.  The caller already waits out the panel's
-- 3150 ms XON-off window, so these retries are the last-resort cover for a
-- request that still landed early; space them out instead of hammering.
local SUSPEND_ATTEMPTS = 3
local SUSPEND_RETRY_US = 300 * 1000

local function suspend_state(pw, allow_fallback)
    local state = pw.suspend_state or "mem"
    for attempt = 1, SUSPEND_ATTEMPTS do
        if write_sysfs("/sys/power/state", state) then
            if attempt > 1 then
                log(state .. " entered on attempt " .. attempt)
            end
            return state
        end
        if attempt < SUSPEND_ATTEMPTS then
            log(string.format("%s refused (attempt %d/%d), retrying",
                state, attempt, SUSPEND_ATTEMPTS))
            pcall(function() ffiUtil.usleep(SUSPEND_RETRY_US) end)
        end
    end
    -- A fallback state is only safe where the wake sources are the ones the
    -- user will reach for.  "freeze" (suspend-to-idle) keeps the touch IRQ
    -- masked, so in the inter-page path it is indistinguishable from a hang:
    -- the reader sits on a page that will not turn until a key or the charger
    -- wakes it.  Never take it there - a refused mem just means no sleep.
    if allow_fallback == false then
        log(string.format("%s failed after %d attempts, no fallback in this path",
            state, SUSPEND_ATTEMPTS))
        return nil
    end
    local fallback = pw.suspend_fallback
    if fallback and fallback ~= "" and fallback ~= state then
        log(state .. " failed, trying " .. fallback)
        if write_sysfs("/sys/power/state", fallback) then
            return fallback
        end
    end
    return nil
end

function M.suspend(device, pw, disp, net, touch_wake, alarm_at)
    local lock = session_lock(pw)
    vlog("suspend begin lock=" .. tostring(lock)
        .. (touch_wake and " touch_wake" or ""))

    -- Wi-Fi is normally brought down before sleeping (bcmdhd's OOB IRQ can
    -- otherwise abort the transition).  Profiles that know the radio cannot
    -- wake the SoC can opt out with wifi_keep_on_suspend.
    --
    -- Only pay for the teardown when the radio is actually up: "wifi-suspend"
    -- is a fork, a full script run and an unconditional `sleep 1`, and this
    -- path runs once per page turn while reading with Wi-Fi off.
    if pw.wifi_keep_on_suspend ~= true then
        local iface = (net and net.iface) or "wlan0"
        local link = read_file("/sys/class/net/" .. iface .. "/operstate")
        if link and link ~= "down" then
            vlog("wifi up (" .. link .. "), bringing it down")
            os.execute(string.format(
                "sh %s/session.sh --profile %s wifi-suspend >/dev/null 2>&1",
                native_dir, profile_id))
        end
    end

    clear_alarm(pw)
    release_other_locks(pw, lock)
    for_each_unbind(pw, "unbind")
    -- No sync here: this is suspend-to-RAM, so /data stays mounted and cached
    -- data survives.  Syncing on every page turn just burns time and I/O.

    -- The session lock must be dropped last: the wakelock driver refuses
    -- late suspend while any lock is active.
    if lock and lock ~= "" then
        write_sysfs("/sys/power/wake_unlock", lock)
    end
    vlog("wake_lock before mem: "
        .. (read_file("/sys/power/wake_lock") or ""))
    vlog("rtc before mem: " .. (read_file(pw.rtc_alarm or "") or ""))
    if diag() then log_wakeup_sources("before mem") end
    -- Put the touch controller into deep sleep so its IRQ cannot wake the
    -- SoC from STR (the driver's own sleep write is compiled out).  The
    -- driver resume path restores active mode; we also re-assert it below.
    -- touch_wake (inter-page autostandby) skips this: the kernel fts driver
    -- then enables gpio_wakeup naturally, so a tap wakes the reader.  The
    -- matching resume MUST also skip the rebind reset (see M.resume).
    if not touch_wake and pw.touch_sleep_node and pw.touch_sleep_cmd then
        write_sysfs(pw.touch_sleep_node, pw.touch_sleep_cmd .. "\n")
        vlog("touch sleep " .. pw.touch_sleep_cmd)
    end
    log("request " .. (pw.suspend_state or "mem"))
    -- Arm the backstop alarm as late as possible: writing /sys/power/state
    -- blocks, so anything after it never runs while suspended.  A stale alarm
    -- was cleared earlier in this function, so this is the only pending one.
    if alarm_at and pw.rtc_alarm and pw.rtc_alarm ~= "" then
        write_sysfs(pw.rtc_alarm, tostring(alarm_at))
        vlog("rtc alarm armed " .. tostring(alarm_at)
            .. " (in " .. (alarm_at - os.time()) .. "s)")
    end
    -- Kill the status LED immediately before sleeping: the write to
    -- /sys/power/state blocks, so this must be the last user-space action.
    if pw.led_sleep_off ~= false then
        led_off(pw)
        vlog("led off " .. led_node(pw))
    end

    local state = suspend_state(pw, not touch_wake)

    -- Reached only after resume (or after a failed/aborted request).
    for_each_unbind(pw, "bind")
    if lock and lock ~= "" then
        write_sysfs("/sys/power/wake_lock", lock)
    end
    vlog("rtc after wake: " .. (read_file(pw.rtc_alarm or "") or ""))
    if diag() then log_wakeup_sources("after wake") end
    clear_alarm(pw)
    if state then
        log("resumed state=" .. tostring(state))
    else
        log("suspend failed/aborted")
    end
    return state ~= nil
end

function M.resume(device, pw, disp, net, touch_wake)
    -- The FT5426 cannot be woken from deep sleep by an I2C write (it NAKs);
    -- it needs a >=10ms reset pulse.  The driver's own 1ms pulse is too
    -- short and its resume re-init is compiled out, so do the full dance:
    -- unbind (releases the reset GPIO), pulse it via sysfs, bind again.
    -- touch_wake (inter-page autostandby) never deep-slept the controller,
    -- so the kernel's own resume_early already restored it: skip the reset
    -- dance entirely (resetting an active controller is what crashed the
    -- earlier mismatched experiment).
    if not touch_wake then
    if pw.touch_rebind and pw.touch_reset_gpio then
        local driver, dev = pw.touch_rebind:match("^([^:]+):(.+)$")
        local g = tostring(pw.touch_reset_gpio)
        if driver and dev then
            os.execute(string.format(
                "echo %s > /sys/bus/i2c/drivers/%s/unbind; " ..
                "echo %s > /sys/class/gpio/export; " ..
                "echo out > /sys/class/gpio/gpio%s/direction; " ..
                "echo 0 > /sys/class/gpio/gpio%s/value; " ..
                "sleep 0.05; " ..
                "echo 1 > /sys/class/gpio/gpio%s/value; " ..
                "sleep 0.3; " ..
                "echo %s > /sys/class/gpio/unexport; " ..
                "echo %s > /sys/bus/i2c/drivers/%s/bind",
                dev, driver, g, g, g, g, g, dev, driver))
            vlog("touch rebind " .. pw.touch_rebind .. " gpio" .. g)
            -- unbind invalidated KOReader's evdev fds; reopen them.
            local ok, err = pcall(function()
                local ko_compat = require("device/native/ko_compat")
                -- The 2026 helpers are methods and need the live instance;
                -- with the 2024 static shape a dot call on the instance is
                -- equivalent, so one call site covers both trees.
                local Input = device.input
                ko_compat.input_teardown(Input)
                for _, path in ipairs(device.input_device_paths or {}) do
                    ko_compat.input_open(Input, path)
                end
            end)
            if not ok then
                log("input reopen failed: " .. tostring(err))
            end
        end
    elseif pw.touch_sleep_node and pw.touch_wake_cmd then
        write_sysfs(pw.touch_sleep_node, pw.touch_wake_cmd .. "\n")
        vlog("touch wake " .. pw.touch_wake_cmd)
    end
    end -- not touch_wake
    if pw.led_sleep_off ~= false then
        led_restore(pw)
        vlog("led restored")
    end
    local lock = session_lock(pw)
    if lock and lock ~= "" then
        write_sysfs("/sys/power/wake_lock", lock)
    end
    clear_alarm(pw)
    -- The wake key and touch state can survive the transition; reset the
    -- parser before the resume UI runs.  The queued wake key itself is
    -- filtered by Device's event timestamp check.
    -- NOT in the touch_wake path: there the controller was never reset, and
    -- the tap that woke us is already sitting in the evdev queue as a
    -- down/up pair.  Resetting here would throw the down half away and make
    -- the waking tap silently do nothing, which is exactly the "first page
    -- turn does nothing" report.  Device's frame guard already rejects a
    -- half frame (slot without x/y), so no reset is needed for safety.
    if not touch_wake and device and device.input and device.input.resetState then
        pcall(function()
            device.input:resetState()
        end)
    end
    -- The EBC controller loses its draw/buffer state across mem.  Re-enable
    -- it before the first post-resume frame; otherwise SEND_BUFFER can time
    -- out and the next GET_BUFFER blocks forever in ebc_empty_buf_get.
    if device and device.screen and device.screen.onResume then
        local ok, err = pcall(function()
            device.screen:onResume()
        end)
        if not ok then
            log("screen resume failed: " .. tostring(err))
        end
    end
    vlog("resume")
end

function M.wake(device, pw, disp, net)
    M.resume(device, pw, disp, net)
end

return M

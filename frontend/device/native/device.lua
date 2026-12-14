-- Profile-driven native (framebuffer/evdev) device backend.
--
-- Device data lives in a generated profile.lua (platform/native/profiles/<id>),
-- selected through KO_NATIVE_PROFILE by platform/native/core/session.sh. This
-- module only wires that data into KOReader, so adding a device is a profile
-- plus, if needed, a display/host/wifi driver.

local Generic = require("device/generic/device")
local ko_compat = require("device/native/ko_compat")
local logger = require("logger")
local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local time = require("ui/time")
local _ = require("gettext")
local C = ffi.C
require("ffi/linux_input_h")

local profile_path = os.getenv("KO_NATIVE_PROFILE")
if not profile_path or profile_path == "" then
    error("device/native: KO_NATIVE_PROFILE is not set")
end
local P = dofile(profile_path)
local native_dir = os.getenv("KO_NATIVE_DIR") or "/data/local/tmp/nativeko"
local profile_id = P.id or "native"

local function yes() return true end
local function no() return false end

-- Verbose per-cycle tracing is opt-in: create this file to turn it back on
-- (`su -c 'touch /sdcard/koreader26/diag'`, then restart the session).  It is
-- off by default so a normal reading session does not write a log line per
-- page turn; warnings and failures are logged unconditionally either way.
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

-- bionic API 19 has no getifaddrs(); use the device's ip/ping tools for the
-- network checks and the network info dialog.
local function run_cmd(cmd)
    local p = io.popen(cmd, "r")
    if not p then return nil end
    local out = p:read("*a")
    p:close()
    return out
end

local pw = P.power or {}
local disp = P.display or {}
local net = P.network or {}
local host = P.host or {}
local inp = P.input or {}
local paths = P.paths or {}
local tools = P.tools or {}
local ip_cmd = tools.ip or "/system/bin/ip"
local ping_cmd = tools.ping or "/system/bin/ping"
local setsid_cmd = tools.setsid or "setsid"
local getprop_cmd = tools.getprop or "getprop"

local has_frontlight = pw.frontlight ~= nil and pw.frontlight ~= ""
local has_warm = (pw.frontlight_warm ~= nil and pw.frontlight_warm ~= "")
    or (pw.frontlight_mixer ~= nil and pw.frontlight_mixer ~= "")
local has_network = net.manage == true

local Device = Generic:extend{
    model = P.model or ("Native e-ink (" .. profile_id .. ")"),
    isTouchDevice = yes,
    hasMultitouch = yes,
    hasKeys = yes,
    hasDPad = no,
    hasEinkScreen = yes,
    hasColorScreen = no,
    canHWInvert = (disp.can_hw_invert ~= false) and yes or no,
    canHWDither = (disp.can_hw_dither ~= false) and yes or no,

    hasFrontlight = has_frontlight and yes or no,
    hasNaturalLight = has_warm and yes or no,
    -- Both two-channel and color-table devices expose the natural-light UI;
    -- powerd decides which write path to use from the profile fields.
    hasNaturalLightMixer = has_warm and yes or no,
    frontlight_settings = has_frontlight and {
        frontlight_white = pw.frontlight,
        frontlight_warm = pw.frontlight_warm,
        frontlight_mixer = pw.frontlight_mixer,
        nl_min = pw.fl_warmth_min,
        nl_max = pw.fl_warmth_max,
        nl_inverted = pw.fl_warmth_inverted,
    } or nil,

    hasWifiManager = has_network and yes or no,
    hasWifiToggle = has_network and yes or no,
    hasWifiRestore = has_network and yes or no,
    hasFastWifiStatusQuery = no,
    hasSeamlessWifiToggle = no,

    hasOTAUpdates = no,
    hasExitOptions = yes,
    canSuspend = (pw.model and pw.model ~= "none") and yes or no,
    -- Inter-page autostandby: STR with the touch controller left active so a
    -- tap wakes the reader (kernel fts driver enables gpio_wakeup).  Power
    -- button suspend stays a503-deep-sleep (no touch wake).  This device can
    -- enter STR while charging, so allow standby plugged in too.
    canStandby = (pw.model and pw.model ~= "none") and yes or no,
    canPowerSaveWhileCharging = yes,
    canPowerOff = yes,
    canReboot = no,
    needsScreenRefreshAfterResume =
        (disp.needs_refresh_after_resume == true) and yes or no,
    suspend_wait_timeout = pw.suspend_wait_timeout or 1,

    display_dpi = disp.dpi or 300,
    home_dir = paths.home_dir or "/sdcard/Books",
}

-- ffi/framebuffer_mxcfb.lua selects the i.MX6 EPDC ABI from this flag; the
-- profile decides which variant (if any) applies.
function Device:isT65A()
    return (disp.mxcfb_variant or "") == "t65a"
end

function Device:isSunxi()
    return (disp.backend or "") == "sunxi"
end

-- The display backend is selected by the profile, so porting to a device with
-- a different e-ink controller does not require editing this file.
local function getFramebufferModule()
    -- Hardware-free dry run: KO_NATIVE_SAFE=1 forces the memory-only dummy
    -- framebuffer so the whole Lua/UI stack can be validated without ever
    -- issuing DISP_EINK_UPDATE2 or writing dispdbg. On this panel that ioctl
    -- crashes the vendor eink buffer manager (__queue_image memcpy on an
    -- unmapped buffer) and the sunxi watchdog reboots the device.
    if os.getenv("KO_NATIVE_SAFE") == "1" then
        return "ffi/framebuffer_dummy"
    end
    local backend = disp.backend or "mxcfb"
    if backend == "rk_ebc" or backend == "onyx_ebc" then
        return "ffi/framebuffer_rk_ebc"
    elseif backend == "sunxi" then
        return "ffi/framebuffer_sunxi"
    elseif backend == "linux" or backend == "fbdev" then
        return "ffi/framebuffer_linux"
    end
    return "ffi/framebuffer_mxcfb"
end

function Device:init()
    self._power_state = "awake"
    local backend = disp.backend or "mxcfb"
    -- Rockchip EBC drives the panel from /dev/ebc's own buffer, not fb0.
    local device_node = disp.fb or "/dev/graphics/fb0"
    if backend == "rk_ebc" or backend == "onyx_ebc" then
        device_node = disp.ebc_device or "/dev/ebc"
    end
    self.screen = require(getFramebufferModule()):new{
        device = self,
        debug = logger.dbg,
        device_node = device_node,
        is_always_portrait = disp.portrait == true,
        boot_rota = disp.boot_rota or 0,
        -- Rockchip EBC direct-buffer geometry and refresh tuning.
        ebc_width = disp.ebc_width,
        ebc_height = disp.ebc_height,
        ebc_bpp = disp.ebc_bpp,
        ebc_stride = disp.ebc_stride,
        ebc_offset = disp.ebc_offset,
        ebc_rotate = disp.ebc_rotate,
        ebc_enabled = disp.ebc_enabled,
        ebc_send_buffer_each = disp.ebc_send_buffer_each,
        ebc_send_initial = disp.ebc_send_initial,
        ebc_cmd_send_buffer = disp.ebc_cmd_send_buffer,
        ebc_cmd_send_update = disp.ebc_cmd_send_update,
        ebc_epd_mode = disp.ebc_epd_mode,
        ebc_rect_order = disp.ebc_rect_order,
        ebc_waveform_full = disp.ebc_waveform_full,
        ebc_update_mode_full = disp.ebc_update_mode_full,
        ebc_waveform_partial = disp.ebc_waveform_partial,
        ebc_update_mode_partial = disp.ebc_update_mode_partial,
        ebc_waveform_fast = disp.ebc_waveform_fast,
        ebc_update_mode_fast = disp.ebc_update_mode_fast,
        ebc_flags = disp.ebc_flags,
        ebc_unknown_1c = disp.ebc_unknown_1c,
        -- Vendor HWC refresh path (Likebook Alita): acquire a buffer with
        -- GET_BUFFER, write 8bpp codes, then SEND_BUFFER with an epd_mode.
        ebc_vendor_post = disp.ebc_vendor_post,
        ebc_cmd_get_buffer = disp.ebc_cmd_get_buffer,
        ebc_cmd_draw_enable = disp.ebc_cmd_draw_enable,
        ebc_cmd_draw_stop = disp.ebc_cmd_draw_stop,
        ebc_epd_mode_full = disp.ebc_epd_mode_full,
        ebc_epd_mode_partial = disp.ebc_epd_mode_partial,
        ebc_epd_mode_ui = disp.ebc_epd_mode_ui,
        ebc_epd_mode_flash = disp.ebc_epd_mode_flash,
        ebc_epd_mode_fast = disp.ebc_epd_mode_fast,
        ebc_epd_mode_a2 = disp.ebc_epd_mode_a2,
        ebc_epd_mode_dither = disp.ebc_epd_mode_dither,
        ebc_epd_mode_screensaver = disp.ebc_epd_mode_screensaver,
        ebc_screensaver_mode = disp.ebc_screensaver_mode,
        ebc_map_len = disp.ebc_map_len,
        ebc_gray_shift = disp.ebc_gray_shift,
        ebc_gray_max = disp.ebc_gray_max,
        ebc_gamma_level = disp.ebc_gamma_level,
    }

    -- KOReader convention (c.f. PocketBook): the total touch rotation is the
    -- current UI rotation plus the panel's raw-touch offset.  A raw-axis
    -- swap/invert is handled separately by the input quirks below.
    G_reader_settings:saveSetting("closed_rotation_mode", 0)
    -- Enable inter-page autostandby by default (3.6s idle -> STR, tap wakes).
    -- 3.6s is the optimum for this panel: the vendor EBC needs 3.5s after the
    -- last refresh before XON falls, and panel_settle_time() spends whatever
    -- is left of that window.  Anything below 3.5 just moves the wait from
    -- idle into the settle usleep (same total, worse tap latency); anything
    -- above 3.6 adds a full extra idle second with no XON benefit.  3.6 keeps
    -- a 100ms margin so the repaint timestamp jitter cannot tip settle into a
    -- PMIC refusal.  The friction it used to cause (a lost tap, then several
    -- pages at once) was an input timing bug at the STR boundary, fixed in the
    -- frame guard below, not a reason to raise the threshold.
    -- One-time migration: the upstream plugin persists -1 ("not opted in") to
    -- settings.reader.lua on first save, so a nil-only seed would never fire on
    -- an existing install.  Force the value once, flag it, then honour any
    -- later menu choice (including an explicit disable) on every subsequent boot.
    if not G_reader_settings:readSetting("nativeko_standby_seeded") then
        G_reader_settings:saveSetting("auto_standby_timeout_seconds", 3.6)
        G_reader_settings:saveSetting("nativeko_standby_seeded", true)
    end
    -- 2026-12-12: keep the inter-page standby, drop the 3 day auto-shutdown.
    -- auto_standby is re-asserted to 3.6s because an earlier build zeroed it
    -- while rolling the whole timer family back.
    if not G_reader_settings:readSetting("nativeko_timers_off") then
        G_reader_settings:saveSetting("auto_standby_timeout_seconds", 3.6)
        G_reader_settings:saveSetting("autoshutdown_timeout_seconds", 0)
        G_reader_settings:saveSetting("nativeko_timers_off", true)
        logger.info("device/native: auto-shutdown disabled, standby kept")
    end
    -- Walk-away sleep: 15 minutes with no touch at all is "the reader put the
    -- device down", and that is when we hand over to the real suspend (the
    -- power-key path: screensaver, touch a503 deep sleep, mem).  This is NOT
    -- the old timer that fired mid-read: the page-interval standby is 4s, so
    -- the check runs from Device:standby just before each nap, on the wall
    -- clock, which keeps counting across naps.  Setting the timeout to 0 in
    -- the menu disables it again.
    if not G_reader_settings:readSetting("nativeko_walkaway_seeded") then
        G_reader_settings:saveSetting("auto_suspend_timeout_seconds", 900)
        G_reader_settings:saveSetting("nativeko_walkaway_seeded", true)
        logger.info("device/native: walk-away suspend 900s enabled")
    end
    -- Idle clock base: os.time() is wall clock, so it keeps counting while
    -- the SoC sits in a page-interval nap.
    self._last_input_at = os.time()
    self.screen.getTouchRotation = function()
        return (4 + self.screen:getRotationMode()
                    + (disp.touch_rotation or 0)) % 4
    end

    self.powerd = require("device/native/powerd"):new{
        device = self,
        profile = P,
    }

    -- Keep the status LED dark: the stopped Android framework never touches it
    -- and the DT marks on_led "retain-state-suspended", so nothing else will
    -- turn it off.  Doing it here (once per session) also means the suspend
    -- hook saves/restores 0, i.e. the LED never lights again.
    pcall(function()
        local f = io.open(pw.led_node or "/sys/class/leds/on_led/brightness", "w")
        if f then f:write("0"); f:close() end
    end)

    -- Hardware suspend driver (profile power.model).  "none" keeps the
    -- screensaver-only behaviour.
    if pw.model and pw.model ~= "none" then
        local ok, suspend_driver = pcall(require,
            "device/native/suspend/" .. pw.model)
        if ok and suspend_driver then
            self.suspend_driver = suspend_driver
        else
            logger.warn("device/native: cannot load suspend driver",
                        pw.model, suspend_driver)
        end
    end

    local event_map = {}
    for code, name in pairs(inp.keys or {}) do
        event_map[tonumber(code)] = name
    end
    self.input = require("device/input"):new{
        device = self,
        event_map = event_map,
    }
    self.input_device_paths = inp.devices or {}
    for _, dev in ipairs(self.input_device_paths) do
        -- 2024 exposed Input.open as a static function (dot), 2026 as a
        -- method (colon); ko_compat picks the shape of the packaged tree.
        ko_compat.input_open(self.input, dev)
    end

    local quirks = {}
    for _, q in ipairs(inp.quirks or {}) do
        quirks[q] = true
    end

    if quirks.power_down_only then
        -- gpio-keys reports KEY_POWER down and up; Device:onPowerEvent()
        -- treats every event as a toggle, so only forward the key-down.
        self.input.event_map_adapter["Power"] = function(ev)
            if ev.value == 1 then
                return "Power"
            end
        end
    end

    if quirks.mt_a_touch_up then
        -- goodix-ts (MT protocol A) sends BTN_TOUCH UP without
        -- ABS_MT_TRACKING_ID = -1; end the current slot ourselves.
        self.input.event_map[C.BTN_TOUCH] = "TouchUp"
        self.input.event_map_adapter["TouchUp"] = function(ev)
            if ev.value == 0 then
                self.input:setCurrentMtSlotChecked("id", -1)
            end
        end
    end

    -- Some panels report raw axes that are transposed or mirrored relative to
    -- the framebuffer.  The standard rotation modes cannot express a pure
    -- swap (they always invert one axis), so allow a profile-driven transform
    -- on ABS_X/ABS_MT_POSITION_* before KOReader sees the events.
    if quirks.touch_swap_xy or quirks.touch_invert_x or quirks.touch_invert_y then
        local max_x = inp.touch_max_x or disp.ebc_width or 1200
        local max_y = inp.touch_max_y or disp.ebc_height or 825
        local swap = quirks.touch_swap_xy and true or false
        local inv_x = quirks.touch_invert_x and true or false
        local inv_y = quirks.touch_invert_y and true or false
        local orig_handle_touch = self.input.handleTouchEv
        self.input.handleTouchEv = function(input, ev)
            if ev.type == C.EV_ABS then
                if ev.code == C.ABS_MT_POSITION_X or ev.code == C.ABS_X then
                    if swap then
                        ev.code = (ev.code == C.ABS_MT_POSITION_X)
                            and C.ABS_MT_POSITION_Y or C.ABS_Y
                        -- the value becomes the new y axis, range max_x
                        if inv_y then ev.value = max_x - ev.value end
                    elseif inv_x then
                        ev.value = max_x - ev.value
                    end
                elseif ev.code == C.ABS_MT_POSITION_Y or ev.code == C.ABS_Y then
                    if swap then
                        ev.code = (ev.code == C.ABS_MT_POSITION_Y)
                            and C.ABS_MT_POSITION_X or C.ABS_X
                        -- the value becomes the new x axis, range max_y
                        if inv_x then ev.value = max_y - ev.value end
                    elseif inv_y then
                        ev.value = max_y - ev.value
                    end
                end
            end
            return orig_handle_touch(input, ev)
        end
        logger.info("device/native: touch transform",
                    swap and "swap" or "keep",
                    inv_x and "inv-x" or "", inv_y and "inv-y" or "")
    end

    -- After suspend/resume the touch controller can deliver a frame that has
    -- a tracking/slot id but no coordinates yet.  Feed the gesture detector
    -- only complete frames: an active slot without x/y would otherwise crash
    -- Contact:getPath (e.g. "attempt to perform arithmetic on field 'x'").
    --
    -- The same wrapper enforces the post-standby tap guard.  A STR resume
    -- takes a moment, and the tap that wakes the SoC plus an impatient second
    -- tap both land in one burst; that is what turned one intended page turn
    -- into several.  Keep the first tap of the burst (so waking *does* turn
    -- the page) and swallow the rest until the finger is lifted.
    do
        local dev = self
        local inner_handle_touch = self.input.handleTouchEv
        local function frame_has_active_slot(input)
            for _, slot in pairs(input.MTSlots or {}) do
                if slot.id ~= nil and slot.id ~= -1 then
                    return true
                end
            end
            return false
        end
        self.input.handleTouchEv = function(input, ev)
            if ev.type == C.EV_SYN and ev.code == C.SYN_REPORT then
                local incomplete = false
                for _, slot in pairs(input.MTSlots or {}) do
                    if slot.id ~= nil and slot.id ~= -1
                        and (slot.x == nil or slot.y == nil) then
                        incomplete = true
                        break
                    end
                end
                if incomplete then
                    input:newFrame()
                    return
                end

                local now = time.now()
                local now_s = os.time()
                -- Remember when the reader last touched the screen: the
                -- inter-page standby uses it to know how long the device has
                -- really been idle, so the autosuspend deadline keeps running
                -- across standby cycles instead of being frozen by
                -- AutoSuspend's shiftScheduledTasksBy().  Whole seconds, to
                -- match the timeout setting (see the idle check in standby).
                dev._last_input_at = now_s
                local active = frame_has_active_slot(input)
                local was_active = dev._standby_prev_active and true or false
                dev._standby_prev_active = active
                if dev._standby_guard_until and now < dev._standby_guard_until then
                    if dev._standby_dropping then
                        -- Still inside the extra tap: discard until release.
                        if not active then
                            dev._standby_dropping = false
                        end
                        input:newFrame()
                        return
                    end
                    -- Count a tap only on the rising edge (no contact -> contact).
                    -- One tap spans many frames (down, moves, up); counting
                    -- frames would mistake the second move for a second tap and
                    -- swallow the whole gesture, leaving the wake tap dead.
                    if active and not was_active then
                        dev._standby_guard_taps = (dev._standby_guard_taps or 0) + 1
                        if dev._standby_guard_taps > 1 then
                            dev._standby_dropping = true
                            logger.info("device/native: post-standby duplicate tap dropped")
                            input:newFrame()
                            return
                        end
                        logger.info("device/native: post-standby waking tap kept")
                    end
                end
            end
            return inner_handle_touch(input, ev)
        end
    end

    logger.info("device/native: profile", profile_id)
    Generic.init(self)
end

-- The generic handler for UIManager:suspend() only dims the frontlight and
-- broadcasts a Suspend event; it never calls the driver.  That is fine on
-- devices whose powerd does the transition, but here the whole transition lives
-- in onPowerEvent (screensaver -> driver suspend -> resume UI).  Without this
-- override the autosuspend plugin's timer, UIManager:suspend(), would look like
-- it worked (frontlight dims) while the device stayed awake.  Route it to the
-- same path the power key uses.
function Device:setEventHandlers(uimgr)
    Generic.setEventHandlers(self, uimgr)
    -- setEventHandlers is called from *inside* ui/uimanager's module body, so
    -- requiring it here would be a circular load ("loop or previous error
    -- loading module 'ui/uimanager'").  Use the instance handed in.
    local UIManager = uimgr
    if not UIManager then return end
    UIManager.event_handlers.Suspend = function()
        self:onPowerEvent("Suspend")
    end
    -- Install the paint-time hook here rather than lazily in the first
    -- Device:standby(): _repaint is already defined by now, no circular
    -- require is involved (the instance is handed to us), and every repaint
    -- from the very first screen on gets latched.  Without this the first nap
    -- of a session had no paint timestamp, settled only 90 ms and asked for
    -- mem inside the panel's 3150 ms XON window, i.e. got refused once and
    -- cost the user a ~1s freeze.
    local orig_repaint = UIManager._repaint
    if orig_repaint and not UIManager._nativeko_paint_hooked then
        UIManager._repaint = function(mgr, ...)
            local ret = orig_repaint(mgr, ...)
            mgr._nativeko_last_paint = time.now()
            return ret
        end
        UIManager._nativeko_paint_hooked = true
    end
end

function Device:initNetworkManager(NetworkMgr)
    if not has_network then
        return
    end

    local iface = net.iface or "wlan0"
    local ctrl_dir = net.ctrl_dir or "/data/misc/wifi/sockets"
    -- Android init often exposes only a global supplicant socket
    -- (-g@android:wpa_wlan0).  In that case commands need an IFNAME prefix,
    -- and the socket path is not ctrl_dir/iface.
    local ctrl_interface = net.ctrl_interface or (ctrl_dir .. "/" .. iface)
    if net.wpa_global then
        local ok, WpaClient = pcall(require, "lj-wpaclient/wpaclient")
        if ok and WpaClient then
            WpaClient.ifname = net.wpa_ifname or iface
        end
    end
    local session = native_dir .. "/session.sh"

    local auto_connect_cb
    local function cancel_auto_connect()
        if auto_connect_cb then
            require("ui/uimanager"):unschedule(auto_connect_cb)
            auto_connect_cb = nil
        end
    end
    local function schedule_auto_connect()
        if auto_connect_cb then return end
        auto_connect_cb = function()
            auto_connect_cb = nil
            if not NetworkMgr:isWifiOn() then return end
            -- Non-interactive: uses KOReader's saved networks and never
            -- opens the AP list.  This is what a manual Wi-Fi tap does after
            -- wifi_up; autostart/resume need the same scan/associate step.
            local ok = NetworkMgr:reconnectOrShowNetworkMenu(nil, false)
            if ok then
                NetworkMgr:scheduleConnectivityCheck()
            end
        end
        require("ui/uimanager"):scheduleIn(4, auto_connect_cb)
    end

    local function session_bg(sub)
        return string.format(
            "%s sh %s --profile %s %s >/dev/null 2>&1 &",
            setsid_cmd, session, profile_id, sub)
    end

    local function session_fg(sub)
        return string.format("sh %s --profile %s %s", session, profile_id, sub)
    end

    function NetworkMgr:getNetworkInterfaceName()
        return iface
    end

    NetworkMgr:setWirelessBackend("wpa_supplicant", {
        ctrl_interface = ctrl_interface,
    })

    -- The generic WPA backend adds/enables a network at runtime but never
    -- persists it.  Without SAVE_CONFIG, wpa_supplicant.conf stays empty and
    -- every new session needs a manual scan/select.  Persist a successful
    -- native authentication so the next wifi_up can auto-connect.
    local orig_authenticate = NetworkMgr.authenticateNetwork
    if orig_authenticate then
        function NetworkMgr:authenticateNetwork(network)
            local ok, msg = orig_authenticate(self, network)
            if ok then
                local saved, WpaClient = pcall(require, "lj-wpaclient/wpaclient")
                if saved and WpaClient then
                    local wcli = WpaClient.new(ctrl_interface)
                    if wcli then
                        local reply, err = wcli:sendCtrlCmd("SAVE_CONFIG")
                        if reply == nil then
                            logger.warn("device/native: SAVE_CONFIG failed:",
                                tostring(err))
                        end
                        wcli:close()
                    end
                end
            end
            return ok, msg
        end
    end

    function NetworkMgr:isWifiOn()
        local prop = net.service_prop
        if prop and prop ~= "" then
            local out = run_cmd(getprop_cmd .. " " .. prop)
            return out ~= nil and out:gsub("%s+$", "") == "running"
        end
        return os.execute(ip_cmd .. " link show " .. iface .. " >/dev/null 2>&1") == 0
    end

    -- connectivityCheck() polls this every 250ms; cache the fork+exec.
    local last_connected_check = 0
    local last_connected = false
    function NetworkMgr:isConnected()
        local now = os.time()
        if now - last_connected_check < 2 then
            return last_connected
        end
        last_connected_check = now
        local out = run_cmd(ip_cmd .. " -4 addr show " .. iface .. " 2>/dev/null")
        last_connected = out ~= nil and out:find("inet ", 1, true) ~= nil
        return last_connected
    end

    function NetworkMgr:turnOnWifi(complete_callback, interactive)
        cancel_auto_connect()
        os.execute(session_bg("wifi-up"))
        local UIManager = require("ui/uimanager")
        local InfoMessage = require("ui/widget/infomessage")
        local wait_msg = InfoMessage:new{ text = _("Turning on Wi-Fi…") }
        UIManager:show(wait_msg)

        local function supplicant_ready()
            if not self:isWifiOn() then
                return false
            end
            local ok, WpaClient = pcall(require, "lj-wpaclient/wpaclient")
            if not ok or not WpaClient then
                return false
            end
            local client = WpaClient.new(ctrl_interface)
            if not client then
                return false
            end
            client:close()
            return true
        end

        local function wait_and_scan(iter)
            if not supplicant_ready() and iter < 30 then
                UIManager:scheduleIn(1, function()
                    wait_and_scan(iter + 1)
                end)
                return
            end
            UIManager:close(wait_msg)
            self:reconnectOrShowNetworkMenu(complete_callback, interactive)
        end
        UIManager:scheduleIn(1, function() wait_and_scan(1) end)
    end

    function NetworkMgr:turnOffWifi(complete_callback)
        cancel_auto_connect()
        os.execute(session_fg("wifi-down"))
        if complete_callback then complete_callback() end
    end

    function NetworkMgr:restoreWifiAsync()
        os.execute(session_bg("wifi-up"))
        schedule_auto_connect()
    end

    function NetworkMgr:obtainIP()
        os.execute(session_bg("wifi-dhcp"))
    end

    function NetworkMgr:releaseIP()
        -- Only drop the DHCP lease; the association stays up so obtainIP()
        -- can renew it (NetworkMgr does this on a stale-lease switch).
        os.execute(session_fg("wifi-release"))
    end

    if net.start_on_boot then
        -- The session starts the radio in the background; make sure KOReader
        -- also performs the scan/associate step for its saved network.
        NetworkMgr:restoreWifiAsync()
    end
end

function Device:retrieveNetworkInfo()
    local iface = net.iface or "wlan0"
    local out = run_cmd(ip_cmd .. " addr show " .. iface .. " 2>/dev/null")
    if not out or out == "" then
        return _("Interface ") .. iface .. _(" is down")
    end

    local lines = {}
    table.insert(lines, _("Interface: ") .. iface)
    local mac = out:match("link/ether%s+(%S+)")
    if mac then
        table.insert(lines, _("MAC: ") .. mac)
    end

    local ssid
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok and NetworkMgr then
        local current = NetworkMgr:getCurrentNetwork()
        ssid = current and current.ssid
    end
    if ssid then
        table.insert(lines, _("SSID: \"") .. ssid .. "\"")
    else
        table.insert(lines, _("SSID: off/any"))
    end

    local ipv4 = out:match("inet%s+([%d%.]+/%d+)")
    if ipv4 then
        table.insert(lines, _("IPv4: ") .. ipv4)
    end
    local ipv6 = out:match("inet6%s+([%x:]+/%d+)")
    if ipv6 then
        table.insert(lines, _("IPv6: ") .. ipv6)
    end

    local route = run_cmd(ip_cmd .. " route show default 2>/dev/null")
    local gateway = route and route:match("via%s+([%d%.]+)")
    if gateway then
        table.insert(lines, _("Default gateway: ") .. gateway)
        local ok_ping = os.execute(string.format(
            "%s -q -c1 -W 2 %s >/dev/null 2>&1", ping_cmd, gateway)) == 0
        table.insert(lines, ok_ping and _("Gateway ping successful")
                                  or _("Gateway ping FAILED"))
    end

    return table.concat(lines, "\n")
end

function Device:saveSettings()
    self.powerd:saveSettings()
end

-- The sleep screen is drawn by this port itself (see onPowerEvent below, which
-- calls ui/screensaver.lua), exactly like Kindle and Kobo do.  The generic
-- Device returns false here, and both readermenu.lua and filemanagermenu.lua
-- hang the whole "Sleep screen" settings submenu off this check, so returning
-- false hides the setting even though the sleep screen works.
function Device:supportsScreensaver() return true end

-- Power state machine: awake -> screensaver -> suspending -> resuming -> awake
-- One explicit state is used instead of several overlapping busy booleans.
function Device:_setPowerState(state)
    if self._power_state ~= state then
        logger.info(string.format("device/native: power state %s -> %s",
            tostring(self._power_state), state))
        self._power_state = state
    end
end

-- Enter hardware suspend.  The driver returns only after the kernel resumes
-- (or after the request was rejected/aborted).
function Device:suspend()
    if not self.suspend_driver or self._power_state ~= "screensaver" then
        return false
    end
    self:_setPowerState("suspending")
    local ok, reason = self.suspend_driver.suspend(self, pw, disp, net)
    logger.info(string.format(
        "device/native: suspend driver returned ok=%s reason=%s",
        tostring(ok), tostring(reason)))
    if not ok then
        -- The request failed or was aborted: stay in the screensaver.
        -- The next power key closes it; no resume-busy state is entered.
        self:_setPowerState("screensaver")
        return false
    end
    -- The kernel slept and the driver returned after wakeup.  Always drive
    -- the resume UI from here; never depend on the wake key being delivered.
    self:_setPowerState("resuming")
    local UIManager = require("ui/uimanager")
    UIManager:scheduleIn(0, self._resumeUI, self, true)
    return true
end

function Device:resume()
    if self.suspend_driver then
        return self.suspend_driver.resume(self, pw, disp, net)
    end
    logger.info("device/native: screensaver closed (no suspend)")
end

-- The vendor EBC library powers the panel down (XON=0) 3150 ms after the last
-- image was queued: dmesg shows "daymode XON OFF after 3150000 us" followed by
-- "_hrtint_xon_off() : XON=0" exactly 3150 ms later.  The jd9930 PMIC refuses
-- to suspend while XON is still high -- "waiting for XON off timing, please
-- retry suspend later !!!" -- and each refusal costs a full dpm round trip
-- (~1 s of frozen UI plus an SD card power cycle).  Remember when the last
-- panel update was queued and spend the rest of that window awake instead of
-- asking for mem too early.
-- fts times are fixed point: build 3.5 s out of whole seconds + ms rather than
-- passing 3.15 through time.s(), which cannot be encoded exactly.
local PANEL_XON_OFF_TARGET = time.s(3) + time.ms(500)
local PANEL_SETTLE_BASE = time.ms(90)
local PANEL_SETTLE_MAX = time.s(2.5)

local function panel_settle_time()
    local UIManager = require("ui/uimanager")
    if not UIManager._nativeko_paint_hooked then
        local orig_repaint = UIManager._repaint
        UIManager._repaint = function(self, ...)
            local ret = orig_repaint(self, ...)
            self._nativeko_last_paint = time.now()
            return ret
        end
        UIManager._nativeko_paint_hooked = true
    end
    local settle = PANEL_SETTLE_BASE
    local last_paint = UIManager._nativeko_last_paint
    if last_paint then
        local since = time.now() - last_paint
        if since < PANEL_XON_OFF_TARGET then
            settle = PANEL_XON_OFF_TARGET - since
        end
    end
    if settle > PANEL_SETTLE_MAX then
        settle = PANEL_SETTLE_MAX
    end
    return settle
end

-- Inter-page autostandby: enter STR with the touch controller left active
-- (touch_wake=true), so a tap resumes reading directly.  Called by
-- AutoSuspend:AllowStandbyHandler from within waitForEvents; input stays
-- enabled.  Unlike Device:suspend this does NOT use the screensaver flow.
-- max_duration is unused: standby is woken by a tap or not at all, we never
-- arm a timer for it.  The a503 deep-sleep / rebind reset pair is skipped on
-- both halves so the active touch controller is never hard-reset.
function Device:standby(max_duration)
    if not self.suspend_driver then return end
    -- A refused mem leaves the device awake; the plugin asks again on its next
    -- tick, and retrying every few seconds just burns CPU and log space.  Back
    -- off so a failing transition does not turn into a busy loop.
    local now_f = time.now()
    if self._standby_backoff_until and now_f < self._standby_backoff_until then
        self.last_standby_time = 0
        self.total_standby_time = self.total_standby_time or 0
        return
    end
    -- Never standby while the screensaver is up: that state is the handover to
    -- a real suspend (a503 + rebind).  Sleeping into STR there would skip it.
    if self._power_state ~= "awake" then
        return
    end
    -- Only ever standby while the reader sits on a page with nothing on top of
    -- it.  In menus, dialogs and the file manager the UI is actively being used
    -- and a suspend/resume in the middle of it buys nothing but latency, so bail
    -- out and let AutoSuspend re-check in a few seconds.  The window stack tells
    -- us exactly that: one window => no menu/dialog is open, and it must be the
    -- reader view (only ReaderView exposes .document).
    do
        local UIManager = require("ui/uimanager")
        local stack = UIManager._window_stack or {}
        local base = stack[1] and stack[1].widget
        local reading = (#stack == 1) and base and base.document ~= nil
        if not reading then
            if diag() and self._standby_skip_logged ~= true then
                self._standby_skip_logged = true
                logger.info(string.format(
                    "device/native: standby skipped (windows=%d, reader=%s)",
                    #stack, tostring(base ~= nil and base.document ~= nil)))
            end
            -- AutoSuspend reads these right after we return.
            self.last_standby_time = 0
            self.total_standby_time = self.total_standby_time or 0
            return
        end
        self._standby_skip_logged = false
    end
    -- Walk-away: no touch at all for the whole timeout means the device was
    -- put down, so stop napping and do the real suspend instead - exactly what
    -- the power key does (screensaver, a503 deep sleep, mem; wake by power
    -- key).  Measured on the wall clock, so the naps in between count.
    do
        local idle_limit = tonumber(G_reader_settings:readSetting(
            "auto_suspend_timeout_seconds", 900)) or 0
        local last_input = self._last_input_at
        if idle_limit > 0 and last_input then
            local idle = os.time() - last_input
            if idle >= idle_limit then
                logger.info(string.format(
                    "device/native: idle %ds >= %ds, real suspend instead of nap",
                    idle, idle_limit))
                -- AutoSuspend reads these right after we return; leaving a
                -- stale value would shift the task queue by the last nap.
                self.last_standby_time = 0
                self.total_standby_time = self.total_standby_time or 0
                -- Defer by one tick: we are inside UIManager's standby
                -- transition and must not show a screensaver under its feet.
                local UIManager = require("ui/uimanager")
                UIManager:nextTick(self.onPowerEvent, self, "Suspend")
                return
            end
        end
    end
    -- No RTC backstop for the nap itself: a page-interval standby is woken by
    -- a tap and by nothing else.  The walk-away case is handled above.
    local alarm_at = nil
    if diag() then
        logger.info("device/native: standby enter (touch_wake)"
            .. (alarm_at and (" alarm in " .. (alarm_at - os.time()) .. "s") or ""))
    end
    local standby_time = time.boottime_or_realtime_coarse()
    -- Wait out the panel's XON-off window before asking for mem: a request the
    -- PMIC sees while XON is still high is refused outright (see above).
    local settle = panel_settle_time()
    pcall(function()
        require("ffi/util").usleep(math.floor(settle / time.s(1) * 1000000))
    end)
    if diag() then
        logger.info(string.format("device/native: standby settle %.0f ms",
            settle / time.s(1) * 1000))
    end
    local ok = self.suspend_driver.suspend(self, pw, disp, net, true, alarm_at)
    self.last_standby_time = time.boottime_or_realtime_coarse() - standby_time
    self.total_standby_time = (self.total_standby_time or 0)
        + self.last_standby_time
    if ok then
        self.suspend_driver.resume(self, pw, disp, net, true)
        -- No repaint here on purpose.  The old code burned one refresh after
        -- every wake on the theory that the EBC silently drops the first one
        -- (eink_update_image() returns 0 when suspend_state is set).  dmesg
        -- disproves it: "eink is suspend(...), don't update" never appears, and
        -- that branch uses __wrn (always printed), so nothing gets dropped and
        -- the extra refresh was pure cost.
        -- Keep one waking tap, drop the impatient extras it triggers.  The
        -- window is short enough not to affect normal reading taps.
        self._standby_guard_until = time.now() + time.s(0.30)
        self._standby_guard_taps = 0
        self._standby_dropping = false
        self._standby_prev_active = false
        if diag() then logger.info("device/native: standby woke") end
    else
        self._standby_backoff_until = time.now() + time.s(30)
        logger.warn("device/native: standby refused/aborted, backing off 30s")
    end
end

-- UIManager signals whether standby is currently allowed (background jobs
-- pair preventStandby/allowStandby).  The actual gating is the UIManager
-- counter; we just record the state for diagnostics.
function Device:setAutoStandby(isAllowed)
    self._auto_standby_allowed = isAllowed and true or false
end

-- Common resume path: close the screensaver, restore frontlight/Wi-Fi, and
-- repaint if the profile asks for it.  from_suspend runs the PM driver's
-- resume hook; closing a plain screensaver does not need it.
function Device:_resumeUI(from_suspend)
    if self._power_state ~= "resuming" then return end
    logger.info("device/native: resumeUI begin from_suspend="
        .. tostring(from_suspend))
    -- Debounce the tail of a resume.  Closing the screensaver (including the
    -- canceled-before-suspend path) can leave a Power event queued; without
    -- this it can be treated as a fresh sleep request and re-enter the
    -- screensaver.  This is a short transition debounce, not a key lockout.
    self._power_debounce_until = time.now() + time.s(1.5)
    local UIManager = require("ui/uimanager")
    local Screensaver = require("ui/screensaver")
    UIManager:unschedule(self.suspend)
    if from_suspend then
        logger.info("device/native: resumeUI driver resume begin")
        self:resume()
        logger.info("device/native: resumeUI driver resume returned")
    end
    local function finish_resume()
        logger.info("device/native: resume UI finished")
        -- A wake is user activity: restart the idle clock from here, otherwise
        -- the time spent before the sleep would immediately count against the
        -- autosuspend deadline again.
        self._last_input_at = os.time()
        self:_setPowerState("awake")
    end
    logger.info("device/native: resumeUI screensaver close begin")
    local widget_was_closed = Screensaver:close()
    logger.info("device/native: resumeUI screensaver close returned "
        .. tostring(widget_was_closed))
    if widget_was_closed and self:needsScreenRefreshAfterResume() then
        logger.info("device/native: resumeUI full refresh scheduled")
        UIManager:scheduleIn(1, function()
            logger.info("device/native: resumeUI full refresh begin")
            self.screen:refreshFull(0, 0,
                self.screen:getWidth(), self.screen:getHeight())
            logger.info("device/native: resumeUI full refresh returned")
            finish_resume()
        end)
    else
        -- Let the close repaint run once before accepting new power keys.
        UIManager:scheduleIn(0.1, finish_resume)
    end
    logger.info("device/native: resumeUI afterResume begin")
    self.powerd:afterResume()
    logger.info("device/native: resumeUI afterResume returned")
    if self._wifi_was_on_before_screensaver then
        local NetworkMgr = require("ui/network/manager")
        NetworkMgr:restoreWifiAsync()
        -- restoreWifiAsync only starts the shell side; also poll so
        -- NetworkConnected/NetworkDisconnected fire and wifi_was_on/lease_ssid
        -- are synced, exactly like NetworkMgr:init does for a restore.
        NetworkMgr:scheduleConnectivityCheck()
        self._wifi_was_on_before_screensaver = false
    end
    logger.info("device/native: resumeUI end")
end

function Device:rescheduleSuspend(delay)
    if not self:canSuspend() then
        return
    end
    local UIManager = require("ui/uimanager")
    self.suspend_wait_timeout = delay or self.suspend_wait_timeout or 1
    UIManager:unschedule(self.suspend)
    UIManager:scheduleIn(self.suspend_wait_timeout, self.suspend, self)
end

function Device:powerOff()
    logger.info("device/native: powering off")
    os.execute("sync")
    -- The session and the NativeKO launcher both run as root.
    local rc = os.execute("/system/bin/reboot -p")
    if rc ~= 0 then
        logger.warn("device/native: reboot -p failed, trying sys.powerctl")
        os.execute("setprop sys.powerctl shutdown")
    end
end

function Device:onPowerEvent(ev)
    local UIManager = require("ui/uimanager")
    local Screensaver = require("ui/screensaver")
    logger.info(string.format(
        "device/native: onPowerEvent ev=%s state=%s saver=%s",
        tostring(ev), tostring(self._power_state),
        tostring(self.screen_saver_mode)))

    if ev ~= "Power" and ev ~= "Suspend" and ev ~= "Resume" then
        return
    end

    -- Ignore the tail of the resume transition (queued wake key or a second
    -- press while the screensaver is closing).  This is deliberately short
    -- and only covers the transition; it is not a general key lockout.
    if self._power_debounce_until and time.now() < self._power_debounce_until then
        logger.info("device/native: power event ignored during resume debounce")
        return
    end

    -- Ignore new keys while the driver is in the kernel or while the resume
    -- UI is closing the screensaver/repainting.  This is tied to the actual
    -- transition, not a timed key lockout.
    if self._power_state == "suspending" or self._power_state == "resuming" then
        logger.dbg("device/native: power event ignored in state "
            .. self._power_state)
        return
    end

    if self._power_state == "screensaver" then
        -- Only a wake request (Power or Resume) closes the screensaver; a
        -- Suspend event must not turn it back on.
        if ev == "Suspend" then
            return
        end
        UIManager:unschedule(self.suspend)
        self:_setPowerState("resuming")
        UIManager:scheduleIn(0, self._resumeUI, self, false)
        return
    end

    -- awake: only a sleep request (Power or Suspend) enters the screensaver;
    -- a Resume event must not put an awake device to sleep.
    if ev == "Resume" then
        return
    end
    local ok, ScreenSaverWidget = pcall(require, "ui/widget/screensaverwidget")
    if ok and ScreenSaverWidget then
        ScreenSaverWidget.onTap = function() end
    end
    Screensaver:setup()
    Screensaver:show()
    if not (self.screen.ebc_screensaver_mode and self.screen.refreshScreensaver)
        and self:needsScreenRefreshAfterResume() then
        self.screen:refreshFull(0, 0,
            self.screen:getWidth(), self.screen:getHeight())
    end
    UIManager:forceRePaint()
    if self.screen.ebc_screensaver_mode and self.screen.refreshScreensaver then
        UIManager:scheduleIn(0.2, function()
            self.screen:refreshScreensaver()
        end)
    end
    -- Keep Wi-Fi only on profiles where the radio cannot wake the SoC.
    local keep_wifi = pw.wifi_keep_on_suspend == true
    if self:hasWifiToggle() and not keep_wifi then
        local NetworkMgr = require("ui/network/manager")
        self._wifi_was_on_before_screensaver = NetworkMgr:isWifiOn()
        if self._wifi_was_on_before_screensaver then
            NetworkMgr:disableWifi()
        end
    else
        self._wifi_was_on_before_screensaver = false
    end
    self.powerd:beforeSuspend()
    self:_setPowerState("screensaver")
    self:rescheduleSuspend(self.suspend_wait_timeout)
end

return Device

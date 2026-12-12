#!/system/bin/sh
# wpa_supplicant + dhcpcd backend for Android-style hosts.
#
# Sourced by core/session.sh. profile.env provides:
#   NET_IFACE, NET_CTRL_DIR, NET_CTRL_INTERFACE, NET_SERVICE, NET_DHCP_SERVICE,
#   NET_DHCP_CMD, NET_DHCP_FLAGS, NET_DRIVER_MODULE/KO/ARGS, NET_ANDROID_PROPS.
#
# The supplicant's init service and dhcpcd are the system's own tools; this
# driver only sequences them and installs the routes/DNS that netd would
# normally set up from the dhcp.<iface>.* properties.

BB="${BB:-busybox}"
if [ -n "${NET_IFACE:-}" ]; then
    # Android's init services often expose only a global supplicant socket
    # (-g@android:wpa_wlan0), not <ctrl_dir>/<iface>.
    NET_CTRL_SOCK="${NET_CTRL_INTERFACE:-$NET_CTRL_DIR/$NET_IFACE}"
else
    NET_CTRL_SOCK=""
fi
NET_DHCP_LOG="${TMP:-${NATIVE_DIR:-/data/local/tmp/nativeko}}/dhcpcd.log"
NET_DHCP_KIND="${NET_DHCP_KIND:-dhcpcd}"
NET_DHCP_BUSYBOX="${NET_DHCP_BUSYBOX:-}"
NET_SELINUX_ALLOW="${NET_SELINUX_ALLOW:-}"

# Apply profile-supplied SELinux allow rules (pipe-separated).  e.g. Android 8
# wpa_supplicant is in hal_wifi_supplicant_default and cannot send replies to
# a root/magisk wpa_ctrl client without this targeted rule.
_net_selinux_allow() {
    [ -n "$NET_SELINUX_ALLOW" ] || return 0
    command -v magiskpolicy >/dev/null 2>&1 || return 0
    _old_ifs="$IFS"
    IFS='|'
    for _rule in $NET_SELINUX_ALLOW; do
        [ -n "$_rule" ] || continue
        if magiskpolicy --live "$_rule" 2>/dev/null; then
            echo "selinux_allow: $_rule" >>"$NET_DHCP_LOG"
        fi
    done
    IFS="$_old_ifs"
    return 0
}

_net_service_state() {
    getprop "init.svc.$NET_SERVICE" 2>/dev/null
}

_net_wait_service() {
    _wanted="$1"
    _i=0
    while [ $_i -lt 10 ]; do
        [ "$(_net_service_state)" = "$_wanted" ] && return 0
        sleep 1
        _i=$((_i + 1))
    done
    return 1
}

_net_has_ipv4() {
    ip -4 addr show "$NET_IFACE" 2>/dev/null | $BB grep -q "inet "
}

# Resolve the default gateway.  Prefer the dhcp.<iface>.gateway property set by
# the ROM's dhcpcd hooks; some Android 6 builds never set it (the hooks fail or
# are disabled), so fall back to the interface address's .1 and then the ARP
# table.
_net_gateway() {
    _gw=$(getprop "dhcp.$NET_IFACE.gateway" 2>/dev/null)
    if [ -n "$_gw" ]; then
        echo "$_gw"
        return 0
    fi
    _addr=$(ip -4 addr show "$NET_IFACE" 2>/dev/null | \
        $BB sed -n 's/.*inet \([0-9.]*\)\/.*/\1/p' | $BB head -1)
    if [ -n "$_addr" ]; then
        echo "${_addr%.*}.1"
        return 0
    fi
    ip neigh 2>/dev/null | \
        $BB sed -n "s/^\([0-9.]*\) dev $NET_IFACE .*/\1/p" | $BB head -1
}

_net_dns1() {
    _dns=$(getprop "dhcp.$NET_IFACE.dns1" 2>/dev/null)
    if [ -n "$_dns" ]; then
        echo "$_dns"
    else
        _net_gateway
    fi
}

_net_install_routes() {
    [ "${NET_ANDROID_PROPS:-0}" = "1" ] || return 0
    GW=$(_net_gateway)
    if [ -n "$GW" ]; then
        ip route show 2>/dev/null | $BB grep -q "^default " || \
            ip route add default via "$GW" dev "$NET_IFACE" onlink 2>/dev/null
        if [ -z "$(getprop net.dns1)" ]; then
            DNS1=$(_net_dns1)
            [ -n "$DNS1" ] && setprop net.dns1 "$DNS1"
        fi
    fi
    DNS2=$(getprop "dhcp.$NET_IFACE.dns2" 2>/dev/null)
    [ -n "$DNS2" ] && setprop net.dns2 "$DNS2"
    return 0
}

_net_release_dhcp() {
    if [ "$NET_DHCP_KIND" = "udhcpc" ]; then
        if [ -n "$NET_DHCP_BUSYBOX" ]; then
            "$NET_DHCP_BUSYBOX" pkill -f "udhcpc -i $NET_IFACE" 2>/dev/null
        fi
        ip addr flush dev "$NET_IFACE" 2>/dev/null
        ip route del default dev "$NET_IFACE" 2>/dev/null
        return 0
    fi
    [ -n "$NET_DHCP_CMD" ] && "$NET_DHCP_CMD" -k "$NET_IFACE" 2>/dev/null
    return 0
}

_net_start_dhcp() {
    _net_release_dhcp
    if [ "$NET_DHCP_KIND" = "udhcpc" ]; then
        if [ -z "$NET_DHCP_BUSYBOX" ]; then
            echo "wifi: udhcpc requested but dhcp_busybox is empty" \
                >>"$NET_DHCP_LOG"
            return 1
        fi
        # Foreground, one-shot lease.  The init service may have left the
        # interface without an address; udhcpc writes it through its script.
        "$NET_DHCP_BUSYBOX" udhcpc -i "$NET_IFACE" \
            -s "$NATIVE_DIR/drivers/wifi/udhcpc.sh" \
            -f -q -n -t 5 -T 3 >>"$NET_DHCP_LOG" 2>&1
        return $?
    fi
    $BB setsid "$NET_DHCP_CMD" $NET_DHCP_FLAGS "$NET_IFACE" >>"$NET_DHCP_LOG" 2>&1 &
}

wifi_dhcp() {
    if _net_has_ipv4; then
        _net_install_routes
        return 0
    fi
    _net_start_dhcp
    _i=0
    while [ $_i -lt 10 ]; do
        _net_has_ipv4 && break
        sleep 1
        _i=$((_i + 1))
    done
    if ! _net_has_ipv4; then
        # The first client may have raced the association; retry once.
        _net_start_dhcp
        _i=0
        while [ $_i -lt 15 ]; do
            _net_has_ipv4 && break
            sleep 1
            _i=$((_i + 1))
        done
    fi
    _net_install_routes
}

WIFI_STATE_DIR="${KO_NATIVE_DIR:-/data/local/tmp/nativeko}"
WIFI_SDIO_SAVED="$WIFI_STATE_DIR/wifi_sdio_unbound"
WIFI_HOST_SAVED="$WIFI_STATE_DIR/wifi_host_unbound"

wifi_host_bind() {
    # Bind whenever the controller exists but is not currently driven, instead
    # of trusting a marker file: an unbind done outside this script must not
    # leave Wi-Fi unable to come back.
    [ -n "${NET_SDIO_HOST_DEVICE:-}" ] || return 0
    [ -e "/sys/bus/platform/devices/$NET_SDIO_HOST_DEVICE" ] || return 0
    _drv="/sys/bus/platform/drivers/${NET_SDIO_HOST_DRIVER:-sdhci}"
    [ -e "$_drv/$NET_SDIO_HOST_DEVICE" ] && return 0
    echo "$NET_SDIO_HOST_DEVICE" > "$_drv/bind" 2>/dev/null || return 0
    rm -f "$WIFI_HOST_SAVED"
    sleep 1
}

wifi_host_unbind() {
    [ -n "${NET_SDIO_HOST_DEVICE:-}" ] || return 0
    [ -e "/sys/bus/platform/devices/$NET_SDIO_HOST_DEVICE" ] || return 0
    # Never pull the controller out from under a still-loaded driver: the card
    # would vanish mid-operation and the module wedges (refcnt pinned at 1,
    # later loads read "Fail to read mp_regs").
    if [ -n "${NET_DRIVER_MODULE:-}" ] && [ -d "/sys/module/$NET_DRIVER_MODULE" ]; then
        echo "wifi_host_unbind: $NET_DRIVER_MODULE still loaded, host left bound" \
            >>"$NET_DHCP_LOG" 2>/dev/null
        return 0
    fi
    echo "$NET_SDIO_HOST_DEVICE" > \
        "/sys/bus/platform/drivers/${NET_SDIO_HOST_DRIVER:-sdhci}/unbind" 2>/dev/null || return 0
    echo "$NET_SDIO_HOST_DEVICE" > "$WIFI_HOST_SAVED"
}

wifi_load() {
    # Bring the SDIO host back first (if suspend unbound it), so the card is
    # detected before the driver module is inserted.
    wifi_host_bind
    # sunxi-wlan RF power: the NXP card is unpowered at boot; power it and
    # rescan the SDIO bus so the card exists before moal is inserted.
    if [ -n "${NET_WIFI_POWER_NODE:-}" ] && [ -e "$NET_WIFI_POWER_NODE" ]; then
        echo 1 > "$NET_WIFI_POWER_NODE" 2>/dev/null
        sleep 1
        if [ -n "${NET_WIFI_SCAN_NODE:-}" ]; then
            echo 1 > "$NET_WIFI_SCAN_NODE" 2>/dev/null
        fi
        sleep 2
    fi
    if [ -n "${NET_DRIVER_KO:-}" ] && [ ! -d "/sys/module/${NET_DRIVER_MODULE:-none}" ]; then
        # shellcheck disable=SC2086
        insmod "$NET_DRIVER_KO" $NET_DRIVER_ARGS
        # Firmware download + netdev registration takes a few seconds.
        _i=0
        while [ $_i -lt 10 ]; do
            [ -e "/sys/class/net/${NET_IFACE:-wlan0}" ] && break
            for _rn in ${NET_IFACE_RENAMES:-}; do
                [ -e "/sys/class/net/${_rn%%:*}" ] && break 2
            done
            sleep 1
            _i=$((_i + 1))
        done
    fi
    # NXP moal without mod_para support names STA mlan0 / P2P wfd0, but the
    # init supplicant service expects wlan0/p2p0. Rename before starting it.
    for _rn in ${NET_IFACE_RENAMES:-}; do
        _old="${_rn%%:*}"; _new="${_rn##*:}"
        if [ -e "/sys/class/net/$_old" ] && [ ! -e "/sys/class/net/$_new" ]; then
            ip link set "$_old" down 2>/dev/null
            ip link set "$_old" name "$_new" 2>/dev/null
        fi
    done
    # If unloading had to fall back to unbinding the SDIO functions,
    # rebind them now (if the module was not unloaded, this restores it).
    # Replay a function unbind left by a previous wifi_unload.  The glue driver
    # name is vendor specific (wlan_sdio here, bcmsdh_sdmmc on Broadcom), so try
    # every sdio driver directory instead of hardcoding one - the hardcoded name
    # only ever produced "No such file or directory" on this stack.  Binding an
    # already-bound device just fails harmlessly.
    if [ -f "$WIFI_SDIO_SAVED" ]; then
        for _drvpath in /sys/bus/sdio/drivers/*; do
            [ -e "$_drvpath/bind" ] || continue
            while read -r _dev; do
                [ -n "$_dev" ] || continue
                echo "$_dev" > "$_drvpath/bind" 2>/dev/null
            done < "$WIFI_SDIO_SAVED"
        done
        rm -f "$WIFI_SDIO_SAVED"
    fi
}

wifi_unload() {
    # bcmdhd's .suspend callback (via bcmsdh_sdmmc) re-arms the OOB IRQ wake
    # even after the interface is down, waking the system right after late
    # suspend. Unload it (or at least unbind the SDIO functions) so the PM
    # path cannot re-arm it; wifi_load restores it on resume.
    [ -n "${NET_DRIVER_MODULE:-}" ] || return 0

    # Drop the SDIO function glue first: it holds a reference to the driver
    # module, so rmmod cannot succeed while the card is still bound to it
    # (refcnt pinned at 1, rmmod answers "Try again").  The glue driver name is
    # vendor specific (wlan_sdio here, bcmsdh_sdmmc on Broadcom), so discover it
    # from each card's uevent instead of hardcoding one.
    if [ -d /sys/bus/sdio/devices ]; then
        : > "$WIFI_SDIO_SAVED"
        for d in /sys/bus/sdio/devices/*; do
            [ -e "$d" ] || continue
            drv=$(sed -n 's/^DRIVER=//p' "$d/uevent" 2>/dev/null)
            [ -n "$drv" ] || continue
            name="${d##*/}"
            echo "$name" >> "$WIFI_SDIO_SAVED"
            echo "$name" > "/sys/bus/sdio/drivers/$drv/unbind" 2>/dev/null
        done
        sleep 1
    fi

    # dhd_stop is asynchronous; wait for the module refcount to drop.    # Built-in bcmdhd has a /sys/module entry but no refcnt; skip the
    # pointless wait and rmmod in that case.
    if [ -e "/sys/module/$NET_DRIVER_MODULE/refcnt" ]; then
        i=0
        while [ $i -lt 6 ]; do
            [ -d "/sys/module/$NET_DRIVER_MODULE" ] || break
            ref=$(cat "/sys/module/$NET_DRIVER_MODULE/refcnt" 2>/dev/null)
            [ "$ref" = "0" ] && break
            sleep 1
            i=$((i+1))
        done
        if [ -d "/sys/module/$NET_DRIVER_MODULE" ]; then
            # The toolbox rmmod works; busybox rmmod silently fails on this ROM.
            /system/bin/rmmod "$NET_DRIVER_MODULE" 2>/dev/null || \
                rmmod "$NET_DRIVER_MODULE" 2>/dev/null
        fi
    fi

    # rmmod can still fail on some builds; unbind the SDIO glue as fallback
    # so its suspend callback cannot run.
    # Unbind the SDIO host controller as well: its own suspend callback
    # re-arms the card IRQ/GPIO wake even with no function driver attached.
    wifi_host_unbind

    # (Removed 2026-12-12: the old bcmsdh_sdmmc fallback below this point only
    # ever ran on a Broadcom stack, which this vendor kernel does not build.
    # The generic glue unbind + retry above covers the same ground here.)

    # 2026-12-12: one last chance to really unload.  The function-driver unbind
    # and the refcount wait can both lose a race with a slow dhd_stop, and a
    # module left loaded pins the host controller: wifi_host_unbind refuses to
    # pull it out (correctly - that wedges moal), so the session would end in
    # the half-configured state seen after a cold start (moal in, sdc1 unbound,
    # card powered).  Re-discover the glue driver and retry once.
    if [ -e "/sys/module/$NET_DRIVER_MODULE" ] && [ -d /sys/bus/sdio/devices ]; then
        for d in /sys/bus/sdio/devices/*; do
            [ -e "$d" ] || continue
            drv=$(sed -n 's/^DRIVER=//p' "$d/uevent" 2>/dev/null)
            [ -n "$drv" ] || continue
            echo "${d##*/}" > "/sys/bus/sdio/drivers/$drv/unbind" 2>/dev/null
        done
        sleep 1
        /system/bin/rmmod "$NET_DRIVER_MODULE" 2>/dev/null || \
            rmmod "$NET_DRIVER_MODULE" 2>/dev/null
        sleep 1
        if [ -e "/sys/module/$NET_DRIVER_MODULE" ]; then
            echo "wifi_unload: retry failed, $NET_DRIVER_MODULE still loaded" \
                >>"$NET_DHCP_LOG" 2>/dev/null
        fi
    fi

    # Nobody can use the card once the module is gone, and a powered-but-idle
    # SDIO card still draws current through every page-interval suspend.  Cut
    # its supply here so "Wi-Fi off" really means "unpowered"; wifi_load powers
    # it back on before the module is inserted again.
    #
    # Only ever cut power once the module is really gone: pulling the SDIO
    # supply from under a still-loaded moal wedges it (refcnt pinned at 1,
    # every later rmmod fails with "Try again" and the next load reads
    # "Fail to read mp_regs").  dhd_stop is asynchronous, so give the refcount
    # a second chance before deciding.
    if [ -e "/sys/module/$NET_DRIVER_MODULE" ]; then
        sleep 3
        /system/bin/rmmod "$NET_DRIVER_MODULE" 2>/dev/null || \
            rmmod "$NET_DRIVER_MODULE" 2>/dev/null
    fi
    if [ -n "${NET_WIFI_POWER_NODE:-}" ] && [ -e "$NET_WIFI_POWER_NODE" ]; then
        if [ -e "/sys/module/$NET_DRIVER_MODULE" ]; then
            echo "wifi_unload: $NET_DRIVER_MODULE still loaded, card left powered" \
                >>"$NET_DHCP_LOG"
        else
            echo 0 > "$NET_WIFI_POWER_NODE" 2>/dev/null
        fi
    fi

    # Last step, now that the driver is really gone: drop the idle SDIO host.
    # An unbound controller is out of the PM list, so page-interval suspends no
    # longer spend ~800 ms re-enumerating an unpowered card on every wake.
    wifi_host_unbind
}

wifi_suspend() {
    # Android's "turn Wi-Fi off while asleep" path: stop the supplicant and
    # bring the interface down.  Profiles with a fragile SDIO/bcmdhd stack
    # can additionally unbind the SDIO functions and host controller so the
    # driver is re-probed cleanly on resume instead of calling dhd_open on a
    # stale card state.
    wifi_down
    if [ "${NET_SUSPEND_UNLOAD:-0}" = "1" ]; then
        wifi_unload
    fi
    # Give the supplicant teardown and the IRQ free a moment to land.
    sleep 1
}

wifi_up() {
    _net_selinux_allow
    wifi_load

    if [ -e /dev/rfkill ]; then
        chown wifi:wifi /dev/rfkill 2>/dev/null
        chmod 660 /dev/rfkill 2>/dev/null
    fi

    ip link set "$NET_IFACE" up 2>/dev/null

    if [ -n "${NET_SERVICE:-}" ]; then
        # A resume/restore can race the startup wifi_up.  Restarting an
        # already running supplicant drops a just-established association;
        # only force a restart at session start (WIFI_FORCE_RESTART=1).
        svc_state=$(getprop "init.svc.$NET_SERVICE" 2>/dev/null)
        if [ "${WIFI_FORCE_RESTART:-0}" = "1" ] || [ "$svc_state" != "running" ]; then
            setprop ctl.stop "$NET_SERVICE" 2>/dev/null
            _net_wait_service stopped
            setprop ctl.start "$NET_SERVICE" 2>/dev/null
            _net_wait_service running
        fi
    fi

    _i=0
    while [ $_i -lt 10 ]; do
        [ -e "$NET_CTRL_SOCK" ] && break
        sleep 1
        _i=$((_i + 1))
    done

    _i=0
    while [ $_i -lt 15 ]; do
        [ "$(cat "/sys/class/net/$NET_IFACE/operstate" 2>/dev/null)" = "up" ] && break
        sleep 1
        _i=$((_i + 1))
    done

    wifi_dhcp
}

wifi_release() {
    _net_release_dhcp
    return 0
}

wifi_down() {
    _net_release_dhcp
    [ -n "${NET_SERVICE:-}" ] && setprop ctl.stop "$NET_SERVICE" 2>/dev/null
    [ -n "${NET_DHCP_SERVICE:-}" ] && setprop ctl.stop "$NET_DHCP_SERVICE" 2>/dev/null
    ip link set "$NET_IFACE" down 2>/dev/null
    return 0
}

#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Capture a read-only peripheral baseline from stock ZUI before installing
# Googlebook OS. It cannot be recreated once system/product/system_ext are gone.
#
# scripts/verify-12gb-peripherals.sh sources this file, so both scripts collect
# the same telemetry with the same parsers. Works with macOS bash 3.2.
#
# Device access is limited to `adb shell` reads: no root, remount, push,
# setprop, settings, input events, service control or reboot. Arbitrary sysfs
# and procfs nodes are listed but never read, because reading some touch and
# factory nodes starts a self-test. /sys/power/wakeup_count is skipped because
# reading it can block.

GBP_FORMAT=gb-peripheral-capture-v1
GBP_ADB=${ADB:-adb}
GBP_SERIAL=${ANDROID_SERIAL:-}
GBP_DIR=
GBP_TRANSPORT=
# Without these captures the peripheral checks have nothing to compare.
GBP_REQUIRED="props modules getevent dumpsys_input input_config bluetooth audio display typec drm"

gbp_die() { printf 'error: %s\n' "$*" >&2; exit 1; }
gbp_note() { printf '%s\n' "$*" >&2; }

# A tool that fails unexpectedly must not leave with status 2, which means
# "finished with gaps". gbp_finish marks the only valid non-error exits.
GBP_FINISHED=
gbp_guard() { trap 'rc=$?; [ "$rc" -eq 0 ] || [ -n "$GBP_FINISHED" ] || { [ "$rc" -eq 1 ] || echo "error: stopped unexpectedly (status $rc)" >&2; exit 1; }' EXIT; }
gbp_finish() { GBP_FINISHED=1; exit "$1"; }

# --- device selection -------------------------------------------------------

gbp_select_device() {
    command -v "$GBP_ADB" >/dev/null 2>&1 || gbp_die "adb not found; install platform-tools or set ADB=/path/to/adb"
    local listing online count
    listing=$("$GBP_ADB" devices </dev/null 2>/dev/null) || gbp_die "'adb devices' failed"
    online=$(printf '%s\n' "$listing" | tr -d '\r' | awk 'NR>1 && $2=="device" {print $1}')
    if [ -n "$GBP_SERIAL" ]; then
        printf '%s\n' "$online" | grep -Fxq -- "$GBP_SERIAL" ||
            gbp_die "the selected device is not online and authorized; check 'adb devices -l'"
    else
        count=$(printf '%s\n' "$online" | grep -c . || true)
        case "$count" in
            0) gbp_die "no online, authorized ADB device; accept the USB debugging prompt on the tablet" ;;
            1) GBP_SERIAL=$online ;;
            *) gbp_die "$count ADB devices are online; choose the tablet with -s SERIAL" ;;
        esac
    fi
    case "$GBP_SERIAL" in
        emulator-*) GBP_TRANSPORT=emulator ;;
        *:*|*._adb-tls-connect._tcp*) GBP_TRANSPORT=network ;;
        *) GBP_TRANSPORT=usb ;;
    esac
}

gbp_live_prop() {
    "$GBP_ADB" -s "$GBP_SERIAL" shell "getprop $1" </dev/null 2>/dev/null | tr -d '\r' | head -n 1
}

# The port keeps the tablet's vendor partition, so vendor identity is valid on
# both systems. The system fingerprint tells them apart.
gbp_identify() {
    GBP_SYSTEM_FP=$(gbp_live_prop ro.build.fingerprint) || true
    GBP_VENDOR_FP=$(gbp_live_prop ro.vendor.build.fingerprint) || true
    GBP_VENDOR_DEVICE=$(gbp_live_prop ro.product.vendor.device) || true
    [ -n "$GBP_SYSTEM_FP$GBP_VENDOR_FP$GBP_VENDOR_DEVICE" ] ||
        gbp_die "could not read build properties from the selected device"
    case "$GBP_VENDOR_FP|$GBP_VENDOR_DEVICE" in
        Lenovo/TB710FU/*|*'|TB710FU') ;;
        *) gbp_die "the selected device is not a TB710FU (vendor device '${GBP_VENDOR_DEVICE:-unknown}'); choose it with -s SERIAL" ;;
    esac
    case "$GBP_SYSTEM_FP" in
        Lenovo/TB710FU/*) GBP_SYSTEM=stock ;;
        Dell/mica/*) GBP_SYSTEM=googlebook ;;
        *) GBP_SYSTEM=unrecognized ;;
    esac
}

# --- capture ----------------------------------------------------------------

# Mask hardware addresses the way Android does (last two octets kept) and drop
# serial numbers and unique IDs before anything reaches the disk.
gbp_sanitize() {
    local mac='s/(^|[^0-9A-Fa-f])([0-9A-Fa-f]{2}:){4}([0-9A-Fa-f]{2}:[0-9A-Fa-f]{2})($|[^0-9A-Fa-f])/\1XX:XX:XX:XX:\3\4/g'
    tr -d '\r' | LC_ALL=C sed -E \
        -e "$mac" -e "$mac" \
        -e 's/([Ss]erial([Nn]o|[Nn]umber|_number|_no)?"?[]]?[ ]*[=:][ ]*)[^][,;})[:space:]]+/\1<redacted>/g' \
        -e 's/(Uniq=).+/\1<redacted>/' \
        -e 's/^( *UniqueId: ).+/\1<redacted>/'
}

# gbp_capture NAME SECONDS COMMAND
# Stores raw/NAME.txt, raw/NAME.err and one row in status.tsv:
#   ok       output, nothing refused
#   partial  output, but part of it was refused, failed or timed out
#   denied | absent | empty | timeout | error   nothing usable
gbp_capture() {
    local name=$1 seconds=$2 command=$3 rc=0 err status quote="'\\''" wrapped head size
    local out="$GBP_DIR/raw/$name.txt"
    wrapped="timeout $seconds sh -c '${command//\'/$quote}'"
    err=$( {
        "$GBP_ADB" -s "$GBP_SERIAL" shell "$wrapped" </dev/null | gbp_sanitize >"$out"
        exit "${PIPESTATUS[0]}"
    } 2>&1 ) || rc=$?
    [ -z "$err" ] || printf '%s\n' "$err" | gbp_sanitize >"$GBP_DIR/raw/$name.err"
    # Here-strings, not pipes: with pipefail an early grep -q match on long
    # output would look like a failure.
    if grep -Eq "^(adb|error): .*(not found|offline|no devices|closed|unauthorized)" <<<"$err"; then
        gbp_die "ADB connection lost while capturing '$name'; the capture in $GBP_DIR is incomplete"
    fi
    size=$(wc -c <"$out" | tr -d ' ')
    head=$(head -n 5 "$out")
    local denied='[Pp]ermission [Dd]en|Operation not permitted|SecurityException'
    local missing="No such file|[Cc]an't find service|not found|inaccessible"
    if grep -Eq "^(Permission Denial|[Cc]an't find service|.*SecurityException)" <<<"$head"; then
        # dumpsys reports refusals on stdout.
        if grep -Eq "$denied" <<<"$head"; then status=denied; else status=absent; fi
    elif [ "$size" -eq 0 ]; then
        if [ "$rc" -eq 124 ]; then status=timeout
        elif grep -Eq "$denied" <<<"$err"; then status=denied
        elif grep -Eq "$missing" <<<"$err"; then status=absent
        elif [ -n "$err" ]; then status=error
        else status=empty; fi
    elif [ "$rc" -eq 124 ] || grep -Eq 'DUMP TIMEOUT' "$out"; then status=partial
    elif grep -Eq "$denied" <<<"$err"; then status=partial
    elif [ "$rc" -ne 0 ] && ! grep -Eq "$missing" <<<"$err"; then status=partial
    else status=ok; fi
    printf '%s\t%s\t%s\t%s\n' "$name" "$status" "$rc" "$size" >>"$GBP_DIR/status.tsv"
    printf '  %-18s %s\n' "$name" "$status" >&2
}

# Device-side snippet: print NODE/ATTRIBUTE=VALUE for an attribute allowlist.
# $1 class directory, $2 extra globs, $3 attributes.
gbp_attributes() {
    printf '%s' "ls $1 >/dev/null && echo class=readable; for d in $1/* $2; do [ -e \"\$d\" ] || continue; echo \"node=\${d##*/}\"; for a in $3; do [ -f \"\$d/\$a\" ] || continue; v=\$(head -c 512 \"\$d/\$a\") && echo \"\${d##*/}/\$a=\$(echo \"\$v\" | tr \"\\n\" \",\" | sed \"s/,*\$//\")\"; done; done"
}

gbp_collect() {
    local usr='/product/usr /system_ext/usr /odm/usr /vendor/usr /apex/*/etc/usr /system/usr'
    local config="find -L $usr -type f \\( -name '*.idc' -o -name '*.kl' -o -name '*.kcm' \\)"
    local names="\\( -iname '*hall*' -o -iname '*pogo*' -o -iname '*stylus*' -o -iname '*_pen' -o -iname '*_pen[_0-9]*' -o -iname 'pen_*' -o -iname 'pen' -o -iname '*keyboard*' -o -iname '*kbd*' -o -iname '*touchpad*' -o -iname 'lid*' -o -iname '*_lid*' \\)"
    : >"$GBP_DIR/status.tsv"

    # Identity and platform
    gbp_capture props 20 "getprop | grep -E '^\\[(ro\\.(build|vendor|product|system|system_ext|odm|soc|board|hardware)\\.|ro\\.boot\\.(slot_suffix|verifiedbootstate|vbmeta\\.device_state|flash\\.locked|hypervisor)|ro\\.bluetooth|ro\\.audio|ro\\.debuggable|bluetooth\\.|persist\\.bluetooth\\.|persist\\.vendor\\.(bluetooth|audio|usb|display)|input_device\\.|init\\.svc\\.|sys\\.boot_completed|sys\\.usb\\.|[^]]*(zui|lgsi))' | grep -viE '^\\[[^]]*(serial|imei|meid|macaddr|bdaddr|btmac|wifimac)'"
    gbp_capture kernel 10 'uname -a; cat /proc/version; getenforce; id'
    # Only known tokens leave the device; the full line carries the serial number.
    gbp_capture cmdline 10 'c=$(cat /proc/cmdline) && { echo readable=1; set -f; for t in $c; do case "$t" in gb_vm_pool_mib|gb_vm_pool_mib=*) echo "$t";; esac; done; }'
    gbp_capture pool_log 10 "dmesg | grep -F 'gb-ram-pool-v1:'"
    gbp_capture gunyah 10 'ls -ldZ /dev/gunyah; ls -ldZ /dev/gunyah_share; ls -ldZ /dev/kvm'
    gbp_capture meminfo 10 'cat /proc/meminfo'

    # Kernel modules
    gbp_capture modules 15 'lsmod'
    gbp_capture sys_module 15 'ls /sys/module'
    gbp_capture module_files 30 "find /vendor/lib/modules/ /vendor_dlkm/lib/modules/ /odm/lib/modules/ /odm_dlkm/lib/modules/ /system_dlkm/lib/modules/ -type f -name '*.ko'"

    # Input: pogo keyboard, touchpad, pen and lid switch
    gbp_capture getevent 20 'getevent -pl'
    gbp_capture proc_input 10 'cat /proc/bus/input/devices'
    gbp_capture dumpsys_input 40 'dumpsys -t 30 input'
    gbp_capture input_config 60 "$config -exec sha256sum {} +"
    gbp_capture input_config_text 90 "$config | while read -r f; do echo \"==== \$f\"; cat \"\$f\"; done"
    gbp_capture peripheral_nodes 40 "find /sys/class /sys/bus /sys/devices/platform /sys/devices/virtual -maxdepth 5 $names"
    gbp_capture devicetree_nodes 40 "find /sys/firmware/devicetree/base/ -maxdepth 7 -type d $names"
    gbp_capture bus_devices 15 'for b in hid i2c spi usb serial serio; do ls /sys/bus/$b/devices | sed "s#^#$b/device/#"; ls /sys/bus/$b/drivers | sed "s#^#$b/driver/#"; done'
    gbp_capture power_supply 15 "$(gbp_attributes /sys/class/power_supply '' 'type scope present online status capacity')"

    # Bluetooth and audio
    gbp_capture bluetooth 40 'dumpsys -t 30 bluetooth_manager'
    gbp_capture audio 40 'dumpsys -t 30 audio'
    gbp_capture audio_policy 40 'dumpsys -t 30 media.audio_policy'
    gbp_capture asound 10 'cat /proc/asound/cards /proc/asound/pcm'

    # Display and USB-C
    gbp_capture display 40 'dumpsys -t 30 display'
    gbp_capture drm 15 "$(gbp_attributes /sys/class/drm '' 'status enabled dpms modes')"
    gbp_capture typec 15 "$(gbp_attributes /sys/class/typec '/sys/bus/typec/devices/*' 'data_role power_role port_type power_operation_mode orientation accessory_mode supports_usb_power_delivery usb_power_delivery_revision svid mode active vdo description')"
    gbp_capture usb_role 10 "$(gbp_attributes /sys/class/usb_role '' 'role')"
    gbp_capture usb 40 'dumpsys -t 30 usb'

    # Suspend and resume
    gbp_capture suspend 15 'for f in /sys/power/state /sys/power/mem_sleep /sys/power/suspend_stats/success /sys/power/suspend_stats/fail /sys/power/suspend_stats/failed_freeze /sys/power/suspend_stats/failed_prepare /sys/power/suspend_stats/failed_suspend /sys/power/suspend_stats/failed_suspend_noirq /sys/power/suspend_stats/failed_resume /sys/power/suspend_stats/last_failed_dev /sys/power/suspend_stats/last_failed_errno /sys/power/suspend_stats/last_failed_step; do v=$(cat $f) && echo "${f#/sys/power/}=$(echo "$v" | tr "\n" "," | sed "s/,*$//")"; done'
    gbp_capture suspend_control 40 'dumpsys -t 30 suspend_control_internal'

    # Services, packages and policy denials
    gbp_capture features 20 'pm list features'
    gbp_capture services 20 'service list'
    gbp_capture lshal 40 'lshal'
    gbp_capture oem_packages 20 "pm list packages -s -f | grep -iE 'lenovo|zui|stylus|keyboard|touchpad|pencil'"
    gbp_capture avc 30 "logcat -b all -d -e 'avc: +denied' | tail -n 400"
}

# gbp_run KIND LABEL OUT: create OUT, record identity, collect, mark complete.
gbp_run() {
    umask 077
    GBP_DIR=$3
    mkdir -p "$(dirname "$GBP_DIR")"
    mkdir "$GBP_DIR" 2>/dev/null || gbp_die "cannot create $GBP_DIR (it must not already exist)"
    GBP_DIR=$(cd "$GBP_DIR" && pwd)
    mkdir "$GBP_DIR/raw"
    {
        printf 'format\t%s\nkind\t%s\n' "$GBP_FORMAT" "$1"
        printf 'captured_utc\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'label\t%s\ntransport\t%s\n' "${2:-none}" "$GBP_TRANSPORT"
        printf 'system_fingerprint\t%s\nvendor_fingerprint\t%s\n' "$GBP_SYSTEM_FP" "$GBP_VENDOR_FP"
    } >"$GBP_DIR/meta.tsv"
    gbp_note "Capturing into $GBP_DIR"
    gbp_collect
    printf 'complete\t1\n' >>"$GBP_DIR/meta.tsv"
}

# --- readers: every function takes a capture directory ------------------------

gbp_meta() { awk -F '\t' -v k="$2" '$1==k {print $2; exit}' "$1/meta.tsv" 2>/dev/null; }
gbp_state() {
    local s
    s=$(awk -F '\t' -v k="$2" '$1==k {print $2; exit}' "$1/status.tsv" 2>/dev/null) || true
    printf '%s\n' "${s:-missing}"
}
gbp_usable() { case "$(gbp_state "$1" "$2")" in ok|partial) return 0 ;; *) return 1 ;; esac; }
gbp_raw() { cat "$1/raw/$2.txt" 2>/dev/null || true; }
gbp_prop() { gbp_raw "$1" props | awk -v k="[$2]: [" 'index($0,k)==1 {v=substr($0,length(k)+1); sub(/\]$/,"",v); if (!n++) print v}'; }

gbp_modules() { gbp_raw "$1" modules | awk 'NR>1 || $1!="Module" {if ($1!="") {gsub(/-/,"_",$1); print $1}}' | sort -u; }

# name TAB comma-separated roles, one row per evdev node. getevent prints
# BTN_TOOL_PEN as BTN_DIGI and BTN_LEFT as BTN_MOUSE (same codes), so accept both.
gbp_input_roles() {
    gbp_raw "$1" getevent | awk '
        function has(k) { return (k in seen) }
        function flush(   r) {
            if (name != "") {
                if (has("KEY_Q") && has("KEY_A") && has("KEY_Z") && has("KEY_SPACE") && has("KEY_ENTER")) r=r ",keyboard"
                if (has("ABS_MT_POSITION_X") && has("INPUT_PROP_DIRECT")) r=r ",touchscreen"
                if ((has("INPUT_PROP_POINTER") || has("INPUT_PROP_BUTTONPAD")) && (has("ABS_MT_POSITION_X") || has("ABS_X"))) r=r ",touchpad"
                if (has("REL_X") && has("REL_Y") && (has("BTN_MOUSE") || has("BTN_LEFT"))) r=r ",mouse"
                if (has("BTN_DIGI") || has("BTN_TOOL_PEN") || has("BTN_STYLUS")) r=r ",pen"
                if (has("ABS_MT_TOOL_TYPE") && has("INPUT_PROP_DIRECT")) r=r ",tooltype"
                if (has("SW_LID")) r=r ",lid"
                sub(/^,/,"",r); print name "\t" (r=="" ? "other" : r)
            }
            split("",seen); name=""
        }
        /^add device/ { flush(); next }
        /^  name:/ { name=$0; sub(/^  name: *"/,"",name); sub(/"$/,"",name); next }
        { for (i=1;i<=NF;i++) seen[$i]=1 }
        END { flush() }'
}

# name TAB bus TAB vendor:product TAB key layout TAB idc, from EventHub's dump.
gbp_input_bindings() {
    gbp_raw "$1" dumpsys_input | awk '
        function flush() { if (name!="") print name "\t" bus "\t" id "\t" kl "\t" idc; name="" }
        /^Event Hub State/ { on=1; next }
        /^[^ ]/ { if (on) flush(); on=0 }
        !on { next }
        /^    -?[0-9]+: / { flush(); name=$0; sub(/^    -?[0-9]+: /,"",name); bus=id=kl=idc="-"; next }
        /^      Identifier: / {
            if (match($0,/bus=0x[0-9a-f]+/)) bus=substr($0,RSTART+4,RLENGTH-4)
            v=p="?"
            if (match($0,/vendor=0x[0-9a-f]+/)) v=substr($0,RSTART+9,RLENGTH-9)
            if (match($0,/product=0x[0-9a-f]+/)) p=substr($0,RSTART+10,RLENGTH-10)
            id=v ":" p
        }
        /^      KeyLayoutFile: ./ { kl=$2 }
        /^      ConfigurationFile: ./ { idc=$2 }
        END { flush() }'
}

# Devices with a role. Keyboards and touchpads on Bluetooth (0x0005) or virtual
# (0x0006) buses are left out: neither can be the pogo accessory.
gbp_role() {
    awk -F '\t' -v role="$2" '
        src==1 { bus[$1]=$2; id[$1]=$3; next }
        ("," $2 ",") ~ ("," role ",") {
            b=($1 in bus) ? bus[$1] : "unknown"
            if ((role=="keyboard" || role=="touchpad") && (b=="0x0005" || b=="0x0006")) next
            print $1 " [bus " b (($1 in id) ? ", id " id[$1] : "") "]"
        }' src=1 <(gbp_input_bindings "$1") src=2 <(gbp_input_roles "$1") | sort -u
}

# kind/file TAB sha256 TAB path of the copy Android picks. InputDevice.cpp
# searches product, system_ext, odm, vendor, the configured APEX, then system.
gbp_input_config() {
    gbp_raw "$1" input_config | awk '
        { hash=$1; path=$0; sub(/^[^ ]+ +\*?/,"",path); rel=path
          if (!sub(/^.*\/usr\//,"",rel)) next
          rank = path ~ /^\/product\// ? 1 : path ~ /^\/system_ext\// ? 2 : path ~ /^\/odm\// ? 3 : path ~ /^\/vendor\// ? 4 : path ~ /^\/apex\// ? 5 : 6
          if (!(rel in best) || rank < best[rel]) { best[rel]=rank; line[rel]=rel "\t" hash "\t" path } }
        END { for (rel in line) print line[rel] }' | sort -u
}

gbp_nodes() { gbp_raw "$1" peripheral_nodes | sed -E 's/(event|input)[0-9]+/\1N/g' | sort -u; }
gbp_hal_services() { gbp_raw "$1" services | sed -nE 's/^[0-9]+[[:space:]]+([^:]+):.*/\1/p' | grep -E '^vendor\.lenovo\.|bluetooth|audio|usb|composer|stylus|keyboard|touch' | sort -u; }
gbp_bt_state() { gbp_raw "$1" bluetooth | awk '$1=="state:" && !n++ {print $2}'; }
gbp_bt_profiles() { gbp_raw "$1" bluetooth | sed -nE 's/^ *Profile: *([A-Za-z0-9_]+).*/\1/p' | sort -u; }

# Connected or active output devices only. Per-device volume indexes name
# bt_a2dp even when nothing is connected, so they are not evidence.
gbp_audio_outputs() {
    gbp_raw "$1" audio | awk -v want="$2" '
        /DeviceInfo: type:0x/ || /^ *Devices: / { if ($0 ~ want) { found=1 } }
        END { exit !found }'
}
gbp_bt_audio() { gbp_audio_outputs "$1" 'bt_a2dp|ble_headset|ble_speaker'; }
gbp_dp_audio() { gbp_audio_outputs "$1" 'hdmi|aux_digital'; }

gbp_dp_connectors() { gbp_raw "$1" drm | sed -nE 's/^node=card[0-9]+-((DP|HDMI-A)-[0-9]+)$/\1/p' | sort -u; }
gbp_dp_connected() { gbp_raw "$1" drm | sed -nE 's/^card[0-9]+-((DP|HDMI-A)-[0-9]+)\/status=connected$/\1/p' | sort -u; }
gbp_external_display() { grep -Eq 'DisplayDeviceInfo\{.*type EXTERNAL' "$1/raw/display.txt" 2>/dev/null; }
gbp_typec_ports() { gbp_raw "$1" typec | sed -nE 's/^node=(port[0-9]+)$/\1/p' | sort -u; }
gbp_dp_altmode() { grep -Eiq '/svid=(0x)?ff01$' "$1/raw/typec.txt" 2>/dev/null; }

gbp_join() { awk 'NR>1 {printf "; "} {printf "%s",$0} END {if (NR) print ""}'; }

# --- baseline command ---------------------------------------------------------

gbp_baseline_usage() {
    cat <<'EOF'
Usage: scripts/capture-stock-baseline.sh [-s SERIAL] [--label TEXT] [--out DIR]

Capture peripheral telemetry from stock ZUI on a TB710FU, before flashing.
Reads only. The default output is artifacts/stock-baseline/<UTC timestamp>/.

  -s, --serial SERIAL  ADB device (default: ANDROID_SERIAL, or the only device)
  --label TEXT         note what is attached, e.g. keyboard+pen+bt+dp
  --out DIR            write to a new directory instead
  -h, --help           show this help

Attach the keyboard, pair and hover the pen, connect Bluetooth audio and the
USB-C display first; hardware that is not present cannot be compared later.
A USB-C display occupies the tablet's only port, so use wireless debugging.

Exit status: 0 captured with every peripheral seen, 1 error, 2 captured with
gaps listed in the summary. Captures stay private: do not publish them.
EOF
}

gbp_seen() {
    # LABEL CAPTURE VALUE
    if [ -n "$3" ]; then printf '  seen      %-22s %s\n' "$1" "$3"
    elif [ "$(gbp_state "$GBP_DIR" "$2")" = ok ]; then
        printf '  NOT SEEN  %-22s attach or connect it, then capture again\n' "$1"
    else
        printf '  UNKNOWN   %-22s %s capture is %s\n' "$1" "$2" "$(gbp_state "$GBP_DIR" "$2")"
    fi
}

gbp_baseline_summary() {
    local d=$GBP_DIR name state value pen
    printf '\nStock baseline: %s\n' "$d"
    printf '  build     %s\n  android   %s   slot %s   bootloader %s\n' \
        "$(gbp_prop "$d" ro.build.version.incremental)" "$(gbp_prop "$d" ro.build.version.release)" \
        "$(gbp_prop "$d" ro.boot.slot_suffix)" "$(gbp_prop "$d" ro.boot.vbmeta.device_state)"
    printf '  memory    %s\n' "$(gbp_raw "$d" meminfo | awk '/^MemTotal:/ {printf "%.1f GiB usable",$2/1048576}')"
    case "$GBP_VENDOR_FP" in
        */ZUI_17.5.04.059_260327_ROW:*) printf '  base      matches the stock base Alpha 1 requires\n' ;;
        *) printf '  base      DIFFERS from ZUI_17.5.04.059_260327_ROW, which Alpha 1 requires\n' ;;
    esac
    [ "$(gbp_prop "$d" ro.boot.slot_suffix)" = _a ] ||
        printf '  slot      slot A is not confirmed active; the installer refuses slot B\n'

    printf '\nPeripherals in this capture:\n'
    gbp_seen 'pogo keyboard' getevent "$(gbp_role "$d" keyboard | gbp_join)"
    gbp_seen 'touchpad' getevent "$(gbp_role "$d" touchpad | gbp_join)"
    pen=$(gbp_role "$d" pen | gbp_join)
    if [ -z "$pen" ] && [ -n "$(gbp_role "$d" tooltype)" ]; then
        printf '  UNKNOWN   %-22s no pen node; the touchscreen may report the pen itself\n' 'pen digitizer'
    else gbp_seen 'pen digitizer' getevent "$pen"; fi
    gbp_seen 'lid (Hall) switch' getevent "$(gbp_role "$d" lid | gbp_join)"
    value=; if gbp_bt_audio "$d"; then value='connected output'; fi
    gbp_seen 'Bluetooth audio' audio "$value"
    gbp_seen 'USB-C display (DRM)' drm "$(gbp_dp_connected "$d" | gbp_join)"

    printf '\nCaptures that are not complete:\n'
    value=$(awk -F '\t' '$2!="ok" {printf "  %-9s %s\n",$2,$1}' "$d/status.tsv")
    printf '%s\n' "${value:-  none}"
    for name in $GBP_REQUIRED; do
        state=$(gbp_state "$d" "$name")
        [ "$state" = ok ] || printf '  required capture %s is %s; related comparisons will be UNKNOWN\n' "$name" "$state"
    done
    printf '\nAfter installing Googlebook OS:\n  scripts/verify-12gb-peripherals.sh --diff %s\n' "$d"
    printf 'Keep this directory private and back it up off this computer.\n'
}

gbp_baseline_main() {
    set -euo pipefail
    gbp_guard
    local label='' out='' root
    root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
    while [ $# -gt 0 ]; do
        case "$1" in
            -s|--serial|--label|--out)
                [ $# -ge 2 ] && [ -n "$2" ] || gbp_die "$1 needs a value"
                case "$1" in --label) label=$(printf '%s' "$2" | tr '\t\n' '  ') ;; --out) out=$2 ;; *) GBP_SERIAL=$2 ;; esac
                shift 2 ;;
            -h|--help) gbp_baseline_usage; exit 0 ;;
            *) gbp_baseline_usage >&2; gbp_die "unknown argument: $1" ;;
        esac
    done
    gbp_select_device
    gbp_identify
    case "$GBP_SYSTEM" in
        stock) ;;
        googlebook) gbp_die "this tablet already runs Googlebook OS; a stock baseline is no longer possible. Use verify-12gb-peripherals.sh" ;;
        *) gbp_die "the system fingerprint is not Lenovo's TB710FU build; refusing to label this capture as stock" ;;
    esac
    gbp_run stock-baseline "$label" "${out:-$root/artifacts/stock-baseline/$(date -u +%Y%m%dT%H%M%SZ)}"
    gbp_baseline_summary | tee "$GBP_DIR/summary.txt"
    if grep -Eq '^  (NOT SEEN|UNKNOWN|base      DIFFERS|slot  |required capture)' "$GBP_DIR/summary.txt"; then gbp_finish 2; fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then gbp_baseline_main "$@"; fi

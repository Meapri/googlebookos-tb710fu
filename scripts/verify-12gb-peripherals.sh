#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Check Googlebook OS peripheral telemetry on the 12 GB TB710FU and compare it
# with the stock ZUI baseline. Reads only; collection and parsing come from
# capture-stock-baseline.sh so both captures are directly comparable.
#
# PASS means the telemetry shows it. It does not mean the feature works: typing,
# pressure, sound, picture and wake-up still need the manual checks in
# docs/bringup-peripherals-plan.md.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/capture-stock-baseline.sh
. "$script_dir/capture-stock-baseline.sh"
gbp_guard

BASE=
PASS=0 WARN=0 UNKNOWN=0

usage() {
    cat <<'EOF'
Usage: scripts/verify-12gb-peripherals.sh [-s SERIAL] [--diff BASELINE_DIR]
                                          [--label TEXT] [--out DIR]

Capture peripheral telemetry from Googlebook OS on a TB710FU and summarize it.
Reads only. The default output is artifacts/device-checks/<UTC timestamp>/.

  -s, --serial SERIAL  ADB device (default: ANDROID_SERIAL, or the only device)
  --diff BASELINE_DIR  compare with a capture-stock-baseline.sh directory
  --label TEXT         note what is attached, e.g. keyboard+pen+bt+dp
  --out DIR            write to a new directory instead
  -h, --help           show this help

  PASS     the telemetry shows it (not proof that the feature works)
  WARN     missing, disconnected or different from stock
  UNKNOWN  refused, incomplete or not present in the capture; no conclusion

Attach the same peripherals as in the baseline before comparing.
Exit status: 0 all PASS, 1 error, 2 finished with WARN or UNKNOWN results.
EOF
}

# --- reporting ----------------------------------------------------------------

say() { printf '%s\n' "$*"; printf '%s\n' "$*" >>"$GBP_DIR/summary.txt"; }
row() {
    case "$1" in PASS) PASS=$((PASS + 1)) ;; WARN) WARN=$((WARN + 1)) ;; UNKNOWN) UNKNOWN=$((UNKNOWN + 1)) ;; esac
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >>"$GBP_DIR/results.tsv"
    say "$(printf '  %-8s %-24s %s' "$1" "$2" "$3")"
}
# indent FILE MAX
indent() {
    [ "$2" -gt 0 ] || return 0
    local total
    total=$(grep -c . "$1" || true)
    while IFS= read -r line; do say "             - $line"; done < <(awk -v m="$2" 'NR<=m' "$1")
    [ "$total" -le "$2" ] || say "             ... $((total - $2)) more in ${1#"$GBP_DIR"/}"
}

# --- current-state checks -------------------------------------------------------

check_platform() {
    local d=$GBP_DIR value incomplete=
    say ''; say 'Platform'
    for name in $GBP_REQUIRED; do
        value=$(gbp_state "$d" "$name")
        [ "$value" = ok ] || incomplete="$incomplete $name=$value"
    done
    if [ -z "$incomplete" ]; then row PASS 'required captures' 'all complete'
    else row UNKNOWN 'required captures' "incomplete:$incomplete"; fi

    case "$GBP_SYSTEM" in
        googlebook) row PASS 'system identity' "$GBP_SYSTEM_FP" ;;
        stock) row WARN 'system identity' 'this is stock ZUI, not Googlebook OS' ;;
        *) row WARN 'system identity' "unrecognized system fingerprint: ${GBP_SYSTEM_FP:-empty}" ;;
    esac
    case "$(gbp_prop "$d" sys.boot_completed)" in
        1) row PASS 'boot completed' 'sys.boot_completed=1' ;;
        *) row WARN 'boot completed' 'sys.boot_completed is not 1; rerun after boot finishes' ;;
    esac
    case "$(gbp_prop "$d" ro.boot.slot_suffix)" in
        _a) row PASS 'active slot' '_a' ;;
        '') row UNKNOWN 'active slot' 'property not reported' ;;
        *) row WARN 'active slot' "$(gbp_prop "$d" ro.boot.slot_suffix); the port is installed to slot A" ;;
    esac

    value=$(gbp_raw "$d" meminfo | awk '/^MemTotal:/ {print int($2/1024)}')
    if [ -z "$value" ]; then row UNKNOWN 'memory' 'MemTotal not readable'
    elif [ "$value" -ge 9728 ] && [ "$value" -le 12288 ]; then row PASS 'memory' "MemTotal $value MiB, consistent with 12 GB"
    else row WARN 'memory' "MemTotal $value MiB is not consistent with a 12 GB unit"; fi

    value=$(gbp_modules "$d" | grep -c . || true)
    if gbp_usable "$d" modules && [ "$value" -gt 0 ]; then row PASS 'kernel modules' "$value loaded (use --diff to find missing ones)"
    else row UNKNOWN 'kernel modules' "lsmod capture is $(gbp_state "$d" modules)"; fi
}

check_gunyah() {
    local d=$GBP_DIR line value
    say ''; say 'Virtualization (Terminal VM)'
    line=$(gbp_raw "$d" gunyah | awk '$NF=="/dev/gunyah"')
    if [ -n "$line" ]; then
        case "$line" in c*) row PASS '/dev/gunyah' "$line" ;; *) row WARN '/dev/gunyah' "not a character device: $line" ;; esac
    elif grep -Eq '/dev/gunyah: .*No such file' "$d/raw/gunyah.err" 2>/dev/null; then
        row WARN '/dev/gunyah' 'node does not exist; the Terminal VM cannot start'
    else row UNKNOWN '/dev/gunyah' 'node could not be inspected (permission or capture failure)'; fi

    # The R2 kernel accepts an even size up to 2048 MiB and disables the pool for
    # anything else (gb-ram-pool.c). 4096 is valid only with the draft 4 GiB
    # kernel, so the kernel's own message decides that case. The last option wins.
    value=$(gbp_raw "$d" cmdline | awk '/^gb_vm_pool_mib/ {v=$0} END {print v}')
    line=$(gbp_raw "$d" pool_log | awk '/gb-ram-pool-v1:/ {sub(/^.*gb-ram-pool-v1: */,""); v=$0} END {print v}')
    if ! grep -q '^readable=1' "$d/raw/cmdline.txt" 2>/dev/null; then
        row UNKNOWN 'gb_vm_pool_mib' "/proc/cmdline is $(gbp_state "$d" cmdline); normal for an unrooted shell"
    elif [ -z "$value" ]; then row WARN 'gb_vm_pool_mib' 'not on the kernel command line; the VM memory pool is disabled'
    else
        case "$value|$line" in
            'gb_vm_pool_mib=2048|'*) row PASS 'gb_vm_pool_mib' '2048 on the kernel command line' ;;
            'gb_vm_pool_mib=4096|ready target=2048 '*) row PASS 'gb_vm_pool_mib' '4096, accepted by this kernel' ;;
            'gb_vm_pool_mib=4096|') row UNKNOWN 'gb_vm_pool_mib' '4096 needs the draft 4 GiB kernel; the R2 kernel disables the pool, and no kernel message is readable' ;;
            'gb_vm_pool_mib=4096|'*) row WARN 'gb_vm_pool_mib' '4096 was not accepted by this kernel; see the kernel log below' ;;
            'gb_vm_pool_mib=0|'*) row WARN 'gb_vm_pool_mib' '0 disables the VM memory pool' ;;
            *) row WARN 'gb_vm_pool_mib' "'$value' is not the expected 2048; odd or oversized values disable the pool" ;;
        esac
    fi
    # Up to 3 of the target 2 MiB pages may be missing: the largest VM window is
    # 6 MiB smaller than the pool.
    case "$line" in
        '') row UNKNOWN 'VM pool kernel log' "no pool message available (dmesg capture is $(gbp_state "$d" pool_log))" ;;
        ready*)
            if awk '{t=a=-1; for (i=1;i<=NF;i++) {if ($i ~ /^target=/) t=substr($i,8)+0; if ($i ~ /^avail=/) a=substr($i,7)+0} exit !(t>0 && a>=t-3)}' <<<"$line"
            then row PASS 'VM pool kernel log' "$line"
            else row WARN 'VM pool kernel log' "pool did not fill at boot: $line"; fi ;;
        *) row WARN 'VM pool kernel log' "$line" ;;
    esac
}

# input_row TITLE ROLE HINT
input_row() {
    local found
    found=$(gbp_role "$GBP_DIR" "$2" | gbp_join)
    if [ -n "$found" ]; then row PASS "$1" "enumerated: $found"
    elif [ "$(gbp_state "$GBP_DIR" getevent)" != ok ]; then row UNKNOWN "$1" "getevent capture is $(gbp_state "$GBP_DIR" getevent)"
    else row WARN "$1" "not enumerated; $3"; fi
}

check_peripherals() {
    local d=$GBP_DIR value
    say ''; say 'Input'
    input_row 'touchscreen' touchscreen 'the touch driver or its firmware may not have loaded'
    input_row 'pogo keyboard' keyboard 'attach the keyboard and rerun before suspecting the driver'
    input_row 'touchpad' touchpad 'attach the keyboard and rerun; it may also report as a mouse'
    if [ -z "$(gbp_role "$d" pen)" ] && [ -n "$(gbp_role "$d" tooltype)" ]; then
        row UNKNOWN 'pen digitizer' 'no pen node; the touchscreen may report the pen itself, so test hover'
    else input_row 'pen digitizer' pen 'charge and pair the pen, then rerun'; fi
    input_row 'lid (Hall) switch' lid 'no SW_LID source; closing the cover may not suspend the tablet'

    say ''; say 'Bluetooth and audio'
    value=$(gbp_bt_state "$d")
    case "$value" in
        ON) row PASS 'Bluetooth adapter' 'state ON' ;;
        '') row UNKNOWN 'Bluetooth adapter' "state not found (dumpsys capture is $(gbp_state "$d" bluetooth))" ;;
        *) row WARN 'Bluetooth adapter' "state $value" ;;
    esac
    if gbp_bt_audio "$d"; then row PASS 'Bluetooth audio route' 'a Bluetooth output is connected'
    elif [ "$(gbp_state "$d" audio)" = ok ]; then row UNKNOWN 'Bluetooth audio route' 'no connected output seen; connect a headset, play audio and rerun'
    else row UNKNOWN 'Bluetooth audio route' "audio capture is $(gbp_state "$d" audio)"; fi

    say ''; say 'USB-C and external display'
    value=$(gbp_typec_ports "$d" | gbp_join)
    if [ -n "$value" ]; then row PASS 'Type-C port' "$value"
    elif [ "$(gbp_state "$d" typec)" = absent ]; then row WARN 'Type-C port' '/sys/class/typec does not exist'
    else row UNKNOWN 'Type-C port' "typec capture is $(gbp_state "$d" typec)"; fi
    value=$(gbp_dp_connected "$d" | gbp_join)
    if [ -n "$value" ]; then row PASS 'DP connector' "connected: $value"
    elif [ -n "$(gbp_dp_connectors "$d")" ]; then row UNKNOWN 'DP connector' 'present, nothing connected; attach a display and rerun'
    elif [ "$(gbp_state "$d" drm)" = ok ]; then row WARN 'DP connector' 'no external DRM connector is registered'
    else row UNKNOWN 'DP connector' "drm capture is $(gbp_state "$d" drm)"; fi
    if gbp_external_display "$d"; then row PASS 'Android display' 'DisplayManager lists an external display'
    elif [ -n "$value" ]; then row WARN 'Android display' 'DRM is connected but DisplayManager has no external display'
    elif [ "$(gbp_state "$d" display)" = ok ]; then row UNKNOWN 'Android display' 'no external display attached in this capture'
    else row UNKNOWN 'Android display' "display capture is $(gbp_state "$d" display)"; fi

    say ''; say 'Suspend'
    local ok fail
    ok=$(gbp_raw "$d" suspend | sed -nE 's#^suspend_stats/success=([0-9]+)$#\1#p')
    fail=$(gbp_raw "$d" suspend | sed -nE 's#^suspend_stats/fail=([0-9]+)$#\1#p')
    if [ -z "$ok" ]; then row UNKNOWN 'kernel suspend' "suspend_stats/success not readable (suspend capture is $(gbp_state "$d" suspend))"
    elif [ "${fail:-0}" -gt 0 ]; then row WARN 'kernel suspend' "$ok succeeded, $fail failed since boot; see raw/suspend.txt"
    elif [ "$ok" -gt 0 ]; then row PASS 'kernel suspend' "$ok suspends since boot, none failed"
    else row UNKNOWN 'kernel suspend' 'no suspend since boot; leave the tablet asleep unplugged and rerun'; fi
}

# --- comparison with stock --------------------------------------------------------

# diff_set TITLE CAPTURE READER FILE MAX [HINT]
# Items present on stock but absent now. A refused or partial current capture
# never becomes a regression, and never becomes a PASS.
diff_set() {
    local title=$1 capture=$2 reader=$3 file="$GBP_DIR/diff/$4" max=$5 hint=${6:-} before after count
    before=$(gbp_state "$BASE" "$capture"); after=$(gbp_state "$GBP_DIR" "$capture")
    if ! gbp_usable "$BASE" "$capture" || ! gbp_usable "$GBP_DIR" "$capture"; then
        row UNKNOWN "$title" "cannot compare: stock capture is $before, current capture is $after"; return
    fi
    if [ -z "$("$reader" "$BASE")" ]; then row UNKNOWN "$title" 'the stock baseline lists none'; return; fi
    LC_ALL=C comm -23 <("$reader" "$BASE" | LC_ALL=C sort -u) <("$reader" "$GBP_DIR" | LC_ALL=C sort -u) >"$file"
    count=$(grep -c . "$file" || true)
    if [ "$count" -eq 0 ]; then
        if [ "$before" = ok ] && [ "$after" = ok ]; then row PASS "$title" 'nothing missing compared with stock'
        else row UNKNOWN "$title" "nothing missing in the readable part (stock $before, current $after)"; fi
    elif [ "$after" = ok ]; then row WARN "$title" "$count missing compared with stock${hint:+; $hint}"; indent "$file" "$max"
    else row UNKNOWN "$title" "$count not seen, but the current capture is $after"; indent "$file" "$max"; fi
}

# Loaded modules, peripheral drivers first. A module that is gone from lsmod but
# still in /sys/module was built into the port's kernel, so it is not missing.
missing_modules_reader() {
    if [ "$1" = "$GBP_DIR" ]; then
        { gbp_modules "$1"; gbp_raw "$1" sys_module | tr '-' '_'; } | sort -u
    else gbp_modules "$1"; fi
}
module_priority='hid|input|touch|goodix|nvt|novatek|himax|synaptics|focal|ilitek|fts|pen|stylus|kbd|keyb|pogo|hall|typec|ucsi|altmode|pmic_glink|dp_|_dp|drm|bt|bluetooth|slim|snd|audio|swr|wcd|usb|dwc'

input_names() { gbp_input_roles "$1" | cut -f 1; }
config_names() { gbp_input_config "$1" | cut -f 1; }
module_files() { gbp_raw "$1" module_files | sed -E 's#^.*/##; s#\.ko$##' | tr '-' '_'; }

# diff_role TITLE ROLE
diff_role() {
    local before after
    before=$(gbp_role "$BASE" "$2" | gbp_join); after=$(gbp_role "$GBP_DIR" "$2" | gbp_join)
    if [ -z "$before" ]; then row UNKNOWN "$1" "not in the stock baseline (its getevent capture is $(gbp_state "$BASE" getevent)), nothing to compare"
    elif [ -n "$after" ]; then row PASS "$1" "present on both: $after"
    elif [ "$(gbp_state "$GBP_DIR" getevent)" = ok ]; then row WARN "$1" "missing; stock had $before"
    else row UNKNOWN "$1" "stock had $before; current getevent capture is $(gbp_state "$GBP_DIR" getevent)"; fi
}

# diff_flag TITLE CAPTURE BEFORE AFTER WHAT  (BEFORE/AFTER are yes or no)
diff_flag() {
    if [ "$3" = no ]; then row UNKNOWN "$1" "$5 not observed on stock (capture is $(gbp_state "$BASE" "$2"))"
    elif [ "$4" = yes ]; then row PASS "$1" "$5 observed on both"
    elif [ "$(gbp_state "$GBP_DIR" "$2")" = ok ]; then row WARN "$1" "$5 observed on stock but not now; check the connection and rerun"
    else row UNKNOWN "$1" "$5 observed on stock; current capture is $(gbp_state "$GBP_DIR" "$2")"; fi
}
yes_if() { if "$@"; then echo yes; else echo no; fi; }
has_connected_dp() { [ -n "$(gbp_dp_connected "$1")" ]; }

compare() {
    local file count before after
    mkdir "$GBP_DIR/diff"
    say ''; say "Compared with stock baseline $BASE"
    say "  stock build $(gbp_prop "$BASE" ro.build.version.incremental), captured $(gbp_meta "$BASE" captured_utc)"
    before=$(gbp_meta "$BASE" label); after=$(gbp_meta "$GBP_DIR" label)
    [ "$before" = "$after" ] || say "  note: labels differ (stock '$before', now '$after'); different attachments look like regressions"
    before=$(gbp_meta "$BASE" vendor_fingerprint)
    if [ "$before" = "$GBP_VENDOR_FP" ]; then row PASS 'vendor build' 'same vendor fingerprint as the baseline'
    else row WARN 'vendor build' "differs from the baseline ($before); vendor files may differ too"; fi

    say ''; say 'Kernel modules'
    diff_set 'loaded modules' modules missing_modules_reader missing-modules.txt 0 'peripheral drivers are listed first below'
    file="$GBP_DIR/diff/missing-modules.txt"
    if [ -s "$file" ]; then
        { grep -E "$module_priority" "$file" || true; grep -Ev "$module_priority" "$file" || true; } >"$file.sorted"
        mv "$file.sorted" "$file"
        indent "$file" 25
    fi
    diff_set 'module files' module_files module_files missing-module-files.txt 15

    say ''; say 'Input devices'
    diff_role 'pogo keyboard' keyboard
    diff_role 'touchpad' touchpad
    diff_role 'pen digitizer' pen
    diff_role 'touchscreen' touchscreen
    diff_role 'lid (Hall) switch' lid
    diff_set 'all input devices' getevent input_names missing-input-devices.txt 30 'accessories that are not attached also appear here'

    say ''; say 'Input configuration (IDC, KL, KCM)'
    diff_set 'config files' input_config config_names missing-input-config.txt 30 'copy sources are in the baseline raw/input_config_text.txt'
    file="$GBP_DIR/diff/changed-input-config.txt"
    awk -F '\t' 'src==1 {h[$1]=$2; p[$1]=$3; next} ($1 in h) && h[$1]!=$2 {print $1 ": " p[$1] " -> " $3}' \
        src=1 <(gbp_input_config "$BASE") src=2 <(gbp_input_config "$GBP_DIR") >"$file"
    count=$(grep -c . "$file" || true)
    [ "$count" -eq 0 ] || say "  INFO     config content            $count files differ in content; see diff/changed-input-config.txt"
    if [ -n "$(gbp_input_bindings "$BASE")" ] && [ -n "$(gbp_input_bindings "$GBP_DIR")" ]; then
        file="$GBP_DIR/diff/changed-bindings.txt"
        awk -F '\t' 'function base(p) {sub(/^.*\//,"",p); return p}
            src==1 {kl[$1]=base($4); idc[$1]=base($5); next}
            ($1 in kl) && (kl[$1]!=base($4) || idc[$1]!=base($5)) {
                print $1 ": key layout " kl[$1] " -> " base($4) ", idc " idc[$1] " -> " base($5)}' \
            src=1 <(gbp_input_bindings "$BASE") src=2 <(gbp_input_bindings "$GBP_DIR") >"$file"
        count=$(grep -c . "$file" || true)
        if [ "$count" -eq 0 ]; then row PASS 'files in use' 'devices on both systems use the same KL and IDC names'
        else row WARN 'files in use' "$count devices use a different KL or IDC file"; indent "$file" 20; fi
    else row UNKNOWN 'files in use' 'dumpsys input has no EventHub device list on one side'; fi
    diff_set 'Hall/pogo/pen nodes' peripheral_nodes gbp_nodes missing-peripheral-nodes.txt 20

    say ''; say 'Bluetooth, audio and services'
    diff_flag 'Bluetooth adapter' bluetooth "$(yes_if [ "$(gbp_bt_state "$BASE")" = ON ])" "$(yes_if [ "$(gbp_bt_state "$GBP_DIR")" = ON ])" 'adapter ON'
    diff_set 'Bluetooth profiles' bluetooth gbp_bt_profiles missing-bt-profiles.txt 20
    diff_flag 'Bluetooth audio' audio "$(yes_if gbp_bt_audio "$BASE")" "$(yes_if gbp_bt_audio "$GBP_DIR")" 'Bluetooth output'
    diff_set 'HAL services' services gbp_hal_services missing-hal-services.txt 20

    say ''; say 'USB-C and external display'
    diff_set 'Type-C ports' typec gbp_typec_ports missing-typec-ports.txt 8
    diff_flag 'DP alternate mode' typec "$(yes_if gbp_dp_altmode "$BASE")" "$(yes_if gbp_dp_altmode "$GBP_DIR")" 'SVID ff01'
    diff_set 'DP connectors' drm gbp_dp_connectors missing-dp-connectors.txt 8
    diff_flag 'DP link' drm "$(yes_if has_connected_dp "$BASE")" "$(yes_if has_connected_dp "$GBP_DIR")" 'connected display'
    diff_flag 'Android display' display "$(yes_if gbp_external_display "$BASE")" "$(yes_if gbp_external_display "$GBP_DIR")" 'external display'
    diff_flag 'DP audio' audio "$(yes_if gbp_dp_audio "$BASE")" "$(yes_if gbp_dp_audio "$GBP_DIR")" 'display audio output'
}

# --- main -------------------------------------------------------------------------

label='' out=''
root=$(cd -- "$script_dir/.." && pwd)
while [ $# -gt 0 ]; do
    case "$1" in
        -s|--serial|--diff|--label|--out)
            [ $# -ge 2 ] && [ -n "$2" ] || gbp_die "$1 needs a value"
            case "$1" in
                --diff) BASE=$2 ;;
                --label) label=$(printf '%s' "$2" | tr '\t\n' '  ') ;;
                --out) out=$2 ;;
                *) GBP_SERIAL=$2 ;;
            esac
            shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; gbp_die "unknown argument: $1" ;;
    esac
done
if [ -n "$BASE" ]; then
    [ -d "$BASE" ] || gbp_die "baseline directory not found: $BASE"
    BASE=$(cd "$BASE" && pwd)
    [ "$(gbp_meta "$BASE" format)" = "$GBP_FORMAT" ] || gbp_die "$BASE is not a $GBP_FORMAT capture"
    [ "$(gbp_meta "$BASE" kind)" = stock-baseline ] || gbp_die "$BASE is not a stock baseline"
    [ "$(gbp_meta "$BASE" complete)" = 1 ] || gbp_die "$BASE is an interrupted capture; use a complete one"
fi

gbp_select_device
gbp_identify
gbp_run device-check "$label" "${out:-$root/artifacts/device-checks/$(date -u +%Y%m%dT%H%M%SZ)}"
say ''
say "Googlebook OS peripheral check: $GBP_DIR"
check_platform
check_gunyah
check_peripherals
[ -z "$BASE" ] || compare
say ''
say "Result: $PASS PASS, $WARN WARN, $UNKNOWN UNKNOWN"
say 'PASS means the telemetry shows it, not that the feature works. Confirm by hand'
say 'with docs/bringup-peripherals-plan.md. Keep captures private.'
[ $((WARN + UNKNOWN)) -eq 0 ] || gbp_finish 2

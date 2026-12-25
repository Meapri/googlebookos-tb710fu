#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Native macOS Bash 3.2 + Python 3 stdlib. fd 3 preserves the operator's
# terminal for suspend mode. Never put adb or a timer in the sleep interval.
set -euo pipefail
umask 077
root=$(cd "$(dirname "$0")/.." && pwd)
exec python3 - "$root" "$@" 3<&0 <<'PY'
import argparse
from collections import Counter, defaultdict
import csv
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

ROOT = Path(sys.argv.pop(1))
NA = "NA"
EVENTS = ("lmkd_kill", "anr", "tombstone", "fatal", "avc_denied")
parser = argparse.ArgumentParser(prog="stability-soak-suite.sh",
    description="Read-only TB710FU sampling. No root, injected input, log clearing or device writes.")
parser.add_argument("--mode", choices=("quick", "suspend", "soak"), default="quick",
                    help="quick = 120 seconds, suspend = one manual cycle, soak = 4 hours")
parser.add_argument("-s", "--serial", default=os.getenv("ANDROID_SERIAL"))
parser.add_argument("--duration", type=int, help="soak duration in seconds (1..86400)")
parser.add_argument("--interval", type=int, help="sampling seconds (quick 30, soak 60)")
parser.add_argument("--out", type=Path, default=ROOT / "artifacts/stability-soak",
                    help="parent of a new UTC timestamp directory")
args = parser.parse_args()
if args.duration is not None and args.mode != "soak":
    parser.error("--duration applies to soak only")
if args.interval is not None and args.mode == "suspend":
    parser.error("no polling between the two suspend snapshots")
duration = args.duration if args.duration is not None else (120 if args.mode == "quick" else 14400)
interval = args.interval if args.interval is not None else (30 if args.mode == "quick" else 60)
if not 1 <= interval <= 86400 or not 1 <= duration <= 86400 or duration > 10000 * interval:
    parser.error("use 1..86400 seconds, with at most 10000 sampling intervals")

# One bounded shell per snapshot. Filter private names, addresses, identifiers
# and log messages on Android. Only the ephemeral boot token reaches host RAM.
PROBE = r"""
exec 2>/dev/null
[ "$(getprop ro.product.vendor.device)" = TB710FU ] || { echo WRONG_DEVICE; exit 3; }
kv() { printf 'S\t%s\t%s\n' "$1" "$2"; }
load_node() {
    # Some sysfs attributes omit the final newline. Never read arbitrary
    # factory/debug nodes, wls_tx/cmd, or the blocking /sys/power/wakeup_count.
    val=
    if [ -r "$1" ]; then IFS= read -r val < "$1" || :; fi
    val=${val:-NA}
}
read_node() { load_node "$1"; printf '%s' "$val"; }
kv boot "$(read_node /proc/sys/kernel/random/boot_id)"
awk '{print "S\tuptime_s\t" $1}' /proc/uptime
awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/ {sub(/:$/, "", $1); print "S\t" $1 "_KiB\t" $2}' /proc/meminfo
awk '/^(oom_kill|pswpin|pswpout) / {print "S\t" $1 "\t" $2}' /proc/vmstat
awk '/^(some|full) / {for(i=2;i<=NF;i++) {split($i,a,"=")
    if(a[1]=="avg10" || a[1]=="total") print "S\tpsi_" $1 "_" a[1] "\t" a[2]}}' /proc/pressure/memory
awk '/\/zram0[[:space:]]/ {print "S\tzram_swap_KiB\t" $3 "\nS\tzram_used_KiB\t" $4}' /proc/swaps
awk 'NF>=3 {print "S\tzram_orig_B\t" $1 "\nS\tzram_compr_B\t" $2 "\nS\tzram_mem_B\t" $3}' /sys/block/zram0/mm_stat
kv zram_disk_B "$(read_node /sys/block/zram0/disksize)"
kv zram_comp "$(read_node /sys/block/zram0/comp_algorithm)"
kv zram_backing "$(read_node /sys/block/zram0/backing_dev)"
kv swappiness "$(read_node /proc/sys/vm/swappiness)"
kv min_free_KiB "$(read_node /proc/sys/vm/min_free_kbytes)"
awk '{for(i=1;i<=NF;i++) if ($i~/^gb_vm_pool_mib=[0-9]+$/) {
    split($i,a,"="); print "S\tpool_cmdline_MiB\t" a[2]}}' /proc/cmdline
ps -A -o NAME | awk '$1~/^(.*\/)?crosvm$/ {n++} END {if (NR>1) print "S\tcrosvm_seen\t" n+0}'
getprop | awk -F'\\]: \\[' '{
    sub(/^\[/,"",$1); sub(/\]$/,"",$2)
    if ($1~/^(ro\.lmk\.|persist\.device_config\.lmkd_native\.|dalvik\.vm\.heap|mmd\.zram\.|mmd\.status\.)/ ||
        $1~/^(sys\.boot_completed|ro\.system\.build\.id|ro\.vendor\.build\.version\.incremental|ro\.config\.low_ram|ro\.config\.ram_based_swap|persist\.sys\.zram_enabled|mmd\.enabled_aconfig|mmd\.setup_complete|vendor\.display\.lcd_density)$/ ||
        $1~/^init\.svc\.(lmkd|mmd|mmd_setup|thermal-engine|vendor\.thermal-hal|vendor\.power|vendor\.health-default|battery_aidl_service|system_suspend)$/)
        print "P\t" $1 "\t" $2
}'
for zone in /sys/class/thermal/thermal_zone* /sys/class/thermal/cooling_device*; do
    [ -d "$zone" ] || continue
    # Several hundred nodes on some boards. Avoid a fork per sysfs read.
    case "$zone" in
        */thermal_zone*) item=temp; limit=NA ;;
        *) item=cur_state; load_node "$zone/max_state"; limit=$val ;;
    esac
    load_node "$zone/type"; kind=$val
    load_node "$zone/$item"
    printf 'T\t%s\t%s\t%s\t%s\n' "${zone##*/}" "$kind" "$val" "$limit"
done
for cpu in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$cpu" ] || continue
    printf 'T\t%s\tcpu_kHz\t%s\t%s\n' "${cpu##*/}" "$(read_node "$cpu/scaling_cur_freq")" "$(read_node "$cpu/scaling_max_freq")"
done
dumpsys -t 3 thermalservice | awk '/^[[:space:]]*Thermal Status: [0-9]+/{print "S\tthermal_status\t" $3;exit}'
for supply in battery usb wls_tx wls_tx_bot; do
    path=/sys/class/power_supply/$supply
    if [ -d "$path" ]; then
        kv "$supply.visible" 1
        for key in present online status current_now voltage_now temp capacity health; do
            load_node "$path/$key"
            kv "$supply.$key" "$val"
        done
    fi
done
dumpsys -t 3 battery | awk '/^[[:space:]]*(level|voltage|temperature|status|health): -?[0-9]+/ {
    sub(/:$/, "", $1); print "S\tbattery_api." $1 "\t" $2}
    /^(  )?(AC|USB|Wireless) powered: (true|false)/ {print "S\tbattery_api." $1 "\t" $3}'
if [ -d /sys/module/cps_wls_charger ]; then kv cps_module 1; fi
pen=/sys/devices/platform/soc/9c0000.qcom,qupv3_i2c_geni_se/98c000.i2c/i2c-2/2-0041
for key in pen_batt_level pen_power_status; do kv "$key" "$(read_node "$pen/$key")"; done
for dir in tombstones anr; do
    # Count visible files, not crashes. A .pb sidecar is not another tombstone.
    { ls -1 "/data/$dir" || echo __UNAVAILABLE__; } | awk -v dir="$dir" '
        /^__UNAVAILABLE__$/ {bad=1}
        /^tombstone_[0-9]+$/ && dir=="tombstones" {n++}
        /^(anr_|traces\.txt)/ && dir=="anr" {n++}
        END {if (!bad) print "S\t" dir "_files\t" n+0}'
done
# Timestamp + class only. Cumulative logcat tails overlap from sample to
# sample. The host accounts for equal-timestamp records and window gaps.
{ timeout 6 logcat -d -b main -b system -b events -b crash -v threadtime -v epoch -v usec -t 5000 '*:V' || echo __UNAVAILABLE__; } |
awk '/^__UNAVAILABLE__$/ {bad=1}
    $1~/^[0-9]+\.[0-9]+$/ && $4~/^[VDIWEFA]$/ {
        if (!n || $1 < first) first=$1
        if (!n || $1 > last) last=$1
        n++
        if ($5~/^(lowmemorykiller|lmkd):?$/ && /: (Kill |Killed |lmkd watchdog killed process )/) print "E\t" $1 "\tlmkd_kill"
        if ($5~/^am_anr:?$/) print "E\t" $1 "\tanr"
        if ($5~/^tombstoned:?$/ && /Tombstone written to/) print "E\t" $1 "\ttombstone"
        if ($4=="F" || /FATAL EXCEPTION:|Fatal signal [0-9]+/) print "E\t" $1 "\tfatal"
        if (/avc:[[:space:]]+denied/) print "E\t" $1 "\tavc_denied"
    }
    END {if (!bad && n) print "L\t" first "\t" last "\t" n}'
"""

SUSPEND = r"""
for key in mem_sleep state autosleep pm_async; do kv "$key" "$(read_node "/sys/power/$key")"; done
for key in success fail failed_freeze failed_prepare failed_suspend failed_suspend_late \
           failed_suspend_noirq failed_resume failed_resume_early failed_resume_noirq \
           last_failed_dev last_failed_errno last_failed_step; do
    kv "$key" "$(read_node "/sys/power/suspend_stats/$key")"
done
kv last_suspend_time "$(read_node /sys/kernel/wakeup_reasons/last_suspend_time)"
dumpsys -t 4 suspend_control_internal --kernel_suspends | awk '{
    gsub(/[^a-zA-Z_0-9]+/," ")
    for(i=1;i<NF;i++) if(tolower($i)~/^(success|fail)$/ && $(i+1)~/^[0-9]+$/)
        print "S\thal_" tolower($i) "\t" $(i+1)
}'
# Use the documented class ABI if debugfs isn't available to adb shell.
if ! awk 'NR>1 && $2~/^[0-9]+$/ && NF>=10 {
    printf "W\tdebugfs\t%s\t%s\t%s\t%s\t%s\n",$1,$2,$3,$4,$7; n++}
    END {exit !n}' /sys/kernel/debug/wakeup_sources; then
    awk 'function node(p, value) { if ((getline value < p)<=0) value="NA"; close(p); return value }
        BEGIN {for(i=1;i<ARGC;i++) {
            d=ARGV[i] "/"; n=node(d "name")
            if (n!="NA") printf "W\tsysfs\t%s\t%s\t%s\t%s\t%s\n",n,node(d "active_count"),node(d "event_count"),node(d "wakeup_count"),node(d "total_time_ms")
        } exit}' /sys/class/wakeup/wakeup*
fi
timeout 4 cmd wifi status | awk '
    /^(Wifi|Wi-Fi) is enabled/ {print "S\twifi\ton"}
    /^(Wifi|Wi-Fi) is disabled/ {print "S\twifi\toff"}
    /^(Wifi|Wi-Fi) is connected/ {print "S\twifi_link\tconnected"}
    /^(Wifi|Wi-Fi) is not connected/ {print "S\twifi_link\tdisconnected"}'
dumpsys -t 4 bluetooth_manager | awk '
    $1=="state:" && $2~/^(ON|OFF|BLE_ON|TURNING_ON|TURNING_OFF)$/ {print "S\tbt\t" tolower($2); exit}
    $1=="enabled:" && $2~/^(true|false)$/ && !seen++ {print "S\tbt\t" ($2=="true"?"on":"off")}'
# Ignore event numbers (they change on reconnect). Count roles separately
# because the Lenovo keyboard and touchpad have the same VID/PID.
input_seen=0
for event in /sys/class/input/event*; do
    d=$event/device
    [ -d "$d" ] || continue
    case "$(read_node "$d/name")" in
        *[Tt]ouchpad*|*Trackpad*) role=touchpad ;;
        *[Kk]eyboard*) role=keyboard ;;
        *[Pp]en*|*[Ss]tylus*) role=pen ;;
        *[Tt]ouch*|*NVT*) role="touch" ;;
        NA) continue ;;
        *) role=other ;;
    esac
    input_seen=1
    printf 'I\t%s\t%s\t%s\t%s\n' "$(read_node "$d/id/bustype")" "$(read_node "$d/id/vendor")" "$(read_node "$d/id/product")" "$role"
done
if [ "$input_seen" = 1 ]; then
    kv input_source sysfs
else
    # Retail policy may hide input sysfs from shell. Never send device names
    # or raw dumpsys input (which can contain the user's typing) to the host.
    dumpsys -t 4 input | awk '
        /^Event Hub State/ {hub=1; next}
        /^[^ ]/ {hub=0}
        hub && /^    [0-9]+: / {
            name=tolower($0); role="other"
            if (name~/touchpad|trackpad/) role="touchpad"
            else if (name~/keyboard/) role="keyboard"
            else if (name~/pen|stylus/) role="pen"
            else if (name~/touch|nvt/) role="touch"
        }
        hub && role && /^      Identifier: / {
            if (!match($0,/bus=0x[0-9a-fA-F]+/)) next
            bus=substr($0,RSTART+6,RLENGTH-6)
            if (!match($0,/vendor=0x[0-9a-fA-F]+/)) next
            vid=substr($0,RSTART+9,RLENGTH-9)
            if (!match($0,/product=0x[0-9a-fA-F]+/)) next
            pid=substr($0,RSTART+10,RLENGTH-10)
            print "I\t" bus "\t" vid "\t" pid "\t" role
            print "S\tinput_source\tEventHub"; role=""
        }'
fi
# A successful transition alone also counts s2idle. Look for an entry AND
# exit newer than the baseline in the SAME clock domain. No dmesg -c.
pm_trace() {
    awk -v src="$1" '
        src=="dmesg" && match($0,/\[[ ]*[0-9]+\.[0-9]+\]/) {
            t=substr($0,RSTART+1,RLENGTH-2); sub(/^ +/,"",t)
        }
        src=="kernel" && $1~/^[0-9]+\.[0-9]+$/ {t=$1}
        t && /PM: suspend entry \(deep\)/ {print "D\t" src "\t" t "\tdeep"}
        t && /PM: suspend entry \(/ && !/\(deep\)/ {print "D\t" src "\t" t "\tother"}
        t && /PM: suspend exit/ {print "D\t" src "\t" t "\texit"}
        END {if(t) print "D\t" src "\t" t "\tend"}'
}
timeout 4 dmesg | pm_trace dmesg
timeout 4 logcat -b kernel -d -v threadtime -v epoch -v usec -t 4096 '*:V' | pm_trace kernel
"""

COMMON = ("uptime_s MemTotal_KiB MemAvailable_KiB SwapTotal_KiB SwapFree_KiB "
          "zram_disk_B zram_swap_KiB zram_used_KiB zram_orig_B zram_compr_B zram_mem_B "
          "zram_comp zram_backing swappiness min_free_KiB pool_cmdline_MiB crosvm_seen "
          "psi_some_avg10 psi_full_avg10 psi_some_total psi_full_total pswpin pswpout oom_kill "
          "thermal_status zones_read tombstones_files anr_files log_window").split()
POWER = (["cps_module", "pen_batt_level", "pen_power_status"] +
         ["battery_api." + k for k in "level status health temperature voltage AC USB Wireless".split()] +
         [s + "." + k for s in ("battery", "usb", "wls_tx", "wls_tx_bot")
          for k in "visible present online status current_now voltage_now temp capacity health".split()])
SLEEP = ("mem_sleep state autosleep pm_async success fail hal_success hal_fail failed_freeze "
         "failed_prepare failed_suspend failed_suspend_late failed_suspend_noirq failed_resume "
         "failed_resume_early failed_resume_noirq last_failed_dev last_failed_errno last_failed_step "
         "last_suspend_time wifi wifi_link bt input_source").split()
HEADERS = {
    "samples": ["utc", "elapsed_s"] + COMMON + list(EVENTS),
    "power": POWER,
    "thermal": ["node", "type", "temp_raw_or_state_or_kHz", "max_state_or_kHz"],
    "properties": ["key", "value"],
}
if args.mode == "suspend":
    HEADERS.update(suspend_stats=SLEEP,
                   wakeup_sources=["source", "name", "active_count", "event_count", "wakeup_count", "total_time_ms"],
                   inputs=["bus", "vendor", "product", "role", "count"],
                   pm_trace=["source", "time_s", "event"])

def adb(*command, timeout=10, script=None):
    try:
        p = subprocess.run([os.environ.get("ADB", "adb"), *command], input=script,
                           stdin=subprocess.DEVNULL if script is None else None,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=timeout,
                           text=True, errors="replace")
    except subprocess.TimeoutExpired:
        raise RuntimeError("ADB timeout") from None
    except OSError:
        raise RuntimeError("Cannot execute adb. Check PATH or ADB.") from None
    if p.stdout.strip() == "WRONG_DEVICE":
        raise RuntimeError("Expected ro.product.vendor.device=TB710FU")
    if p.returncode:
        raise RuntimeError("ADB failed. Check authorization and the selected transport.")
    return p.stdout

def select_device():
    online = [line.split()[0] for line in adb("devices").splitlines()
              if len(line.split()) >= 2 and line.split()[1] == "device"]
    if args.serial:
        if args.serial not in online:
            raise RuntimeError("Selected device is not online and authorized")
        return args.serial
    if len(online) != 1:
        raise RuntimeError("Need exactly one online ADB device, or use -s SERIAL")
    return online[0]

def utc():
    return datetime.now(timezone.utc)

def scalar(x):
    # Make every row one physical TSV line. Never export address-shaped labels.
    s = re.sub(r'[\x00-\x1f\x7f]', ' ', str(x)).strip()[:160]
    if re.search(r'(?:[0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}', s):
        return "redacted"
    return s or NA

def number(x):
    return int(x) if str(x).isdecimal() else None

def delta(start, end):
    a, b = number(start), number(end)
    return b-a if a is not None and b is not None and b >= a else None

def get_num(metrics, name):
    return number(metrics.get(name))

def stamp_us(stamp):
    sec, frac = stamp.split(".")
    return int(sec) * 1000000 + int((frac + "000000")[:6])

def log_interval(window, events, previous):
    """Return new lines only, never count pre-test crashes as soak events."""
    unknown = dict.fromkeys(EVENTS, NA)
    if not window:
        return "unavailable", unknown, None
    first, last, _ = window
    edge = Counter(kind for t, kind in events if t == last)
    cursor = last, edge
    if previous is None:
        return "baseline", unknown, cursor
    before, old_edge = previous
    if last < before:
        return "clock_reset", unknown, cursor
    new = Counter(kind for t, kind in events if t > before)
    new += Counter(kind for t, kind in events if t == before) - old_edge
    return ("gap" if first > before else "overlap"), {k: new[k] for k in EVENTS}, cursor

def parse(output):
    records = defaultdict(list)
    for line in output.splitlines():
        tag, *values = line.split("\t")
        if tag in ("S", "P", "T", "E", "L", "W", "I", "D"):
            records[tag].append(tuple(map(scalar, values)))
    m = dict(records["S"])
    if not output.rstrip().endswith("\nEND") or not get_num(m, "MemTotal_KiB") or get_num(m, "MemAvailable_KiB") is None:
        raise RuntimeError("Incomplete sample or /proc/meminfo unavailable")
    m["zones_read"] = sum(1 for n, _, v, _ in records["T"]
                          if n.startswith("thermal_zone") and re.fullmatch(r"-?[0-9]+", v))
    m["inputs"] = Counter(records["I"])
    m["trace"] = [(src, stamp_us(t), ev) for src, t, ev in records["D"]]
    return records, m

def counter_delta(a, b, key):
    for source in (key, "hal_" + key):
        if get_num(a, source) is not None and get_num(b, source) is not None:
            return delta(a[source], b[source])
    return None

def trace_evidence(before, after):
    # Require a new, complete kernel pair, not an old ring-buffer entry.
    for src in ("dmesg", "kernel"):
        start = [t for s, t, event in before if s == src and event == "end"]
        if not start:
            continue
        entered = False
        for s, t, event in after:
            if s != src or t <= start[-1]:
                continue
            if event == "exit" and entered:
                return src
            entered = event == "deep"
    return None

def manual_cycle():
    print("\nUnplug USB. Turn the screen off manually. Wait, wake and unlock the tablet.")
    print("Test (1) touch/keys/pen (2) BT audio or HID (3) web access over Wi-Fi.")
    print("Reconnect the same ADB device when ready. No polling during sleep.", flush=True)
    with os.fdopen(3, "r") as terminal:
        while True:
            print("Input / BT / Wi-Fi [y=yes n=no ?=untested, e.g. y y y, Enter=???] ", end="", flush=True)
            line = terminal.readline()
            if not line:
                raise RuntimeError("No manual resume confirmation on stdin")
            checks = "".join(line.lower().split()) or "???"
            if re.fullmatch("[yn?]{3}", checks):
                return checks

def suspend_result(a, b, checks, summary):
    success, fail = (counter_delta(a, b, k) for k in ("success", "fail"))
    same = a.get("boot", NA) != NA and a.get("boot") == b.get("boot")
    trace = trace_evidence(a["trace"], b["trace"]) if same else None
    selected = all("[deep]" in x.get("mem_sleep", "") for x in (a, b))
    comparable = bool(a["inputs"] and b["inputs"] and a.get("input_source") == b.get("input_source"))
    missing = a["inputs"] - b["inputs"] if comparable else Counter()
    wireless = ("wifi", "wifi_link", "bt")
    wanted = ("on", "connected", "on")
    lost = [key for key, val in zip(wireless, wanted)
            if a.get(key) == val and b.get(key, NA) not in (val, NA)]
    if success == 0:
        deep = "NO_SUCCESS"
    elif same and trace and success and fail == 0:
        deep = "OBSERVED"
    elif selected and success:
        deep = "DEEP_SELECTED_ONLY"
    else:
        deep = "UNKNOWN"
    if fail or missing or lost or "n" in checks:
        wake = "FAIL"
    elif (same and success and fail == 0 and comparable and checks == "yyy" and
          all(x.get(k) == v for x in (a, b) for k, v in zip(wireless, wanted))):
        wake = "PASS"
    else:
        wake = "UNKNOWN"
    summary.update(suspend_success_delta=success, suspend_fail_delta=fail,
                   deep_sleep=deep, new_kernel_deep_pair=trace, clean_wake=wake,
                   lost_input_count=sum(missing.values()) if comparable else NA,
                   radio_regressions=",".join(lost) or "none_observed",
                   manual_input_bt_wifi=checks)
    if wake == "FAIL" or success == 0:
        return "REVIEW"
    return "COMPLETE" if wake == "PASS" and deep == "OBSERVED" else "INCONCLUSIVE"

def run():
    serial = select_device()
    out = args.out / utc().strftime("%Y%m%dT%H%M%S.%fZ")
    out.mkdir(parents=True, exist_ok=False)
    print("Results:", out, flush=True)
    files = {name: (out / (name + ".tsv")).open("x", encoding="utf-8", newline="")
             for name in HEADERS}
    writers = {name: csv.writer(f, delimiter="\t", lineterminator="\n") for name, f in files.items()}
    for name, columns in HEADERS.items():
        writers[name].writerow(["sample"] + columns)
    suspend = args.mode == "suspend"
    # Send code on stdin, never as a long ADB service name. Parse the whole
    # group first so children such as dumpsys can't consume the script.
    script = "(\n" + PROBE + (SUSPEND if suspend else "") + "\nprintf 'END\\n'\n) </dev/null\n"
    limit = 45 if suspend else 25
    summary = dict(mode=args.mode, requested_s=NA if suspend else duration,
                   interval_s=NA if suspend else interval)
    status, checks = "ERROR", "???"
    first = last = cursor = None
    extrema, totals, windows, coverage = {}, Counter(), Counter(), Counter()
    start = due = time.monotonic()
    count = 0
    try:
        while True:
            if not suspend:
                time.sleep(max(0, due - time.monotonic()))
            stamp, elapsed = utc().isoformat(timespec="seconds"), time.monotonic() - start
            records, m = parse(adb("-s", serial, "shell", "-T", f"timeout {limit-2} sh -s",
                                   script=script, timeout=limit))
            if last is not None:
                if (last.get("boot", NA) != NA and m.get("boot", NA) != NA and last["boot"] != m["boot"]):
                    raise RuntimeError("Device rebooted or changed; counters are not comparable")
                if (m.get("uptime_s", NA) != NA and last.get("uptime_s", NA) != NA and
                        float(m["uptime_s"]) < float(last["uptime_s"])):
                    raise RuntimeError("Uptime decreased; possible reboot")
            window = None
            if records["L"]:
                lo, hi, n = records["L"][-1]
                window = (stamp_us(lo), stamp_us(hi), int(n))
            events = [(stamp_us(t), k) for t, k in records["E"] if k in EVENTS]
            quality, counts, cursor = log_interval(window, events, cursor)
            windows[quality] += 1
            totals.update({k: n for k, n in counts.items() if n != NA})
            m.update(counts, log_window=quality, utc=stamp, elapsed_s=round(elapsed, 2))
            for name in ("samples", "power", "suspend_stats") if suspend else ("samples", "power"):
                writers[name].writerow([count] + [m.get(k, NA) for k in HEADERS[name]])
            for tag, name in (("T", "thermal"), ("P", "properties"), ("W", "wakeup_sources"), ("D", "pm_trace")):
                for row in records[tag]:
                    writers[name].writerow([count, *row])
            for key, num in sorted(m["inputs"].items()):
                writers["inputs"].writerow([count, *key, num])
            for f in files.values():
                f.flush()
            for key in ("MemAvailable_KiB", "SwapFree_KiB", "zram_mem_B", "thermal_status", "psi_full_avg10"):
                if m.get(key, NA) != NA:
                    measure = min if key in ("MemAvailable_KiB", "SwapFree_KiB") else max
                    v = float(m[key]) if key.startswith("psi") else int(m[key])
                    label = measure.__name__ + "_" + key
                    extrema[label] = measure(extrema.get(label, v), v)
            for key in ("zram_disk_B", "zram_mem_B", "psi_full_avg10", "thermal_status", "battery.current_now",
                        "battery.voltage_now", "wls_tx.visible", "wls_tx.online", "pen_batt_level",
                        "pen_power_status", "tombstones_files", "anr_files"):
                coverage[key] += int(m.get(key, NA) != NA)
            coverage["thermal_zones"] += int(m["zones_read"] > 0)
            coverage["wakeup_sources"] += int(bool(records["W"]))
            count += 1
            if first is None:
                first = m
            last = m
            print(f'[{count}] +{elapsed:.1f}s MemAvailable={m["MemAvailable_KiB"]} KiB '
                  f'zones={m["zones_read"]} logs={quality}', flush=True)
            if suspend:
                if count == 2:
                    status = suspend_result(first, last, checks, summary)
                    break
                checks = manual_cycle()
            else:
                if elapsed >= duration:
                    status = "COMPLETE"
                    break
                # Fixed schedule including both endpoints; skip missed slots rather
                # than producing a burst of samples after a slow call.
                now = time.monotonic()
                due = start + min(duration, (int((now-start) / interval) + 1) * interval)
    except (RuntimeError, ValueError, OSError) as exc:
        summary["error"] = str(exc) if isinstance(exc, RuntimeError) else type(exc).__name__
    except KeyboardInterrupt:
        status = "INTERRUPTED"
    finally:
        for f in files.values():
            f.close()
        summary.update(samples=count, elapsed_s=round(time.monotonic()-start, 2), **extrema)
        seen = windows["overlap"] + windows["gap"]
        summary.update(log_intervals=seen, log_gaps=windows["gap"],
                       log_unavailable=windows["unavailable"], log_clock_reset=windows["clock_reset"])
        for k in EVENTS:
            summary["observed_" + k + "_lines"] = totals[k] if seen else NA
        for k, n in coverage.items():
            if k != "wakeup_sources" or suspend:
                summary["read_samples." + k] = n
        if count:
            summary["boot_id_comparable"] = first.get("boot", NA) != NA and first.get("boot") == last.get("boot")
        if count >= 2:
            oom = delta(first.get("oom_kill"), last.get("oom_kill"))
            summary["oom_kill_delta"] = oom
            if status == "COMPLETE" and not suspend and (not seen or not coverage["thermal_zones"]
                    or not coverage["psi_full_avg10"] or not coverage["zram_mem_B"]):
                status = "INCONCLUSIVE"
            if status in ("COMPLETE", "INCONCLUSIVE") and (oom or any(totals[k] for k in ("fatal", "anr", "tombstone"))):
                status = "REVIEW"
        lines = ["status=" + status] + [f"{k}={NA if v is None else v}" for k, v in summary.items()]
        (out / "summary.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
        print("\n".join(lines))
    return {"COMPLETE": 0, "REVIEW": 2, "INCONCLUSIVE": 2, "INTERRUPTED": 130}.get(status, 1)

def interrupted(_signal, _frame):
    raise KeyboardInterrupt

signal.signal(signal.SIGTERM, interrupted)
try:
    sys.exit(run())
except (OSError, RuntimeError) as exc:
    sys.exit("error: " + str(exc))
PY

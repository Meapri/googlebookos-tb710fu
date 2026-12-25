#!/usr/bin/env python3
"""Capture the inputs Google uses to decide Play certification, and check them.

Play Store certification is decided by Google, not by the tablet: GMS sends a
checkin (build fingerprint, build fields, product identity, GSF ID) and the
server answers certified or not. A port cannot run Google's CTS, so this tool
does not "enable" certification. It does three things instead:

  capture  Read the decision inputs from one authorized ADB device, in the
           current user, and write evidence plus a findings report. Read-only
           unless --ui-dump is given (one temporary file under /data/local/tmp).
  check    Re-evaluate an existing capture, a getprop dump or a candidate
           build.prop set. Offline; no device and no network.
  register Print the GSF ID and the uncertified-device registration steps.
           Offline; the account owner performs the registration.

Findings are evidence-graded: pass, fail, warn, info or unknown. "unknown"
means the capture could not observe it; it is never reported as pass.
Exit status: 0 all checks pass, 1 tool error, 2 findings or unknowns remain.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

SCHEMA = "gb-play-certification-v1"
UNCAUGHT_URL = "https://www.google.com/android/uncertified"

US = "\N{MICRO SIGN}"
LEVELS = ("pass", "fail", "warn", "info", "unknown")
LEVEL_REPORT = {"pass": "PASS", "fail": "FAIL", "warn": "WARN",
                "info": "INFO", "unknown": "UNKNOWN"}

# Props whose values are device identifiers. Nothing derived from them lands in
# capture.json or report.md; the raw GSF ID goes only to a 0600 private file.
SECRET_PROP = re.compile(
    r"(serial|macaddr|mac_addr|btaddr|bluetooth_addr|wifi_addr|imei|meid|"
    r"android_id|udid|device_id|widevine_id)", re.I)
EMAIL = re.compile(r"[\w.+-]+@[\w-]+(?:\.[\w-]+)+")
ACCOUNT = re.compile(r"Account \{name=[^,]+,")

FINGERPRINT = re.compile(
    r"^(?P<brand>[^/]+)/(?P<name>[^/]+)/(?P<device>[^:]+):"
    r"(?P<release>[^/]+)/(?P<id>[^/]+)/(?P<incremental>[^:]+):"
    r"(?P<type>[^/]+)/(?P<tags>[^/]+)$")

# One canonical build field set: the composite fingerprint must agree with these.
BUILD_FIELDS = {
    "release": "ro.build.version.release",
    "id": "ro.build.id",
    "incremental": "ro.build.version.incremental",
    "type": "ro.build.type",
    "tags": "ro.build.tags",
}
FINGERPRINT_KEYS = {
    "composite": "ro.build.fingerprint",
    "system": "ro.system.build.fingerprint",
    "product": "ro.product.build.fingerprint",
    "system_ext": "ro.system_ext.build.fingerprint",
    "vendor": "ro.vendor.build.fingerprint",
    "odm": "ro.odm.build.fingerprint",
    "bootimage": "ro.bootimage.build.fingerprint",
}
# A Treble vendor/odm may legitimately carry its own Android and build ID.
VENDOR_PARTS = ("vendor", "odm", "bootimage")
# A missing fingerprint here is unusual; on the other partitions it is not.
IDENTITY_PARTITIONS = ("system", "product", "system_ext")

PRODUCT_KEYS = {
    ns: [f"ro.product.{ns}.{field}" for field in
         ("brand", "device", "manufacturer", "model", "name")]
    for ns in ("system", "vendor", "product", "odm", "system_ext")
}
PRODUCT_DEFAULTS = {field: f"ro.product.{field}"
                    for field in ("brand", "device", "manufacturer", "model", "name")}

HARDENING = ("ro.debuggable", "ro.secure", "ro.adb.secure", "ro.build.type",
             "ro.build.tags", "ro.build.keys", "ro.boot.veritymode",
             "ro.boot.veritymode.managed", "ro.boot.vbmeta.device_state")

VERIFIED_BOOT = {
    "green": ("pass", "verified boot green: locked bootloader and stock keys"),
    "yellow": ("warn", "verified boot yellow: locked bootloader with a custom "
                       "AVB key. Play Integrity DEVICE/STRONG are out of reach"),
    "orange": ("fail", "verified boot orange: unlocked bootloader. Play Integrity "
                       "DEVICE/STRONG are out of reach"),
    "red": ("fail", "verified boot red: verification failed"),
}

SETTINGS_KEYS = (
    ("secure", "android_id"),
    ("global", "device_provisioned"),
    ("secure", "user_setup_complete"),
    ("global", "package_verifier_enable"),
    ("global", "verifier_verify_adb_installs"),
    ("secure", "package_verifier_user_consent"),
)

GOOGLE_PACKAGES = ("com.google.android.gms", "com.google.android.gsf",
                   "com.android.vending", "com.google.android.gms.supervision")

UI_CERTIFIED = re.compile(
    r"(?i)(\bis certified\b|\bplay protect certified\b|기기가 인증됨|인증됨|認証済み)")
UI_UNCERTIFIED = re.compile(
    r"(?i)(isn'?t\s+(?:play protect\s+)?certified|not\s+(?:play protect\s+)?certified|"
    r"uncertified|인증되지\s*않|인증\s*안\s*됨|未認証)")


class ToolError(Exception):
    """Fixed message; never carries device output."""


# --- small helpers ------------------------------------------------------------

def utc_stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def sha256_short(text: str, size: int = 12) -> str:
    return hashlib.sha256(text.encode()).hexdigest()[:size]


def redact(text: str) -> str:
    """Drop account addresses and account names from captured text."""
    text = EMAIL.sub("<account>", text)
    return ACCOUNT.sub("Account {name=<account>,", text)


def sanitize_prop(key: str, value: str) -> str:
    if SECRET_PROP.search(key):
        return "<redacted>"
    return redact(value)


def parse_getprop(text: str) -> dict[str, str]:
    props: dict[str, str] = {}
    for line in text.splitlines():
        match = re.match(r"^\[([^\]]+)\]: \[(.*)\]$", line)
        if match:
            props[match.group(1)] = sanitize_prop(*match.groups())
    return props


def parse_prop_file(text: str) -> dict[str, str]:
    """Accept `[key]: [value]`, `key=value` and `key value` prop dumps."""
    props: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = re.match(r"^\[([^\]]+)\]: \[(.*)\]$", line)
        if match:
            props.update({match.group(1): sanitize_prop(*match.groups())})
            continue
        for pattern in (r"^([^=:\s]+)=(.*)$", r"^([^=:\s]+):\s+(.*)$"):
            match = re.match(pattern, line)
            if match:
                props.update({match.group(1): sanitize_prop(*match.groups())})
                break
    return props


def parse_fingerprint(text: str) -> dict[str, str] | None:
    match = FINGERPRINT.match(text or "")
    return match.groupdict() if match else None


def gsf_forms(value: str) -> dict[str, str] | None:
    """GSF ID is stored decimal in gservices on newer GMS; UIs show 16 hex."""
    value = value.strip()
    if re.fullmatch(r"[0-9a-fA-F]{16}", value):
        return {"stored": value, "hex": value.lower(), "decimal": str(int(value, 16))}
    if re.fullmatch(r"[0-9]{1,20}", value) and int(value) != 0:
        return {"stored": value, "hex": format(int(value), "x").zfill(16),
                "decimal": value}
    return None


# --- findings -----------------------------------------------------------------

@dataclass
class Finding:
    level: str
    key: str
    detail: str

    def as_dict(self) -> dict[str, str]:
        return {"level": self.level, "key": self.key, "detail": self.detail}


@dataclass
class Evaluation:
    findings: list[Finding] = field(default_factory=list)

    def add(self, level: str, key: str, detail: str) -> None:
        assert level in LEVELS
        self.findings.append(Finding(level, key, detail))

    def count(self, *levels: str) -> int:
        return sum(1 for finding in self.findings if finding.level in levels)

    @property
    def overall(self) -> str:
        if self.count("fail"):
            return "not_certification_consistent"
        if self.count("warn", "unknown"):
            return "not_established"
        return "certification_inputs_consistent"

    @property
    def exit_code(self) -> int:
        return 0 if self.overall == "certification_inputs_consistent" else 2


# --- offline evaluation -------------------------------------------------------

def evaluate_identity(props: dict[str, str]) -> Evaluation:
    evaluation = Evaluation()
    composite_text = props.get(FINGERPRINT_KEYS["composite"], "")
    composite = parse_fingerprint(composite_text)
    if not composite_text:
        evaluation.add("fail", "ro.build.fingerprint", "missing")
    elif not composite:
        evaluation.add("fail", "ro.build.fingerprint", "not a build fingerprint")

    if composite:
        for field_name, prop_name in BUILD_FIELDS.items():
            value = props.get(prop_name, "")
            if not value:
                evaluation.add("unknown", prop_name, "missing; cannot compare")
            elif value != composite[field_name]:
                evaluation.add("fail", f"fingerprint.{field_name}",
                               f"{prop_name}={value} but fingerprint has "
                               f"{composite[field_name]}")
            else:
                evaluation.add("pass", f"fingerprint.{field_name}", value)

        for field in ("brand", "name", "device"):
            value = props.get(PRODUCT_DEFAULTS[field], "")
            prop = PRODUCT_DEFAULTS[field]
            if not value:
                evaluation.add("unknown", prop, "missing; cannot compare")
            elif value != composite[field]:
                evaluation.add("fail", f"fingerprint.{field}",
                               f"{prop}={value} but fingerprint has "
                               f"{composite[field]}")
            else:
                evaluation.add("pass", f"fingerprint.{field}", value)

    for partition, key in FINGERPRINT_KEYS.items():
        if partition == "composite":
            continue
        text = props.get(key, "")
        parsed = parse_fingerprint(text)
        if not text:
            evaluation.add("warn" if partition in IDENTITY_PARTITIONS else "info",
                           key, "missing; this partition carries no fingerprint here")
            continue
        if not parsed:
            evaluation.add("fail", key, "not a build fingerprint")
            continue
        if partition in VENDOR_PARTS:
            # A Treble vendor/odm has its own build. Only require that it is a
            # release build; comparing its build ID with the system would be noise.
            for field, want in (("type", "user"), ("tags", "release-keys")):
                evaluation.add("pass" if parsed[field] == want else "warn",
                               f"{partition}.{field}",
                               f"{parsed[field]}" + ("" if parsed[field] == want
                                                     else f", expected {want}"))
            evaluation.add("info", partition,
                           f"own build {parsed['brand']}/{parsed['name']}/"
                           f"{parsed['device']} {parsed['release']}/{parsed['id']}")
            continue
        mismatches = [
            (field, parsed[field], composite[field] if composite else "?")
            for field in ("brand", "name", "device")
            if composite and parsed[field] != composite[field]
        ] + [
            (field, parsed[field], props.get(BUILD_FIELDS.get(field, ""), ""))
            for field in ("release", "id", "incremental", "type", "tags")
            if props.get(BUILD_FIELDS.get(field, ""), "")
            and parsed[field] != props[BUILD_FIELDS[field]]
        ]
        if mismatches:
            for field, seen, wanted in mismatches:
                evaluation.add("warn", f"{partition}.{field}",
                               f"{seen} while the composite/build prop has {wanted}")
        else:
            evaluation.add("pass", partition, "matches the composite identity")
    return evaluation


def evaluate_hardening(props: dict[str, str]) -> Evaluation:
    evaluation = Evaluation()
    expectations = {
        "ro.build.type": ("user", "fail", "an engineering build cannot be certified"),
        "ro.build.tags": ("release-keys", "fail", "a development build is not a release build"),
        "ro.build.keys": ("release-keys", "warn", "Play Integrity BASIC needs release keys"),
        "ro.debuggable": ("0", "fail", "a debuggable build fails Play Integrity"),
        "ro.secure": ("1", "fail", "ro.secure=0 is a debug configuration"),
        "ro.adb.secure": ("1", "warn", "ADB without authentication is not a certified state"),
    }
    for key, (want, level, why) in expectations.items():
        value = props.get(key, "")
        if not value:
            evaluation.add("unknown", key, "missing")
        elif value == want:
            evaluation.add("pass", key, value)
        else:
            evaluation.add(level, key, f"{value}, expected {want}: {why}")

    boot = props.get("ro.boot.verifiedbootstate", "").lower()
    level, why = VERIFIED_BOOT.get(boot, ("unknown", f"value '{boot}' is not comparable"))
    evaluation.add(level, "ro.boot.verifiedbootstate", boot or "missing: " + why)
    locked = props.get("ro.boot.flash.locked", "")
    if not locked:
        evaluation.add("unknown", "ro.boot.flash.locked", "missing")
    elif locked == "1" and boot in ("green", "yellow"):
        evaluation.add("pass", "ro.boot.flash.locked", "1 (bootloader claims locked)")
    elif locked == "0":
        evaluation.add("warn", "ro.boot.flash.locked",
                       "0: unlocked; Play Integrity DEVICE/STRONG are out of reach")
    else:
        evaluation.add("warn", "ro.boot.flash.locked",
                       f"{locked} does not match verified boot state {boot or '?'}")
    return evaluation


def evaluate_platform(props: dict[str, str], expect: dict[str, str] | None,
                      features: list[str] | None, packages: dict[str, str] | None) -> Evaluation:
    evaluation = Evaluation()
    if props.get("ro.kernel.qemu") == "1" or props.get("ro.boot.qemu") == "1":
        evaluation.add("warn", "emulator",
                       "an emulator reports emulated hardware; results do not transfer "
                       "to the tablet")
    if "ro.com.google.clientidbase" not in props:
        evaluation.add("unknown", "ro.com.google.clientidbase", "missing")
    elif not props["ro.com.google.clientidbase"]:
        evaluation.add("fail", "ro.com.google.clientidbase",
                       "empty: GMS client base is not set")
    else:
        evaluation.add("pass", "ro.com.google.clientidbase",
                       props["ro.com.google.clientidbase"])

    api = props.get("ro.product.first_api_level", "")
    evaluation.add("pass" if api else "unknown", "ro.product.first_api_level",
                   api or "missing")

    if features is None:
        evaluation.add("unknown", "features", "not in this capture")
    else:
        wanted = ("android.hardware.keystore.app_attest_key",
                  "android.software.device_id_attestation")
        for feature in wanted:
            evaluation.add("pass" if feature in features else "warn", f"feature.{feature}",
                           "declared" if feature in features else
                           "not declared; some Play features and apps require it")

    if packages is None:
        evaluation.add("unknown", "packages", "not in this capture")
    else:
        required = ("com.google.android.gms", "com.google.android.gsf",
                    "com.android.vending")
        for name in GOOGLE_PACKAGES:
            level = "pass" if name in packages else (
                "fail" if name in required else "warn")
            detail = packages.get(name, "not installed")
            if name == "com.android.vending" and "licensechecker" in detail.lower():
                level = "fail"
                detail = f"{detail}: LicenseChecker is not the Play Store"
            evaluation.add(level, f"package.{name}", detail)

    if expect:
        for key, want in sorted(expect.items()):
            value = props.get(key, "")
            if not value:
                evaluation.add("unknown", f"expect.{key}", f"missing; expected {want}")
            elif value != want:
                evaluation.add("fail", f"expect.{key}", f"{value}, expected {want}")
            else:
                evaluation.add("pass", f"expect.{key}", value)
    return evaluation


def evaluate_integrity(props: dict[str, str]) -> Evaluation:
    """Predict the three Play Integrity verdicts from platform state.

    These are predictions from Google's published requirements, not verdicts.
    A locked bootloader alone is not enough: the bootloader must also verify
    the images against the key it trusts (verified boot green). The 8 GB
    development unit was observed locked while booting test-key-signed builds,
    so green is read from the device, never assumed in either direction.
    """
    evaluation = Evaluation()
    boot = props.get("ro.boot.verifiedbootstate", "").lower()
    locked = props.get("ro.boot.flash.locked", "")
    qemu = props.get("ro.kernel.qemu") == "1" or props.get("ro.boot.qemu") == "1"
    blockers = []
    if props.get("ro.build.type", "") not in ("", "user"):
        blockers.append(f"ro.build.type={props['ro.build.type']}")
    if props.get("ro.build.tags", "") not in ("", "release-keys"):
        blockers.append(f"ro.build.tags={props['ro.build.tags']}")
    if props.get("ro.debuggable", "") not in ("", "0"):
        blockers.append(f"ro.debuggable={props['ro.debuggable']}")
    if qemu:
        blockers.append("emulator")
    if blockers:
        evaluation.add("fail", "play_integrity.basic",
                       "predicted fail: " + ", ".join(blockers))
    elif props.get("ro.build.type"):
        evaluation.add("pass", "play_integrity.basic",
                       "predicted pass; a probe app is still required")
    else:
        evaluation.add("unknown", "play_integrity.basic", "build type not captured")

    system_patch = props.get("ro.build.version.security_patch", "")
    vendor_patch = props.get("ro.vendor.build.security_patch", "")
    build_date = props.get("ro.build.date.utc", "")

    def patch_age(patch: str) -> int | None:
        if not patch or not build_date.isdigit():
            return None
        try:
            built = datetime.fromtimestamp(int(build_date), timezone.utc).date()
            return (built - datetime.strptime(patch, "%Y-%m-%d").date()).days
        except (ValueError, OverflowError):
            return None

    # The OS security patch level is the "recent patch" value apps see.
    system_age = patch_age(system_patch)
    if system_age is not None:
        evaluation.add("warn" if system_age > 365 else "pass",
                       "play_integrity.patch_level",
                       f"system security patch {system_patch}, "
                       f"{system_age} days before the build")
    elif system_patch:
        evaluation.add("unknown", "play_integrity.patch_level",
                       f"system {system_patch}; build date missing, recency unknown")
    else:
        evaluation.add("unknown", "play_integrity.patch_level",
                       "no system patch level captured")

    # Key attestation also carries vendorPatchLevel. A stock device may keep an
    # older vendor level, so this is reported separately and never fails on its
    # own; whether Google's verdict weighs it must be measured.
    vendor_age = patch_age(vendor_patch)
    if vendor_age is not None:
        stale = vendor_age > 365
        evaluation.add("info" if stale else "pass", "play_integrity.vendor_patch_level",
                       f"vendor patch level {vendor_patch}, "
                       f"{vendor_age} days before the build"
                       + ("; the attestation record carries vendorPatchLevel "
                          "separately, measure whether the verdict weighs it"
                          if stale else ""))
    elif vendor_patch:
        evaluation.add("unknown", "play_integrity.vendor_patch_level",
                       f"vendor {vendor_patch}; build date missing")
    else:
        evaluation.add("unknown", "play_integrity.vendor_patch_level",
                       "no vendor patch level captured")

    green = boot == "green" and locked == "1"
    if not boot:
        evaluation.add("unknown", "play_integrity.device",
                       "verified boot state not readable; read "
                       "ro.boot.verifiedbootstate on the device")
        evaluation.add("unknown", "play_integrity.strong",
                       "verified boot state not readable")
    elif not green:
        why = (f"verified boot is {boot} and flash.locked is "
               f"{locked or 'unknown'}; device integrity expects a verified "
               "(green), locked boot")
        evaluation.add("info", "play_integrity.device",
                       "predicted unavailable on this build: " + why)
        evaluation.add("info", "play_integrity.strong",
                       "predicted unavailable on this build: " + why +
                       ". The device's own keybox cannot help unless the "
                       "attestation record says Verified; do not import another "
                       "device's keybox")
    else:
        evaluation.add("pass", "play_integrity.verified_boot",
                       "green verified boot with a locked bootloader")
        evaluation.add("unknown", "play_integrity.device",
                       "green and locked observed; the build must also be "
                       "Play-certified. Measure with a probe app")
        evaluation.add("unknown", "play_integrity.strong",
                       "green and locked observed; STRONG then needs a "
                       "hardware-backed attestation record (TEE/StrongBox), a "
                       "recent patch level and a certified build. Measure the "
                       "attestation record with a probe app; do not assume")
    return evaluation


def classify_play_ui(xml: str, foreground: str = "") -> tuple[str, str]:
    """Return (state, evidence) from a uiautomator dump of Play Store."""
    if 'package="com.android.vending"' not in xml:
        return "unknown", "uiautomator dump is not the Play Store"
    texts = re.findall(r'text="([^"]*)"', xml)
    joined = " | ".join(text for text in texts if text.strip())
    if UI_UNCERTIFIED.search(joined):
        return "uncertified", UI_UNCERTIFIED.search(joined).group(0)
    matched = UI_CERTIFIED.search(joined)
    if matched:
        return "certified", matched.group(0)
    if foreground and "vending" not in foreground:
        return "unknown", "the Play Store is not the foreground app"
    return "unknown", "no certification string on screen; open Play Store > " \
                      "profile > Settings > About > Play Protect certification"


def evaluate_all(props: dict[str, str], *, expect: dict[str, str] | None = None,
                 features: list[str] | None = None,
                 packages: dict[str, str] | None = None,
                 ui_state: str = "unknown", ui_evidence: str = "") -> Evaluation:
    evaluation = Evaluation()
    for part in (evaluate_identity(props), evaluate_hardening(props),
                 evaluate_platform(props, expect, features, packages),
                 evaluate_integrity(props)):
        evaluation.findings.extend(part.findings)
    if ui_state == "certified":
        evaluation.add("pass", "play_protect_certification", ui_evidence)
    elif ui_state == "uncertified":
        evaluation.add("fail", "play_protect_certification", ui_evidence)
    else:
        evaluation.add("unknown", "play_protect_certification",
                       ui_evidence or "not observed; register or check the Play Store UI")
    return evaluation


# --- ADB access ---------------------------------------------------------------

def which_adb(adb: str) -> str:
    found = shutil.which(adb)
    if not found:
        raise ToolError(f"adb not found: {adb}")
    return found


def adb_devices(adb: str) -> list[str]:
    result = subprocess.run([adb, "devices"], capture_output=True, text=True,
                            timeout=30, check=False)
    if result.returncode != 0:
        raise ToolError(f"'adb devices' failed: {result.stderr.strip()[:120]}")
    online = []
    for line in result.stdout.splitlines()[1:]:
        fields = line.split()
        if len(fields) >= 2 and fields[1] == "device":
            online.append(fields[0])
    return online


def select_serial(adb: str, requested: str | None) -> str:
    requested = requested or os.environ.get("ANDROID_SERIAL", "")
    devices = adb_devices(adb)
    if requested:
        if requested not in devices:
            raise ToolError("the selected device is not online and authorized")
        return requested
    if not devices:
        raise ToolError("no online, authorized ADB device")
    if len(devices) > 1:
        raise ToolError(f"{len(devices)} devices are online; choose one with --serial")
    return devices[0]


def transport_of(serial: str) -> str:
    if serial.startswith("emulator-"):
        return "emulator"
    if ":" in serial or "_adb-tls-connect._tcp" in serial:
        return "network"
    return "usb"


@dataclass
class Step:
    name: str
    command: str
    required: bool = True


def run_shell(adb: str, serial: str, command: str, timeout: int) -> tuple[int, str, str]:
    try:
        result = subprocess.run([adb, "-s", serial, "shell", command],
                                capture_output=True, text=True, timeout=timeout,
                                check=False)
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    return result.returncode, result.stdout.replace("\r\n", "\n"), \
        result.stderr.replace("\r\n", "\n")


def step_status(rc: int, out: str, err: str) -> str:
    low = (out + "\n" + err).lower()
    if "permission denial" in low or "operation not permitted" in low or \
            "securityexception" in low:
        return "denied"
    if rc == 124:
        return "timeout"
    if not out.strip():
        if "no such file" in low or "not found" in low or "can't find service" in low:
            return "absent"
        return "error" if err.strip() else "empty"
    return "ok" if rc == 0 else "partial"


CAPTURE_STEPS = (
    Step("getprop", "getprop"),
    Step("uid", "id -u"),
    Step("selinux", "getenforce"),
    Step("features", "pm list features"),
    Step("system_packages", "pm list packages -s"),
    Step("foreground", "dumpsys activity activities | grep -m1 -E "
                       "'(mResumedActivity|topResumedActivity|ResumedActivity)'"),
    Step("current_user", "am get-current-user"),
    Step("main_user", "cmd user get-main-user"),
    Step("users", "dumpsys user | grep -E 'UserInfo|flags='"),
    Step("accounts", "dumpsys account | grep -E 'type=com.google' | head -n 5"),
    Step("logcat", "logcat -d -v threadtime -t 3000 | grep -iE "
                   "'certif|checkin|droidguard|playprotect|device integrity'"),
)
for _package in GOOGLE_PACKAGES:
    CAPTURE_STEPS += (Step(_package, f"dumpsys package {_package} | grep -E "
                                    "'versionName=|firstInstallTime=|lastUpdateTime=|"
                                    "codePath=|pkgFlags=' | head -n 8"),)
CAPTURE_STEPS += (Step("vending_path", "pm path com.android.vending"),)
for _scope, _key in SETTINGS_KEYS:
    CAPTURE_STEPS += (Step(f"setting_{_scope}_{_key}", f"settings get {_scope} {_key}"),)

UI_STEP = Step(
    "play_ui",
    "uiautomator dump /data/local/tmp/gb-play-certification.xml >/dev/null 2>&1; "
    "cat /data/local/tmp/gb-play-certification.xml; "
    "rm -f /data/local/tmp/gb-play-certification.xml",
    required=False)


def capture_gsf(adb: str, serial: str, uid: str) -> dict[str, str]:
    """Read the GSF android_id. Needs root; never escalates by itself."""
    if uid != "0":
        return {"status": "denied", "detail": "not root; rerun with --allow-root"}
    databases = ("/data/data/com.google.android.gms/databases/gservices.db",
                 "/data/data/com.google.android.gsf/databases/gservices.db")
    for database in databases:
        rc, out, _ = run_shell(
            adb, serial,
            f"sqlite3 {database} \"select value from main where name='android_id';\"",
            30)
        if rc == 0 and out.strip():
            value = out.strip().splitlines()[0]
            forms = gsf_forms(value)
            if forms:
                return {"status": "ok", **forms}
            return {"status": "unusable", "detail": "unexpected value shape"}
        rc, out, _ = run_shell(
            adb, serial,
            f"ls {database} 2>/dev/null && echo present", 20)
        if "present" not in out:
            continue
        copied = read_database(adb, serial, database)
        if copied is None:
            return {"status": "denied", "detail": "sqlite3 and cat both failed"}
        forms = gsf_forms(copied)
        return {"status": "ok", **forms} if forms else \
            {"status": "unusable", "detail": "unexpected value shape"}
    return {"status": "absent", "detail": "no gservices.db found"}


def read_database(adb: str, serial: str, path: str) -> str | None:
    import sqlite3

    with tempfile.TemporaryDirectory() as temp:
        local = Path(temp) / "gservices.db"
        for suffix in ("", "-wal", "-shm"):
            try:
                with open(local.with_name(local.name + suffix), "wb") as handle:
                    result = subprocess.run([adb, "-s", serial, "exec-out", "cat",
                                             path + suffix], stdout=handle,
                                            stderr=subprocess.DEVNULL, timeout=60,
                                            check=False)
            except subprocess.TimeoutExpired:
                return None
            if result.returncode != 0 and suffix == "":
                return None
        try:
            connection = sqlite3.connect(f"file:{local}?mode=ro", uri=True)
            row = connection.execute(
                "select value from main where name='android_id'").fetchone()
            connection.close()
        except sqlite3.Error:
            return None
        return row[0] if row else None


# --- reporting ----------------------------------------------------------------

def render_report(capture: dict) -> str:
    evaluation = Evaluation([Finding(**finding) for finding in capture["findings"]])
    props = capture["props"]
    composite = parse_fingerprint(props.get(FINGERPRINT_KEYS["composite"], ""))
    lines = [
        "# Play certification evidence",
        "",
        f"- schema: `{SCHEMA}`",
        f"- captured: {capture['generated_at']}",
        f"- transport: {capture['transport']} (serial `{capture['serial_sha256']}`)",
        f"- overall: **{evaluation.overall}**",
        "",
        "Play certification is decided by Google from this device's checkin. "
        "This report shows the inputs and what could be observed; it does not "
        "assert a server verdict that was never observed.",
        "",
        "## Identity",
        "",
        "| field | value |",
        "| --- | --- |",
    ]
    for key in ("ro.product.brand", "ro.product.name", "ro.product.device",
                "ro.product.model", "ro.build.fingerprint",
                "ro.build.id", "ro.build.version.incremental",
                "ro.build.version.release", "ro.build.version.security_patch",
                "ro.build.type", "ro.build.tags", "ro.board.api_level",
                "ro.product.first_api_level"):
        lines.append(f"| `{key}` | `{props.get(key, '') or '<empty>'}` |")
    if composite:
        lines += ["", "Composite fingerprint parsed:", "",
                  "| brand | name | device | release | id | incremental | type | tags |",
                  "| --- | --- | --- | --- | --- | --- | --- | --- |",
                  "| " + " | ".join(f"`{composite[field]}`" for field in
                                     ("brand", "name", "device", "release", "id",
                                      "incremental", "type", "tags")) + " |"]
    lines += ["", "## Per-partition fingerprints", "",
              "| partition | fingerprint |", "| --- | --- |"]
    for partition, key in FINGERPRINT_KEYS.items():
        if partition == "composite":
            continue
        lines.append(f"| {partition} | `{props.get(key, '') or '<missing>'}` |")
    lines += ["", "## Findings", "", "| level | check | detail |",
              "| --- | --- | --- |"]
    order = {level: index for index, level in enumerate(("fail", "warn", "unknown",
                                                         "pass", "info"))}
    for finding in sorted(capture["findings"],
                          key=lambda item: order.get(item["level"], 9)):
        lines.append(f"| {LEVEL_REPORT[finding['level']]} | `{finding['key']}` | "
                     f"{finding['detail']} |")
    lines += ["", "## Observed on device", "",
              f"- root for GSF read: {capture['gsf'].get('status', 'unknown')}",
              f"- Play Protect certification: {capture['ui']['state']}"
              f" ({capture['ui']['evidence'] or 'not observed'})",
              f"- SELinux: {capture['device'].get('selinux', '<unknown>')}",
              f"- foreground activity: `{capture['device'].get('foreground', '') or '?'}`",
              ""]
    if capture["packages"]:
        lines += ["| package | version |", "| --- | --- |"]
        for name, version in sorted(capture["packages"].items()):
            lines.append(f"| `{name}` | {version} |")
        lines.append("")
    lines += ["## Next steps", ""] + [
        f"{index}. {step}" for index, step in
        enumerate(next_steps(capture), start=1)] + [
        "",
        "## What this does not prove",
        "",
        "- It does not run CTS or obtain Google's approval per model and build.",
        "- It does not prove Play Integrity verdicts; those need a probe app that",
        "  calls the Play Integrity API with a real Google Cloud project.",
        "- A registered device is registered for one Google account; another",
        "  account sees its own certification state.",
        "- Play Protect text captured from the UI is a snapshot; Google can change",
        "  the verdict after the next checkin.",
        ""]
    return "\n".join(lines)


def next_steps(capture: dict) -> list[str]:
    steps: list[str] = []
    levels = {finding["key"]: finding["level"] for finding in capture["findings"]}
    gsf = capture["gsf"].get("hex_sha256", "")
    if any(level == "fail" for key, level in levels.items()
           if key.startswith(("fingerprint", "system.", "product.",
                              "system_ext."))):
        steps.append("Unify the identity before registering: the composite "
                     "fingerprint, the app-visible `ro.product.*` values and the "
                     "system/product/system_ext fingerprints disagree. Re-run "
                     "`check --props` on the candidate build.prop set first.")
    if any(levels.get(key) == "fail" for key in
           ("ro.build.type", "ro.build.tags", "ro.debuggable")):
        steps.append("Capture again from a user/release-keys build. An engineering "
                     "build cannot be certified and fails Play Integrity BASIC.")
    if capture["ui"]["state"] != "certified":
        target = "the GSF ID in `private/gsf-id.txt`" if gsf else \
            "the GSF ID (rerun with --allow-root)"
        steps.append(f"Sign in on the tablet with the owner account, open "
                     f"{UNCAUGHT_URL}, and register {target}. Keep it private: it "
                     "identifies this device. Recheck the Play Store "
                     "certification screen afterwards.")
    if levels.get("ro.boot.verifiedbootstate") in ("fail", "warn"):
        steps.append("Accept that Play Integrity DEVICE/STRONG are unavailable with "
                     "custom AVB keys or an unlocked bootloader. Do not import a "
                     "third-party keybox; it is someone else's credential.")
    if not steps:
        steps.append("Record this capture as the observed baseline, then repeat it "
                     "after the next Play services update.")
    steps.append("Run `scripts/play-certification.py check --capture "
                 "<this directory> --out <file>` after any property change and "
                 "attach the report to the release notes.")
    return steps


# --- commands -----------------------------------------------------------------

def command_capture(args: argparse.Namespace) -> int:
    adb = which_adb(args.adb)
    serial = select_serial(adb, args.serial)
    transport = transport_of(serial)
    destination = Path(args.out) if args.out else (
        Path(__file__).resolve().parents[1] / "artifacts/play-certification" /
        utc_stamp())
    raw_dir = destination / "raw"
    private_dir = destination / "private"
    raw_dir.mkdir(parents=True, exist_ok=True)
    private_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(private_dir, 0o700)

    raw: dict[str, str] = {}
    statuses: dict[str, str] = {}
    steps = list(CAPTURE_STEPS)
    if args.ui_dump:
        steps.append(UI_STEP)
    for step in steps:
        rc, out, err = run_shell(adb, serial, step.command, args.timeout)
        status = step_status(rc, out, err)
        if step.name == "getprop":
            out = "\n".join(
                f"[{key}]: [{sanitize_prop(key, value)}]"
                for key, value in parse_getprop(out).items())
        else:
            out = redact(out)
        (raw_dir / f"{step.name}.txt").write_text(out)
        if err.strip():
            (raw_dir / f"{step.name}.err").write_text(redact(err))
        statuses[step.name] = status
        raw[step.name] = out
        if step.required and status in ("denied", "absent") and step.name in (
                "getprop", "features"):
            raise ToolError(f"capture step '{step.name}' returned {status}; "
                            "is this an authorized, booted Android device?")
        print(f"  {step.name:<28} {status}", file=sys.stderr)
    (destination / "status.tsv").write_text(
        "".join(f"{name}\t{status}\n" for name, status in statuses.items()))

    props = parse_getprop(raw["getprop"])
    uid = raw.get("uid", "").strip()
    gsf = capture_gsf(adb, serial, uid) if args.allow_root else {
        "status": "skipped", "detail": "pass --allow-root to read gservices.db"}
    if gsf.get("hex"):
        private = private_dir / "gsf-id.txt"
        private.write_text(gsf["hex"] + "\n")
        os.chmod(private, 0o600)
        print(f"GSF ID: {gsf['hex']}\n"
              f"Keep it private; it is stored in {private}", file=sys.stderr)

    features = [line.split(":", 1)[1] for line in raw.get("features", "").splitlines()
                if line.startswith("feature:")]
    packages: dict[str, str] = {}
    for package in GOOGLE_PACKAGES:
        text = raw.get(package, "")
        if not text.strip():
            continue
        version = re.search(r"versionName=(\S+)", text)
        packages[package] = version.group(1) if version else "installed"
    path = raw.get("vending_path", "").strip()
    if path:
        code_path = path.splitlines()[0].split(":", 1)[-1]
        packages["com.android.vending"] = (
            f"{packages.get('com.android.vending', 'installed')} ({code_path})")

    state, evidence = ("unknown", "")
    if args.ui_dump:
        state, evidence = classify_play_ui(raw.get("play_ui", ""),
                                           raw.get("foreground", ""))
        if state == "unknown":
            print(f"Play Store UI: {evidence}", file=sys.stderr)

    evaluation = evaluate_all(props, features=features, packages=packages,
                              ui_state=state, ui_evidence=evidence)
    if gsf.get("hex"):
        evaluation.add("pass", "gsf_id", "read from gservices.db; stored privately")
    elif gsf.get("status") == "skipped":
        evaluation.add("unknown", "gsf_id",
                       "not read; rerun with --allow-root to prepare registration")
    else:
        evaluation.add("unknown", "gsf_id",
                       f"{gsf.get('status')}: {gsf.get('detail', 'not available')}")
    capture = {
        "schema": SCHEMA,
        "generated_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "transport": transport,
        "serial_sha256": sha256_short(serial),
        "props": props,
        "device": {
            "uid": uid,
            "selinux": raw.get("selinux", "").strip(),
            "foreground": raw.get("foreground", "").strip(),
            "current_user": raw.get("current_user", "").strip(),
            "main_user": raw.get("main_user", "").strip(),
            "users": redact(raw.get("users", "")).strip().splitlines(),
            "accounts_google": len([line for line in
                                    raw.get("accounts", "").splitlines() if line.strip()]),
        },
        "settings": {
            f"{scope}.{key}": (
                f"sha256:{sha256_short(value)}" if "android_id" in key and value
                else value)
            for scope, key in SETTINGS_KEYS
            for value in (raw.get(f"setting_{scope}_{key}", "").strip(),)},
        "features": features,
        "packages": packages,
        "gsf": {"status": gsf.get("status", "unknown"),
                "hex_sha256": sha256_short(gsf["hex"]) if gsf.get("hex") else None,
                "stored_form": ("decimal" if gsf.get("decimal") == gsf.get("stored")
                                else "hex") if gsf.get("stored") else None},
        "ui": {"state": state, "evidence": evidence},
        "findings": [finding.as_dict() for finding in evaluation.findings],
        "overall": evaluation.overall,
        "limitations": [
            "certification is a server verdict; only the Play Store screen observes it",
            "Play Integrity verdicts need a probe app and are not covered here",
            "registration applies to one Google account",
        ],
    }
    (destination / "capture.json").write_text(
        json.dumps(capture, indent=2, sort_keys=True) + "\n")
    (destination / "report.md").write_text(render_report(capture))

    print("")
    for finding in evaluation.findings:
        if finding.level in ("fail", "warn", "unknown"):
            print(f"  {LEVEL_REPORT[finding.level]:<7} {finding.key}: {finding.detail}")
    print(f"\noverall: {evaluation.overall}\n"
          f"wrote {destination}/capture.json and report.md")
    return evaluation.exit_code


def command_check(args: argparse.Namespace) -> int:
    props: dict[str, str] = {}
    features: list[str] | None = None
    packages: dict[str, str] | None = None
    ui_state, ui_evidence = "unknown", ""
    if args.props:
        props.update(parse_prop_file(Path(args.props).read_text()))
    if args.capture:
        capture = json.loads(Path(args.capture, "capture.json").read_text())
        props.update(capture["props"])
        features = capture.get("features")
        packages = capture.get("packages")
        ui_state = capture.get("ui", {}).get("state", "unknown")
        ui_evidence = capture.get("ui", {}).get("evidence", "")
    if not props:
        raise ToolError("one of --props or --capture is required")
    expect = parse_prop_file(Path(args.expect).read_text()) if args.expect else None
    evaluation = evaluate_all(props, expect=expect, features=features,
                              packages=packages, ui_state=ui_state,
                              ui_evidence=ui_evidence)
    width = max((len(finding.key) for finding in evaluation.findings), default=10)
    for finding in evaluation.findings:
        if args.quiet and finding.level in ("pass", "info"):
            continue
        print(f"{LEVEL_REPORT[finding.level]:<7} {finding.key:<{width}}  "
              f"{finding.detail}")
    print(f"\noverall: {evaluation.overall}")
    if args.out:
        Path(args.out).write_text(json.dumps({
            "schema": SCHEMA,
            "overall": evaluation.overall,
            "findings": [finding.as_dict() for finding in evaluation.findings],
        }, indent=2, sort_keys=True) + "\n")
    if args.capture:
        return evaluation.exit_code
    # Offline prop checks cannot observe features, packages or the Play Store
    # screen. Those stay listed as unknown but do not decide the result.
    return 0 if evaluation.count("fail", "warn") == 0 else 2


def command_register(args: argparse.Namespace) -> int:
    gsf = args.gsf_id
    if not gsf and args.capture:
        private = Path(args.capture, "private/gsf-id.txt")
        if private.is_file():
            gsf = private.read_text().strip()
    if not gsf:
        raise ToolError("provide --gsf-id or a capture made with --allow-root")
    forms = gsf_forms(gsf)
    if not forms:
        raise ToolError("the GSF ID must be 16 hex characters or a decimal value")
    print(f"GSF ID: {forms['hex']}")
    print("")
    print("1. On the tablet, sign in to the account that should own the device.")
    print("2. Open Play Store once so GMS performs a checkin.")
    print(f"3. Visit {UNCAUGHT_URL} with that account and enter the GSF ID.")
    print("4. Wait a few minutes, reopen Play Store > profile > Settings > About.")
    print("5. Re-run `capture --ui-dump` and keep the report with the release.")
    print("")
    print("This registers one account's device allowance. It does not change the")
    print("build identity and does not grant Play Integrity DEVICE/STRONG.")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Capture and check Play certification inputs for the TB710FU port.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="Exit status: 0 all pass, 1 tool error, 2 findings or unknowns remain.")
    subparsers = parser.add_subparsers(dest="command", required=True)

    capture = subparsers.add_parser("capture", help="read one device and write evidence")
    capture.add_argument("-s", "--serial", help="ADB serial (default: the only device)")
    capture.add_argument("--adb", default=os.environ.get("ADB", "adb"))
    capture.add_argument("--out", help="output directory (default: artifacts/...)")
    capture.add_argument("--allow-root", action="store_true",
                         help="read the GSF ID from gservices.db when adbd is already root")
    capture.add_argument("--ui-dump", action="store_true",
                         help="read Play Store text from the current screen; writes one "
                              "temporary file under /data/local/tmp")
    capture.add_argument("--timeout", type=int, default=60, help="seconds per step")
    capture.set_defaults(function=command_capture)

    check = subparsers.add_parser("check", help="evaluate a capture or prop dump offline")
    check.add_argument("--props", help="getprop or build.prop-style file")
    check.add_argument("--capture", help="directory written by capture")
    check.add_argument("--expect", help="props that must match exactly")
    check.add_argument("--out", help="write a JSON summary")
    check.add_argument("--quiet", action="store_true", help="hide passing checks")
    check.set_defaults(
        description="Without --capture this is a prop-only check: unknowns about "
                    "features, packages and the Play Store screen are listed but do "
                    "not change the exit status.")
    check.set_defaults(function=command_check)

    register = subparsers.add_parser("register", help="print GSF ID and registration steps")
    register.add_argument("--gsf-id")
    register.add_argument("--capture")
    register.set_defaults(function=command_register)

    args = parser.parse_args(argv)
    try:
        return args.function(args)
    except ToolError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

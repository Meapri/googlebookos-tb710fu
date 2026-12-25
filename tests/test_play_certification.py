"""Offline tests for scripts/play-certification.py.

No tablet, Play account or network is used. The capture test runs the real
script against a fake adb that returns canned device output, so parsing,
sanitizing, file permissions and the report are covered end to end.
"""

import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/play-certification.py"

spec = importlib.util.spec_from_file_location("play_certification", SCRIPT)
pc = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules[spec.name] = pc
spec.loader.exec_module(pc)

GSF_HEX = "37889317c9af1d15"
GSF_DECIMAL = "4001609999295913237"

R2_PROPS = """\
[ro.build.fingerprint]: [Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys]
[ro.build.id]: [CL3B.260622.276.R2]
[ro.build.version.incremental]: [16560795]
[ro.build.version.release]: [17]
[ro.build.version.sdk]: [37]
[ro.build.version.security_patch]: [2026-09-01]
[ro.build.type]: [user]
[ro.build.tags]: [release-keys]
[ro.build.keys]: [release-keys]
[ro.product.brand]: [Dell]
[ro.product.name]: [mica]
[ro.product.device]: [mica]
[ro.product.model]: [XPS Googlebook]
[ro.system.build.fingerprint]: [Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys]
[ro.system_ext.build.fingerprint]: [Dell/mica/mica:17/CL3B.260622.276.R2/16560795:user/release-keys]
[ro.product.build.fingerprint]: [Dell/mica/mica:17/CL3B.260622.276.R2/16560795:user/release-keys]
[ro.vendor.build.fingerprint]: [Android/UKQ1.250123.001/eng.root:14/UKQ1.250123.001/1:user/release-keys]
[ro.boot.verifiedbootstate]: [yellow]
[ro.boot.flash.locked]: [1]
[ro.debuggable]: [0]
[ro.secure]: [1]
[ro.adb.secure]: [1]
[ro.com.google.clientidbase]: [android-google]
[ro.product.first_api_level]: [35]
[ro.board.api_level]: [34]
[ro.serialno]: [ABC123]
[ro.boot.wifimacaddr]: [aa:bb:cc:dd:ee:ff]
"""

CONSISTENT_PROPS = """\
ro.build.fingerprint=Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys
ro.build.id=CL3B.260622.276.R2
ro.build.version.incremental=16560795
ro.build.version.release=17
ro.build.version.security_patch=2026-09-01
ro.build.type=user
ro.build.tags=release-keys
ro.build.keys=release-keys
ro.product.brand=Android
ro.product.name=desktop_system
ro.product.device=desktop
ro.product.model=XPS Googlebook
ro.system.build.fingerprint=Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys
ro.system_ext.build.fingerprint=Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys
ro.product.build.fingerprint=Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys
ro.boot.verifiedbootstate=green
ro.boot.flash.locked=1
ro.debuggable=0
ro.secure=1
ro.adb.secure=1
ro.com.google.clientidbase=android-google
ro.product.first_api_level=35
"""

FAKE_ADB = '''\
#!/usr/bin/env python3
"""Canned adb for the capture test. One serial, FAKESERIAL."""
import sys

args = sys.argv[1:]
if args[:1] == ["devices"]:
    for serial in SERIALS:
        print("List of devices attached" if serial == SERIALS[0] else "")
        print("%s\\tdevice" % serial)
    raise SystemExit(0)
if args[:1] == ["version"]:
    print("Android Debug Bridge version 1.0.41")
    raise SystemExit(0)
if args[:3] != ["-s", "FAKESERIAL", "shell"]:
    print("unexpected adb call: %r" % (args,), file=sys.stderr)
    raise SystemExit(1)
cmd = args[3]
prop = dict(PROPS_ITEMS)
table = {
    "getprop": "\\n".join("[%s]: [%s]" % item for item in prop.items()),
    "id -u": "0",
    "getenforce": "Enforcing",
    "pm list features": "feature:android.hardware.keystore.app_attest_key\\n"
                        "feature:android.software.device_id_attestation\\n"
                        "feature:android.hardware.type.pc",
    "pm list packages -s": "package:com.google.android.gms\\n"
                           "package:com.google.android.gsf\\n"
                           "package:com.android.vending\\n",
    "am get-current-user": "10",
    "cmd user get-main-user": "10",
    "pm path com.android.vending": "package:/product/priv-app/Phonesky/Phonesky.apk",
    "settings get secure android_id": "6dfe250fcb234624",
    "settings get global device_provisioned": "1",
    "settings get secure user_setup_complete": "1",
}
for fragment, output in table.items():
    if cmd == fragment or cmd.startswith(fragment + " "):
        print(output)
        raise SystemExit(0)
if cmd.startswith("sqlite3 ") and "android_id" in cmd:
    print(GSF)
    raise SystemExit(0)
if cmd.startswith("dumpsys package "):
    print("    versionName=25.26.35 (260400-783060121)")
    raise SystemExit(0)
if cmd.startswith("dumpsys account"):
    print("Account {name=owner@example.com, type=com.google}")
    raise SystemExit(0)
if cmd.startswith("dumpsys activity"):
    print("mResumedActivity: ActivityRecord{abc u0 com.android.vending/"
          ".assetbrowser.AssetBrowserActivity t12}")
    raise SystemExit(0)
if cmd.startswith("dumpsys user"):
    print("UserInfo{10:Owner:13} flags=0x10c013")
    raise SystemExit(0)
if cmd.startswith("uiautomator dump"):
    print(UI_XML)
    raise SystemExit(0)
if cmd.startswith("logcat"):
    raise SystemExit(1)
print("")
'''


def write_fixture(directory: Path, name: str, text: str) -> Path:
    path = directory / name
    path.write_text(text)
    return path


class PropParsing(unittest.TestCase):
    def test_getprop_shape_and_redaction(self):
        props = pc.parse_getprop(
            "[ro.serialno]: [ABC123]\n"
            "[ro.boot.wifimacaddr]: [aa:bb:cc:dd:ee:ff]\n"
            "[ro.build.fingerprint]: [Android/desktop_system/desktop:17/"
            "CL3B.260622.276.R2/16560795:user/release-keys]\n"
            "garbage line\n")
        self.assertEqual(props["ro.serialno"], "<redacted>")
        self.assertEqual(props["ro.boot.wifimacaddr"], "<redacted>")
        self.assertIn("desktop_system", props["ro.build.fingerprint"])
        self.assertNotIn("garbage", props)

    def test_prop_file_accepts_two_shapes_and_redacts(self):
        props = pc.parse_prop_file(
            "ro.serialno=ABC123\n"
            "ro.product.model: XPS Googlebook\n"
            "# comment\n")
        self.assertEqual(props["ro.serialno"], "<redacted>")
        self.assertEqual(props["ro.product.model"], "XPS Googlebook")

    def test_fingerprint_parser(self):
        parsed = pc.parse_fingerprint(
            "Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys")
        self.assertEqual(parsed["brand"], "Android")
        self.assertEqual(parsed["name"], "desktop_system")
        self.assertEqual(parsed["device"], "desktop")
        self.assertEqual(parsed["release"], "17")
        self.assertEqual(parsed["incremental"], "16560795")
        self.assertEqual(parsed["type"], "user")
        self.assertEqual(parsed["tags"], "release-keys")
        self.assertIsNone(pc.parse_fingerprint("not a fingerprint"))
        self.assertIsNone(pc.parse_fingerprint(""))

    def test_gsf_forms_cover_both_storages(self):
        decimal = pc.gsf_forms(GSF_DECIMAL)
        self.assertEqual(decimal["hex"], GSF_HEX)
        self.assertEqual(decimal["decimal"], GSF_DECIMAL)
        hexed = pc.gsf_forms(GSF_HEX)
        self.assertEqual(hexed["decimal"], GSF_DECIMAL)
        self.assertIsNone(pc.gsf_forms("0"))
        self.assertIsNone(pc.gsf_forms("not-an-id"))


class IdentityEvaluation(unittest.TestCase):
    def levels(self, evaluation):
        return {finding.key: finding.level for finding in evaluation.findings}

    def test_split_identity_reports_the_app_visible_mismatch(self):
        props = pc.parse_prop_file(R2_PROPS)
        findings = self.levels(pc.evaluate_identity(props))
        # Build fields agree, so only the product identity is at issue.
        self.assertEqual(findings["fingerprint.id"], "pass")
        self.assertEqual(findings["fingerprint.brand"], "fail")
        self.assertEqual(findings["fingerprint.device"], "fail")
        # Partition fingerprints are warnings: a Treble vendor may differ.
        self.assertEqual(findings["product.name"], "warn")
        self.assertEqual(findings["vendor"], "info")
        self.assertEqual(findings["vendor.type"], "pass")

    def test_consistent_identity_has_no_failure(self):
        props = pc.parse_prop_file(CONSISTENT_PROPS)
        evaluation = pc.evaluate_identity(props)
        self.assertEqual(evaluation.count("fail"), 0, evaluation.findings)

    def test_release_field_mismatch_is_a_failure(self):
        props = pc.parse_prop_file(CONSISTENT_PROPS)
        props["ro.build.version.release"] = "16"
        findings = self.levels(pc.evaluate_identity(props))
        self.assertEqual(findings["fingerprint.release"], "fail")

    def test_unparseable_or_missing_fingerprint_is_reported(self):
        props = pc.parse_prop_file("ro.build.id=X\n")
        findings = self.levels(pc.evaluate_identity(props))
        self.assertEqual(findings["ro.build.fingerprint"], "fail")
        props = pc.parse_prop_file("[ro.build.fingerprint]: [nonsense]\n")
        findings = self.levels(pc.evaluate_identity(props))
        self.assertEqual(findings["ro.build.fingerprint"], "fail")


class HardeningEvaluation(unittest.TestCase):
    def levels(self, evaluation):
        return {finding.key: finding.level for finding in evaluation.findings}

    def test_user_release_build_passes(self):
        evaluation = pc.evaluate_hardening(pc.parse_prop_file(CONSISTENT_PROPS))
        self.assertEqual(evaluation.count("fail"), 0, evaluation.findings)
        self.assertEqual(self.levels(evaluation)["ro.boot.verifiedbootstate"], "pass")

    def test_engineering_build_and_unlocked_boot_fail(self):
        props = pc.parse_prop_file(CONSISTENT_PROPS)
        props.update({"ro.build.type": "userdebug", "ro.build.tags": "dev-keys",
                      "ro.debuggable": "1", "ro.boot.verifiedbootstate": "orange",
                      "ro.boot.flash.locked": "0"})
        findings = self.levels(pc.evaluate_hardening(props))
        self.assertEqual(findings["ro.build.type"], "fail")
        self.assertEqual(findings["ro.build.tags"], "fail")
        self.assertEqual(findings["ro.debuggable"], "fail")
        self.assertEqual(findings["ro.boot.verifiedbootstate"], "fail")

    def test_yellow_verified_boot_is_a_warning_not_a_pass(self):
        props = pc.parse_prop_file(R2_PROPS)
        findings = self.levels(pc.evaluate_hardening(props))
        self.assertEqual(findings["ro.boot.verifiedbootstate"], "warn")
        self.assertEqual(findings["ro.boot.flash.locked"], "pass")

    def test_unknown_verified_boot_stays_unknown(self):
        props = pc.parse_prop_file("ro.build.type=user\n")
        findings = self.levels(pc.evaluate_hardening(props))
        self.assertEqual(findings["ro.boot.verifiedbootstate"], "unknown")


class PlatformEvaluation(unittest.TestCase):
    def test_missing_play_store_fails_and_optional_package_warns(self):
        evaluation = pc.evaluate_platform(
            pc.parse_prop_file(CONSISTENT_PROPS), None,
            ["android.hardware.keystore.app_attest_key"],
            {"com.google.android.gms": "25", "com.google.android.gsf": "10"})
        levels = {finding.key: finding.level for finding in evaluation.findings}
        self.assertEqual(levels["package.com.android.vending"], "fail")
        self.assertEqual(levels["feature.android.hardware.keystore.app_attest_key"], "pass")
        self.assertEqual(levels["feature.android.software.device_id_attestation"], "warn")

    def test_licensechecker_is_not_the_play_store(self):
        evaluation = pc.evaluate_platform(
            pc.parse_prop_file(CONSISTENT_PROPS), None, None,
            {"com.google.android.gms": "25", "com.google.android.gsf": "10",
             "com.android.vending": "1.8 (/product/app/LicenseChecker/LicenseChecker.apk)"})
        levels = {finding.key: finding.level for finding in evaluation.findings}
        self.assertEqual(levels["package.com.android.vending"], "fail")

    def test_expect_mismatch_fails(self):
        expect = {"ro.build.version.security_patch": "2026-10-05"}
        evaluation = pc.evaluate_platform(pc.parse_prop_file(CONSISTENT_PROPS), expect,
                                          None, None)
        levels = {finding.key: finding.level for finding in evaluation.findings}
        self.assertEqual(levels["expect.ro.build.version.security_patch"], "fail")

    def test_emulator_is_flagged(self):
        props = pc.parse_prop_file(CONSISTENT_PROPS)
        props["ro.kernel.qemu"] = "1"
        evaluation = pc.evaluate_platform(props, None, None, None)
        self.assertIn("emulator", {finding.key for finding in evaluation.findings})


class IntegrityPrediction(unittest.TestCase):
    def levels(self, evaluation):
        return {finding.key: finding.level for finding in evaluation.findings}

    def test_engineering_build_blocks_basic(self):
        props = pc.parse_prop_file(R2_PROPS)
        props.update({"ro.build.type": "userdebug", "ro.build.tags": "dev-keys",
                      "ro.debuggable": "1"})
        findings = self.levels(pc.evaluate_integrity(props))
        self.assertEqual(findings["play_integrity.basic"], "fail")
        self.assertEqual(findings["play_integrity.strong"], "info")

    def test_yellow_boot_declares_device_and_strong_unreachable(self):
        findings = self.levels(pc.evaluate_integrity(pc.parse_prop_file(R2_PROPS)))
        self.assertEqual(findings["play_integrity.basic"], "pass")
        self.assertEqual(findings["play_integrity.device"], "info")
        self.assertEqual(findings["play_integrity.strong"], "info")
        detail = [finding.detail for finding in
                  pc.evaluate_integrity(pc.parse_prop_file(R2_PROPS)).findings
                  if finding.key == "play_integrity.strong"][0]
        self.assertIn("keybox", detail)

    def test_green_locked_still_requires_measurement(self):
        findings = self.levels(pc.evaluate_integrity(
            pc.parse_prop_file(CONSISTENT_PROPS)))
        self.assertEqual(findings["play_integrity.device"], "unknown")
        self.assertEqual(findings["play_integrity.strong"], "unknown")

    def test_green_locked_is_the_decisive_gate(self):
        props = pc.parse_prop_file(R2_PROPS)
        props.update({"ro.boot.verifiedbootstate": "green",
                      "ro.vendor.build.security_patch": "2025-01-05",
                      "ro.build.date.utc": "1791567402"})
        findings = self.levels(pc.evaluate_integrity(props))
        self.assertEqual(findings["play_integrity.verified_boot"], "pass")
        self.assertEqual(findings["play_integrity.device"], "unknown")
        self.assertEqual(findings["play_integrity.strong"], "unknown")
        # System patch (2026-09-01) is 38 days before the 2026-10-09 build.
        self.assertEqual(findings["play_integrity.patch_level"], "pass")
        # The 2025-01-05 vendor level is stale but reported separately, as on stock.
        self.assertEqual(findings["play_integrity.vendor_patch_level"], "info")

    def test_stale_system_patch_warns_and_missing_date_is_unknown(self):
        props = pc.parse_prop_file(R2_PROPS)
        props.update({"ro.build.version.security_patch": "2025-01-05",
                      "ro.build.date.utc": "1791567402"})
        findings = self.levels(pc.evaluate_integrity(props))
        self.assertEqual(findings["play_integrity.patch_level"], "warn")
        props.pop("ro.build.date.utc")
        findings = self.levels(pc.evaluate_integrity(props))
        self.assertEqual(findings["play_integrity.patch_level"], "unknown")
        self.assertEqual(findings["play_integrity.vendor_patch_level"], "unknown")

    def test_stock_059_baseline_is_green_and_locked(self):
        # Values read from the 12 GB unit's stock capture, 2026-12-25.
        props = pc.parse_prop_file("""
ro.build.fingerprint=Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys
ro.build.id=BP2A.250605.031.A3
ro.build.version.incremental=ZUI_17.5.04.059_260327_ROW
ro.build.version.release=16
ro.build.version.security_patch=2026-03-05
ro.build.date.utc=1774606810
ro.build.type=user
ro.build.tags=release-keys
ro.build.keys=release-keys
ro.product.brand=Lenovo
ro.product.name=TB710FU
ro.product.device=TB710FU
ro.product.model=TB710FU
ro.system.build.fingerprint=Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys
ro.product.build.fingerprint=Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys
ro.system_ext.build.fingerprint=Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys
ro.odm.build.fingerprint=Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys
ro.vendor.build.fingerprint=Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys
ro.vendor.build.security_patch=2025-01-05
ro.boot.verifiedbootstate=green
ro.boot.flash.locked=1
ro.debuggable=0
ro.secure=1
ro.adb.secure=1
""")
        identity = pc.evaluate_identity(props)
        self.assertEqual(identity.count("fail"), 0, identity.findings)
        integrity = self.levels(pc.evaluate_integrity(props))
        self.assertEqual(integrity["play_integrity.basic"], "pass")
        self.assertEqual(integrity["play_integrity.verified_boot"], "pass")
        self.assertEqual(integrity["play_integrity.patch_level"], "pass")
        self.assertEqual(integrity["play_integrity.vendor_patch_level"], "info")
        self.assertEqual(integrity["play_integrity.device"], "unknown")
        self.assertEqual(integrity["play_integrity.strong"], "unknown")

    def test_unreadable_boot_state_stays_unknown(self):
        findings = self.levels(pc.evaluate_integrity(pc.parse_prop_file(
            "ro.build.type=user\nro.build.tags=release-keys\n")))
        self.assertEqual(findings["play_integrity.device"], "unknown")
        self.assertEqual(findings["play_integrity.strong"], "unknown")


class PlayUiClassification(unittest.TestCase):
    def xml(self, *texts, package="com.android.vending"):
        entries = "".join(f'<node text="{text}" package="{package}"/>' for text in texts)
        return f'<hierarchy><node package="{package}">{entries}</node></hierarchy>'

    def test_certified(self):
        state, evidence = pc.classify_play_ui(self.xml("Play Protect certification",
                                                       "Device is certified"))
        self.assertEqual(state, "certified")
        self.assertIn("certified", evidence)

    def test_uncertified_wins_over_certified_word(self):
        state, _ = pc.classify_play_ui(
            self.xml("Device isn't Play Protect certified", "certified"))
        self.assertEqual(state, "uncertified")

    def test_korean_strings(self):
        state, _ = pc.classify_play_ui(self.xml("Play 프로텍트 인증", "기기가 인증됨"))
        self.assertEqual(state, "certified")
        state, _ = pc.classify_play_ui(self.xml("기기가 인증되지 않음"))
        self.assertEqual(state, "uncertified")

    def test_wrong_screen_is_unknown(self):
        state, evidence = pc.classify_play_ui(self.xml("Device is certified",
                                                       package="com.android.settings"))
        self.assertEqual(state, "unknown")
        self.assertIn("not the Play Store", evidence)

    def test_missing_string_is_unknown_with_a_hint(self):
        state, evidence = pc.classify_play_ui(self.xml("Account"))
        self.assertEqual(state, "unknown")
        self.assertIn("Play Protect certification", evidence)


class OfflineCommandLine(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.props = write_fixture(self.root, "props.txt", CONSISTENT_PROPS)

    def run_script(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *map(str, args)],
                              capture_output=True, text=True)

    def test_consistent_props_exit_zero(self):
        result = self.run_script("check", "--props", self.props, "--quiet")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("FAIL", result.stdout)

    def test_split_identity_exits_two(self):
        props = write_fixture(self.root, "r2.props", R2_PROPS)
        result = self.run_script("check", "--props", props, "--quiet")
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("FAIL", result.stdout)

    def test_expect_drift_exits_two_and_writes_json(self):
        expect = write_fixture(self.root, "expect.props",
                               "ro.build.version.security_patch=2026-10-05\n")
        out = self.root / "result.json"
        result = self.run_script("check", "--props", self.props,
                                 "--expect", expect, "--out", out, "--quiet")
        self.assertEqual(result.returncode, 2)
        payload = json.loads(out.read_text())
        self.assertEqual(payload["schema"], pc.SCHEMA)
        self.assertTrue(any(finding["key"].startswith("expect.")
                            for finding in payload["findings"]))

    def test_missing_input_is_a_tool_error(self):
        result = self.run_script("check")
        self.assertEqual(result.returncode, 1)
        self.assertIn("--props", result.stderr)


class RegistrationCommand(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def run_script(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *map(str, args)],
                              capture_output=True, text=True)

    def test_prints_steps_and_normalizes_the_id(self):
        result = self.run_script("register", "--gsf-id", GSF_DECIMAL)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(GSF_HEX, result.stdout)
        self.assertIn(pc.UNCAUGHT_URL, result.stdout)
        self.assertIn("Play Integrity", result.stdout)

    def test_rejects_a_malformed_id(self):
        result = self.run_script("register", "--gsf-id", "xyz")
        self.assertEqual(result.returncode, 1)
        self.assertIn("GSF ID", result.stderr)


class CaptureWithFakeAdb(unittest.TestCase):
    UI_XML = ('<hierarchy><node package="com.android.vending">'
              '<node text="Device is certified" package="com.android.vending"/>'
              "</node></hierarchy>")

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.props = pc.parse_prop_file(R2_PROPS)
        self.out = self.root / "capture"
        self.adb = self.make_adb("FAKESERIAL")

    def make_adb(self, *serials):
        body = (FAKE_ADB
                .replace("SERIALS", repr(list(serials)))
                .replace("PROPS_ITEMS", json.dumps(list(self.props.items())))
                .replace("UI_XML", json.dumps(self.UI_XML))
                .replace("GSF", json.dumps(GSF_DECIMAL)))
        path = self.root / ("adb-" + "-".join(serials))
        path.write_text(body)
        path.chmod(path.stat().st_mode | stat.S_IXUSR)
        return path

    def capture(self, *extra):
        return subprocess.run(
            [sys.executable, str(SCRIPT), "capture", "--adb", str(self.adb),
             "--serial", "FAKESERIAL", "--out", str(self.out), *extra],
            capture_output=True, text=True)

    def test_capture_end_to_end(self):
        result = self.capture("--allow-root", "--ui-dump")
        self.assertIn(result.returncode, (0, 2), result.stdout + result.stderr)
        capture = json.loads((self.out / "capture.json").read_text())
        self.assertEqual(capture["schema"], pc.SCHEMA)
        self.assertEqual(capture["transport"], "usb")
        self.assertEqual(capture["ui"]["state"], "certified")
        self.assertEqual(capture["gsf"]["stored_form"], "decimal")
        self.assertEqual(capture["packages"]["com.google.android.gms"], "25.26.35")
        self.assertIn("Phonesky", capture["packages"]["com.android.vending"])
        self.assertTrue(capture["findings"])

        # No raw identifier leaves in the published artifacts.
        self.assertNotIn("FAKESERIAL", (self.out / "capture.json").read_text())
        self.assertNotIn(GSF_HEX, (self.out / "capture.json").read_text())
        self.assertNotIn(GSF_HEX, (self.out / "report.md").read_text())
        self.assertNotIn("owner@example.com", (self.out / "report.md").read_text())
        self.assertIn("[ro.serialno]: [<redacted>]",
                      (self.out / "raw/getprop.txt").read_text())

        private = self.out / "private/gsf-id.txt"
        self.assertEqual(private.read_text().strip(), GSF_HEX)
        self.assertEqual(stat.S_IMODE(private.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(private.parent.stat().st_mode), 0o700)

        report = (self.out / "report.md").read_text()
        self.assertIn("not_certification_consistent", report)
        self.assertIn("Next steps", report)
        self.assertIn("unify the identity", report.lower())

    def test_capture_without_root_stays_unknown(self):
        result = self.capture()
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        capture = json.loads((self.out / "capture.json").read_text())
        self.assertEqual(capture["gsf"]["status"], "skipped")
        self.assertFalse((self.out / "private/gsf-id.txt").exists())
        self.assertEqual(capture["ui"]["state"], "unknown")

    def test_no_second_device_is_never_guessed(self):
        fake = self.make_adb("FAKESERIAL", "OTHERSERIAL")
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "capture", "--adb", str(fake),
             "--out", str(self.out)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertIn("--serial", result.stderr)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()

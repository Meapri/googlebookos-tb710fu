# TB710FU Settings Developer Options Crash Fix Candidates

Root cause & full R2 forensic audit: [`docs/opt-settings-crash.md`](../../../../docs/opt-settings-crash.md).

## Patches (mutually exclusive — pick ONE)

1. **`disable-debuggable-prop.patch` (Recommended / Primary)**
   - Target: `/system_ext/etc/build.prop` (R2 SHA-256: `68dd19cbc606f041a7ca906ff95948a25b77d1dc1d0d048e8702a0e16162b3c9`)
   - Action: Removes the trailing `ro.debuggable=1` override appended after `# end of file`, restoring `/system/build.prop:72` (`ro.debuggable=0`).
   - Effect: Disables `AbstractLogpersistPreferenceController` (`isAvailable()` checks only `ro.debuggable == "1"`), eliminating both Crash A and Crash B, activating `gb-adb-boot-debug.rc` for normal authenticated USB debugging (`ro.adb.secure=1`), and fixing the `ro.debuggable=1` Play Integrity hardening failure. Zero regressions for Linux Terminal, AVF, virglrenderer, or normal `adb`.

2. **`fallback-selinux-logpersist.patch` (Fallback — ONLY if `ro.debuggable=1` must stay enabled)**
   - Target: `/system_ext/etc/selinux/system_ext_sepolicy.cil` (R2 SHA-256: `f7e29b9c4168343a45f7b8e09c3c7817be073f71426c6224a386ef5b259836ee`)
   - Action: Grants `(allow system_app logpersistd_logging_prop (property_service (set)))`.
   - Verified with `secilc -m -M true -G -c 30` against R2's full CIL set: **0 new `neverallow` violations**, clean runtime compilation (`-N`).
   - Caveat: Keeps `ro.debuggable=1` (fails Play Integrity hardening, keeps `gb-adb-boot-debug.rc` inactive, and exposes a non-functional persistent-logging UI entry since `logcatd.rc` is absent in this `user` build). Do NOT apply alongside `disable-debuggable-prop.patch`.

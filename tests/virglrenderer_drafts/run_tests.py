#!/usr/bin/env python3
"""Offline, compiler-backed TB710FU bridge regression tests (no device)."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
VIRGL = ROOT / "patches/tb710fu/virglrenderer"
CUBE = ROOT / "patches/tb710fu/vulkan-tools"
PLATFORM = (
    "allocation-boundary-and-fd-cleanup", "android-gbm-format-conversion",
    "android-udmabuf-feature", "bounded-native-allocation-diagnostics",
    "explicit-guest-vram-policy", "explicit-private-vulkan-loader",
)
D93 = ("android-image-layout-diagnostics", "android-image-opaque-formats",
       "android-image-swapchain-budget", "android-image-state-diagnostics",
       "android-image-backing-budget")
DRAFTS = ("draft-resize-linear-preservation", "draft-bridge-reclaim-and-recovery",
          "draft-import-refusal-containment", "draft-suspend-context-recovery")
HEADER = "src/gb_android_image_bridge.h"
LIFECYCLE = (
    "rapid_resize_late_fence", "late_fence_recovers", "device_lost_is_reclaimed",
    "unproven_stays_quarantined", "poll_eintr", "slow_producer", "sync_export_failure",
    "submit_out_of_memory", "submit_device_lost", "concurrent_reapers", "deferred_import",
    "allocation_failure_retries", "permanent_refusal",
)
RECOVERY = ("wake_reimport", "wake_pending", "wake_close_pending", "wake_refusal",
            "allocation_backoff", "idle_device_reuse", "idle_device_reset", "idle_lost_excluded")
SHARED_SCENES = (
    "healthy", "invalid", "proof", "exhaustion", "late", "lost",
    "egl_lost", "dead_context", "reset_status", "recreate_retry", "wake_pending",
    "lost_during_import", "wake_cycles",
)
MESA_CASES = (*SHARED_SCENES, "subcontext_bind")
E2E = (
    *SHARED_SCENES, "opt_out", "gl_lost", "bind_retry", "storage_retry", "benign_unbind",
    "five_textures", "invalid_command", "bad_context", "egl_alloc_retry", "unsupported_state",
)


def check_hash(path, expected):
    actual = hashlib.sha256(path.read_bytes()).hexdigest()
    if actual != expected:
        raise ValueError(f"{path}: expected SHA-256 {expected}, got {actual}")


def manifest(folder, name):
    data = json.loads((folder / f"{name}.json").read_text())
    check_hash(folder / f"{name}.patch", data["patch_sha256"])
    if "files" not in data:
        if "path" in data:
            data["files"] = [{key: data[key] for key in ("path", "sha256", "result_sha256")}]
        else:
            data["files"] = [dict(path=data["base_file"], sha256=data["base_sha256"],
                                  result_sha256=data["result_sha256"])]
    # The first platform manifests use paths relative to the artifact checkout.
    for entry in data["files"]:
        name = entry["path"].split("/external/virglrenderer/", 1)[-1]
        if Path(name).is_absolute() or ".." in Path(name).parts:
            raise ValueError(f"unexpected manifest path {name}")
        entry["path"] = name
    return data


def apply(work, folder, name, *, reverse=False, only=None):
    entries = [x for x in manifest(folder, name)["files"] if only is None or x["path"] == only]
    if not entries:
        raise ValueError(f"{name}: no files selected")
    before, after = ("result_sha256", "sha256") if reverse else ("sha256", "result_sha256")
    for entry in entries:
        check_hash(work / entry["path"], entry[before])
    # Prevent git from treating this temporary directory as a checkout subdirectory.
    env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
    cmd = ["git", "apply"]
    if not name.startswith("draft-"):
        cmd.append("--unidiff-zero")  # Historical zero-context patches.
    if reverse:
        cmd.append("--reverse")
    if only:
        cmd.append("--include=" + only)
    patch = folder / (name + ".patch")
    for flags in (["--check"], []):
        subprocess.run([*cmd, *flags, patch], cwd=work, env=env, check=True, timeout=15)
    for entry in entries:
        check_hash(work / entry["path"], entry[after])


def bridge_headers(tree):
    for entry in manifest(VIRGL, "android-image-bridge")["payloads"]:
        source = VIRGL / entry["input"]
        check_hash(source, entry["sha256"])
        shutil.copyfile(source, tree / entry["path"])


def materialize_d93(work, repo):
    """Read the pinned commit, leaving the caller's branch, files and index untouched."""
    d93 = work / "d93"
    revision = manifest(VIRGL, "android-image-bridge")["revision"]
    # Forbid a partial clone from silently fetching absent tree/blob objects.
    env = dict(os.environ, GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="", GIT_OPTIONAL_LOCKS="0")
    with tempfile.TemporaryFile(dir=work) as stream:
        subprocess.run(["git", "-C", repo, "archive", "--format=tar", revision,
                        "Android.bp", "src", "tests", "prebuilt-intermediates"],
                       stdout=stream, check=True, env=env, timeout=60)
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r:") as archive:
            for entry in archive:
                if not entry.isfile():  # no symlinks or special files
                    continue
                name = Path(entry.name)
                if name.is_absolute() or ".." in name.parts:
                    raise ValueError(f"unexpected archive path {name}")
                dest = d93 / name
                dest.parent.mkdir(exist_ok=True, parents=True)
                with archive.extractfile(entry) as src, dest.open("xb") as out:
                    shutil.copyfileobj(src, out)
    bridge_headers(d93)
    for name in (*PLATFORM, "android-image-bridge", *D93):
        apply(d93, VIRGL, name)
    print(f"PASS D93 reconstruction from {revision}", flush=True)
    return d93


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError("unexpected mock or source layout at " + repr(old))
    return text.replace(old, new)


def stage_mock(work, *, multi=False):
    """Reuse the fixture's Vulkan/AHB dispatch. Only its test double is instrumented."""
    source = (ROOT / "tests/fixtures/android_image_bridge_mock.c").read_text()
    source = source[:source.index("#undef MOCK_PROC") + len("#undef MOCK_PROC")]
    source = replace_once(source, "#define _GNU_SOURCE", "")
    source = replace_once(source, "if (!successful_imports) return -1;",
                          "if (!successful_imports || ahb_fails) return -1;")
    source = replace_once(source, "ns==2000000000ull", "ns==expected_wait_ns")
    source = replace_once(source, "static unsigned unloads;", """
#ifdef GB_IMAGE_WAIT_NS
#define expected_wait_ns 4000000ull
#else
#define expected_wait_ns 2000000000ull
#endif
static unsigned unloads;""")
    if multi:
        # A command buffer belongs to one destination image. Keep layout and
        # submission history per handle even with 16 overlapping generations.
        source = replace_once(source, "static VkResult status=VK_NOT_READY,wait_result=VK_SUCCESS;",
                              """static bool gpu_done=true, gpu_lost, queued[8192];
static unsigned first_use[8192];
static unsigned index_of(uintptr_t id) { assert(id && id < 8192); return (unsigned)id; }""")
        source = replace_once(source, "(void)f;return status;", """
   if (gpu_lost) return VK_ERROR_DEVICE_LOST;
   return queued[index_of((uintptr_t)f)] && gpu_done ? VK_SUCCESS : VK_NOT_READY;""")
        source = replace_once(source, "resets++;status=VK_NOT_READY;",
                              "resets++;queued[index_of((uintptr_t)*f)]=false;")
        source = replace_once(source, "begins++;return VK_SUCCESS;",
                              "begins=++first_use[index_of((uintptr_t)c)];return VK_SUCCESS;")
        source = replace_once(source, "submits++;return VK_SUCCESS;",
                              "submits++;queued[index_of((uintptr_t)f)]=true;return VK_SUCCESS;")
        source = replace_once(source, "if (wait_result==VK_SUCCESS) status=VK_SUCCESS;return wait_result;",
                              "return gpu_lost ? VK_ERROR_DEVICE_LOST : gpu_done ? VK_SUCCESS : VK_TIMEOUT;")
    (work / "gpu_mock.inc").write_text(source + "\n")


def d93_fragments(full=None):
    """Apply only hunks with exact preimages in the pinned D93 excerpts."""
    raw = (HERE / "d93.inc").read_text()
    parts = re.split(r"/\* D93 (\w+\.c) (\d+)-(\d+) \*/\n", raw)
    excerpts = {}
    for index in range(1, len(parts), 4):
        name, first, last, text = parts[index:index + 4]
        text = text.rstrip("\n") + "\n"
        if full:
            original = (full / "src" / name).read_text().splitlines(keepends=True)
            if text != "".join(original[int(first)-1:int(last)]):
                raise ValueError(f"D93 excerpt drift: {name}:{first}-{last}")
        excerpts.setdefault(name, []).append(text)
    for draft in DRAFTS:
        manifest(VIRGL, draft)
        patch = (VIRGL / (draft + ".patch")).read_text()
        for change in re.split(r"(?m)^--- a/src/", patch)[1:]:
            filename = change.splitlines()[0]
            for hunk in re.split(r"(?m)^@@ .*?@@[^\n]*\n", change)[1:]:
                lines = hunk.splitlines(keepends=True)
                old = "".join(line[1:] for line in lines if line.startswith((" ", "-")))
                new = "".join(line[1:] for line in lines if line.startswith((" ", "+")))
                for i, text in enumerate(excerpts.get(filename, [])):
                    if old in text:
                        excerpts[filename][i] = replace_once(text, old, new)
    return excerpts


def stage_decoder(work, fragments, full=None):
    # The same functions are byte-compared with the complete git-applied
    # source when --d93 is supplied. Only GL object storage is mocked here.
    functions = {
        "vrend_winsys_egl.c": (
            "virgl_egl_recovery_enabled", "virgl_egl_context_lost", "virgl_egl_mark_lost",
            "virgl_egl_context_alive", "virgl_egl_recovery_complete", "virgl_egl_make_context_current",
            "virgl_egl_get_current_context", "virgl_egl_android_bridge_open",
            "virgl_egl_android_bridge_refresh", "virgl_egl_android_bridge_invalidate",
            "virgl_egl_android_bridge_refuse", "virgl_egl_android_bridge_destroy",
            "virgl_egl_image_destroy"),
        "vrend_renderer.c": (
            "gb_android_effective_modifier", "vrend_context_lost", "gb_release_images",
            "gb_bind_candidate", "gb_recreate_group", "vrend_recover_context",
            "vrend_finish_context_switch", "vrend_hw_switch_context", "vrend_prepare_context",
            "vrend_check_no_error", "gb_android_attach_image", "gb_android_resource_read",
            "gb_android_framebuffer_writable", "gb_android_shader_reads"),
        "vrend_decode.c": ("vrend_decode_ctx_submit_cmd",),
    }
    output = []
    for file, names in functions.items():
        source = "\n".join(fragments[file])
        for name in names:
            match = re.search(r"^[a-z][^\n;]*[ *]" + name + r"\([^;]*?\n\{\n.*?^\}\n",
                              source, re.M | re.S)
            if not match:
                raise ValueError(f"missing {file}:{name}")
            body = match[0]
            if full and body not in (full / "src" / file).read_text():
                raise ValueError(f"partial hunk application in {file}:{name}")
            output.append(body)
    source = "\n".join(output)
    source = source.replace("#if defined(__ANDROID__) && defined(__aarch64__) && defined(ENABLE_VULKAN_DLOAD)",
                            "#if 1 /* mock GPU */")
    (work / "decoder.inc").write_text(source)


def compile_test(work, name, *, sanitize=False):
    command = [os.environ.get("CC", "cc"), "-std=gnu11", "-Wall", "-Wextra", "-Werror",
               "-fno-omit-frame-pointer", "-g", "-pthread",
               "-I" + str(work), "-I" + str(work / "src"), "-I" + str(HERE / "include")]
    if sanitize:
        command.extend(["-fsanitize=address,undefined", "-fno-sanitize-recover=all"])
    subprocess.run([*command, HERE / f"{name}.c", "-o", work / name],
                   cwd=work, check=True, timeout=60)


def run_cases(work, name, cases):
    for case in cases:
        result = subprocess.run([work / name, case], cwd=work, timeout=20, check=False,
                                stdout=subprocess.PIPE, text=True)
        if result.returncode or result.stdout.strip() != f"PASS {case}":
            raise RuntimeError(f"{name}/{case}: exit {result.returncode} {result.stdout}")
        print(f"PASS {name}/{case}", flush=True)


def round_trip(work, folder, drafts):
    for reverse in (False, True, False):
        for draft in reversed(drafts) if reverse else drafts:
            apply(work, folder, draft, reverse=reverse)
    print(f"PASS apply/reverse/reapply {drafts[-1]}", flush=True)


def run_mesa(work, full, d93, sanitize):
    """Build the Android.bp source list locally, substituting only the test winsys hooks."""
    from concurrent.futures import ThreadPoolExecutor

    bp = (d93 / "Android.bp").read_text().split("cc_library {", 1)[1]

    def entries(field):
        block = re.search(r"\b" + field + r":\s*\[(.*?)\]", bp, re.S)[1]
        return re.findall(r'"([^"]+)"', re.sub(r"//.*", "", block))

    def path(item):
        return (full if item.split("/")[0] == "src" else d93) / item

    sources = [path(item) for item in entries("srcs") if item.endswith(".c")]
    winsys = full / "src/vrend_winsys_egl.c"
    if winsys not in sources or (full / "src/vrend_decode.c") not in sources:
        raise ValueError("missing Android.bp renderer sources")
    code = winsys.read_text()
    code = replace_once(code, '#include "gb_android_image_bridge.h"', '#include "bridge.h"')
    code = code.replace("#if defined(__ANDROID__) && defined(__aarch64__) && defined(ENABLE_VULKAN_DLOAD)",
                        "#if 1 /* mock GPU */")
    code = replace_once(code, "return !has_bit(egl->extension_bits,EGL_EXT_IMAGE_DMA_BUF_IMPORT);",
                        "return true;")
    code = replace_once(code, "virgl_has_egl_khr_gl_colorspace(egl)", "(1)")
    code = code.replace('"EGL_ANDROID_image_native_buffer"', '"EGL_KHR_image_base"')
    code = code.replace('"EGL_ANDROID_get_native_client_buffer"', '"EGL_KHR_image_base"')
    # Independent of the driver exposing the extension, inject a real callback
    # through the production eglGetProcAddress branch.
    code = replace_once(code, 'epoxy_has_gl_extension("GL_KHR_robustness")', "(1)")
    winsys.write_text(code)
    flags = [os.environ.get("CC", "cc"), "-std=gnu17", "-g", "-fno-omit-frame-pointer",
             "-DHAVE_CONFIG_H", "-include", d93 / "prebuilt-intermediates/config.h",
             "-DHAVE_MEMFD_CREATE=1", "-fPIC",
             *["-I" + str(path(inc)) for inc in entries("local_include_dirs")],
             "-I/usr/include/libdrm", "-I" + str(HERE / "mesa"), "-I" + str(HERE), "-I" + str(work), "-I" + str(d93 / "tests")]
    if sanitize:
        flags += ["-fsanitize=address,undefined", "-fno-sanitize-recover=all"]
    test_files = [HERE / "mesa/scene.c", HERE / "mesa/proof.c", d93 / "tests/testvirgl.c",
                  d93 / "tests/testvirgl_encode.c"]

    def build(entry):
        index, source = entry
        obj = work / f"obj-{index}.o"
        # Use the release renderer with assertions enabled in all test doubles,
        # the instrumented winsys and the actual scene/readback checks.
        extra = [] if source == winsys or source in test_files else ["-DNDEBUG"]
        subprocess.run([*flags, *extra, "-c", source, "-o", obj], cwd=work, check=True, timeout=120)
        return obj

    with ThreadPoolExecutor(max_workers=4) as pool:
        objects = list(pool.map(build, enumerate(sources + test_files)))
    binary = work / "scene"
    subprocess.run([*flags, *objects, "-o", binary, "-lepoxy", "-ldrm", "-lm", "-ldl",
                    "-lpthread", "-lrt"], cwd=work, check=True, timeout=60)
    env = dict(os.environ, LIBGL_ALWAYS_SOFTWARE="1", GALLIUM_DRIVER="llvmpipe", EGL_PLATFORM="surfaceless",
               MESA_SHADER_CACHE_DISABLE="true")
    if sanitize:
        # Mesa and libdrm have process-lifetime allocations. The scene checks
        # all bridge allocations, native images, slots, charges and fd deltas.
        env["ASAN_OPTIONS"] = env.get("ASAN_OPTIONS", "") + ":detect_leaks=0"
    # This test needs the real Venus structs and export implementation. It
    # includes two source files for their private layout-recording helper.
    venus = work / "venus"
    rest = [obj for src, obj in zip(sources, objects)
            if src.name not in ("vkr_image.c", "vkr_device_memory.c")]
    subprocess.run([*flags, HERE / "mesa/venus.c", *rest, "-o", venus, "-lepoxy", "-ldrm",
                    "-lm", "-ldl", "-lpthread", "-lrt"], cwd=work, check=True, timeout=60)
    subprocess.run([venus], cwd=work, check=True, timeout=20)
    for case in MESA_CASES:
        result = subprocess.run([binary, case], env=env, cwd=work, timeout=30, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        if result.returncode or not result.stdout.rstrip().endswith("PASS " + case):
            raise RuntimeError(f"llvmpipe/{case} exited {result.returncode}\n{result.stdout}")
        print(f"PASS llvmpipe/{case}", flush=True)


CUBE_STACK = ("owned-resize-diagnostic", "owned-fixed-window", "owned-soak-window",
              "draft-rapid-resize-resume-diagnostic")
RAPID = ("sequence", "modes", "stale_configure", "no_replacement", "no_present",
         "wrong_extent", "unacknowledged", "bounds")


def stage_rapid(work, original):
    """The entire helper block is added in the first, zero-context patch.
    Apply later hunks at their recorded line offsets, checking each preimage.
    No Vulkan SDK, Wayland, downloaded source or device is needed.
    """
    start = 0
    lines = []
    for name in CUBE_STACK:
        manifest(CUBE, name)
        patch = (CUBE / f"{name}.patch").read_text()
        hunks = list(re.finditer(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,\d+)? @@[^\n]*\n", patch, re.M))
        for i in reversed(range(len(hunks))):
            h = hunks[i]
            body = patch[h.end():hunks[i+1].start() if i+1 < len(hunks) else None]
            add = [line[1:] for line in body.splitlines(True) if line[0] in " +"]
            if name == CUBE_STACK[0]:
                if "GB_OWNED_RESIZE_HELPERS_BEGIN" in body:
                    start = int(h[3])
                    lines = add
                continue
            old = [line[1:] for line in body.splitlines(True) if line[0] in " -"]
            at = int(h[1]) - start + (not old)
            if at < 0:
                start += len(add) - len(old)
            elif at + len(old) <= len(lines):
                if lines[at:at+len(old)] != old:
                    raise ValueError(f"cube helper preimage mismatch in {name} at {h[1]}")
                lines[at:at+len(old)] = add
    helpers = "".join(lines)
    helpers = helpers[helpers.index("struct gb_owned_resize_state {"):helpers.index("/* GB_OWNED_RESIZE_HELPERS_END")]
    (work / "rapid.inc").write_text(helpers)
    if original:
        folder = work / "cube"
        folder.mkdir()
        shutil.copyfile(original, folder / "cube.c")
        round_trip(folder, CUBE, CUBE_STACK)
        if helpers not in (folder / "cube.c").read_text():
            raise ValueError("offline cube helpers differ from the applied source")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sanitize", action="store_true", help="build with ASan and UBSan")
    inputs = parser.add_mutually_exclusive_group()
    inputs.add_argument("--d93", type=Path, help="verify the full patch stack on a local D93 copy")
    inputs.add_argument("--virgl-repo", type=Path,
                        help="reconstruct D93 offline from a local virglrenderer Git repository")
    parser.add_argument("--llvmpipe", action="store_true", help="also run actual GLES readback (Linux, requires --d93 or --virgl-repo)")
    parser.add_argument("--cube-source", type=Path, help="also round-trip the full v1.4.304 cube.c stack")
    args = parser.parse_args()
    if args.llvmpipe and not (args.d93 or args.virgl_repo):
        parser.error("--llvmpipe requires --d93 or --virgl-repo")
    if args.d93:
        args.d93 = args.d93.resolve()
    with tempfile.TemporaryDirectory(prefix="gb-drafts-") as tmp:
        work = Path(tmp).resolve()
        (work / "src").mkdir()
        bridge_headers(work)
        if args.virgl_repo:
            args.d93 = materialize_d93(work, args.virgl_repo.resolve())
        for name in (*D93, *DRAFTS[1:3]):
            apply(work, VIRGL, name, only=HEADER)
        stage_mock(work)
        compile_test(work, "lifecycle", sanitize=args.sanitize)
        print("Drafts 1–3", flush=True)
        run_cases(work, "lifecycle", LIFECYCLE)
        for reverse in (False, True, False):
            apply(work, VIRGL, DRAFTS[-1], only=HEADER, reverse=reverse)
        print("Drafts 1–4", flush=True)
        compile_test(work, "lifecycle", sanitize=args.sanitize)
        run_cases(work, "lifecycle", LIFECYCLE + RECOVERY)

        full = None
        fragments = d93_fragments(args.d93)
        if args.d93:
            full = work / "renderer"
            shutil.copytree(args.d93 / "src", full / "src")
            round_trip(full, VIRGL, DRAFTS)
        stage_mock(work, multi=True)
        stage_decoder(work, fragments, full)
        compile_test(work, "e2e", sanitize=args.sanitize)
        run_cases(work, "e2e", E2E)
        stage_rapid(work, args.cube_source)
        compile_test(work, "rapid", sanitize=args.sanitize)
        run_cases(work, "rapid", RAPID)
        subprocess.run([sys.executable, "-B", HERE / "controller_test.py"], cwd=work, check=True, timeout=60)
        if args.llvmpipe:
            run_mesa(work, full, args.d93, args.sanitize)
    print(f"PASS drafts 1–3 ({len(LIFECYCLE)} lifecycle), drafts 1–4 "
          f"({len(LIFECYCLE) + len(RECOVERY)} lifecycle, {len(E2E)} mock scenes), "
          f"{len(RAPID)} rapid-resize cases and host controller tests")
    if args.llvmpipe:
        print(f"PASS Venus layout proof and {len(MESA_CASES)} llvmpipe scenes")


if __name__ == "__main__":
    main()

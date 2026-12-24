#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
# Subprocess adapter to B. Kerler's GPLv3 EDL client. See third_party/edl-bridge.
"""Private JSON protocol for gb-install. No arbitrary XML, erase or slot commands."""
import ctypes
import json
import os
from pathlib import Path
import platform
import re
import runpy
import sys

# Homebrew prefixes: Apple Silicon, then Intel (also used under Rosetta).
HOMEBREW_PREFIXES = ("/opt/homebrew", "/usr/local")
MIN_CLIENT_PYTHON = (3, 10)  # requires-python of the pinned EDL client.
MAX_CONNECT_FAILURES = 10  # The client retries about once per second, forever.


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def describe_python():
    return f"{platform.machine()} Python {platform.python_version()} ({sys.executable})"


def libusb_problem(path):
    """Why this process cannot use a library, or None. Loading it is the only
    reliable architecture check: Homebrew's library must match Python, not macOS."""
    try:
        library = ctypes.CDLL(path)
    except OSError as error:
        return (str(error).splitlines() or ["load failed"])[0][:400]
    return None if hasattr(library, "libusb_init") else "not a libusb-1.0 library"


def find_backend(get_backend, explicit=None, system=sys.platform, machine=None):
    """An explicit library is used or refused, never replaced by another one.
    macOS otherwise tries absolute Homebrew paths: SIP strips DYLD_* variables
    from /bin/sh and Apple's Python, and only some Pythons search Homebrew."""
    if explicit:
        path = os.path.abspath(explicit) if os.path.isfile(explicit) else explicit
        problem = libusb_problem(path)
        require(problem is None, f"--libusb {explicit} is unusable by {describe_python()}: {problem}")
        backend = get_backend(find_library=lambda _: path)
        require(backend is not None, f"--libusb {explicit} could not be initialized")
        return backend
    tried = []
    if system == "darwin":
        prefixes = HOMEBREW_PREFIXES
        if (machine or platform.machine()) == "x86_64":
            prefixes = prefixes[::-1]
        for prefix in prefixes:
            path = f"{prefix}/lib/libusb-1.0.dylib"
            problem = libusb_problem(path) if os.path.isfile(path) else "not installed"
            if problem is None:
                backend = get_backend(find_library=lambda _, path=path: path)
                if backend is not None:
                    return backend
                problem = "could not be initialized"
            tried.append(f"\n  {path}: {problem}")
    backend = get_backend()
    hint = ("; run 'brew install libusb' with a Homebrew matching Python's architecture, or supply --libusb"
            if system == "darwin" else "; install it or supply --libusb")
    require(backend is not None, f"libusb-1.0 unavailable to {describe_python()}{hint}" + "".join(tried))
    return backend


def missing_dependency(error, client):
    """Explain an import failure. The client's fallback imports hide the first one."""
    while isinstance(error.__context__, ImportError):
        error = error.__context__
    windows = os.name == "nt"
    python = r"edl-python\Scripts\python.exe" if windows else "edl-python/bin/python"
    message = f"{describe_python()} cannot import the EDL client's dependencies: {error}\n"
    needed = ".".join(map(str, MIN_CLIENT_PYTHON))
    if sys.version_info < MIN_CLIENT_PYTHON:
        message += (f"The EDL client needs Python {needed} or newer"
                    + ("; Apple's python3 is older, so use for example 'brew install python'.\n"
                       if sys.platform == "darwin" else ".\n"))
    return message + (
        f"With Python {needed} or newer, create an environment and pass it with --python:\n"
        f"  {'python' if windows else 'python3'} -m venv edl-python\n"
        f"  {python} -m pip install -r \"{Path(client) / 'requirements.txt'}\"\n"
        f"  gb-install ... --python {python}\n"
        "Packages from 'pip install --user' are ignored because the bridge runs isolated.")


def storage_identity(fh):
    result = fh.cmd_getstorageinfo()
    require(result and len(result) == 2, "missing UFS storage report")
    text, response = result
    require(response and response.resp and isinstance(text, str), "storage report NACK")
    info = json.loads(text.removeprefix("INFO:").strip())["storage_info"]
    identity = {
        "serial": str(info["serial_num"]),
        "sector_bytes": int(info["page_size"]),
        "luns": int(info["num_physical"]),
        "memory": str(info["mem_type"]).lower(),
        "product": str(info["prod_name"]),
    }
    require(identity["memory"] == "ufs" and identity["sector_bytes"] == 4096
            and 1 <= identity["luns"] <= 8 and identity["serial"] not in ("", "0"),
            "unsupported or unidentified storage")
    require(fh.cfg.SECTOR_SIZE_IN_BYTES == 4096, "configured sector size differs")
    return identity


def digest(fh, lun, start, sectors):
    xml = ('<?xml version="1.0"?><data><getsha256digest '
           f'SECTOR_SIZE_IN_BYTES="4096" physical_partition_number="{lun}" '
           f'start_sector="{start}" num_partition_sectors="{sectors}"/></data>')
    result = fh.xmlsend(xml)
    require(result.resp, "device digest NACK")
    text = "\n".join(result.log or [])
    if isinstance(result.data, (str, bytes)):
        text += "\n" + (result.data.decode("utf-8", "replace")
                          if isinstance(result.data, bytes) else result.data)
    hashes = set(x.lower() for x in re.findall(r"(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])", text))
    require(len(hashes) == 1, "missing or ambiguous device SHA-256 digest")
    return hashes.pop()


def perform(fh, request):
    """Called only after Sahara + configure. Also exercised without USB by tests."""
    fh.modules = None  # Never run vendor write hooks or bootloader-modifying modules.
    identity = storage_identity(fh)
    op = request["operation"]
    if op == "probe":
        return {"identity": identity}
    require(identity["serial"] == request["serial"], "wrong UFS storage serial; no operation sent")
    if op == "reset":
        require(fh.cmd_reset("reset"), "reset NACK")
        return {"identity": identity}
    lun, start, sectors = (request[k] for k in ("lun", "start_sector", "sectors"))
    require(all(type(x) is int for x in (lun, start, sectors))
            and 0 <= lun < identity["luns"] and 0 <= start < 2**40
            and 0 < sectors <= 2**32 and start + sectors < 2**40, "invalid sector range")
    if op == "read":
        require(sectors * 4096 <= 128 * 1024**2, "readback exceeds bound")
        path = Path(request["path"])
        require(not path.exists(), "readback destination already exists")
        require(fh.cmd_read(lun, start, sectors, str(path), display=False), "read NACK")
        require(path.is_file() and path.stat().st_size == sectors * 4096, "short readback")
        return {"identity": identity}
    if op == "digest":
        return {"identity": identity, "sha256": digest(fh, lun, start, sectors)}
    require(op == "program", "unsupported operation")
    path = Path(request["path"])
    require(path.is_file() and not path.is_symlink() and path.stat().st_size == sectors * 4096,
            "program input is not the exact aligned raw range")
    with path.open("rb") as source:
        require(source.read(4) != b"\x3a\xff\x26\xed", "sparse program input is forbidden")
    require(fh.cmd_program(lun, start, str(path), display=False), "program final NACK")
    # Do not report a completed write without a matching device-side digest.
    actual = digest(fh, lun, start, sectors)
    require(actual == request["sha256"], "post-program device SHA-256 mismatch")
    return {"identity": identity, "sha256": actual}


def guarded_xmlsend(original, fh, data, skipresponse=False):
    encoded = data if isinstance(data, bytes) else data.encode("utf-8")
    previous_read = fh.cdc.read
    if b"<getsha256digest " in encoded:
        def read(length=None, timeout=-1):
            return previous_read(length, 120000 if timeout is None else timeout)
        fh.cdc.read = read
    try:
        result = original(fh, data, skipresponse)
        # Upstream cmd_program otherwise returns True after an initial NACK.
        if b"<program " in encoded:
            require(not skipresponse and result.resp, "program initial NACK")
        return result
    finally:
        fh.cdc.read = previous_read


def main(request, response_path):
    client = Path(request["client"]).resolve()
    sys.path.insert(0, str(client))
    import usb.core
    import usb.backend.libusb1
    from edlclient.Library.Connection.usblib import usb_class
    from edlclient.Library.firehose import firehose
    from edlclient.Library.firehose_client import firehose_client

    # pyusb caches this backend; the client's own lookup only knows a Linux name.
    backend = find_backend(usb.backend.libusb1.get_backend, request.get("libusb"))
    original_connect = usb_class.connect
    failures = 0

    def connect(self, *args, **kwargs):
        nonlocal failures
        self.backend = backend
        devices = list(usb.core.find(find_all=True, idVendor=0x05c6, idProduct=0x9008, backend=backend))
        require(len(devices) == 1,
                f"connect exactly one EDL/9008 device; no loader uploaded ({len(devices)} found)")
        self.portconfig = [[0x05c6, 0x9008, -1]]
        connected = original_connect(self, *args, **kwargs)
        failures = 0 if connected else failures + 1
        require(failures < MAX_CONNECT_FAILURES,
                "the EDL/9008 device is visible but its USB interface cannot be opened; no loader uploaded. "
                "Close other EDL tools and check the USB driver or permissions")
        return connected

    usb_class.connect = connect
    original_xmlsend = firehose.xmlsend
    def xmlsend(self, data, skipresponse=False):
        return guarded_xmlsend(original_xmlsend, self, data, skipresponse)
    firehose.xmlsend = xmlsend

    def handle(self, _command, _options):
        result = perform(self.firehose, request)
        with open(response_path, "x", encoding="utf-8") as output:
            json.dump({"schema_version": 1, "ok": True, **result}, output)
            output.flush()
            os.fsync(output.fileno())
        return True

    firehose_client.handle_firehose = handle
    script = client / "edl.py"
    sys.argv = [str(script), "getstorageinfo", "--memory=ufs", "--loader=" + request["loader"],
                "--vid=0x05c6", "--pid=0x9008", "--devicemodel=TB710FU"]
    runpy.run_path(str(script), run_name="__main__")


if __name__ == "__main__":
    request = {}
    try:
        require(len(sys.argv) == 3, "expected request and response paths")
        request_path, response_path = sys.argv[1:]
        require(Path(request_path).stat().st_size <= 65536, "oversized bridge request")
        with open(request_path, encoding="utf-8") as source:
            request = json.load(source)
        main(request, response_path)
    except ImportError as error:
        print("EDL bridge blocked: " + missing_dependency(error, request.get("client", "edl-host")), file=sys.stderr)
        sys.exit(1)
    except Exception as error:
        print("EDL bridge blocked: " + str(error), file=sys.stderr)
        sys.exit(1)

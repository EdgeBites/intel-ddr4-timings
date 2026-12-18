#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
intel-ddr4-timings -- read/write access to Intel Skylake-SP / Purley memory
controller timing registers through the iMC PCI configuration space.

Read commands (`read`, `dump`, `diff`) are read-only.  Live writes are
available through guarded `probe`, `set-byte` and profile `apply` commands.

The iMC devices on this Dell Precision 7820 (Xeon Gold 6138) are:
    0000:64:0a.0-4   memory controller 0 (functions 0..4)
    0000:64:0c.0-4   memory controller 1 (functions 0..4)

The 4 KiB config space of these devices is read/written through
/sys/bus/pci/devices/<dev>/config, which requires root.

Mapped control fields (verified from Windows MemTweakIt before/after dumps):
  * fn0 0xE04 b0 tRAS, b1 tRFC; fn0 0xE08 b2 tFAW
  * fn2 0x200: CL, tRCD, tRP
  * fn2 0x204: tRRD, tRTP, tCKE, tWTR, tRPRDEN, tWR
  * fn2 0x208: t_RRDR, t_RRDD, t_WWDR, t_WWDD, t_WRDR, t_WRDD, t_CCD
  * fn2 0x214: tREFI
  * fn2 0x2A0: tRRD_L, tWTR_L, t_CCD_L, t_CCD_WR_L

The read-only shadow anchors (fn0 0xA80, 0x108..0x114, 0xD78..0xDB0) are
kept as sanity checks; the 0xA80 primary shadow is stale on this board.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import platform
import struct
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

TOOL = "intel-ddr4-timings"
VERSION = "0.2.0"

# ---------------------------------------------------------------------------
# Register-map anchors (Skylake-SP, Dell Precision 7820 / BIOS 2.1.4)
# ---------------------------------------------------------------------------

PRIMARY_OFF = 0xA80          # fn0: byte0=CL-6, byte1=tRCD-6, byte2=tRP-6
TRAS_OFFS = (0x108, 0x10C, 0x110, 0x114)   # fn0: low byte = tRAS
TREFI_OFFS = (                # fn0: low 16 bits = tREFI
    0xD78, 0xD7C, 0xD80, 0xD88, 0xD8C, 0xD90, 0xDA8, 0xDAC, 0xDB0,
)

# Unverified secondary / refresh block (fn0)
CANDIDATE_OFFS = (
    0xE00, 0xE04, 0xE08, 0xE0C, 0xE18, 0xE1C,
    0xE80, 0xE88, 0xE8C, 0xE90, 0xE98, 0xE9C,
    0xEA0, 0xEA8,
)

# Per-channel candidate blocks (functions 1 and 3)
FN1_CAND_OFFS = tuple(range(0xA00, 0xAA0, 4))
FN3_CAND_OFFS = (
    0x080, 0x084, 0x08C, 0x0A0,
    0x11C, 0x120, 0x124, 0x128,
    0x404, 0x43C, 0x440, 0x444, 0x44C, 0x450, 0x454, 0x458, 0x45C, 0x460,
    0x464, 0x468, 0x46C, 0x470, 0x474, 0x478, 0x47C, 0x480, 0x484, 0x488,
    0x48C, 0x534,
)

CONFIG_SIZE = 0x1000

# ---------------------------------------------------------------------------
# Live writable block (Skylake-SP, this board)
#
# These statuses were established with non-destructive +1 write probes:
# write byte+1, read back, restore.  "w" means the changed value read back
# (writable); "r" means the write was ignored (read-only).
# ---------------------------------------------------------------------------

LIVE_BLOCK_OFFS = (0xE00, 0xE04, 0xE08, 0xE0C, 0xE1C, 0xEA0, 0xEA8)

LIVE_BYTE_STATUS = {
    (0xE00, 0): "w", (0xE00, 1): "r",
    (0xE04, 0): "w", (0xE04, 1): "w",
    (0xE08, 1): "w", (0xE08, 2): "w",
    (0xE0C, 0): "r", (0xE0C, 1): "r", (0xE0C, 2): "w",
    (0xE1C, 0): "r", (0xE1C, 2): "r",
    (0xEA0, 0): "w", (0xEA0, 1): "w", (0xEA0, 2): "w", (0xEA0, 3): "w",
    (0xEA8, 1): "w", (0xEA8, 2): "r",
}

# fn2 (0000:64:0a.2) is a second writable block.  Do NOT write 0x10C:
# it behaved like a command/status register (a +1 probe cleared it and it
# did not restore by writing the old value).
LIVE_FN2_WRITABLE = (
    (0x108, 0), (0x108, 1), (0x108, 2),
    (0x110, 0), (0x110, 1),
    (0x114, 0), (0x114, 1),
)
LIVE_FN2_CONTROL = (0x10C,)

PROBE_MCS = (":0a.0", ":0c.0")

PROBE_FN0 = (
    (0xE00, 0),
    (0xE04, 0), (0xE04, 1),
    (0xE08, 1), (0xE08, 2),
    (0xE0C, 2),
    (0xEA0, 0), (0xEA0, 1), (0xEA0, 2), (0xEA0, 3),
    (0xEA8, 1),
)
PROBE_FN2 = LIVE_FN2_WRITABLE

# Mapped fn0 byte fields (both memory controllers).  The values are stored
# directly in the byte (no offset encoding).
NAMED_FIELDS = {
    "tRAS": (":0a.0", 0xE04, 0, 20, 60,
             "fn0 0xE04 b0"),
    "tRFC": (":0a.0", 0xE04, 1, 100, 400,
             "fn0 0xE04 b1 (REF Cycle)"),
    "tFAW": (":0a.0", 0xE08, 2, 8, 40,
             "fn0 0xE08 b2"),
}

# Verified live bitfields in fn2 (both memory controllers).  All were mapped
# from Windows MemTweakIt before/after dumps:
#   0x200: CL [14:9], tRCD [7:0], tRP [31:27]
#   0x204: tRRD [3:0], tRTP [7:4], tCKE [11:8], tWTR [15:12],
#          tRPRDEN [23:22], tWR [31:24]
#   0x208: t_RRDR [1:0], t_RRDD [4:3], t_WWDR [8:6], t_WWDD [11:9],
#          t_WRDR [19:18], t_WRDD [22:21], t_CCD [27]
#   0x214: tREFI [15:0]
#   0x2A0: tRRD_L [3:0], tWTR_L [11:8], t_CCD_L [19:16],
#          t_CCD_WR_L [27:24]
# All fields are stored directly (no offset encoding).

_FN2_MCS = (":0a.2", ":0c.2")


def _fn2_field(off, shift, mask, lo, hi, note):
    return {
        "mcs": _FN2_MCS,
        "off": off,
        "shift": shift,
        "mask": mask,
        "lo": lo,
        "hi": hi,
        "note": note,
    }


BITFIELDS = {
    # ---- fn2 0x200 (primary) ----
    "CL": _fn2_field(0x200, 9, 0x3F, 4, 63,
                     "live CL: fn2 0x200 bits [14:9] (Windows 15->14)"),
    "tRCD": _fn2_field(0x200, 0, 0xFF, 4, 63,
                       "live tRCD: fn2 0x200 bits [7:0] (Windows 13->14)"),
    "tRP": _fn2_field(0x200, 27, 0x1F, 4, 31,
                      "live tRP: fn2 0x200 bits [31:27] (Windows 13->14)"),

    # ---- fn2 0x204 (secondary) ----
    "tRRD": _fn2_field(0x204, 0, 0xF, 1, 15,
                       "live tRRD: fn2 0x204 bits [3:0] (Windows 4->5)"),
    "tRTP": _fn2_field(0x204, 4, 0xF, 1, 15,
                       "live tRTP: fn2 0x204 bits [7:4] (Windows 8->9)"),
    "tCKE": _fn2_field(0x204, 8, 0xF, 1, 15,
                       "live tCKE: fn2 0x204 bits [11:8] (Windows 6->7)"),
    "tWTR": _fn2_field(0x204, 12, 0xF, 1, 15,
                       "live tWTR: fn2 0x204 bits [15:12] (Windows 3->4)"),
    "tRPRDEN": _fn2_field(0x204, 22, 0x3, 0, 3,
                          "live tRPRDEN: fn2 0x204 bits [23:22] (Windows 2->3)"),
    "tWR": _fn2_field(0x204, 24, 0x3F, 1, 63,
                      "live tWR: fn2 0x204 bits [29:24] (Windows 16->17)"),

    # ---- fn2 0x208 (tertiary) ----
    "t_RRDR": _fn2_field(0x208, 0, 0x3, 0, 3,
                         "live t_RRDR: fn2 0x208 bits [1:0] (Windows 2->3)"),
    "t_RRDD": _fn2_field(0x208, 3, 0x3, 0, 3,
                         "live t_RRDD: fn2 0x208 bits [4:3] (Windows 2->3)"),
    "t_WWDR": _fn2_field(0x208, 6, 0x7, 0, 7,
                         "live t_WWDR: fn2 0x208 bits [8:6] (Windows 3->4)"),
    "t_WWDD": _fn2_field(0x208, 9, 0x7, 0, 7,
                         "live t_WWDD: fn2 0x208 bits [11:9] (Windows 3->4)"),
    "t_WRDR": _fn2_field(0x208, 18, 0x3, 0, 3,
                         "live t_WRDR: fn2 0x208 bits [19:18] (Windows 1->2)"),
    "t_WRDD": _fn2_field(0x208, 21, 0x3, 0, 3,
                         "live t_WRDD: fn2 0x208 bits [22:21] (Windows 2->3)"),
    "t_CCD": _fn2_field(0x208, 27, 0x1, 0, 1,
                        "live t_CCD: fn2 0x208 bit 27 (Windows 0->1)"),

    # ---- fn2 0x214 (refresh) ----
    "tREFI": _fn2_field(0x214, 0, 0xFFFF, 1, 65535,
                        "live tREFI: fn2 0x214 bits [15:0] (Windows 32767->32766)"),

    # ---- fn2 0x2A0 (secondary/tertiary) ----
    "tRRD_L": _fn2_field(0x2A0, 0, 0xF, 1, 15,
                         "live tRRD_L: fn2 0x2A0 bits [3:0] (Windows 4->5)"),
    "tWTR_L": _fn2_field(0x2A0, 8, 0xF, 1, 15,
                         "live tWTR_L: fn2 0x2A0 bits [11:8] (Windows 8->9)"),
    "t_CCD_L": _fn2_field(0x2A0, 16, 0xF, 0, 15,
                          "live t_CCD_L: fn2 0x2A0 bits [19:16] (Windows 2->3)"),
    "t_CCD_WR_L": _fn2_field(0x2A0, 24, 0xF, 0, 15,
                             "live t_CCD_WR_L: fn2 0x2A0 bits [27:24] (Windows 2->3)"),
}

# Windows MemTweakIt fields that are still unmapped: CR (changes disabled),
# tWCL (test interrupted), and tertiary fields whose +1 test did not change
# any timing register (t_RWDR, t_RWDD, t_RWSR, t_CCD_WR, t_RRDS, t_RWDS,
# t_WRDS, t_WWDS).
UNMAPPED_FIELDS = (
    "CR", "tWCL", "t_RWDR", "t_RWDD", "t_RWSR", "t_CCD_WR",
    "t_RRDS", "t_RWDS", "t_WRDS", "t_WWDS",
)

WRITABLE_WHITELIST = {(mc, o, b) for mc in PROBE_MCS for o, b in PROBE_FN0}
WRITABLE_WHITELIST |= {(":0a.2", o, b) for o, b in PROBE_FN2}

# Registers observed to change on their own (training/counters/status).
# Used only by `diff --ignore-dynamic` to keep Windows before/after diffs
# readable.  Offsets are per device suffix.
DYNAMIC_OFFSETS = {
    ":0a.0": {0x90C, 0x910, 0x930, 0x950, 0xC20, 0xC70, 0xCC0,
              0xE18, 0xE8C, 0xE9C},
    ":0c.0": {0x90C, 0x910, 0x930, 0x950, 0xC20, 0xC70, 0xCC0,
              0xE18, 0xE8C, 0xE9C},
    ":0a.1": {0xA24, 0xD20},
    ":0c.1": {0xA24, 0xD20},
    ":0a.2": {0x10C, 0x150, 0x15C, 0x198, 0x1A0, 0x1A4, 0x1E4, 0x1E8,
              0x1EC, 0x1F0, 0x404, 0x508, 0x50C, 0x510, 0x514, 0x518,
              0x658, 0x664, 0x710},
    ":0c.2": {0x10C, 0x150, 0x15C, 0x198, 0x1A0, 0x1A4, 0x1E4, 0x1E8,
              0x1EC, 0x1F0, 0x404, 0x508, 0x50C, 0x510, 0x514, 0x518,
              0x658, 0x664, 0x710},
    ":0a.3": {0x080, 0x08C, 0x0A0, 0x138, 0x178, 0x17C, 0x180, 0x184,
              0x188, 0x19C},
    ":0c.3": {0x080, 0x08C, 0x0A0, 0x138, 0x178, 0x17C, 0x180, 0x184,
              0x188, 0x19C},
}


# ---------------------------------------------------------------------------
# Low-level helpers
# ---------------------------------------------------------------------------

def u16(data: bytes, off: int) -> int:
    return struct.unpack_from("<H", data, off)[0]


def u32(data: bytes, off: int) -> int:
    if off + 4 > len(data):
        return 0
    return struct.unpack_from("<I", data, off)[0]


def hex32(v: int) -> str:
    return f"0x{v & 0xFFFFFFFF:08X}"


def byte_fields(v: int) -> str:
    b = [(v >> (8 * i)) & 0xFF for i in range(4)]
    return " ".join(f"{x:02X}" for x in b)


def word_fields(v: int) -> str:
    return f"w0={v & 0xFFFF} w1={(v >> 16) & 0xFFFF}"


def read_text(path: str, default: str = "") -> str:
    try:
        return Path(path).read_text(errors="replace").strip()
    except OSError:
        return default


# ---------------------------------------------------------------------------
# SMBIOS / DMI (no external tools)
# ---------------------------------------------------------------------------

def _dmi_strings(data: bytes, start: int, length: int):
    strings = []
    pos = start + length
    if pos + 1 < len(data) and data[pos:pos + 2] == b"\x00\x00":
        return strings, pos + 2
    while pos < len(data):
        end = data.find(b"\x00", pos)
        if end < 0:
            end = len(data)
        if end == pos:
            return strings, pos + 1
        strings.append(data[pos:end].decode("utf-8", "replace").strip())
        pos = end + 1
    return strings, pos


def _dmi_str(strings, index: int) -> str:
    if index <= 0 or index > len(strings):
        return ""
    return strings[index - 1]


MEMORY_TYPES = {
    0x18: "DDR3", 0x19: "DDR3", 0x1A: "DDR4", 0x1B: "LPDDR4",
    0x1C: "LPDDR4X", 0x1D: "DDR5", 0x1E: "LPDDR5",
}


def read_smbios_memory():
    """Parse SMBIOS type 17 structures from /sys/firmware/dmi/tables/DMI."""
    try:
        data = Path("/sys/firmware/dmi/tables/DMI").read_bytes()
    except OSError:
        return {"dims": [], "total_mb": 0, "configured_speed_mts": None,
                "error": "cannot read /sys/firmware/dmi/tables/DMI (need root?)"}

    dims = []
    total_mb = 0
    pos = 0
    while pos + 4 <= len(data):
        stype = data[pos]
        length = data[pos + 1]
        if stype == 127:
            break
        if length < 4:
            break
        strings, nxt = _dmi_strings(data, pos, length)
        if nxt <= pos:
            break
        if stype == 17 and length >= 0x1B:
            try:
                # SMBIOS Type 17 layout:
                #   0x0C size (word), 0x10 device locator, 0x11 bank,
                #   0x12 memory type, 0x15 speed, 0x17 manufacturer,
                #   0x1A part number, 0x1B attributes, 0x1C extended size,
                #   0x20 configured memory speed.
                size_raw = u16(data, pos + 0x0C)
                if size_raw == 0x7FFF and length >= 0x20:
                    size_mb = u32(data, pos + 0x1C)
                elif size_raw & 0x8000:
                    size_mb = (size_raw & 0x7FFF) // 1024
                else:
                    size_mb = size_raw
                if size_mb and size_mb != 0xFFFF:
                    speed = u16(data, pos + 0x15)
                    cfg_speed = u16(data, pos + 0x20) if length >= 0x22 else 0
                    mem_type = data[pos + 0x12]
                    attrs = data[pos + 0x1B]
                    dim = {
                        "locator": _dmi_str(strings, data[pos + 0x10]),
                        "bank": _dmi_str(strings, data[pos + 0x11]),
                        "size_mb": size_mb,
                        "type": MEMORY_TYPES.get(mem_type, f"0x{mem_type:02X}"),
                        "speed_mts": speed or None,
                        "configured_speed_mts": cfg_speed or None,
                        "manufacturer": _dmi_str(strings, data[pos + 0x17]),
                        "part_number": _dmi_str(strings, data[pos + 0x1A]),
                        "rank": attrs & 0x0F or None,
                    }
                    dims.append(dim)
                    total_mb += size_mb
            except (struct.error, IndexError):
                pass
        pos = nxt

    speeds = [d["configured_speed_mts"] or d["speed_mts"] for d in dims]
    speeds = [s for s in speeds if s]
    return {
        "dims": dims,
        "total_mb": total_mb,
        "configured_speed_mts": max(set(speeds), key=speeds.count) if speeds else None,
    }


# ---------------------------------------------------------------------------
# Hardware access (live) and saved dumps
# ---------------------------------------------------------------------------

class HardwareError(RuntimeError):
    pass


def require_root(action: str):
    if os.geteuid() != 0:
        raise HardwareError(
            f"root is required to {action}; run with sudo: "
            f"sudo python3 {Path(sys.argv[0]).resolve()}"
        )


def discover_imc_devices():
    """Find iMC PCI devices 8086:2040..2044 and read their 4 KiB config."""
    require_root("read the full iMC config space")
    devices = []
    for p in sorted(glob.glob("/sys/bus/pci/devices/*")):
        cfg = os.path.join(p, "config")
        try:
            with open(cfg, "rb") as f:
                hdr = f.read(4)
        except OSError:
            continue
        if len(hdr) < 4:
            continue
        vid, did = struct.unpack("<HH", hdr)
        if vid != 0x8086 or not (0x2040 <= did <= 0x2044):
            continue
        try:
            with open(cfg, "rb") as f:
                data = f.read(CONFIG_SIZE)
        except OSError as exc:
            raise HardwareError(f"cannot read {cfg}: {exc}") from exc
        if len(data) < 64:
            continue
        devices.append({
            "name": os.path.basename(p),
            "id": f"{vid:04x}:{did:04x}",
            "data": data,
        })
    devices.sort(key=lambda d: d["name"])
    if not devices:
        raise HardwareError(
            "no Intel iMC devices (8086:2040..2044) found; "
            "this tool targets Skylake-SP / Purley"
        )
    return devices


def host_info():
    cpu = ""
    for line in read_text("/proc/cpuinfo").splitlines():
        if line.lower().startswith("model name"):
            cpu = line.split(":", 1)[1].strip()
            break
    return {
        "hostname": platform.node(),
        "kernel": platform.release(),
        "arch": platform.machine(),
        "cpu": cpu,
        "board_vendor": read_text("/sys/class/dmi/id/board_vendor"),
        "board_name": read_text("/sys/class/dmi/id/board_name"),
        "bios_version": read_text("/sys/class/dmi/id/bios_version"),
        "product_name": read_text("/sys/class/dmi/id/product_name"),
        "boot_id": read_text("/proc/sys/kernel/random/boot_id"),
    }


def snapshot_live():
    devices = discover_imc_devices()
    dmi = read_smbios_memory()
    return {
        "schema": 1,
        "tool": TOOL,
        "version": VERSION,
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "host": host_info(),
        "dmi": dmi,
        "devices": [
            {"name": d["name"], "id": d["id"], "size": len(d["data"]),
             "data_hex": d["data"].hex()}
            for d in devices
        ],
    }


def devices_from_dump(doc):
    out = []
    for d in doc.get("devices", []):
        out.append({
            "name": d["name"],
            "id": d.get("id", ""),
            "data": bytes.fromhex(d["data_hex"]),
        })
    return out


def load_source(args):
    """Return (devices, dmi, host, timestamp, source_label)."""
    if getattr(args, "from_file", None):
        doc = json.loads(Path(args.from_file).read_text())
        return (devices_from_dump(doc), doc.get("dmi", {}), doc.get("host", {}),
                doc.get("timestamp", ""), args.from_file)
    snap = snapshot_live()
    return (devices_from_dump(snap), snap["dmi"], snap["host"],
            snap["timestamp"], "live")


def find_dev(devices, suffix):
    for d in devices:
        if d["name"].endswith(suffix):
            return d
    return None


# ---------------------------------------------------------------------------
# Decoders
# ---------------------------------------------------------------------------

def decode_primary(dev):
    if not dev:
        return {"available": False}
    v = u32(dev["data"], PRIMARY_OFF)
    b = [(v >> (8 * i)) & 0xFF for i in range(4)]
    def dec(x):
        return x + 6 if 0 < x < 64 else None
    return {
        "available": True,
        "register": f"{dev['name']}+0x{PRIMARY_OFF:03X}",
        "raw": hex32(v),
        "bytes": b,
        "CL": dec(b[0]),
        "tRCD": dec(b[1]),
        "tRP": dec(b[2]),
        "note": "READ-ONLY shadow; live primary is fn2 0x200",
    }


def decode_tras(dev):
    if not dev:
        return {"available": False}
    vals = [(o, u32(dev["data"], o)) for o in TRAS_OFFS]
    lows = [v & 0xFF for _, v in vals]
    unique = sorted(set(lows))
    return {
        "available": True,
        "offsets": [f"0x{o:03X}" for o in TRAS_OFFS],
        "raw": [hex32(v) for _, v in vals],
        "values": lows,
        "value": lows[0] if len(unique) == 1 else None,
        "unique": unique,
        "note": "READ-ONLY shadow; live tRAS is fn0 0xE04 b0",
    }


def decode_trefi(dev):
    if not dev:
        return {"available": False}
    vals = []
    for o in TREFI_OFFS:
        v = u32(dev["data"], o) & 0xFFFF
        if v:
            vals.append((o, v))
    unique = sorted(set(v for _, v in vals))
    return {
        "available": True,
        "offsets": [f"0x{o:03X}" for o, _ in vals],
        "values": [v for _, v in vals],
        "value": unique[0] if len(unique) == 1 else None,
        "unique": unique,
        "note": "READ-ONLY shadow; live tREFI is fn2 0x214 [15:0]",
    }


def decode_live_primary(devices):
    out = {}
    for name, spec in BITFIELDS.items():
        vals = []
        for mc in spec["mcs"]:
            dev = find_dev(devices, mc)
            if not dev:
                continue
            v = u32(dev["data"], spec["off"])
            vals.append({
                "mc": mc,
                "raw": hex32(v),
                "value": (v >> spec["shift"]) & spec["mask"],
            })
        unique = sorted({x["value"] for x in vals})
        hi_bit = spec["shift"] + spec["mask"].bit_length() - 1
        out[name] = {
            "available": bool(vals),
            "values": vals,
            "value": unique[0] if len(unique) == 1 else None,
            "unique": unique,
            "location": f"fn2 0x{spec['off']:03X} bits [{hi_bit}:{spec['shift']}]",
            "note": spec["note"],
        }
    return out


def collect_candidates(dev, offsets):
    if not dev:
        return []
    out = []
    for o in offsets:
        v = u32(dev["data"], o)
        if v == 0 and o not in CANDIDATE_OFFS:
            continue
        out.append({
            "offset": f"0x{o:03X}",
            "raw": hex32(v),
            "bytes": byte_fields(v),
            "b": [(v >> (8 * i)) & 0xFF for i in range(4)],
            "w": [v & 0xFFFF, (v >> 16) & 0xFFFF],
        })
    return out


def live_block(devices):
    """Status-annotated view of the writable config-space blocks."""
    mc0 = find_dev(devices, ":0a.0")
    fn2 = find_dev(devices, ":0a.2")
    fn0_rows = []
    if mc0:
        for off in LIVE_BLOCK_OFFS:
            v = u32(mc0["data"], off)
            b = [(v >> (8 * i)) & 0xFF for i in range(4)]
            st = [LIVE_BYTE_STATUS.get((off, i), "?") for i in range(4)]
            fn0_rows.append({
                "offset": f"0x{off:03X}",
                "raw": hex32(v),
                "bytes": byte_fields(v),
                "b": b,
                "status": st,
            })
    fn2_rows = []
    if fn2:
        for off in sorted({o for o, _ in LIVE_FN2_WRITABLE}):
            v = u32(fn2["data"], off)
            b = [(v >> (8 * i)) & 0xFF for i in range(4)]
            st = []
            for i in range(4):
                if (off, i) in LIVE_FN2_WRITABLE:
                    st.append("w")
                elif off in LIVE_FN2_CONTROL:
                    st.append("c")
                else:
                    st.append("?")
            fn2_rows.append({
                "offset": f"0x{off:03X}",
                "raw": hex32(v),
                "bytes": byte_fields(v),
                "b": b,
                "status": st,
            })
    return {
        "fn0": fn0_rows,
        "fn2": fn2_rows,
        "fn2_control": [f"0x{o:03X}" for o in LIVE_FN2_CONTROL],
    }


def extra_candidates(devices):
    """Low-confidence value-based guesses; never written by this tool."""
    fn2 = find_dev(devices, ":0a.2")
    out = []
    if not fn2:
        return out
    v = u32(fn2["data"], 0x108)
    b0 = v & 0xFF
    b1 = (v >> 8) & 0xFF
    out.append({
        "name": "tRCD/tRP?",
        "location": "0000:64:0a.2+0x108 b0",
        "raw": hex32(v),
        "value": (b0 - 8) if 8 < b0 < 64 else None,
        "note": "byte - 8; speculative, may be RTL/IOL instead",
    })
    out.append({
        "name": "CR?",
        "location": "0000:64:0a.2+0x108 b1",
        "raw": hex32(v),
        "value": b1,
        "note": "small field; UI says 1T but encoding is unknown",
    })
    v = u32(fn2["data"], 0x15C)
    out.append({
        "name": "tREFI?",
        "location": "0000:64:0a.2+0x15C low16",
        "raw": hex32(v),
        "value": v & 0xFFFF,
        "note": "high 16 bits change on their own (dynamic); low16 is the candidate",
    })
    return out


def selftest(devices):
    mc0 = find_dev(devices, ":0a.0")
    res = {"primary": False, "tras": False, "trefi": False, "messages": []}
    prim = decode_primary(mc0)
    if prim.get("available"):
        vals = [prim["CL"], prim["tRCD"], prim["tRP"]]
        if all(v is not None and 4 <= v <= 60 for v in vals):
            res["primary"] = True
            res["messages"].append(
                f"primary shadow OK: {vals[0]}-{vals[1]}-{vals[2]} "
                f"(raw {prim['raw']})"
            )
        else:
            res["messages"].append(f"primary anchor unusual: raw {prim['raw']} bytes {prim['bytes']}")
    tras = decode_tras(mc0)
    if tras.get("available") and tras["value"] is not None and 8 <= tras["value"] <= 90:
        res["tras"] = True
        res["messages"].append(f"tRAS shadow OK: {tras['value']} (copies {tras['values']})")
    elif tras.get("available"):
        res["messages"].append(f"tRAS anchor not consistent: {tras['values']}")
    trefi = decode_trefi(mc0)
    if trefi.get("available") and trefi["value"] is not None and 1000 <= trefi["value"] <= 65535:
        res["trefi"] = True
        res["messages"].append(
            f"tREFI shadow OK: {trefi['value']} "
            f"({len(trefi['values'])} copies)"
        )
    elif trefi.get("available"):
        res["messages"].append(f"tREFI anchor not consistent: {trefi['unique']}")
    res["ok"] = all((res["primary"], res["tras"], res["trefi"]))
    return res


def analyze(devices):
    mc0 = find_dev(devices, ":0a.0")
    mc1 = find_dev(devices, ":0c.0")
    fn1 = find_dev(devices, ":0a.1")
    fn3 = find_dev(devices, ":0a.3")
    cand = collect_candidates(mc0, CANDIDATE_OFFS)
    mc1_cand = collect_candidates(mc1, CANDIDATE_OFFS)
    mc1_diff = []
    if mc0 and mc1:
        for o in CANDIDATE_OFFS:
            a = u32(mc0["data"], o)
            b = u32(mc1["data"], o)
            if a != b:
                mc1_diff.append({
                    "offset": f"0x{o:03X}",
                    "mc0": hex32(a),
                    "mc1": hex32(b),
                })
    return {
        "devices": [{"name": d["name"], "id": d["id"], "size": len(d["data"])}
                    for d in devices],
        "primary": decode_primary(mc0),
        "tras": decode_tras(mc0),
        "trefi": decode_trefi(mc0),
        "candidates_mc0_fn0": cand,
        "candidates_mc1_fn0": mc1_cand,
        "mc1_differences": mc1_diff,
        "fn1_candidates": collect_candidates(fn1, FN1_CAND_OFFS),
        "fn3_candidates": collect_candidates(fn3, FN3_CAND_OFFS),
        "live_block": live_block(devices),
        "live_primary": decode_live_primary(devices),
        "extra_candidates": extra_candidates(devices),
        "selftest": selftest(devices),
    }


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

def print_memory_summary(dmi):
    dims = dmi.get("dims", [])
    total_mb = dmi.get("total_mb", 0)
    speed = dmi.get("configured_speed_mts")
    print(f"Memory: {total_mb / 1024:.1f} GB ({len(dims)} DIMMs)"
          + (f", {speed} MT/s configured" if speed else ""))
    for d in dims:
        print(f"  {d['locator']:<14} {d['size_mb']:>5} MB  {d['type']}  "
              f"{d['configured_speed_mts'] or d['speed_mts'] or '?'} MT/s  "
              f"{d['rank'] or '?'}R  {d['manufacturer']} {d['part_number']}")


def print_analysis(devices, dmi, host, ts, source, analysis, verbose=False):
    print(f"{TOOL} {VERSION}  (read command; no writes)")
    if host:
        board = " ".join(x for x in (host.get("board_vendor"),
                                     host.get("board_name")) if x)
        print(f"Host: {host.get('product_name', '')} / {board} / BIOS {host.get('bios_version', '')}")
        print(f"CPU:  {host.get('cpu', '')}")
        print(f"Kernel: {host.get('kernel', '')} ({host.get('arch', '')})")
    if ts:
        print(f"Snapshot: {ts} ({source})")
    if dmi:
        print_memory_summary(dmi)
    print("iMC devices: " + ", ".join(d["name"] for d in analysis["devices"]))

    p = analysis["primary"]
    print("\nRead-only shadow anchors (MC0 fn0; NOT the live writable block):")
    if p.get("available"):
        print(f"  raw {p['register']} = {p['raw']}  bytes {byte_fields(int(p['raw'], 16))}")
        print(f"  CL    = {p['CL']}")
        print(f"  tRCD  = {p['tRCD']}")
        print(f"  tRP   = {p['tRP']}   ({p['note']})")
    else:
        print("  not available")

    t = analysis["tras"]
    print("\nOther read-only shadow anchors (MC0 fn0):")
    if t.get("available"):
        print(f"  tRAS  = {t['value']}   copies {t['values']}  at {', '.join(t['offsets'])}")
    tf = analysis["trefi"]
    if tf.get("available"):
        print(f"  tREFI = {tf['value']}   {len(tf['values'])} copies, "
              f"unique {tf['unique']}")

    live = analysis.get("live_primary", {})
    shown = [(name, lp) for name, lp in live.items() if lp.get("available")]
    if shown:
        print("\nLive mapped fn2 fields (verified from Windows diffs):")
        for name, lp in shown:
            vals = ", ".join(f"{x['mc']}={x['value']}" for x in lp["values"])
            print(f"  {name:<11} {vals:<20} raw {lp['values'][0]['raw']}  "
                  f"({lp['location']})")

    st = analysis["selftest"]
    print("\nShadow selftest:")
    for msg in st["messages"]:
        print(f"  {'OK' if st['ok'] else '--'}  {msg}")
    if not st["ok"]:
        print("  WARNING: shadows did not all match; this may be a different "
              "BIOS/platform or DIMM population.")

    print("\nMapped fn0 fields (both memory controllers):")
    for name, (suffix, off, bi, _lo, _hi, note) in NAMED_FIELDS.items():
        dev = find_dev(devices, suffix)
        if dev:
            cur = (u32(dev["data"], off) >> (8 * bi)) & 0xFF
            print(f"  {name:<5} = {cur:>3}  ({note})")

    if verbose:
        print("\nUnmapped candidate block (MC0 fn0; raw values, NOT decoded):")
        print("  offset  raw         bytes       b0  b1  b2  b3")
        for c in analysis["candidates_mc0_fn0"]:
            b = c["b"]
            print(f"  {c['offset']}  {c['raw']}  {c['bytes']}  "
                  f"{b[0]:>3} {b[1]:>3} {b[2]:>3} {b[3]:>3}")
        if analysis["mc1_differences"]:
            print("  MC1 fn0 differs at:")
            for d in analysis["mc1_differences"]:
                print(f"    {d['offset']}: MC0 {d['mc0']}  MC1 {d['mc1']}")

        lb = analysis.get("live_block", {})
        print("\nLive writable block (MC0 fn0):")
        print("  status: w = verified writable, r = tested read-only, ? = untested")
        print("  offset  raw         bytes       b0  b1  b2  b3   status")
        for row in lb.get("fn0", []):
            b = row["b"]
            st = " ".join(row["status"])
            print(f"  {row['offset']}  {row['raw']}  {row['bytes']}  "
                  f"{b[0]:>3} {b[1]:>3} {b[2]:>3} {b[3]:>3}   {st}")
        if lb.get("fn2"):
            print("  fn2 (MC0 0000:64:0a.2) writable fields:")
            for row in lb["fn2"]:
                b = row["b"]
                st = " ".join(row["status"])
                print(f"  {row['offset']}  {row['raw']}  {row['bytes']}  "
                      f"{b[0]:>3} {b[1]:>3} {b[2]:>3} {b[3]:>3}   {st}")
            print("  fn2 0x10C is a command/status register: do not write it.")

        extra = analysis.get("extra_candidates", [])
        if extra:
            print("\nLow-confidence candidates (read-only; never written):")
            for c in extra:
                val = "?" if c["value"] is None else c["value"]
                print(f"  {c['name']:<10} = {val:>5}  {c['location']}  ({c['note']})")

        print("\nfn1 candidate block (MC0 ch0, raw):")
        for c in analysis["fn1_candidates"]:
            print(f"  {c['offset']}  {c['raw']}  {c['bytes']}")
        print("\nfn3 candidate block (MC0 ch2, raw):")
        for c in analysis["fn3_candidates"]:
            print(f"  {c['offset']}  {c['raw']}  {c['bytes']}")

    print("\nRead command: nothing was written.")


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

def cmd_read(args):
    devices, dmi, host, ts, source = load_source(args)
    analysis = analyze(devices)
    if args.json:
        out = {
            "tool": TOOL,
            "version": VERSION,
            "timestamp": ts,
            "source": source,
            "host": host,
            "dmi": dmi,
            "devices": analysis["devices"],
            "analysis": analysis,
        }
        print(json.dumps(out, indent=2))
    else:
        print_analysis(devices, dmi, host, ts, source, analysis, args.verbose)
    return 0


def cmd_dump(args):
    snap = snapshot_live()
    out_dir = Path(__file__).resolve().parent / "dumps"
    if args.out:
        out = Path(args.out)
    else:
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        out_dir.mkdir(exist_ok=True)
        out = out_dir / f"imc-{stamp}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(snap, indent=1) + "\n")
    print(f"wrote {out} ({len(snap['devices'])} devices)")
    return 0


def cmd_raw(args):
    devices, dmi, host, ts, source = load_source(args)
    if args.dev:
        dev = None
        for d in devices:
            if args.dev in d["name"]:
                dev = d
                break
        if not dev:
            print(f"device matching {args.dev!r} not found", file=sys.stderr)
            return 1
    else:
        dev = find_dev(devices, ":0a.0") or devices[0]
    data = dev["data"]
    start = args.offset if args.offset is not None else 0
    end = start + args.length if args.length is not None else len(data)
    print(f"{dev['name']}  {dev['id']}  [{hex(start)}..{hex(min(end, len(data)))})")
    for o in range(start, min(end, len(data)), 4):
        v = u32(data, o)
        if v == 0 and not args.all:
            continue
        print(f"  0x{o:03X}: {hex32(v)}  {byte_fields(v)}")
    return 0


def _is_dynamic(name, off):
    for suffix, offs in DYNAMIC_OFFSETS.items():
        if name.endswith(suffix) and off in offs:
            return True
    return False


def _diff_one(a, b, max_items, name="", ignore_dynamic=False):
    changes = []
    n = min(len(a), len(b))
    for o in range(0, n - 3, 4):
        if ignore_dynamic and _is_dynamic(name, o):
            continue
        va, vb = u32(a, o), u32(b, o)
        if va != vb:
            changes.append((o, va, vb))
            if len(changes) >= max_items:
                break
    return changes


def cmd_diff(args):
    da = json.loads(Path(args.a).read_text())
    db = json.loads(Path(args.b).read_text())
    ma = {d["name"]: bytes.fromhex(d["data_hex"]) for d in da.get("devices", [])}
    mb = {d["name"]: bytes.fromhex(d["data_hex"]) for d in db.get("devices", [])}
    names = sorted(set(ma) | set(mb))
    total = 0
    for name in names:
        if name not in ma or name not in mb:
            print(f"{name}: only in one dump")
            continue
        ch = _diff_one(ma[name], mb[name], args.max, name, args.ignore_dynamic)
        if ch:
            print(f"{name}: {len(ch)} changed dword(s)")
            for o, va, vb in ch:
                print(f"  0x{o:03X}: {hex32(va)} -> {hex32(vb)}   "
                      f"bytes {byte_fields(va)} -> {byte_fields(vb)}")
            total += len(ch)
    if not total:
        print("no differences")
    return 0


def cmd_selftest(args):
    devices, _, _, _, _ = load_source(args)
    st = selftest(devices)
    for msg in st["messages"]:
        print(("OK   " if st["ok"] else "--   ") + msg)
    print("RESULT:", "PASS" if st["ok"] else "CHECK MAP")
    return 0 if st["ok"] else 1


def cfg_path(dev):
    return f"/sys/bus/pci/devices/{dev['name']}/config"


def read_cfg_dword(dev, off):
    with open(cfg_path(dev), "rb") as f:
        f.seek(off)
        data = f.read(4)
    if len(data) != 4:
        raise HardwareError(f"short read at {dev['name']}+0x{off:03X}")
    return struct.unpack("<I", data)[0]


def write_cfg_dword(dev, off, value):
    with open(cfg_path(dev), "r+b", buffering=0) as f:
        f.seek(off)
        n = f.write(struct.pack("<I", value))
    if n != 4:
        raise HardwareError(f"short write at {dev['name']}+0x{off:03X}")


def save_snapshot(tag):
    snap = snapshot_live()
    out_dir = Path(__file__).resolve().parent / "dumps"
    out_dir.mkdir(exist_ok=True)
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    out = out_dir / f"{tag}-{stamp}.json"
    out.write_text(json.dumps(snap, indent=1) + "\n")
    return out


def cmd_probe(args):
    """Non-destructive byte writability probe: +delta, read back, restore."""
    devices = discover_imc_devices()
    entries = []
    if not args.fn2_only:
        for mc in PROBE_MCS:
            entries += [(mc, off, bi, "fn0") for off, bi in PROBE_FN0]
    if args.include_fn2 or args.fn2_only:
        entries += [(":0a.2", off, bi, "fn2") for off, bi in PROBE_FN2]

    plan = []
    for suffix, off, bi, block in entries:
        dev = find_dev(devices, suffix)
        if not dev:
            continue
        cur = read_cfg_dword(dev, off)
        val = (cur >> (8 * bi)) & 0xFF
        plan.append((dev, off, bi, block, cur, val))

    if args.dry_run:
        print("probe plan (no writes):")
        for dev, off, bi, block, cur, val in plan:
            print(f"  {dev['name']} 0x{off:03X} b{bi}={val} ({block})")
        return 0

    if not args.yes:
        print("This will write a changed byte, read it back, and restore it "
              "for each field below.\nRe-run with --yes to perform the probe.\n")
        for dev, off, bi, block, cur, val in plan:
            print(f"  {dev['name']} 0x{off:03X} b{bi}={val} ({block})")
        return 1

    backup = save_snapshot("preprobe")
    print(f"pre-probe snapshot: {backup}")
    writable = 0
    readonly = 0
    for dev, off, bi, block, cur, val in plan:
        if val in (0, 0xFF):
            print(f"  {dev['name']} 0x{off:03X} b{bi}={val} skip (0/0xFF)")
            continue
        delta = args.delta
        if val + delta > 0xFF:
            delta = -delta
        newval = val + delta
        if not (0 < newval < 0xFF):
            print(f"  {dev['name']} 0x{off:03X} b{bi}={val} skip (range)")
            continue
        mask = 0xFF << (8 * bi)
        new = (cur & ~mask) | (newval << (8 * bi))
        try:
            write_cfg_dword(dev, off, new)
            time.sleep(0.03)
            after = read_cfg_dword(dev, off)
        finally:
            write_cfg_dword(dev, off, cur)
            time.sleep(0.03)
            restored = read_cfg_dword(dev, off)
        if restored != cur:
            print(f"  {dev['name']} 0x{off:03X} b{bi}: RESTORE FAILED "
                  f"(wanted 0x{cur:08X}, got 0x{restored:08X})")
            return 1
        if after == new:
            writable += 1
            print(f"  {dev['name']} 0x{off:03X} b{bi} {val}->{newval}: WRITABLE")
        else:
            readonly += 1
            print(f"  {dev['name']} 0x{off:03X} b{bi} {val}->{newval}: read-only")
    print(f"\nprobe done: {writable} writable, {readonly} read-only, all restored")
    return 0


def verify_written(entries, off=None):
    """Read back all targets after a write batch; raise if any did not stick."""
    time.sleep(0.05)
    bad = []
    for e in entries:
        o = off if off is not None else e["off"]
        after = read_cfg_dword(e["dev"], o)
        if after != e["new"]:
            bad.append((e["dev"]["name"], o, after, e["new"]))
    if bad:
        raise HardwareError("write did not stick: " +
                            ", ".join(f"{n}+0x{o:03X} got 0x{a:08X} "
                                      f"wanted 0x{w:08X}"
                                      for n, o, a, w in bad))


def restore_entries(entries, off=None):
    """Best-effort restore of entries to their original dword values."""
    restore_ok = True
    for e in entries:
        o = off if off is not None else e["off"]
        try:
            write_cfg_dword(e["dev"], o, e["cur"])
        except OSError:
            restore_ok = False
    time.sleep(0.03)
    for e in entries:
        o = off if off is not None else e["off"]
        try:
            if read_cfg_dword(e["dev"], o) != e["cur"]:
                restore_ok = False
        except OSError:
            restore_ok = False
    return restore_ok


def commit_writes(entries, tag):
    """Write a batch of dword entries, verify, and restore all on failure."""
    backup = save_snapshot(tag)
    print(f"pre-write snapshot: {backup}")
    try:
        for e in entries:
            write_cfg_dword(e["dev"], e["off"], e["new"])
        verify_written(entries)
    except (OSError, HardwareError) as exc:
        print(f"write failed: {exc}", file=sys.stderr)
        restore_ok = restore_entries(entries)
        print(f"restore {'ok' if restore_ok else 'FAILED'}", file=sys.stderr)
        return 2

    print("write ok; read back all targets")
    for e in entries:
        if e.get("restore"):
            print(f"  {e['name']}: {e['restore']}")
            continue
        print(f"to restore {e['dev']['name']} 0x{e['off']:03X}:")
        changes = e.get("changes")
        bit_changes = e.get("bit_changes")
        if changes:
            for bi, old, _newval, name in changes:
                print(f"  {name:<5} sudo {Path(sys.argv[0]).name} set-byte "
                      f"--dev {e['dev']['name']} --offset 0x{e['off']:03X} "
                      f"--byte {bi} --value {old} --yes")
        elif bit_changes:
            for name, old, _newval in bit_changes:
                print(f"  {name:<5} sudo {Path(sys.argv[0]).name} set-byte "
                      f"--dev {e['dev']['name']} --field {name} "
                      f"--value {old} --yes")
        else:
            print(f"  sudo {Path(sys.argv[0]).name} set-byte "
                  f"--dev {e['dev']['name']} --offset 0x{e['off']:03X} "
                  f"--byte {e['bi']} --value {e['old']} --yes")
    return 0


def profile_key(name):
    return "REFCycle" if name == "tRFC" else name


def load_profile(path):
    doc = json.loads(Path(path).read_text())
    fields = doc.get("fields")
    if not isinstance(fields, dict):
        raise ValueError("profile has no 'fields' object")
    mapped_keys = {profile_key(n) for n in (*NAMED_FIELDS, *BITFIELDS)}
    known_keys = mapped_keys | set(UNMAPPED_FIELDS)
    unknown = sorted(set(fields) - known_keys)
    if unknown:
        raise ValueError("profile has unknown field(s): " + ", ".join(unknown))
    return doc


def cmd_verify(args):
    devices = discover_imc_devices()
    try:
        profile = load_profile(args.profile)
    except (OSError, ValueError) as exc:
        print(f"cannot load profile: {exc}", file=sys.stderr)
        return 2
    fields = profile["fields"]
    print(f"profile: {profile.get('name', args.profile)}")
    print("mapped fields:")
    diffs = 0
    for name, (suffix, off, bi, lo, hi, note) in NAMED_FIELDS.items():
        key = profile_key(name)
        if key not in fields:
            continue
        target = int(fields[key])
        vals = []
        for mc in PROBE_MCS:
            dev = find_dev(devices, mc)
            if dev:
                vals.append((mc, (u32(dev["data"], off) >> (8 * bi)) & 0xFF))
        shown = "/".join(str(v) for _, v in vals)
        ok = all(v == target for _, v in vals)
        if not ok:
            diffs += 1
        print(f"  {name:<11} profile {target:>5}  live {shown:>9}  "
              f"{'MATCH' if ok else 'DIFF'}")
    for name, spec in BITFIELDS.items():
        if name not in fields:
            continue
        target = int(fields[name])
        vals = []
        for mc in spec["mcs"]:
            dev = find_dev(devices, mc)
            if dev:
                vals.append((mc, (u32(dev["data"], spec["off"]) >> spec["shift"]) & spec["mask"]))
        shown = "/".join(str(v) for _, v in vals)
        ok = all(v == target for _, v in vals)
        if not ok:
            diffs += 1
        print(f"  {name:<11} profile {target:>5}  live {shown:>9}  "
              f"{'MATCH' if ok else 'DIFF'}")
    unmapped = profile.get("unmapped", [])
    if unmapped:
        print("unmapped fields (not written by this tool):")
        print("  " + ", ".join(f"{k}={fields.get(k)}" for k in unmapped))
    print("RESULT:", "ALL MAPPED FIELDS MATCH" if diffs == 0 else
          f"{diffs} mapped field(s) differ")
    return 0 if diffs == 0 else 1


def cmd_apply(args):
    devices = discover_imc_devices()
    if not args.force:
        st = selftest(devices)
        if not st["ok"]:
            print("anchor check failed; refusing to write (use --force to override):",
                  file=sys.stderr)
            for msg in st["messages"]:
                print(f"  {msg}", file=sys.stderr)
            return 2
    try:
        profile = load_profile(args.profile)
    except (OSError, ValueError) as exc:
        print(f"cannot load profile: {exc}", file=sys.stderr)
        return 2
    fields = profile["fields"]
    byte_entries = []
    for name, (suffix, off, bi, lo, hi, note) in NAMED_FIELDS.items():
        key = profile_key(name)
        if key not in fields:
            continue
        target = int(fields[key])
        if not (lo <= target <= hi):
            print(f"{name} value {target} outside {lo}..{hi}", file=sys.stderr)
            return 2
        for mc in PROBE_MCS:
            dev = find_dev(devices, mc)
            if not dev:
                continue
            cur = read_cfg_dword(dev, off)
            old = (cur >> (8 * bi)) & 0xFF
            new = (cur & ~(0xFF << (8 * bi))) | (target << (8 * bi))
            byte_entries.append({
                "dev": dev, "off": off, "bi": bi, "cur": cur,
                "old": old, "new": new, "newval": target, "name": name,
            })

    bit_entries = []
    for name, spec in BITFIELDS.items():
        if name not in fields:
            continue
        target = int(fields[name])
        if not (spec["lo"] <= target <= spec["hi"]):
            print(f"{name} value {target} outside {spec['lo']}..{spec['hi']}",
                  file=sys.stderr)
            return 2
        for mc in spec["mcs"]:
            dev = find_dev(devices, mc)
            if not dev:
                continue
            cur = read_cfg_dword(dev, spec["off"])
            old = (cur >> spec["shift"]) & spec["mask"]
            new = ((cur & ~(spec["mask"] << spec["shift"])) |
                   ((target & spec["mask"]) << spec["shift"]))
            bit_entries.append({
                "dev": dev, "off": spec["off"], "cur": cur, "old": old,
                "new": new, "newval": target, "name": name,
                "shift": spec["shift"], "mask": spec["mask"],
                "restore": (f"sudo {Path(sys.argv[0]).name} set-byte "
                            f"--field {name} --value {old} --yes"),
            })

    if not byte_entries and not bit_entries:
        print("nothing mapped in this profile", file=sys.stderr)
        return 2

    print(f"profile: {profile.get('name', args.profile)}")
    print("mapped writes (each applies to both MCs):")
    for e in byte_entries:
        print(f"  {e['name']:<5} {e['dev']['name']} 0x{e['off']:03X} b{e['bi']}: "
              f"{e['old']} -> {e['newval']}")
    for e in bit_entries:
        print(f"  {e['name']:<5} {e['dev']['name']} 0x{e['off']:03X} bits: "
              f"{e['old']} -> {e['newval']}")

    # Several byte fields can share one dword (tRAS and tRFC are both in
    # 0xE04).  Merge them so the last write cannot undo an earlier one.
    merged = {}
    for e in byte_entries:
        key = (e["dev"]["name"], e["off"])
        m = merged.get(key)
        if m is None:
            m = {"dev": e["dev"], "off": e["off"], "cur": e["cur"],
                 "new": e["cur"], "changes": []}
            merged[key] = m
        m["new"] = ((m["new"] & ~(0xFF << (8 * e["bi"]))) |
                    (e["newval"] << (8 * e["bi"])))
        m["changes"].append((e["bi"], e["old"], e["newval"], e["name"]))

    # CL, tRCD and tRP all live in fn2 0x200.  Merge those writes too, or
    # the last one would put the other two fields back.
    bit_merged = {}
    for e in bit_entries:
        key = (e["dev"]["name"], e["off"])
        m = bit_merged.get(key)
        if m is None:
            m = {"dev": e["dev"], "off": e["off"], "cur": e["cur"],
                 "new": e["cur"], "bit_changes": []}
            bit_merged[key] = m
        m["new"] = ((m["new"] & ~(e["mask"] << e["shift"])) |
                    ((e["newval"] & e["mask"]) << e["shift"]))
        m["bit_changes"].append((e["name"], e["old"], e["newval"]))
    entries = list(merged.values()) + list(bit_merged.values())

    unmapped = profile.get("unmapped", [])
    if unmapped:
        print("not applied (unmapped):")
        print("  " + ", ".join(f"{k}={fields.get(k)}" for k in unmapped))

    if args.dry_run:
        print("dry run: nothing written")
        return 0
    if not args.yes:
        print("refusing without --yes (writes live hardware)")
        return 1
    return commit_writes(entries, "apply")


def cmd_set_bitfield(args):
    name = args.field
    spec = BITFIELDS[name]
    if not (spec["lo"] <= args.value <= spec["hi"]):
        print(f"{name} value {args.value} outside {spec['lo']}..{spec['hi']}",
              file=sys.stderr)
        return 2
    devices = discover_imc_devices()
    entries = []
    for mc in spec["mcs"]:
        dev = find_dev(devices, mc)
        if not dev:
            print(f"device {mc} not found", file=sys.stderr)
            return 2
        cur = read_cfg_dword(dev, spec["off"])
        oldval = (cur >> spec["shift"]) & spec["mask"]
        new = ((cur & ~(spec["mask"] << spec["shift"])) |
               ((args.value & spec["mask"]) << spec["shift"]))
        entries.append({"dev": dev, "cur": cur, "new": new, "old": oldval})
    hi_bit = spec["shift"] + spec["mask"].bit_length() - 1
    print(f"target: {name} (fn2 0x{spec['off']:03X} bits [{hi_bit}:{spec['shift']}]):")
    for e in entries:
        print(f"  {e['dev']['name']}: {e['old']} -> {args.value} "
              f"(dword 0x{e['cur']:08X} -> 0x{e['new']:08X})")
    if args.dry_run:
        print("dry run: nothing written")
        return 0
    if not args.yes:
        print("refusing without --yes (this writes live hardware)")
        return 1
    backup = save_snapshot("preset")
    print(f"pre-write snapshot: {backup}")
    off = spec["off"]
    try:
        for e in entries:
            write_cfg_dword(e["dev"], off, e["new"])
        verify_written(entries, off)
    except (OSError, HardwareError) as exc:
        print(f"write failed: {exc}", file=sys.stderr)
        restore_ok = restore_entries(entries, off)
        print(f"restore {'ok' if restore_ok else 'FAILED'}", file=sys.stderr)
        return 2
    print("write ok; read back all targets")
    for e in entries:
        print(f"to restore {e['dev']['name']}: sudo {Path(sys.argv[0]).name} "
              f"set-byte --field {name} --value {e['old']} --yes")
    return 0


def cmd_set_byte(args):
    if args.field and args.field in BITFIELDS:
        return cmd_set_bitfield(args)
    if args.field:
        if args.field not in NAMED_FIELDS:
            print(f"unknown field {args.field!r}; known: "
                  f"{', '.join(NAMED_FIELDS)}", file=sys.stderr)
            return 2
        _suffix, off, bi, lo, hi, _note = NAMED_FIELDS[args.field]
        if not (lo <= args.value <= hi):
            print(f"{args.field} value {args.value} outside {lo}..{hi}",
                  file=sys.stderr)
            return 2
        # Mapped fn0 fields live in both memory controllers.
        targets = PROBE_MCS
    else:
        if args.offset is None or args.byte is None:
            print("set-byte needs --field, or --offset and --byte", file=sys.stderr)
            return 2
        targets = (args.dev or ":0a.0",)
        off = args.offset
        bi = args.byte

    for suffix in targets:
        if (suffix, off, bi) not in WRITABLE_WHITELIST:
            allowed = ", ".join(f"{s} 0x{o:03X} b{b}"
                                for s, o, b in sorted(WRITABLE_WHITELIST))
            print(f"refusing: {suffix} 0x{off:03X} b{bi} is not in the verified "
                  f"writable whitelist.\nAllowed:\n  {allowed}", file=sys.stderr)
            return 2

    devices = discover_imc_devices()
    entries = []
    newval = args.value & 0xFF
    for suffix in targets:
        dev = find_dev(devices, suffix)
        if not dev:
            print(f"device {suffix} not found", file=sys.stderr)
            return 2
        cur = read_cfg_dword(dev, off)
        oldval = (cur >> (8 * bi)) & 0xFF
        new = (cur & ~(0xFF << (8 * bi))) | (newval << (8 * bi))
        entries.append({"dev": dev, "cur": cur, "new": new, "old": oldval})

    for e in entries:
        print(f"target: {e['dev']['name']} 0x{off:03X} b{bi}: "
              f"{e['old']} -> {newval} "
              f"(dword 0x{e['cur']:08X} -> 0x{e['new']:08X})")
    if args.dry_run:
        print("dry run: nothing written")
        return 0
    if not args.yes:
        print("refusing without --yes (this writes live hardware)")
        return 1

    backup = save_snapshot("preset")
    print(f"pre-write snapshot: {backup}")
    try:
        for e in entries:
            write_cfg_dword(e["dev"], off, e["new"])
        verify_written(entries, off)
    except (OSError, HardwareError) as exc:
        print(f"write failed: {exc}", file=sys.stderr)
        restore_ok = restore_entries(entries, off)
        print(f"restore {'ok' if restore_ok else 'FAILED'}", file=sys.stderr)
        return 2

    print("write ok; read back all targets")
    for e in entries:
        print(f"to restore {e['dev']['name']}: sudo {Path(sys.argv[0]).name} "
              f"set-byte --dev {e['dev']['name']} --offset 0x{off:03X} "
              f"--byte {bi} --value {e['old']} --yes")
    return 0


# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

def build_parser():
    p = argparse.ArgumentParser(
        prog="memtweak.py",
        description="Intel Skylake-SP iMC timing inspector (Linux port of "
                    "MemTweakIt).  read/dump are read-only; probe/set-byte "
                    "are guarded live-hardware writes.",
    )
    sub = p.add_subparsers(dest="cmd")

    def add_source(sp):
        sp.add_argument("--from", dest="from_file", metavar="DUMP.json",
                        help="decode a saved dump instead of live hardware")

    sp = sub.add_parser("read", help="decode and print timing anchors (default)")
    add_source(sp)
    sp.add_argument("--json", action="store_true", help="machine-readable output")
    sp.add_argument("--verbose", action="store_true",
                    help="also print legacy raw/candidate register diagnostics")
    sp.set_defaults(func=cmd_read)

    sp = sub.add_parser("dump", help="save a full iMC config-space snapshot")
    sp.add_argument("--out", metavar="FILE", help="output JSON (default dumps/imc-<ts>.json)")
    sp.set_defaults(func=cmd_dump)

    sp = sub.add_parser("raw", help="print raw config-space dwords")
    add_source(sp)
    sp.add_argument("--dev", metavar="SUBSTR", help="device name substring (default MC0 fn0)")
    sp.add_argument("--offset", type=lambda x: int(x, 0), metavar="HEX")
    sp.add_argument("--length", type=lambda x: int(x, 0), metavar="N")
    sp.add_argument("--all", action="store_true", help="include zero dwords")
    sp.set_defaults(func=cmd_raw)

    sp = sub.add_parser("diff", help="diff two saved dumps")
    sp.add_argument("a", metavar="A.json")
    sp.add_argument("b", metavar="B.json")
    sp.add_argument("--max", type=int, default=200, help="max changes per device")
    sp.add_argument("--ignore-dynamic", action="store_true",
                    help="skip registers known to change on their own")
    sp.set_defaults(func=cmd_diff)

    sp = sub.add_parser("selftest", help="check timing anchors")
    add_source(sp)
    sp.set_defaults(func=cmd_selftest)

    default_profile = str(Path(__file__).resolve().parent /
                          "profiles" / "windows-tune.json")

    sp = sub.add_parser("verify", help="compare a profile with live mapped fields")
    sp.add_argument("profile", nargs="?", default=default_profile)
    sp.set_defaults(func=cmd_verify)

    sp = sub.add_parser("apply", help="apply the mapped fields of a profile")
    sp.add_argument("profile", nargs="?", default=default_profile)
    sp.add_argument("--yes", action="store_true", help="actually write")
    sp.add_argument("--dry-run", action="store_true", help="print the plan only")
    sp.add_argument("--force", action="store_true",
                    help="apply even if the read-only anchor self-test fails")
    sp.set_defaults(func=cmd_apply)

    sp = sub.add_parser("probe",
                        help="non-destructive +1 writability probe of the live block")
    sp.add_argument("--include-fn2", action="store_true",
                    help="also probe the writable fn2 fields")
    sp.add_argument("--fn2-only", action="store_true",
                    help="only probe the writable fn2 fields")
    sp.add_argument("--delta", type=int, default=1, help="temporary byte delta (default 1)")
    sp.add_argument("--yes", action="store_true", help="actually write and restore")
    sp.add_argument("--dry-run", action="store_true", help="print the plan only")
    sp.set_defaults(func=cmd_probe)

    sp = sub.add_parser("set-byte", aliases=["set"],
                        help="guarded write of one verified-writable byte")
    sp.add_argument("--field", choices=sorted(list(NAMED_FIELDS) + list(BITFIELDS)),
                    help="mapped field name (fn0 byte or fn2 bitfield)")
    sp.add_argument("--dev", metavar="SUBSTR", help="device suffix (default :0a.0)")
    sp.add_argument("--offset", type=lambda x: int(x, 0), metavar="HEX")
    sp.add_argument("--byte", type=int, choices=(0, 1, 2, 3))
    sp.add_argument("--value", type=lambda x: int(x, 0), required=True,
                    help="new byte value (decimal or 0x..)")
    sp.add_argument("--yes", action="store_true", help="actually write")
    sp.add_argument("--dry-run", action="store_true", help="print old/new only")
    sp.set_defaults(func=cmd_set_byte)

    return p


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    if not argv:
        argv = ["read"]
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return args.func(args)
    except HardwareError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except FileNotFoundError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())

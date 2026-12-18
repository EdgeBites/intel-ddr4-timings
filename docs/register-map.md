# Register map and evidence

Validated on a Dell Precision 7820 Tower (BIOS 2.1.4), Xeon Gold 6138
(Skylake-SP), 5 x 8 GB Samsung DDR4-2133 RDIMMs.

## Why not MCHBAR?

The client/Skylake MCHBAR path is not available on this Dell server board:

- host bridge `0000:00:00.0` offset `0x48` is hardwired 0;
- offset `0x50` (currently `0x903FE000`) cannot be enabled (bit 0 does not
  stick, both via sysfs and via raw ECAM/CF8 port I/O);
- the window reads `0xFFFFFFFF`.

The live timing block is instead in the **iMC extended config space**:

```text
0000:64:0a.0 .. 0000:64:0a.4   memory controller 0
0000:64:0c.0 .. 0000:64:0c.4   memory controller 1
```

The tool reads/writes `/sys/bus/pci/devices/<dev>/config` as root. It does
not use `/dev/mem` and needs no kernel module.

## Read-only shadow registers

| Field | Location | Current | Notes |
|---|---|---|---|
| CL / tRCD / tRP | `fn0 +0xA80` | 13 / 13 / 13 | bytes, timing = byte + 6 |
| tRAS | `fn0 +0x108..0x114` | 30 | four copies, low byte |
| tREFI | `fn0 +0xD78..0xDB0` | 32767 | low 16 bits, nine copies |

Writes to these registers are ignored. They are kept as anchor checks in
`selftest`. The `0xA80` shadow is stale on this board (it reads 13-13-13
even when the live primary timings differ); live values are decoded from
`fn2 0x200`.

## Live mapped fields

All bitfields are stored directly (no offset encoding). Windows MemTweakIt
before/after config-space diffs were used to determine each field. Every
field is read/written on both memory controllers (`fn2` of `0000:64:0a` and
`0000:64:0c`).

### fn0 byte fields

| Field | Register | Byte | Windows baseline -> applied |
|---|---|---|---|
| tRAS | `fn0 0xE04` | b0 | 31 -> 30 |
| tRFC / REF Cycle | `fn0 0xE04` | b1 | 224 -> 230 |
| tFAW | `fn0 0xE08` | b2 | 19 -> 16 |

### fn2 bitfields

| Field | Register | Bits | Windows diff |
|---|---|---|---|
| tRCD | `0x200` | `[7:0]` | 13 -> 14 |
| CL | `0x200` | `[14:9]` | 15 -> 14 |
| tRP | `0x200` | `[31:27]` | 13 -> 14 |
| tRRD | `0x204` | `[3:0]` | 4 -> 5 |
| tRTP | `0x204` | `[7:4]` | 8 -> 9 |
| tCKE | `0x204` | `[11:8]` | 6 -> 7 |
| tWTR | `0x204` | `[15:12]` | 3 -> 4 |
| tRPRDEN | `0x204` | `[23:22]` | 2 -> 3 |
| tWR | `0x204` | `[29:24]` | 16 -> 17 |
| t_RRDR | `0x208` | `[1:0]` | 2 -> 3 |
| t_RRDD | `0x208` | `[4:3]` | 2 -> 3 |
| t_WWDR | `0x208` | `[8:6]` | 3 -> 4 |
| t_WWDD | `0x208` | `[11:9]` | 3 -> 4 |
| t_WRDR | `0x208` | `[19:18]` | 1 -> 2 |
| t_WRDD | `0x208` | `[22:21]` | 2 -> 3 |
| t_CCD | `0x208` | `[27]` | 0 -> 1 |
| tREFI | `0x214` | `[15:0]` | 32767 -> 32766 |
| tRRD_L | `0x2A0` | `[3:0]` | 4 -> 5 |
| tWTR_L | `0x2A0` | `[11:8]` | 8 -> 9 |
| t_CCD_L | `0x2A0` | `[19:16]` | 2 -> 3 |
| t_CCD_WR_L | `0x2A0` | `[27:24]` | 2 -> 3 |

Fields sharing a dword (`0x200`, `0x204`, `0x208`, `0x2A0`) are merged by
`apply` so changing one field cannot undo another.

Still unmapped:

- `CR` — command-rate changes are disabled in the Windows batch mapper by
  request.
- `tWCL` — the Windows test was interrupted after the baseline dump.
- `t_RWDR`, `t_RWDD`, `t_RWSR`, `t_CCD_WR`, `t_RRDS`, `t_RWDS`, `t_WRDS`,
  `t_WWDS` — the `+1` tests caused training-register churn but changed no
  timing register; a different test value is needed to map them.

## Probe results and reserved registers

Non-destructive `+1` write/read-back/restore probes produced:

```text
0xE00  12 07 00 00   b0 w, b1 r
0xE04  1F E6 00 00   b0 w, b1 w
0xE08  00 E8 10 00   b1 w, b2 w
0xE0C  90 41 C8 00   b2 w
0xE1C  98 00 BA 00   b0 r, b2 r
0xEA0  A0 0F 5C 44   all four writable
0xEA8  00 E8 03 00   b1 w, b2 r
```

`w` = changed value read back (writable); `r` = write ignored.

fn2 writable fields (`0000:64:0a.2`):

```text
0x108  15 02 07 98   b0/b1/b2 writable
0x110  4B 50 00 00   b0/b1 writable
0x114  4B 50 00 00   b0/b1 writable
```

`0x10C` is a **command/status register**. Do not write it. An early probe
cleared it on MC0 (3 -> 0) and it did not restore by writing the old value;
no instability was observed, but the tool deliberately excludes it.

Low-confidence value-based candidates (read-only, never written):

| Candidate | Location | Current | Guess |
|---|---|---|---|
| CR? | `0000:64:0a.2+0x108 b1` | 2 | small field; encoding unknown |
| tREFI? | `0000:64:0a.2+0x15C low16` | 32767 | high 16 bits are dynamic |

## Dynamic register offsets

`diff --ignore-dynamic` and the Windows differ skip offsets that change on
their own (training/counters/status). The offset sets live in
`DYNAMIC_OFFSETS` in `memtweak.py` and the matching list in
`windows/diff-dumps.ps1`.

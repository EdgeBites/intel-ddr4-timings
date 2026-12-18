# intel-ddr4-timings

Linux tool to inspect and safely control Intel Skylake-SP / Purley memory
controller DRAM timing registers through the iMC PCI configuration space.
It is a Linux port of the useful timing-control portion of ASUS
**MemTweakIt**.

Validated on:

- Dell Precision 7820 Tower (BIOS 2.1.4)
- Intel Xeon Gold 6138 (Skylake-SP)
- 5 x 8 GB Samsung DDR4-2133 RDIMMs

The Windows-side PowerShell tools in `windows/` document the
before/after-oracle method used to map the registers.

> **Warning:** writing iMC timing registers affects live memory
> operation. Wrong timings can hang or corrupt the machine. These mappings
> and hardware checks are validated only for the configuration above.
> Read the code and use `--dry-run` before writing.

The tool does not use `/dev/mem` and needs no kernel module. It reads and
writes `/sys/bus/pci/devices/<dev>/config` as root, using only the Python
standard library.

## Usage

Run as root:

```bash
# read-only snapshot: mapped fields, anchors, selftest
sudo ./memtweak.py read
sudo ./memtweak.py read --verbose
sudo ./memtweak.py read --json

# save/compare full config-space dumps
sudo ./memtweak.py dump
./memtweak.py diff dumps/a.json dumps/b.json
./memtweak.py diff --ignore-dynamic dumps/a.json dumps/b.json

# raw config-space dwords
sudo ./memtweak.py raw --offset 0xE00 --length 0x20
sudo ./memtweak.py raw --dev :0a.2 --offset 0x100 --length 0x20

# guarded writes of one mapped field
sudo ./memtweak.py set-byte --field CL --value 14 --dry-run
sudo ./memtweak.py set-byte --field CL --value 14 --yes
sudo ./memtweak.py set-byte --field tRFC --value 230 --yes
sudo ./memtweak.py set-byte --field tRP --value 13 --yes

# profile compare/apply
sudo ./memtweak.py verify
sudo ./memtweak.py apply --dry-run
sudo ./memtweak.py apply --yes          # refuses if anchor selftest fails
sudo ./memtweak.py apply --yes --force  # override the anchor guard

# non-destructive writability probe (+1, read back, restore)
sudo ./memtweak.py probe --dry-run
sudo ./memtweak.py probe --yes
```

`set-byte` refuses locations outside the verified-writable whitelist. Live
writes save a pre-write snapshot under `dumps/`, read back every target,
and restore the old values if a write does not stick. `apply --yes` writes
all mapped fields in `profiles/windows-tune.json` to both memory
controllers. Runtime timings reset on reboot.

## Mapped fields

| Register | Fields |
|---|---|
| `fn0 0xE04` / `0xE08` | `tRAS`, `tRFC` (REF Cycle), `tFAW` |
| `fn2 0x200` | `CL`, `tRCD`, `tRP` |
| `fn2 0x204` | `tRRD`, `tRTP`, `tCKE`, `tWTR`, `tRPRDEN`, `tWR` |
| `fn2 0x208` | `t_RRDR`, `t_RRDD`, `t_WWDR`, `t_WWDD`, `t_WRDR`, `t_WRDD`, `t_CCD` |
| `fn2 0x214` | `tREFI` |
| `fn2 0x2A0` | `tRRD_L`, `tWTR_L`, `t_CCD_L`, `t_CCD_WR_L` |

Still unmapped: `CR` (command-rate changes are disabled in the Windows
batch mapper), `tWCL`, and `t_RWDR`, `t_RWDD`, `t_RWSR`, `t_CCD_WR`,
`t_RRDS`, `t_RWDS`, `t_WRDS`, `t_WWDS` (the `+1` Windows tests changed no
timing register).

See [`docs/register-map.md`](docs/register-map.md) for exact bit positions,
Windows diff evidence, probe results, and reserved registers.

## Windows mapping oracle

The PowerShell scripts in [`windows/`](windows/README.md) use the CPU-Z SDK
driver loaded by MemTweakIt to dump iMC config space before/after changes
in the MemTweakIt UI. They are PowerShell-only and need no Python on
Windows.

```bat
windows\one-step.cmd CL 14
windows\Map-AllFields.cmd
windows\Get-MemTweakItValues.cmd
```

The resulting JSON dumps are compatible with `memtweak.py read --from` and
`memtweak.py diff`.

## Optional boot-time apply

`systemd/install.sh` generates and installs
`intel-ddr4-timings-apply.service`, which runs `apply --yes` at boot:

```bash
sudo ./systemd/install.sh
```

See [`systemd/README.md`](systemd/README.md). It is not installed
automatically.

## Repository layout

```text
memtweak.py          CLI (stdlib only)
profiles/            timing profiles
windows/             PowerShell oracle / Windows mapping tools
systemd/             optional boot-time apply unit
docs/                register map and mapping evidence
dumps/               local snapshots (git-ignored)
re/                  local reverse-engineering artifacts (git-ignored)
```

## License

MIT — see [`LICENSE`](LICENSE).

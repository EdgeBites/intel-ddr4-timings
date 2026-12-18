# Windows-side oracle dump / one-command mapping

This is the Windows half of the register-mapping workflow.  It uses the
CPU-Z SDK driver that MemTweakIt loads:

```
device:  \\.\CPUZ151
IOCTL:   0x9C402708   read physical dword
input:   uint32 physical_address, uint32 compare_dword
output:  uint32 value
```

The compare dword is the dword at the mapped page base (for PCI ECAM that is
the vendor/device ID).  The scripts handle that automatically.

## One command

Boot Windows, start `C:\prog\MemTweakIt.exe` **as Administrator**, then from
an Administrator prompt in this folder:

```bat
one-step.cmd CL 14
```

It will:

1. read the current CL from the visible MemTweakIt window;
2. dump the baseline iMC config space;
3. change CL to `14` and click **Apply**, auto-confirming the warning;
4. dump the after state;
5. print the changed dwords (with dynamic/training offsets filtered);
6. restore CL to its old value.

Useful variants:

```bat
one-step.cmd tRCD 14
one-step.cmd tRP 14
one-step.cmd tREFI 30000
one-step.cmd CL 15 --keep     :: leave the new value applied
```

The field names are the MemTweakIt Timings #1 names: `CL`, `tRCD`, `tRP`,
`tRAS`, `CR`, `tRRD`, `tRRD_L`, `REF Cycle`/`tRFC`, `tREFI`, `tWR`, `tRTP`,
`tFAW`, `tWTR`, `tWTR_L`, `tCKE`, `tWCL`, and the tertiary names
(`t_RRDR`, `t_CCD`, ...).

Outputs:

```
dumps/win-before.txt     current value
dumps/win-baseline.json  before dump
dumps/win-after.json     after dump
dumps/win-diff.txt       register diff
```

Send back `win-diff.txt` (or the two JSON files).  The changed dword is the
live register for that field.  Repeat for the remaining fields.

## Batch-map everything in one session

Instead of one run per field, use the batch mapper.  It reads all current
values first, then for each unmapped field saves a baseline dump, changes
the field to a safer nearby value (`+1` for timings, `-1` for `tREFI`;
`CR` is skipped and never changed), dumps again, diffs with dynamic registers filtered,
and restores the old value.  MemTweakIt must already be running (the script
starts it if needed).

```bat
Map-AllFields.cmd
```

Useful variants:

```bat
Map-AllFields.cmd -Only tRCD,tRP
Map-AllFields.cmd -IncludeMapped
```

Outputs:

```
memtweakit-values.json / .txt     all 34 current Timings #1 values
Set-MemTweakItField.log           per-field UI helper log
Map-AllFields.log                 batch progress log
dumps\map-all\
  values-start.json               values before any test
  <field>-baseline.json
  <field>-after.json
  <field>-diff.txt
  map-summary.txt                 old/test/restore status per field
```

The script aborts the run if a dump fails and warns loudly if any field is
not restored to its starting value.  To read only the current values without
testing anything, run:

```bat
Get-MemTweakItValues.cmd
```

which writes `memtweakit-values.json` and `memtweakit-values.txt` using the
helper's `-List` mode.

## Manual two-run fallback

If `one-step.cmd` fails before the UI automation step, you can still use the
pure dumper:

1. Run `dump-imc.cmd` → `imc-windows-<timestamp>.json`.
2. Change one timing in MemTweakIt and click Apply.
3. Run `dump-imc.cmd` again.
4. On Linux:

   ```bash
   cd ~/proj/intel-ddr4-timings
   ./memtweak.py diff --ignore-dynamic baseline.json after.json
   ```

## Notes

- The `windows` folder is self-contained and **PowerShell only** (no
  Python needed): `one-step.cmd` uses the local `diff-dumps.ps1`.  It can be
  copied anywhere on the Windows drive.
- `dump-imc.ps1` finds the ECAM base from the ACPI `MCFG` table and falls
  back to `0x80000000`.  It reads `0000:64:0a.0-4` and `0000:64:0c.0-4`.
- `diff-dumps.ps1` is a standalone PowerShell/C# differ; `-IgnoreDynamic`
  hides training/counter/status registers.
- `Set-MemTweakItField.ps1` is a parameterized version of the tested
  `MemTweakIt-Auto-v2.ps1`.  It only resolves visible controls (never the
  hidden shadow copies), verifies the read-back, and aborts before Apply if
  the field cannot be set.
- Batch mapping has verified:
  - primary fields in `fn2 0x200`: `tRCD` `[7:0]`, `CL` `[14:9]`, `tRP` `[31:27]`;
  - secondary/tertiary fields in `fn2 0x204/0x208/0x214/0x2A0`:
    `tRRD`, `tRTP`, `tCKE`, `tWTR`, `tRPRDEN`, `tWR`, `t_RRDR`, `t_RRDD`,
    `t_WWDR`, `t_WWDD`, `t_WRDR`, `t_WRDD`, `t_CCD`, `tREFI`, `tRRD_L`,
    `tWTR_L`, `t_CCD_L`, `t_CCD_WR_L`;
  - `tRAS`, `tRFC` and `tFAW` in `fn0 0xE04`/`0xE08`.
- CR changes are disabled in `Map-AllFields.ps1` (CR is reported as
  `SKIP-DISABLED` and never changed).
- Mapped fields are skipped by default in `Map-AllFields.cmd`; use `-Only`
  or `-IncludeMapped` to retest them. Remaining unmapped: `CR`, `tWCL`,
  `t_RWDR`, `t_RWDD`, `t_RWSR`, `t_CCD_WR`, `t_RRDS`, `t_RWDS`, `t_WRDS`,
  `t_WWDS` (the last eight had no timing-register change on their `+1`
  test).
- If a step fails, send `Map-AllFields.log`, `dump-imc.log`,
  `Set-MemTweakItField.log`, and the console output.
- Only change timings that are known stable.  Increasing latency is safe;
  decreasing it can hang the machine.  The existing Windows tune is the safe
  reference.

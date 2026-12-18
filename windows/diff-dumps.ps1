# diff-dumps.ps1
#
# Standalone register-dump differ (PowerShell only, no Python).
#
# Usage:
#   diff-dumps.ps1 -A baseline.json -B after.json
#   diff-dumps.ps1 -A baseline.json -B after.json -IgnoreDynamic
#
# Compatible with dumps written by dump-imc.ps1 and memtweak.py.

param(
    [Parameter(Mandatory=$true)][string]$A,
    [Parameter(Mandatory=$true)][string]$B,
    [switch]$IgnoreDynamic,
    [int]$Max = 200
)

$ErrorActionPreference = 'Stop'

if (-not ('DiffTool' -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;

public static class DiffTool {
    static HashSet<int> GetDynamic(string name) {
        HashSet<int> s = new HashSet<int>();
        if (name.EndsWith(":0a.0", StringComparison.Ordinal) ||
            name.EndsWith(":0c.0", StringComparison.Ordinal)) {
            int[] v = { 0x90C, 0x910, 0x930, 0x950, 0xC20, 0xC70, 0xCC0,
                        0xE18, 0xE8C, 0xE9C };
            foreach (int x in v) s.Add(x);
        } else if (name.EndsWith(":0a.1", StringComparison.Ordinal) ||
                   name.EndsWith(":0c.1", StringComparison.Ordinal)) {
            int[] v = { 0xA24, 0xD20 };
            foreach (int x in v) s.Add(x);
        } else if (name.EndsWith(":0a.2", StringComparison.Ordinal) ||
                   name.EndsWith(":0c.2", StringComparison.Ordinal)) {
            int[] v = { 0x10C, 0x150, 0x15C, 0x198, 0x1A0, 0x1A4, 0x1E4,
                        0x1E8, 0x1EC, 0x1F0, 0x404, 0x508, 0x50C, 0x510,
                        0x514, 0x518, 0x658, 0x664, 0x710 };
            foreach (int x in v) s.Add(x);
        } else if (name.EndsWith(":0a.3", StringComparison.Ordinal) ||
                   name.EndsWith(":0c.3", StringComparison.Ordinal)) {
            int[] v = { 0x080, 0x08C, 0x0A0, 0x138, 0x178, 0x17C, 0x180,
                        0x184, 0x188, 0x19C };
            foreach (int x in v) s.Add(x);
        }
        return s;
    }

    static byte[] HexToBytes(string hex) {
        if (hex == null) return new byte[0];
        int n = hex.Length / 2;
        byte[] b = new byte[n];
        for (int i = 0; i < n; i++)
            b[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16);
        return b;
    }

    static string Bytes4(uint v) {
        return string.Format("{0:X2} {1:X2} {2:X2} {3:X2}",
            v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF);
    }

    public static string[] DiffDevice(string name, string aHex, string bHex,
                                      bool ignoreDynamic, int max) {
        byte[] a = HexToBytes(aHex);
        byte[] b = HexToBytes(bHex);
        HashSet<int> dyn = ignoreDynamic ? GetDynamic(name) : null;
        List<string> outList = new List<string>();
        int n = Math.Min(a.Length, b.Length);
        for (int o = 0; o + 4 <= n; o += 4) {
            if (dyn != null && dyn.Contains(o)) continue;
            uint va = BitConverter.ToUInt32(a, o);
            uint vb = BitConverter.ToUInt32(b, o);
            if (va != vb) {
                outList.Add(string.Format(
                    "  0x{0:X3}: 0x{1:X8} -> 0x{2:X8}   bytes {3} -> {4}",
                    o, va, vb, Bytes4(va), Bytes4(vb)));
                if (outList.Count >= max) break;
            }
        }
        return outList.ToArray();
    }
}
"@
}

$da = Get-Content -LiteralPath $A -Raw | ConvertFrom-Json
$db = Get-Content -LiteralPath $B -Raw | ConvertFrom-Json

$ma = @{}
foreach ($d in @($da.devices)) {
    if ($d) { $ma[[string]$d.name] = [string]$d.data_hex }
}
$mb = @{}
foreach ($d in @($db.devices)) {
    if ($d) { $mb[[string]$d.name] = [string]$d.data_hex }
}

$names = @((@($ma.Keys) + @($mb.Keys)) | Sort-Object -Unique)
$total = 0
foreach ($name in $names) {
    if (-not $ma.ContainsKey($name) -or -not $mb.ContainsKey($name)) {
        Write-Output ("{0}: only in one dump" -f $name)
        continue
    }
    $changes = [DiffTool]::DiffDevice($name, $ma[$name], $mb[$name],
                                      [bool]$IgnoreDynamic, $Max)
    if ($changes.Length -gt 0) {
        Write-Output ("{0}: {1} changed dword(s)" -f $name, $changes.Length)
        foreach ($c in $changes) { Write-Output $c }
        $total += $changes.Length
    }
}
if ($total -eq 0) { Write-Output 'no differences' }
exit 0

# dump-imc.ps1
#
# Windows-side iMC config-space dumper (PowerShell only, no Python).
# Uses the CPU-Z SDK driver that MemTweakIt loads at startup:
#   device \\.\CPUZ151, IOCTL 0x9C402708 (read physical dword)
#   input : uint32 physical_address, uint32 compare_dword
#   output: uint32 value
#
# Reads 0000:64:0a.0-4 and 0000:64:0c.0-4 via the ACPI MCFG ECAM base.
# Output JSON is compatible with memtweak.py read --from / diff.
#
# Usage:
#   dump-imc.ps1
#   dump-imc.ps1 -Out imc-windows-after.json
#
# Run elevated, with MemTweakIt already running so cpuz151 is loaded.

param(
    [string]$Out = ''
)

$ErrorActionPreference = 'Stop'

$transcript = Join-Path $PSScriptRoot 'dump-imc.log'
try { Start-Transcript -Path $transcript -Append | Out-Null } catch {}

if (-not ('ImcDump' -as [type])) {
Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;

public class PageResult {
    public byte[] Data;
    public uint First;
    public int Failures;
}

public static class ImcDump {
    const uint GENERIC_READ = 0x80000000;
    const uint GENERIC_WRITE = 0x40000000;
    const uint FILE_SHARE_READ = 1;
    const uint FILE_SHARE_WRITE = 2;
    const uint OPEN_EXISTING = 3;
    const uint IOCTL_READ_PHYS = 0x9C402708;

    [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share,
        IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf,
        uint inSize, byte[] outBuf, uint outSize, out uint returned,
        IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern uint GetSystemFirmwareTable(uint provider, uint table,
        byte[] buffer, uint size);

    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();

    [StructLayout(LayoutKind.Sequential)]
    struct LUID { public uint LowPart; public int HighPart; }
    [StructLayout(LayoutKind.Sequential)]
    struct LUID_AND_ATTRIBUTES { public LUID Luid; public uint Attributes; }
    [StructLayout(LayoutKind.Sequential)]
    struct TOKEN_PRIVILEGES { public uint PrivilegeCount; public LUID_AND_ATTRIBUTES Privileges; }

    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess,
        out IntPtr tokenHandle);
    [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool LookupPrivilegeValueW(string systemName, string name,
        out LUID luid);
    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool AdjustTokenPrivileges(IntPtr tokenHandle,
        bool disableAllPrivileges, ref TOKEN_PRIVILEGES newState,
        uint bufferLength, IntPtr previousState, IntPtr returnLength);

    public static string OpenedPath;
    public static string McfgSource;
    public static string LastOpenError;
    public static string PrivilegeStatus;

    public static bool EnableLoadDriverPrivilege() {
        IntPtr token = IntPtr.Zero;
        if (!OpenProcessToken(GetCurrentProcess(), 0x0028, out token)) {
            int e = Marshal.GetLastWin32Error();
            PrivilegeStatus = "OpenProcessToken failed: " + e + " (" +
                new Win32Exception(e).Message + ")";
            return false;
        }
        try {
            LUID luid;
            if (!LookupPrivilegeValueW(null, "SeLoadDriverPrivilege", out luid)) {
                int e = Marshal.GetLastWin32Error();
                PrivilegeStatus = "LookupPrivilegeValue failed: " + e + " (" +
                    new Win32Exception(e).Message + ")";
                return false;
            }
            TOKEN_PRIVILEGES tp = new TOKEN_PRIVILEGES();
            tp.PrivilegeCount = 1;
            tp.Privileges = new LUID_AND_ATTRIBUTES();
            tp.Privileges.Luid = luid;
            tp.Privileges.Attributes = 0x00000002; // SE_PRIVILEGE_ENABLED
            if (!AdjustTokenPrivileges(token, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero)) {
                int e = Marshal.GetLastWin32Error();
                PrivilegeStatus = "AdjustTokenPrivileges failed: " + e + " (" +
                    new Win32Exception(e).Message + ")";
                return false;
            }
            int err = Marshal.GetLastWin32Error();
            if (err == 1300) { // ERROR_NOT_ALL_ASSIGNED
                PrivilegeStatus = "SeLoadDriverPrivilege not held (ERROR_NOT_ALL_ASSIGNED)";
                return false;
            }
            PrivilegeStatus = "SeLoadDriverPrivilege enabled";
            return true;
        } finally {
            if (token != IntPtr.Zero) CloseHandle(token);
        }
    }

    public static IntPtr OpenDriver() {
        OpenedPath = null;
        LastOpenError = "";
        PrivilegeStatus = "";
        EnableLoadDriverPrivilege();
        string[] candidates = new string[] {
            "\\\\.\\CPUZ151", "\\\\.\\cpuz151",
            "\\\\.\\Global\\CPUZ151", "\\\\.\\Global\\cpuz151"
        };
        uint[] accesses = new uint[] {
            GENERIC_READ | GENERIC_WRITE, GENERIC_READ, GENERIC_WRITE, 0
        };
        foreach (string p in candidates) {
            foreach (uint acc in accesses) {
                IntPtr h = CreateFileW(p, acc, FILE_SHARE_READ | FILE_SHARE_WRITE,
                    IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero);
                if (h != IntPtr.Zero && h != new IntPtr(-1)) {
                    OpenedPath = p;
                    return h;
                }
                int err = Marshal.GetLastWin32Error();
                if (LastOpenError.Length == 0) {
                    LastOpenError = p + " access=0x" + acc.ToString("X") +
                        " error=" + err + " (" +
                        new Win32Exception(err).Message + ")";
                }
            }
        }
        return IntPtr.Zero;
    }

    public static void Close(IntPtr h) {
        if (h != IntPtr.Zero && h != new IntPtr(-1)) CloseHandle(h);
    }

    static uint ReadPhys(IntPtr h, uint addr, uint compare) {
        byte[] inBuf = new byte[8];
        Buffer.BlockCopy(BitConverter.GetBytes(addr), 0, inBuf, 0, 4);
        Buffer.BlockCopy(BitConverter.GetBytes(compare), 0, inBuf, 4, 4);
        byte[] outBuf = new byte[4];
        uint returned;
        if (!DeviceIoControl(h, IOCTL_READ_PHYS, inBuf, 8, outBuf, 4,
                             out returned, IntPtr.Zero)) {
            throw new Win32Exception(Marshal.GetLastWin32Error());
        }
        return BitConverter.ToUInt32(outBuf, 0);
    }

    public static ulong GetMcfgBase() {
        uint provider = 0x41435049;   // 'ACPI'
        uint table = 0x4746434D;      // 'MCFG'
        uint size = GetSystemFirmwareTable(provider, table, null, 0);
        if (size == 0) {
            McfgSource = "fallback (MCFG unavailable)";
            return 0x80000000UL;
        }
        byte[] buf = new byte[(int)size];
        uint got = GetSystemFirmwareTable(provider, table, buf, size);
        if (got == 0) {
            McfgSource = "fallback (MCFG read failed)";
            return 0x80000000UL;
        }
        int off = 44;  // ACPI header 36 + 8 reserved
        while (off + 16 <= (int)got) {
            ulong baseAddr = BitConverter.ToUInt64(buf, off);
            byte startBus = buf[off + 10];
            byte endBus = buf[off + 11];
            if (startBus <= 0x64 && 0x64 <= endBus) {
                McfgSource = "MCFG entry bus " + startBus.ToString("x2") +
                             "-" + endBus.ToString("x2");
                return baseAddr;
            }
            off += 16;
        }
        McfgSource = "fallback (no MCFG entry for bus 64)";
        return 0x80000000UL;
    }

    public static PageResult ReadPage(IntPtr h, ulong ecamBase, int bus,
                                      int dev, int fn) {
        ulong base64 = ecamBase + ((ulong)bus << 20) +
                       ((ulong)dev << 15) + ((ulong)fn << 12);
        if (base64 > 0xFFFFFFFFUL)
            throw new Exception("ECAM address above 4 GiB");
        uint baseAddr = (uint)base64;
        uint expected = 0x20408086u | ((uint)fn << 16);
        uint[] candidates = new uint[] {
            expected, 0x20408086, 0x20418086, 0x20428086,
            0x20438086, 0x20448086, 0
        };
        uint compare = 0;
        uint first = 0;
        bool found = false;
        string last = null;
        foreach (uint c in candidates) {
            try {
                uint v = ReadPhys(h, baseAddr, c);
                if (v != 0xAAAAAAAA && v != 0xBBBBBBBB && v != 0xCCCCCCCC) {
                    compare = c;
                    first = v;
                    found = true;
                    break;
                }
            } catch (Exception ex) {
                last = ex.Message;
            }
        }
        if (!found) {
            throw new Exception("could not read page base for " +
                bus.ToString("x2") + ":" + dev.ToString("x2") + "." + fn +
                (last != null ? ": " + last : ""));
        }
        byte[] data = new byte[4096];
        Buffer.BlockCopy(BitConverter.GetBytes(first), 0, data, 0, 4);
        int failures = 0;
        for (int off = 4; off < 4096; off += 4) {
            uint v = 0xFFFFFFFF;
            try {
                v = ReadPhys(h, baseAddr + (uint)off, compare);
            } catch {
                v = 0xFFFFFFFF;
            }
            if (v == 0xAAAAAAAA || v == 0xBBBBBBBB || v == 0xCCCCCCCC)
                failures++;
            Buffer.BlockCopy(BitConverter.GetBytes(v), 0, data, off, 4);
        }
        PageResult r = new PageResult();
        r.Data = data;
        r.First = first;
        r.Failures = failures;
        return r;
    }
}
"@
}

$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Host ("PowerShell {0}, elevated={1}" -f $PSVersionTable.PSVersion.ToString(), $elevated)
if (-not $elevated) {
    Write-Error 'run this from an Administrator prompt'
    exit 2
}

if (-not $Out) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $Out = Join-Path $PSScriptRoot ("imc-windows-{0}.json" -f $stamp)
}
if (-not [System.IO.Path]::IsPathRooted($Out)) {
    $Out = Join-Path (Get-Location).Path $Out
}
$Out = [System.IO.Path]::GetFullPath($Out)
$outDir = [System.IO.Path]::GetDirectoryName($Out)
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) {
    [System.IO.Directory]::CreateDirectory($outDir) | Out-Null
}

$handle = [ImcDump]::OpenDriver()
$path = [ImcDump]::OpenedPath
Write-Host ("privilege: {0}" -f [ImcDump]::PrivilegeStatus)
if ($handle -eq [IntPtr]::Zero) {
    Write-Host 'cannot open the CPU-Z driver device.' -ForegroundColor Red
    Write-Host ("last open error: {0}" -f [ImcDump]::LastOpenError)
    Write-Host 'Start MemTweakIt as Administrator first (it loads cpuz151_x64.sys), then run this script again.'
    exit 2
}
Write-Host ("opened {0}" -f $path)

$ecam = [ImcDump]::GetMcfgBase()
$source = [ImcDump]::McfgSource
Write-Host ("ECAM base: 0x{0:X} ({1})" -f [uint64]$ecam, $source)
if ($ecam -gt [uint64]4294967295) {
    Write-Host 'ECAM base is above 4 GiB; the CPU-Z IOCTL path uses 32-bit physical addresses.' -ForegroundColor Red
    [ImcDump]::Close($handle)
    exit 2
}

$devices = New-Object System.Collections.ArrayList
try {
    foreach ($dev in @(0x0A, 0x0C)) {
        for ($fn = 0; $fn -lt 5; $fn++) {
            try {
                $res = [ImcDump]::ReadPage($handle, [uint64]$ecam, 0x64, $dev, $fn)
                $vid = [int]($res.First -band 0xFFFF)
                $did = [int](($res.First -shr 16) -band 0xFFFF)
                $id = ('{0:x4}:{1:x4}' -f $vid, $did)
                $name = ('0000:{0:x2}:{1:x2}.{2}' -f 0x64, $dev, $fn)
                $hex = [BitConverter]::ToString($res.Data).Replace('-', '').ToLowerInvariant()
                $entry = [ordered]@{
                    name = $name
                    id = $id
                    size = 4096
                    data_hex = $hex
                    failures = $res.Failures
                }
                [void]$devices.Add($entry)
                Write-Host ("  {0} {1} failures={2}" -f $name, $id, $res.Failures)
            } catch {
                Write-Host ("  64:{0:x2}.{1} failed: {2}" -f $dev, $fn, $_.Exception.Message) -ForegroundColor Yellow
            }
        }
    }
} finally {
    [ImcDump]::Close($handle)
}

if ($devices.Count -eq 0) {
    Write-Host 'no devices dumped' -ForegroundColor Red
    exit 2
}

$doc = [ordered]@{
    schema = 1
    tool = 'memtweak-windows-dump'
    version = '0.1.0'
    timestamp = (Get-Date).ToUniversalTime().ToString('o')
    host = [ordered]@{
        hostname = $env:COMPUTERNAME
        kernel = [System.Environment]::OSVersion.VersionString
        arch = $env:PROCESSOR_ARCHITECTURE
        note = 'Windows MemTweakIt oracle dump'
    }
    dmi = @{}
    devices = $devices
}

$json = $doc | ConvertTo-Json -Depth 6
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false
[System.IO.File]::WriteAllText($Out, $json + "`n", $utf8NoBom)
Write-Host ("`nwrote {0}" -f $Out)
Write-Host "`nNext: change ONE timing in MemTweakIt, click Apply, then run this script again with -Out imc-windows-after.json."
Write-Host "Or just run one-step.cmd - it does the dump, change, dump, diff and restore automatically."
exit 0

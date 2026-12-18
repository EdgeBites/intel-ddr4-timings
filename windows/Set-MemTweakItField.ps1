# Set-MemTweakItField.ps1
#
# Minimal, parameterized version of the tested MemTweakIt-Auto-v2 UI driver.
# It changes ONE visible Timings #1 field, verifies the read-back, and clicks
# Apply (auto-confirming the warning dialog).  It never touches hidden shadow
# controls.
#
# Usage:
#   Set-MemTweakItField.ps1 -Field CL -ReadOnly -StateFile before.txt
#   Set-MemTweakItField.ps1 -Field CL -Value 14
#   Set-MemTweakItField.ps1 -Field tREFI -Value 30000
#   Set-MemTweakItField.ps1 -List -OutFile memtweakit-values.json
#
# Must run elevated (MemTweakIt runs as administrator).

param(
    [string]$Field = '',
    [string]$Value = '',
    [switch]$ReadOnly,
    [switch]$NoApply,
    [switch]$Force,
    [switch]$List,
    [string]$OutFile = '',
    [string]$StateFile = '',
    [string]$Exe = 'C:\prog\MemTweakIt.exe',
    [int]$WaitSeconds = 25
)

$ErrorActionPreference = 'Stop'
$LogFile = Join-Path $PSScriptRoot 'Set-MemTweakItField.log'

function Log([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

Add-Type -AssemblyName System.Windows.Forms

Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public class Mtw2 {
  public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr lp);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr h, EnumProc cb, IntPtr lp);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder t, int c);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder t, int c);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="SendMessageW")] public static extern IntPtr SendMessageStr(IntPtr h, uint msg, IntPtr w, string l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="SendMessageW")] public static extern IntPtr SendMessageText(IntPtr h, uint msg, IntPtr w, StringBuilder l);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool attach);
  [DllImport("user32.dll")] public static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern bool GetGUIThreadInfo(uint tid, ref GUITHREADINFO info);
  public struct RECT { public int Left, Top, Right, Bottom; }
  public struct GUITHREADINFO {
    public uint cbSize; public uint flags; public IntPtr hwndActive; public IntPtr hwndFocus;
    public IntPtr hwndCapture; public IntPtr hwndMenuOwner; public IntPtr hwndMoveSize; public IntPtr hwndCaret;
    public RECT rcCaret;
  }
}
"@

$WM_GETTEXT      = 0x000D
$WM_COMMAND      = 0x0111
$BM_CLICK        = 0x00F5
$CB_GETCOUNT     = 0x0146
$CB_GETCURSEL    = 0x0147
$CB_GETLBTEXT    = 0x0148
$CB_SETCURSEL    = 0x014E
$CBN_SELCHANGE   = 1

# field name (normalized: lower case, no spaces) -> control descriptor
$Fields = @{}
function Add-Field([string]$Name, [string]$Kind, [int]$Id, [string]$Value, [int]$EditOrdinal = 0) {
    $key = ($Name -replace '\s','').ToLowerInvariant()
    $Fields[$key] = [pscustomobject]@{
        Name = $Name; Kind = $Kind; Id = $Id; EditOrdinal = $EditOrdinal
    }
}
Add-Field 'CL'         'combo' 1199 '14'
Add-Field 'tRCD'       'combo' 1200 '13'
Add-Field 'tRP'        'combo' 1201 '13'
Add-Field 'tRAS'       'combo' 1202 '30'
Add-Field 'CR'         'combo' 1204 '1T'
Add-Field 'tRRD'       'combo' 1864 '4'
Add-Field 'tRRD_L'     'combo' 1865 '4'
Add-Field 'REF Cycle'  'edit'  1001 '220' 0
Add-Field 'tREFI'      'edit'  1001 '32767' 1
Add-Field 'tWR'        'combo' 1868 '12'
Add-Field 'tRTP'       'combo' 1869 '6'
Add-Field 'tFAW'       'combo' 1870 '16'
Add-Field 'tWTR'       'combo' 1871 '3'
Add-Field 'tWTR_L'     'combo' 1872 '6'
Add-Field 'tCKE'       'combo' 1873 '6'
Add-Field 'tWCL'       'combo' 1874 '14'
Add-Field 't_RRDR'     'combo' 1628 '2'
Add-Field 't_RRDD'     'combo' 1629 '2'
Add-Field 't_RWDR'     'combo' 1630 '5'
Add-Field 't_RWDD'     'combo' 1631 '5'
Add-Field 't_WRDR'     'combo' 1632 '1'
Add-Field 't_WRDD'     'combo' 1633 '2'
Add-Field 't_WWDR'     'combo' 1634 '2'
Add-Field 't_WWDD'     'combo' 1635 '3'
Add-Field 't_RWSR'     'combo' 1636 '4'
Add-Field 't_CCD'      'combo' 1637 '0'
Add-Field 't_CCD_L'    'combo' 1638 '2'
Add-Field 't_CCD_WR'   'combo' 1639 '0'
Add-Field 't_CCD_WR_L' 'combo' 1640 '2'
Add-Field 't_RRDS'     'combo' 1641 '2'
Add-Field 't_RWDS'     'combo' 1642 '5'
Add-Field 't_WRDS'     'combo' 1643 '1'
Add-Field 't_WWDS'     'combo' 1644 '3'
Add-Field 'tRPRDEN'    'combo' 1645 '2'
$Fields['trfc'] = $Fields['refcycle']

$FieldOrder = @(
    'CL','tRCD','tRP','tRAS','CR',
    'tRRD','tRRD_L','REF Cycle','tREFI','tWR','tRTP','tFAW','tWTR','tWTR_L','tCKE','tWCL',
    't_RRDR','t_RRDD','t_RWDR','t_RWDD','t_WRDR','t_WRDD','t_WWDR','t_WWDD',
    't_RWSR','t_CCD','t_CCD_L','t_CCD_WR','t_CCD_WR_L','t_RRDS','t_RWDS','t_WRDS','t_WWDS','tRPRDEN'
)

function Get-Children([IntPtr]$Root) {
    $result = New-Object System.Collections.ArrayList
    $cb = [Mtw2+EnumProc]{
        param($h, $l)
        $text = New-Object System.Text.StringBuilder 512
        [void][Mtw2]::GetWindowText($h, $text, 512)
        $cls = New-Object System.Text.StringBuilder 256
        [void][Mtw2]::GetClassName($h, $cls, 256)
        $r = New-Object Mtw2+RECT
        [void][Mtw2]::GetWindowRect($h, [ref]$r)
        [void]$result.Add([pscustomobject]@{
            Handle  = $h
            Id      = [Mtw2]::GetDlgCtrlID($h)
            Class   = $cls.ToString()
            Text    = $text.ToString()
            X       = $r.Left
            Y       = $r.Top
            W       = $r.Right - $r.Left
            H       = $r.Bottom - $r.Top
            Visible = [Mtw2]::IsWindowVisible($h)
        })
        return $true
    }
    [void][Mtw2]::EnumChildWindows($Root, $cb, [IntPtr]::Zero)
    return @($result)
}

function Get-TopWindows([int]$ProcessId) {
    $result = New-Object System.Collections.ArrayList
    $cb = [Mtw2+EnumProc]{
        param($h, $l)
        $p = 0
        [void][Mtw2]::GetWindowThreadProcessId($h, [ref]$p)
        if ($p -eq $ProcessId) {
            $text = New-Object System.Text.StringBuilder 256
            [void][Mtw2]::GetWindowText($h, $text, 256)
            $cls = New-Object System.Text.StringBuilder 256
            [void][Mtw2]::GetClassName($h, $cls, 256)
            [void]$result.Add([pscustomobject]@{
                Handle  = $h
                Class   = $cls.ToString()
                Title   = $text.ToString()
                Visible = [Mtw2]::IsWindowVisible($h)
            })
        }
        return $true
    }
    [void][Mtw2]::EnumWindows($cb, [IntPtr]::Zero)
    return @($result)
}

function Wait-MainWindow($Process, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $p = Get-Process -Id $Process.Id -ErrorAction SilentlyContinue
        if (-not $p) { return [IntPtr]::Zero }
        $tops = Get-TopWindows $Process.Id | Where-Object { $_.Visible }
        foreach ($w in $tops) {
            $kids = Get-Children $w.Handle
            if (@($kids | Where-Object { $_.Class -in @('Edit', 'ComboBox') }).Count -ge 10) {
                return $w.Handle
            }
        }
        Start-Sleep -Milliseconds 500
    }
    return [IntPtr]::Zero
}

function Get-ComboText([IntPtr]$Handle, [int]$Index) {
    if ($Index -lt 0) { return '' }
    $sb = New-Object System.Text.StringBuilder 256
    [void][Mtw2]::SendMessageText($Handle, $CB_GETLBTEXT, [IntPtr]$Index, $sb)
    return $sb.ToString()
}

function Get-ComboSelectedText([IntPtr]$Handle) {
    $sel = [Mtw2]::SendMessage($Handle, $CB_GETCURSEL, [IntPtr]::Zero, [IntPtr]::Zero).ToInt64()
    return Get-ComboText $Handle ([int]$sel)
}

function Find-ComboIndex([IntPtr]$Handle, [string]$Text) {
    $count = [Mtw2]::SendMessage($Handle, $CB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero).ToInt64()
    for ($i = 0; $i -lt $count; $i++) {
        if ((Get-ComboText $Handle $i).Trim() -eq $Text.Trim()) { return $i }
    }
    return -1
}

function Get-EditText([IntPtr]$Handle) {
    $sb = New-Object System.Text.StringBuilder 256
    [void][Mtw2]::SendMessageText($Handle, $WM_GETTEXT, [IntPtr]256, $sb)
    return $sb.ToString()
}

function Resolve-Target($Target, $Children) {
    if ($Target.Kind -eq 'combo') {
        $matches = @($Children | Where-Object { $_.Visible -and $_.Class -eq 'ComboBox' -and $_.Id -eq $Target.Id } | Sort-Object Y, X)
        if ($matches.Count -eq 0) { return $null }
        return $matches[0]
    }
    $matches = @($Children | Where-Object { $_.Visible -and $_.Class -eq 'Edit' -and $_.Id -eq $Target.Id } | Sort-Object Y, X)
    $ord = [int]$Target.EditOrdinal
    if ($ord -lt $matches.Count) { return $matches[$ord] }
    return $null
}

function Get-FocusedHandle([IntPtr]$Main) {
    $pid2 = [uint32]0
    $tid = [Mtw2]::GetWindowThreadProcessId($Main, [ref]$pid2)
    $gti = New-Object Mtw2+GUITHREADINFO
    $gti.cbSize = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf($gti)
    if ([Mtw2]::GetGUIThreadInfo($tid, [ref]$gti)) { return $gti.hwndFocus }
    return [IntPtr]::Zero
}

function Focus-Window([IntPtr]$Main) {
    [void][Mtw2]::ShowWindow($Main, 9)
    [void][Mtw2]::SetForegroundWindow($Main)
    Start-Sleep -Milliseconds 250
    if ([Mtw2]::GetForegroundWindow() -eq $Main) { return $true }
    $fg = [Mtw2]::GetForegroundWindow()
    $fgPid = [uint32]0
    $fgThread = [Mtw2]::GetWindowThreadProcessId($fg, [ref]$fgPid)
    $cur = [Mtw2]::GetCurrentThreadId()
    [void][Mtw2]::AttachThreadInput($cur, $fgThread, $true)
    [void][Mtw2]::SetForegroundWindow($Main)
    [void][Mtw2]::AttachThreadInput($cur, $fgThread, $false)
    Start-Sleep -Milliseconds 250
    return ([Mtw2]::GetForegroundWindow() -eq $Main)
}

function Click-Control($Control) {
    $x = $Control.X + [int]($Control.W / 2)
    $y = $Control.Y + [int]($Control.H / 2)
    [void][Mtw2]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 120
    [Mtw2]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 60
    [Mtw2]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 300
}

function Set-EditViaKeyboard($Target, $Control, [string]$Text, [IntPtr]$Main) {
    if (-not (Focus-Window $Main)) { return 'could not bring MemTweakIt to the foreground' }
    Click-Control $Control
    if ([Mtw2]::GetForegroundWindow() -ne $Main) { return 'MemTweakIt lost the foreground before typing' }
    $focus = Get-FocusedHandle $Main
    if ($focus -ne $Control.Handle) { return ('focus is not the {0} edit (0x{1:X})' -f $Target.Name, [int64]$focus) }
    [System.Windows.Forms.SendKeys]::SendWait('^a')
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait($Text)
    Start-Sleep -Milliseconds 150
    [System.Windows.Forms.SendKeys]::SendWait('{TAB}')
    Start-Sleep -Milliseconds 350
    return $null
}

function Set-ComboByText($Target, $Control, [string]$Text) {
    $want = Find-ComboIndex $Control.Handle $Text
    if ($want -lt 0) { return ("value '{0}' not found in combo id {1}" -f $Text, $Target.Id) }
    [void][Mtw2]::SendMessage($Control.Handle, $CB_SETCURSEL, [IntPtr]$want, [IntPtr]::Zero)
    $parent = [Mtw2]::GetParent($Control.Handle)
    if ($parent -ne [IntPtr]::Zero) {
        $wp = [IntPtr]((($CBN_SELCHANGE -shl 16)) -bor $Target.Id)
        [void][Mtw2]::SendMessage($parent, $WM_COMMAND, $wp, $Control.Handle)
    }
    return $null
}

function Get-CurrentValue($Target, $Control) {
    if ($Target.Kind -eq 'combo') { return (Get-ComboSelectedText $Control.Handle) }
    return (Get-EditText $Control.Handle)
}

function Invoke-Apply([IntPtr]$Main, $Proc) {
    $apply = Get-Children $Main | Where-Object { $_.Class -eq 'Button' -and $_.Visible -and $_.Text.Trim() -match '^(?i)apply$' } | Sort-Object Y -Descending | Select-Object -First 1
    if (-not $apply) {
        Log 'Apply button not found. Visible buttons:'
        Get-Children $Main | Where-Object { $_.Class -eq 'Button' -and $_.Text } | Format-Table Text -AutoSize | Out-String -Width 120 | Write-Host
        return $false
    }
    Log 'clicking Apply'
    [void][Mtw2]::SendMessage($apply.Handle, $BM_CLICK, [IntPtr]::Zero, [IntPtr]::Zero)
    Start-Sleep -Seconds 2
    $deadline = (Get-Date).AddSeconds(5)
    $confirmed = $false
    while ((Get-Date) -lt $deadline -and -not $confirmed) {
        $dialogs = @(Get-TopWindows $Proc.Id | Where-Object { $_.Visible -and $_.Handle -ne $Main -and $_.Class -eq '#32770' })
        foreach ($d in $dialogs) {
            $buttons = @(Get-Children $d.Handle | Where-Object { $_.Class -eq 'Button' -and $_.Text.Trim() })
            $ok = $buttons | Where-Object { $_.Text.Trim() -match '^(?i)(ok|yes|&yes)$' } | Select-Object -First 1
            if ($ok) {
                Log ("confirming dialog '{0}' via '{1}'" -f $d.Title, $ok.Text.Trim())
                [void][Mtw2]::SendMessage($ok.Handle, $BM_CLICK, [IntPtr]::Zero, [IntPtr]::Zero)
                $confirmed = $true
            } else {
                Log ("dialog '{0}' has buttons: {1}" -f $d.Title, (($buttons | ForEach-Object { $_.Text }) -join ', '))
            }
        }
        Start-Sleep -Milliseconds 500
    }
    Log 'apply sequence finished'
    return $true
}

# ---------------------------------------------------------------------------

$target = $null
if (-not $List) {
    $key = ($Field -replace '\s','').ToLowerInvariant()
    if (-not $Fields.ContainsKey($key)) {
        Log ("unknown field '{0}'. Known: {1}" -f $Field, (($Fields.Keys | Sort-Object) -join ', '))
        exit 2
    }
    $target = $Fields[$key]
}

$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($List) {
    Log ("PowerShell {0} user={1} list=True elevated={2}" -f $PSVersionTable.PSVersion.ToString(), $env:USERNAME, $elevated)
} else {
    Log ("PowerShell {0} user={1} field={2} readOnly={3} value='{4}' elevated={5}" -f $PSVersionTable.PSVersion.ToString(), $env:USERNAME, $target.Name, $ReadOnly, $Value, $elevated)
}
if (-not $elevated) {
    Log 'not elevated - MemTweakIt controls are not accessible. Aborting.'
    exit 1
}

$procs = @(Get-Process -Name MemTweakIt -ErrorAction SilentlyContinue)
Log ("MemTweakIt processes: " + (($procs | ForEach-Object { "pid=$($_.Id) hwnd=$($_.MainWindowHandle) title='$($_.MainWindowTitle)'" }) -join '; '))

$proc = $null
$main = [IntPtr]::Zero
$ordered = @($procs | Where-Object { $_.MainWindowHandle -ne 0 }) + @($procs | Where-Object { $_.MainWindowHandle -eq 0 })
foreach ($p in $ordered) {
    Log ("checking MemTweakIt pid={0} hwnd={1} title='{2}'" -f $p.Id, $p.MainWindowHandle, $p.MainWindowTitle)
    $w = Wait-MainWindow $p 3
    if ($w -ne [IntPtr]::Zero) { $proc = $p; $main = $w; break }
}
if (-not $proc -and $procs.Count -gt 0) {
    Log 'existing MemTweakIt process has no usable window; waiting on the first process'
    $proc = $procs[0]
    $main = Wait-MainWindow $proc $WaitSeconds
}
if (-not $proc) {
    Log ("starting {0}" -f $Exe)
    $proc = Start-Process -FilePath $Exe -PassThru
    Start-Sleep -Seconds 2
    if (-not $proc) {
        Log 'MemTweakIt is not running and could not be started.'
        exit 1
    }
    $main = Wait-MainWindow $proc $WaitSeconds
}
if ($main -eq [IntPtr]::Zero) {
    Log 'Could not find the MemTweakIt main window.'
    exit 1
}
Start-Sleep -Seconds 2
Log ('main window: 0x{0:X} pid={1}' -f [int64]$main, $proc.Id)

$children = Get-Children $main
if ($List) {
    $jsonOut = if ($OutFile) { $OutFile } else { Join-Path $PSScriptRoot 'memtweakit-values.json' }
    if (-not [System.IO.Path]::IsPathRooted($jsonOut)) { $jsonOut = Join-Path (Get-Location).Path $jsonOut }
    $jsonOut = [System.IO.Path]::GetFullPath($jsonOut)
    $outDir = [System.IO.Path]::GetDirectoryName($jsonOut)
    if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { [System.IO.Directory]::CreateDirectory($outDir) | Out-Null }
    $txtOut = [System.IO.Path]::ChangeExtension($jsonOut, '.txt')
    $fieldsObj = [ordered]@{}
    $lines = New-Object System.Collections.ArrayList
    foreach ($name in $FieldOrder) {
        $k = ($name -replace '\s','').ToLowerInvariant()
        if (-not $Fields.ContainsKey($k)) { continue }
        $t = $Fields[$k]
        $c = Resolve-Target $t $children
        if (-not $c) {
            $fieldsObj[$t.Name] = $null
            [void]$lines.Add(("{0,-11} NOT FOUND" -f $t.Name))
            continue
        }
        $v = (Get-CurrentValue $t $c).Trim()
        $fieldsObj[$t.Name] = $v
        [void]$lines.Add(("{0,-11} {1}" -f $t.Name, $v))
    }
    $doc = [ordered]@{
        timestamp = (Get-Date).ToUniversalTime().ToString('o')
        computer = $env:COMPUTERNAME
        user = $env:USERNAME
        fields = $fieldsObj
    }
    $json = $doc | ConvertTo-Json -Depth 5
    $utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false
    [System.IO.File]::WriteAllText($jsonOut, $json + "`n", $utf8NoBom)
    [System.IO.File]::WriteAllLines($txtOut, [string[]]$lines.ToArray(), $utf8NoBom)
    foreach ($line in $lines) { Write-Host $line }
    Log ("wrote {0} and {1}" -f $jsonOut, $txtOut)
    exit 0
}
$ctrl = Resolve-Target $target $children
if (-not $ctrl) {
    Log ("visible control not found: {0} (id {1})" -f $target.Name, $target.Id)
    exit 2
}
$cur = (Get-CurrentValue $target $ctrl).Trim()
Log ("current {0} = '{1}'" -f $target.Name, $cur)

if ($ReadOnly) {
    if ($StateFile) {
        Set-Content -LiteralPath $StateFile -Value $cur -NoNewline -Encoding ASCII
        Log ("wrote current value to {0}" -f $StateFile)
    }
    exit 0
}

if (-not $Value) {
    Log 'Value is required when not using -ReadOnly.'
    exit 2
}
if ($cur -eq $Value.Trim()) {
    Log ("{0} is already '{1}'; nothing to change." -f $target.Name, $Value)
    exit 0
}

if ($target.Kind -eq 'combo') {
    $err = Set-ComboByText $target $ctrl $Value
} else {
    $err = Set-EditViaKeyboard $target $ctrl $Value $main
}
if ($err) {
    Log ("{0}: {1}" -f $target.Name, $err)
    exit 2
}

Start-Sleep -Milliseconds 400
$now = (Get-CurrentValue $target $ctrl).Trim()
if ($now -ne $Value.Trim() -and -not $Force) {
    Log ("did not stick: wanted '{0}', got '{1}'" -f $Value, $now)
    exit 2
}

if ($NoApply) {
    Log ("set {0} = {1} (Apply not clicked)" -f $target.Name, $Value)
    exit 0
}

if (-not (Invoke-Apply $main $proc)) { exit 3 }
exit 0

# Map-AllFields.ps1
#
# Batch mapping driver for the Windows MemTweakIt oracle.  For each unmapped
# visible Timings #1 field it:
#   1. reads the current value;
#   2. dumps the iMC config space to dumps\map-all\<field>-baseline.json;
#   3. changes the field to a nearby, safer value (+1 for timings, -1 for
#      tREFI; CR is skipped and never changed) and clicks Apply via
#      Set-MemTweakItField.ps1;
#   4. dumps again to <field>-after.json;
#   5. diffs the two dumps (ignoring dynamic registers) to <field>-diff.txt;
#   6. restores the original value and clicks Apply.
#
# At the end it writes all current UI values to memtweakit-values.json/.txt and
# a per-field summary to dumps\map-all\map-summary.txt.
#
# Run via Map-AllFields.cmd (it requests elevation and starts MemTweakIt if
# needed).  PowerShell 5.1 compatible; no Python required.

param(
    [string[]]$Only = @(),
    [switch]$IncludeMapped,
    [string]$Exe = 'C:\prog\MemTweakIt.exe',
    [int]$WaitSeconds = 25
)

$ErrorActionPreference = 'Stop'

$Root = $PSScriptRoot
$Helper = Join-Path $Root 'Set-MemTweakItField.ps1'
$Dumper = Join-Path $Root 'dump-imc.ps1'
$Differ = Join-Path $Root 'diff-dumps.ps1'
$MapDir = Join-Path (Join-Path $Root 'dumps') 'map-all'
$LogFile = Join-Path $Root 'Map-AllFields.log'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path -LiteralPath $ps)) { $ps = 'powershell.exe' }

if (-not (Test-Path -LiteralPath $MapDir)) {
    [System.IO.Directory]::CreateDirectory($MapDir) | Out-Null
}

function Log([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line
}

$FieldOrder = @(
    'CL','tRCD','tRP','tRAS','CR',
    'tRRD','tRRD_L','REF Cycle','tREFI','tWR','tRTP','tFAW','tWTR','tWTR_L','tCKE','tWCL',
    't_RRDR','t_RRDD','t_RWDR','t_RWDD','t_WRDR','t_WRDD','t_WWDR','t_WWDD',
    't_RWSR','t_CCD','t_CCD_L','t_CCD_WR','t_CCD_WR_L','t_RRDS','t_RWDS','t_WRDS','t_WWDS','tRPRDEN'
)

function Get-NormKey([string]$Name) {
    return ($Name -replace '\s', '').ToLowerInvariant()
}

function Get-SafeName([string]$Name) {
    return ($Name -replace '[^A-Za-z0-9_.-]', '_')
}

function Invoke-Helper {
    param([string[]]$HelperArgs)
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File $Helper @HelperArgs 2>&1
    $code = $LASTEXITCODE
    return [pscustomobject]@{ Output = @($out); Code = $code }
}

function Read-FieldValue([string]$Name, [string]$StateFile) {
    if (Test-Path -LiteralPath $StateFile) {
        Remove-Item -LiteralPath $StateFile -Force -ErrorAction SilentlyContinue
    }
    $r = Invoke-Helper @('-Field', $Name, '-ReadOnly', '-StateFile', $StateFile)
    $val = ''
    if ($r.Code -eq 0 -and (Test-Path -LiteralPath $StateFile)) {
        $val = ([string](Get-Content -LiteralPath $StateFile -Raw)).Trim()
    }
    return [pscustomobject]@{ Value = $val; Code = $r.Code }
}

function Get-TestCandidates([string]$Name, [string]$Current) {
    $list = New-Object System.Collections.ArrayList
    # CR (command rate) changes are disabled: never test 1T -> 2T here.
    if ($Name -eq 'CR') {
        return @()
    }
    $n = 0
    if (-not [int]::TryParse($Current, [ref]$n)) {
        return @()
    }
    $deltas = @(1, -1, 2)
    if ($Name -eq 'tREFI') { $deltas = @(-1, 1, -2) }
    foreach ($d in $deltas) {
        $cand = $n + $d
        if ($cand -gt 0 -and $cand -ne $n) { [void]$list.Add([string]$cand) }
    }
    return @($list)
}

function Invoke-Dump([string]$OutFile) {
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File $Dumper -Out $OutFile 2>&1
    if ($LASTEXITCODE -ne 0) {
        $out | ForEach-Object { Write-Host $_ }
        return $false
    }
    return $true
}

function Invoke-Diff([string]$A, [string]$B, [string]$OutFile) {
    $out = & $ps -NoProfile -ExecutionPolicy Bypass -File $Differ -IgnoreDynamic -A $A -B $B 2>&1
    $lines = @($out | ForEach-Object { [string]$_ })
    $utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false
    [System.IO.File]::WriteAllLines($OutFile, [string[]]$lines, $utf8NoBom)
    return $lines
}

# ---------------------------------------------------------------------------

$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $elevated) {
    Log 'not elevated; run Map-AllFields.cmd so it can request administrator elevation'
    exit 1
}

$mappedKeys = @(
    'cl', 'trcd', 'trp', 'tras', 'refcycle', 'tfaw',
    'trrd', 'trrd_l', 'trefi', 'twr', 'trtp', 'twtr', 'twtr_l', 'tcke',
    'trprden', 't_rrdr', 't_rrdd', 't_wrdr', 't_wrdd', 't_wwdr', 't_wwdd',
    't_ccd', 't_ccd_l', 't_ccd_wr_l'
)
$onlyKeys = @()
foreach ($n in $Only) {
    foreach ($part in (([string]$n) -split ',')) {
        $k = Get-NormKey $part
        if ($k) { $onlyKeys += $k }
    }
}

$fields = New-Object System.Collections.ArrayList
foreach ($name in $FieldOrder) {
    $k = Get-NormKey $name
    if ($onlyKeys.Count -gt 0 -and ($onlyKeys -notcontains $k)) { continue }
    if (-not $IncludeMapped -and $onlyKeys.Count -eq 0 -and ($mappedKeys -contains $k)) { continue }
    [void]$fields.Add($name)
}

if ($fields.Count -eq 0) {
    Log 'no fields selected'
    exit 2
}

Log ("start: {0} field(s): {1}" -f $fields.Count, ($fields -join ', '))
Log ("MemTweakIt exe: {0}; wait={1}s" -f $Exe, $WaitSeconds)

# Ensure MemTweakIt is running before the first dump (it loads the CPU-Z driver).
$stateTmp = Join-Path $MapDir 'current.txt'
$pre = Read-FieldValue 'CL' $stateTmp
if ($pre.Code -ne 0 -or -not $pre.Value) {
    Log 'CL read failed; starting MemTweakIt'
    $global:LASTEXITCODE = 0
    try {
        Start-Process -FilePath $Exe | Out-Null
    } catch {
        Log ("could not start {0}: {1}" -f $Exe, $_.Exception.Message)
    }
    Start-Sleep -Seconds 2
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $deadline) {
        $pre = Read-FieldValue 'CL' $stateTmp
        if ($pre.Code -eq 0 -and $pre.Value) { break }
        Start-Sleep -Seconds 1
    }
    if ($pre.Code -ne 0 -or -not $pre.Value) {
        Log 'MemTweakIt is not reachable; aborting'
        exit 1
    }
}
Log ("MemTweakIt ready; current CL={0}" -f $pre.Value)

# Read all current values up front (kept in dumps\map-all\values-start.json).
$valuesOutPath = Join-Path $Root 'memtweakit-values.json'
$valuesBeforePath = Join-Path $MapDir 'values-start.json'
$listBefore = Invoke-Helper @('-List', '-OutFile', $valuesBeforePath)
if ($listBefore.Code -ne 0) {
    $listBefore.Output | ForEach-Object { Write-Host $_ }
    Log 'initial -List failed; aborting'
    exit 1
}
$beforeDoc = Get-Content -LiteralPath $valuesBeforePath -Raw | ConvertFrom-Json
$beforeFields = @{}
foreach ($p in $beforeDoc.fields.PSObject.Properties) {
    $beforeFields[$p.Name] = [string]$p.Value
}

$summary = New-Object System.Collections.ArrayList
$aborted = $false
$idx = 0
foreach ($name in $fields) {
    $idx++
    $safe = Get-SafeName $name
    Log ("[{0}/{1}] field {2}" -f $idx, $fields.Count, $name)

    $curRes = Read-FieldValue $name $stateTmp
    if ($curRes.Code -ne 0 -or -not $curRes.Value) {
        Log ("  cannot read current value (exit {0}); skipping" -f $curRes.Code)
        [void]$summary.Add(("{0}`tUNREADABLE`t`t" -f $name))
        continue
    }
    $cur = $curRes.Value
    $candidates = @(Get-TestCandidates $name $cur)
    if ($candidates.Count -eq 0) {
        if ($name -eq 'CR') {
            Log '  CR (command rate) test disabled; skipping'
            [void]$summary.Add(("{0}`t{1}`tSKIP-DISABLED`t" -f $name, $cur))
        } else {
            Log ("  no safe test candidate for '{0}'; skipping" -f $cur)
            [void]$summary.Add(("{0}`t{1}`tSKIP-NO-CANDIDATE`t" -f $name, $cur))
        }
        continue
    }

    $basePath = Join-Path $MapDir ($safe + '-baseline.json')
    $afterPath = Join-Path $MapDir ($safe + '-after.json')
    $diffPath = Join-Path $MapDir ($safe + '-diff.txt')

    Log ("  current={0}; baseline dump -> {1}" -f $cur, $basePath)
    if (-not (Invoke-Dump $basePath)) {
        Log '  baseline dump failed; aborting run'
        $aborted = $true
        break
    }

    $changed = $false
    $used = ''
    foreach ($cand in $candidates) {
        if ($cand -eq $cur) { continue }
        Log ("  trying {0} {1} -> {2}" -f $name, $cur, $cand)
        $setRes = Invoke-Helper @('-Field', $name, '-Value', $cand)
        if ($setRes.Code -eq 0) {
            $changed = $true
            $used = $cand
            break
        }
        Log ("  set to {0} failed (exit {1}); restoring {2} and trying next candidate" -f $cand, $setRes.Code, $cur)
        $null = Invoke-Helper @('-Field', $name, '-Value', $cur)
    }

    if (-not $changed) {
        Log '  no test candidate accepted; skipping field'
        [void]$summary.Add(("{0}`t{1}`tSKIP-NO-VALUE`t" -f $name, $cur))
        continue
    }

    Start-Sleep -Seconds 2
    Log ("  after dump -> {0}" -f $afterPath)
    if (-not (Invoke-Dump $afterPath)) {
        Log '  after dump failed; restoring and aborting run'
        $null = Invoke-Helper @('-Field', $name, '-Value', $cur)
        $aborted = $true
        break
    }

    $diffLines = Invoke-Diff $basePath $afterPath $diffPath
    Log ("  diff ({0} line(s)) -> {1}" -f @($diffLines).Count, $diffPath)
    foreach ($line in $diffLines) { Write-Host ("    " + $line) }

    Log ("  restoring {0} {1} -> {2}" -f $name, $used, $cur)
    $restoreRes = Invoke-Helper @('-Field', $name, '-Value', $cur)
    $restored = 'RESTORE-OK'
    if ($restoreRes.Code -ne 0) {
        $restored = 'RESTORE-FAILED'
        Log ("  WARNING: restore returned exit {0}; set {1} back to {2} manually" -f $restoreRes.Code, $name, $cur)
    } else {
        $verifyRes = Read-FieldValue $name $stateTmp
        if ($verifyRes.Code -ne 0 -or $verifyRes.Value -ne $cur) {
            $restored = 'RESTORE-MISMATCH'
            Log ("  WARNING: read-back after restore is '{0}', expected '{1}'" -f $verifyRes.Value, $cur)
        }
    }
    [void]$summary.Add(("{0}`t{1}`t{2}`t{3}" -f $name, $cur, $used, $restored))
    Start-Sleep -Milliseconds 500
}

# Final all-values read and summary.
$listAfter = Invoke-Helper @('-List', '-OutFile', $valuesOutPath)
$afterDoc = $null
if ($listAfter.Code -eq 0) {
    try {
        $afterDoc = Get-Content -LiteralPath $valuesOutPath -Raw | ConvertFrom-Json
    } catch {
        $afterDoc = $null
    }
}
if ($listAfter.Code -ne 0) {
    Log ("final -List returned exit {0}" -f $listAfter.Code)
}
if ($afterDoc) {
    $untouched = New-Object System.Collections.ArrayList
    foreach ($p in $afterDoc.fields.PSObject.Properties) {
        $old = $beforeFields[$p.Name]
        $new = [string]$p.Value
        if ($old -ne $new) { [void]$untouched.Add(("{0}: {1} -> {2}" -f $p.Name, $old, $new)) }
    }
    if ($untouched.Count -eq 0) {
        Log 'final values match the starting values for all fields'
    } else {
        Log ('WARNING: these fields differ from the starting values: ' + ($untouched -join '; '))
    }
}

$summaryPath = Join-Path $MapDir 'map-summary.txt'
$header = @(
    "field`told`ttest`trestore",
    ("# aborted=" + $aborted + " fields=" + $fields.Count)
)
$rows = @($summary | ForEach-Object { [string]$_ })
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false
[System.IO.File]::WriteAllLines($summaryPath, [string[]]($header + $rows), $utf8NoBom)
Log ("wrote {0}" -f $summaryPath)
Log ("wrote {0}" -f $valuesOutPath)
Log 'done'
if ($aborted) { exit 3 }
exit 0

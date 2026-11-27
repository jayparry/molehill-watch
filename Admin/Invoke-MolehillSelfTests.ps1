<#
.SYNOPSIS
    Runs every Molehill Manager self-test suite in one command and reports one line each.

.DESCRIPTION
    There are six suites and they need different things: two need nothing, one reads the live
    database, two make and drop their own databases on a server, and one rewrites a test copy.
    Running them by hand is six commands with six different shapes, which is how a half-verified
    change gets committed, so this runs the lot and sets the exit code from all of them together.

    It builds first, because the install script travels inside the exe as an embedded resource
    (see the .csproj). Editing MolehillAdmin_Install.sql and running the suites without building
    tests the previous schema and tells you nothing.

    It calls MolehillManager.cmd rather than the .exe. The app is a windowed program so that
    double-clicking it does not leave an empty console behind, and PowerShell does not wait for a
    windowed child: run the .exe here and the output file is empty and the exit code is not set.
    The .cmd exists for exactly this. Its own comments have the measurements.

.PARAMETER TestDatabase
    The copy the write suite is allowed to rewrite. It refuses anything that does not look like a
    test copy, because --selftest-write adds clients, agreements, tickets and invoices to whatever
    it is pointed at and the app's own --allow-writes check does not look at the name.

.EXAMPLE
    .\Invoke-MolehillSelfTests.ps1
    All six, building first, write suite against MolehillAdmin_pitest.

.EXAMPLE
    .\Invoke-MolehillSelfTests.ps1 -Rebuild
    The same, but drops and reinstalls the test copy first. Do this after a mutation pass: a
    mutation lets the write suite create data that breaks the rule it broke, and that data then
    sits there making later runs look wrong, or worse, look right.

.EXAMPLE
    .\Invoke-MolehillSelfTests.ps1 -SkipLive -SkipWrite -NoBuild
    The two that need no database, for a quick loop while editing C#.
#>
[CmdletBinding()]
param(
    # the server for the setup and install suites, and for the write suite's test copy
    [string] $Server = 'localhost',

    # the write suite's target. Must look like a test copy; see the refusal below
    [string] $TestDatabase = 'MolehillAdmin_pitest',

    # where to keep each suite's full output. Defaults to a folder beside this script, ignored by git
    [string] $OutDir,

    [switch] $NoBuild,

    # skip the suite that reads the live database
    [switch] $SkipLive,

    # skip the suite that writes to the test copy
    [switch] $SkipWrite,

    # drop and reinstall the test copy before the write suite
    [switch] $Rebuild
)

$ErrorActionPreference = 'Stop'

$app = Join-Path $PSScriptRoot 'MolehillManager'
$outBin = Join-Path $app 'bin\Release\testrun'
$cmd = Join-Path $outBin 'MolehillManager.cmd'
if (-not $OutDir) { $OutDir = Join-Path $app 'selftest-output' }

# --- the write suite's target must be a test copy -------------------------------------------------
# --selftest-write creates a client, an agreement, tickets, time and invoices, and bills them. The
# app asks for --allow-writes but never looks at WHICH database, so the only thing between a typo
# and the live books is this check. 'MolehillAdmin' is the live name by convention everywhere in
# this repo; anything without 'test' in it is assumed to be somebody's real database.
if (-not $SkipWrite) {
    if ($TestDatabase -ieq 'MolehillAdmin' -or $TestDatabase -notmatch '(?i)test') {
        throw ("-TestDatabase is '$TestDatabase', which does not look like a test copy. The write " +
               "suite rewrites whatever it is given, so this script only accepts a name with " +
               "'test' in it (MolehillAdmin_pitest is the usual one). Pass -SkipWrite to leave the " +
               "write suite out altogether.")
    }
}

$testCs = "Server=$Server;Database=$TestDatabase;Integrated Security=true;TrustServerCertificate=true;Encrypt=false"

# --- build ----------------------------------------------------------------------------------------
if (-not $NoBuild) {
    Write-Host 'building ... ' -NoNewline
    $log = & dotnet build (Join-Path $app 'MolehillManager.csproj') -c Release -o $outBin 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'FAILED'
        $log | Select-Object -Last 25 | ForEach-Object { $_ }
        exit 1
    }
    $warn = @($log | Where-Object { $_ -match ': warning ' }).Count
    Write-Host ("ok" + ($(if ($warn) { " ($warn warnings)" } else { '' })))
}
if (-not (Test-Path $cmd)) { throw "No $cmd - build first (do not pass -NoBuild)." }

# --- rebuild the test copy ------------------------------------------------------------------------
# NEVER run MolehillAdmin_Install.sql raw against a connection. Its first batches are
#
#     USE master;  CREATE DATABASE MolehillAdmin;  USE MolehillAdmin;
#
# so sqlcmd -i, or any runner that just executes the file, ignores the database you connected to
# and targets the LIVE one. An upgrade reached live by accident exactly this way. Installer.Run
# skips every batch up to and including the USE, and that skip is what is reproduced below.
#
# The app's own --install cannot be used here: it reads the configured database and ignores -c, so
# `--install -c <test copy>` would install over live. The app now refuses that rather than doing
# it, but the honest reason this is PowerShell and not one call to the installer is that
# AdminInstaller.Install takes an AppConfig, and there is no way yet to hand it an arbitrary
# connection string. Worth adding; until then, the skip lives here.
if ($Rebuild -and -not $SkipWrite) {
    Write-Host "rebuilding [$TestDatabase] ... " -NoNewline
    Add-Type -AssemblyName System.Data
    $masterCs = "Server=$Server;Database=master;Integrated Security=true;TrustServerCertificate=true;Encrypt=false"
    [System.Data.SqlClient.SqlConnection]::ClearAllPools()

    function Invoke-OnMaster([string] $sql) {
        $c = New-Object System.Data.SqlClient.SqlConnection $masterCs
        $c.Open()
        try { $k = $c.CreateCommand(); $k.CommandText = $sql; $k.CommandTimeout = 600; [void]$k.ExecuteNonQuery() } finally { $c.Close() }
    }
    Invoke-OnMaster "IF DB_ID('$TestDatabase') IS NOT NULL BEGIN ALTER DATABASE [$TestDatabase] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [$TestDatabase]; END"
    Invoke-OnMaster "CREATE DATABASE [$TestDatabase];"

    $script = Get-Content (Join-Path $PSScriptRoot 'MolehillAdmin_Install.sql') -Raw
    $batches = [regex]::Split($script, '(?im)^\s*GO\s*$') | Where-Object { $_.Trim().Length -gt 0 }
    $start = -1
    for ($i = 0; $i -lt $batches.Count; $i++) { if ($batches[$i].Trim() -ieq 'USE MolehillAdmin;') { $start = $i; break } }
    if ($start -lt 0) { throw "No 'USE MolehillAdmin;' batch in the install script - its layout has changed, and the preamble skip above can no longer be trusted. Stopping rather than guessing." }
    $batches = $batches[($start + 1)..($batches.Count - 1)]

    $c = New-Object System.Data.SqlClient.SqlConnection $testCs
    $c.Open()
    $n = 0
    try {
        foreach ($b in $batches) {
            $n++
            $k = $c.CreateCommand(); $k.CommandText = $b; $k.CommandTimeout = 600
            try { [void]$k.ExecuteNonQuery() }
            catch {
                Write-Host "FAILED in batch $n of $($batches.Count)"
                $_.Exception.Message
                (($b -split "`n") | Select-Object -First 20) -join "`n"
                exit 1
            }
        }
    } finally { $c.Close() }
    Write-Host "ok ($n batches)"
}

# --- the suites -----------------------------------------------------------------------------------
$suites = @(
    @{ Name = 'config';    Args = @('--selftest-config') }
    @{ Name = 'gui';       Args = @('--selftest-gui') }
    @{ Name = 'read-only'; Args = @('--selftest');        Skip = $SkipLive;  Note = 'live, read-only' }
    @{ Name = 'setup';     Args = @('--selftest-setup', $Server) }
    @{ Name = 'install';   Args = @('--selftest-install', $Server) }
    @{ Name = 'write';     Args = @('--selftest-write', '--allow-writes', '-c', $testCs); Skip = $SkipWrite; Note = $TestDatabase }
)

$null = New-Item -ItemType Directory -Path $OutDir -Force
$failed = 0
$ran = 0
$started = Get-Date

foreach ($s in $suites) {
    if ($s.Skip) { Write-Host ("{0,-11} skipped" -f $s.Name); continue }
    $file = Join-Path $OutDir "$($s.Name).txt"
    $t0 = Get-Date
    & $cmd @($s.Args) *> $file
    $code = $LASTEXITCODE
    $secs = [int]((Get-Date) - $t0).TotalSeconds

    $lines = @(Get-Content $file -ErrorAction SilentlyContinue)
    $tally = $lines | Where-Object { $_ -match '^\s*(\d+) passed, (\d+) failed' } | Select-Object -Last 1
    $fails = @($lines | Where-Object { $_ -match '^\s*(FAIL|ERROR)' })

    if ($tally -and $tally -match '^\s*(\d+) passed, (\d+) failed') {
        $pass = [int]$Matches[1]; $fail = [int]$Matches[2]
        $ran++
        if ($fail -gt 0 -or $code -ne 0) { $failed++ }
        $mark = if ($fail -eq 0 -and $code -eq 0) { 'ok  ' } else { 'FAIL' }
        Write-Host ("{0,-11} {1} {2,4} passed {3,3} failed  {4,4}s{5}" -f `
            $s.Name, $mark, $pass, $fail, $secs, $(if ($s.Note) { "  ($($s.Note))" } else { '' }))
    }
    else {
        $failed++
        Write-Host ("{0,-11} NO TALLY (exit $code) {1,4}s - see $file" -f $s.Name, $secs)
    }
    $fails | Select-Object -First 6 | ForEach-Object { Write-Host "              $_" }
}

$mins = [math]::Round(((Get-Date) - $started).TotalMinutes, 1)
Write-Host ''
if ($failed) {
    Write-Host "$failed of $ran suites failed, in $mins min. Full output in $OutDir"
    exit 1
}
Write-Host "all $ran suites green, in $mins min. Full output in $OutDir"
exit 0

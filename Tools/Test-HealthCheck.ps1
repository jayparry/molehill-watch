#Requires -Version 5.1

<#
.SYNOPSIS
    Tests Client\AzureSqlDatabaseHealthCheck.sql against a database built to be wrong on purpose.

.DESCRIPTION
    Molehill Data Services | Test-HealthCheck

    "I ran it and it found some things" is not a test. Build-HealthCheckFixture.sql builds a
    database containing one known instance of every fault the health check looks for, and this
    asserts, by check code, that every one of them was found.

    Three things are checked, and all three have to pass:

      1  every check the fixture was built to trigger actually fired. A check that silently
         stops firing - because a catalog view changed, or an edit broke a predicate - is
         caught here rather than in front of a client
      2  nothing at all was reported against dbo.Control and dbo.ControlChild, which are built
         correctly. A health check that cries wolf is worse than none
      3  no check failed to run. A thin report must never be mistaken for a clean one

    The health check itself is read-only. This script writes only when -Rebuild is passed, and
    then only to the fixture database.

.PARAMETER Rebuild
    Drop and rebuild the fixture database first. Do this after changing the fixture, and after
    any change to the health check that adds a new check code.

.PARAMETER Full
    Also print the full findings grid, worst first, rather than the summary by check code.

.EXAMPLE
    .\Test-HealthCheck.ps1 -Rebuild

.EXAMPLE
    # against a real, well-built database: the cry-wolf test. Expect very few findings.
    .\Test-HealthCheck.ps1 -Database MolehillAdmin -NoAssert -Full
#>
[CmdletBinding()]
param(
    [string] $Server     = 'localhost',
    [string] $Database   = 'MolehillHealthCheckFixture',
    [switch] $Rebuild,
    [switch] $Full,
    [switch] $NoAssert,
    [hashtable] $Set     = @{}
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$repo       = Split-Path $PSScriptRoot -Parent
$healthPath = Join-Path $repo 'Client\AzureSqlDatabaseHealthCheck.sql'
$fixturePath= Join-Path $PSScriptRoot 'Build-HealthCheckFixture.sql'

if (-not (Test-Path $healthPath)) { throw "Cannot find the health check at $healthPath" }

# Every check the fixture is built to trigger. Grows with each group of checks.
$expected = @(
    'STR-001', 'STR-002', 'STR-003', 'STR-004', 'STR-005', 'STR-006', 'STR-007',
    'STR-008', 'STR-009', 'STR-010', 'STR-011', 'STR-012', 'STR-013', 'STR-014',
    'IDX-001', 'IDX-002', 'IDX-003', 'IDX-004', 'IDX-005', 'IDX-006', 'IDX-007',
    'IDX-008', 'IDX-009', 'IDX-010',
    'KEY-001', 'KEY-002', 'KEY-003', 'KEY-004',
    'TYP-001', 'TYP-002', 'TYP-003', 'TYP-004', 'TYP-005', 'TYP-006', 'TYP-007',
    'TYP-008', 'TYP-009', 'TYP-010', 'TYP-011', 'TYP-012', 'TYP-013', 'TYP-014',
    'TYP-015', 'TYP-016', 'TYP-017',
    'NAM-001', 'NAM-002', 'NAM-003', 'NAM-004', 'NAM-005', 'NAM-006', 'NAM-007', 'NAM-008',
    'NAM-009', 'NAM-010',
    'OLD-001', 'OLD-002', 'OLD-003', 'OLD-004', 'OLD-005',
    'COD-001', 'COD-002', 'COD-003', 'COD-004', 'COD-005',
    'COD-006', 'COD-007', 'COD-008', 'COD-009', 'COD-010', 'COD-011',
    'CFG-001', 'CFG-002', 'CFG-003', 'CFG-004', 'CFG-005', 'CFG-006'
)

# The three that only exist with @SampleData on. Asserted twice: that they fire when it is on, and
# that with it off they appear in the not-checked grid rather than silently vanishing, which is the
# whole promise of that grid.
$sampleOnly = @('TYP-015', 'TYP-016', 'TYP-017')

# The fixture is built seconds before it is tested, so its usage counters are hours old at most.
# IDX-003 and IDX-004 refuse to speak on counters younger than @MinCounterDays, which is right in
# the field and useless here, so the test lowers the bar. Nothing else about the run is changed.
if (-not $Set.ContainsKey('MinCounterDays')) { $Set['MinCounterDays'] = 0 }

# The fixture is a test database built by this repo; reading its data proves the checks that need
# to read data. Against a client database this stays off, which is what the second pass below
# checks still works.
if (-not $Set.ContainsKey('SampleData')) { $Set['SampleData'] = 1 }

# Every table in the fixture was created seconds ago, and sys.tables.create_date cannot be
# faked, so the abandoned-empty-table check would never fire here. Lowering the age is the
# only way to prove the rest of its predicate works.
if (-not $Set.ContainsKey('EmptyTableDays')) { $Set['EmptyTableDays'] = 0 }

# Two more thresholds the fixture cannot reach honestly: nothing here has gone 30 days without a
# statistics update, and nothing here is 500 MB. Lowering both proves the rest of each predicate.
if (-not $Set.ContainsKey('StaleStatsDays'))    { $Set['StaleStatsDays'] = 0 }
if (-not $Set.ContainsKey('MinCompressibleMB')) { $Set['MinCompressibleMB'] = 1 }

# An assertion run always starts from a fresh fixture, whether or not -Rebuild was asked for.
# OLD-004 is "written to but never read", and a previous run with sampling on READ every table in
# the database, so the second run in a row would find it no longer true and fail for a reason that
# has nothing to do with the code. A test that passes on alternate runs is not a test.
if (-not $NoAssert -and $Database -eq 'MolehillHealthCheckFixture' -and -not $Rebuild) {
    Write-Host 'Rebuilding the fixture first: asserting needs a known starting state.' -ForegroundColor DarkGray
    $Rebuild = $true
}

if ($Rebuild) {
    if ($Database -ne 'MolehillHealthCheckFixture') { throw "-Rebuild only ever builds MolehillHealthCheckFixture, not $Database." }
    Write-Host "Rebuilding $Database ..." -ForegroundColor DarkGray
    $out = & sqlcmd -S $Server -E -b -i $fixturePath 2>&1
    if ($LASTEXITCODE -ne 0) { $out | Write-Host; throw 'The fixture would not build.' }
}

# @RunAnyway is flipped in memory only: the file on disk still refuses to run off Azure.
$sql = [IO.File]::ReadAllText($healthPath) -replace '(?m)^(DECLARE @RunAnyway bit = )0;', '${1}1;'
foreach ($k in $Set.Keys) {
    $pattern = '(?m)^(DECLARE @' + [regex]::Escape($k) + ' (?:bit|bigint|int) = )[^;]+;'
    if ($sql -notmatch $pattern) { throw "No setting called @$k in the health check." }
    $sql = $sql -replace $pattern, ('${1}' + $Set[$k] + ';')
}

$cs = "Server=$Server;Database=$Database;Integrated Security=true;TrustServerCertificate=true;Encrypt=false;Application Name=Molehill health check test"
$conn = New-Object System.Data.SqlClient.SqlConnection $cs
$conn.Open()
$cmd = $conn.CreateCommand(); $cmd.CommandText = $sql; $cmd.CommandTimeout = 900
$ds = New-Object System.Data.DataSet
$da = New-Object System.Data.SqlClient.SqlDataAdapter $cmd
$sw = [Diagnostics.Stopwatch]::StartNew()
try { [void]$da.Fill($ds) } finally { $sw.Stop(); $conn.Close() }

if ($ds.Tables.Count -lt 5) { throw "Expected 5 result sets, got $($ds.Tables.Count). The script did not reach the end." }

$header = $ds.Tables[0]; $findings = $ds.Tables[2]; $notRun = $ds.Tables[3]
$actual = @($findings | ForEach-Object { $_['Check'] } | Sort-Object -Unique)

Write-Host ''
Write-Host "=== $Database ===" -ForegroundColor Cyan
Write-Host ("  score {0} ({1}) - {2} finding(s) across {3} check(s) - {4} not run - {5:N2}s" -f `
    $header.Rows[0]['Score out of 100'], $header.Rows[0]['Band'], $findings.Rows.Count,
    $actual.Count, $notRun.Rows.Count, $sw.Elapsed.TotalSeconds)
Write-Host ''

if ($Full) {
    $findings | Select-Object @{N='Impact';E={$_['Impact']}}, @{N='Class';E={$_['Class']}},
        @{N='Check';E={$_['Check']}}, @{N='Object';E={$_['Object']}}, @{N='What';E={$_['What']}} |
        Format-Table -AutoSize | Out-String -Width 300 | Write-Host
} else {
    $findings | Group-Object { $_['Check'] } | Sort-Object Name | ForEach-Object {
        Write-Host ("    {0}  x{1,-3} {2}" -f $_.Name, $_.Count, (@($_.Group | ForEach-Object { $_['Object'] }) -join ', '))
    }
    Write-Host ''
}

if ($NoAssert) { exit 0 }

$fail = $false
$missing     = @($expected | Where-Object { $_ -notin $actual })
$extra       = @($actual   | Where-Object { $_ -notin $expected })
$falseAlarms = @($findings | Where-Object { $_['Object'] -match '\[Control\]|\[ControlChild\]' })

if ($missing.Count) {
    $fail = $true
    Write-Host "  FAIL  built into the fixture but not found:" -ForegroundColor Red
    $missing | ForEach-Object { Write-Host "          $_" -ForegroundColor Red }
} else {
    Write-Host "  PASS  all $($expected.Count) expected checks fired" -ForegroundColor Green
}

if ($extra.Count) {
    Write-Host "  NOTE  fired but not expected (read these - they may well be real):" -ForegroundColor Yellow
    $extra | ForEach-Object { Write-Host "          $_" -ForegroundColor Yellow }
}

if ($falseAlarms.Count) {
    $fail = $true
    Write-Host "  FAIL  reported against a correctly built control table:" -ForegroundColor Red
    $falseAlarms | ForEach-Object { Write-Host ("          {0}  {1}" -f $_['Check'], $_['Object']) -ForegroundColor Red }
} else {
    Write-Host "  PASS  nothing reported against dbo.Control or dbo.ControlChild" -ForegroundColor Green
}

# The not-checked grid holds two different things: a check that COULD not run, which is a
# failure here, and an object deliberately left out, which is the exclusion feature working and
# is reported in the same place so that it cannot hide.
$couldNotRun = @($notRun | Where-Object { $_['Check'] -notin @('(excluded)', '(acknowledged)') })
$excludedSay = @($notRun | Where-Object { $_['Check'] -eq '(excluded)' })
if ($couldNotRun.Count) {
    $fail = $true
    Write-Host "  FAIL  checks that could not run:" -ForegroundColor Red
    $couldNotRun | ForEach-Object { Write-Host ("          {0}  {1}" -f $_['Check'], $_['Why it could not be checked']) -ForegroundColor Red }
} else {
    Write-Host "  PASS  every check ran" -ForegroundColor Green
}

# --------------------------------------------------------------------------------------------
# Other people's objects. The fixture's copies of Ola Hallengren, the First Responder Kit and
# Entity Framework are deliberately dreadful - heaps, no keys, nvarchar(max), sp_ names, SELECT *
# and NOLOCK - so if the exclusion ever stops working this goes from silence to a page of
# findings nobody can act on. Each tool must also be NAMED, because an exclusion that hides
# itself is indistinguishable from a database with nothing wrong.
# --------------------------------------------------------------------------------------------
$theirs = @($findings | Where-Object { $_['Object'] -match '\[dba\]|sp_Blitz|BlitzCache|__EFMigrationsHistory|\[Queue\]|IndexOptimize|CommandLog' })
if ($theirs.Count) {
    $fail = $true
    Write-Host "  FAIL  reported on objects that were supposed to be excluded:" -ForegroundColor Red
    $theirs | Select-Object -First 8 | ForEach-Object { Write-Host ("          {0}  {1}" -f $_['Check'], $_['Object']) -ForegroundColor Red }
} else {
    Write-Host "  PASS  nothing said about the third-party objects in the fixture" -ForegroundColor Green
}

$named = ($excludedSay | ForEach-Object { [string]$_['Why it could not be checked'] }) -join ' '
$wantNamed = @('Ola Hallengren', 'First Responder Kit', 'Entity Framework')
$notNamed = @($wantNamed | Where-Object { $named -notmatch [regex]::Escape($_) })
if ($notNamed.Count) {
    $fail = $true
    Write-Host "  FAIL  excluded without saying so: $($notNamed -join ', ')" -ForegroundColor Red
} else {
    Write-Host "  PASS  every exclusion names the tool it belongs to, and counts it" -ForegroundColor Green
}

# The spelling control. tbl_cnt is a deliberate abbreviation and must never be reported: if the
# spelling checks ever start guessing at short names, this is what catches it.
$abbrev = @($findings | Where-Object { $_['Check'] -in 'NAM-009', 'NAM-010' -and $_['Object'] -match 'tbl_cnt' })
if ($abbrev.Count) {
    $fail = $true
    Write-Host "  FAIL  the spelling checks flagged tbl_cnt, which is an abbreviation" -ForegroundColor Red
} else {
    Write-Host "  PASS  the spelling checks left the abbreviation alone" -ForegroundColor Green
}

# ---------------------------------------------------------------------------------------------
# The HTML report. Built by string concatenation in T-SQL, which is exactly where a document
# silently loses its second half: a chain of string literals is typed nvarchar(4000) however long
# it is, and assigning it to an nvarchar(max) variable does not undo the truncation. That happened,
# and the only reason it was noticed is that the file was opened and looked at. These assertions
# are cheaper than looking every time.
# ---------------------------------------------------------------------------------------------
$reportGrid = $ds.Tables | Where-Object { $_.Columns.Contains('HTML report') } | Select-Object -First 1
if ($reportGrid -and $reportGrid.Rows.Count -eq 1) {
    $html = [string]$reportGrid.Rows[0]['HTML report']
    $said = [int]$reportGrid.Rows[0]['Characters']
    $problems = @()
    if (-not $html.StartsWith('<!doctype html>'))  { $problems += 'does not start with a doctype' }
    if (-not $html.TrimEnd().EndsWith('</html>'))  { $problems += 'does not end with </html>' }
    if ($html.Length -ne $said)                    { $problems += "is $($html.Length) long but reports $said" }
    foreach ($t in 'div', 'table', 'p', 'h2') {
        $o = ([regex]::Matches($html, "<$t[ >]")).Count
        $cl = ([regex]::Matches($html, "</$t>")).Count
        if ($o -ne $cl) { $problems += "$o <$t> against $cl </$t>" }
    }
    # every finding in grid 3 must appear in the document, or the report is quietly shorter
    # than the grid it claims to present
    $missing = @($findings | Where-Object { $html.IndexOf([string]$_['Check']) -lt 0 } |
                 ForEach-Object { $_['Check'] } | Sort-Object -Unique)
    if ($missing.Count) { $problems += "check(s) missing from the document: $($missing -join ', ')" }

    if ($problems.Count) {
        $fail = $true
        Write-Host '  FAIL  the HTML report is malformed:' -ForegroundColor Red
        $problems | ForEach-Object { Write-Host "          $_" -ForegroundColor Red }
    } else {
        Write-Host ("  PASS  HTML report well formed, {0:N0} characters, every check present" -f $html.Length) -ForegroundColor Green
    }
} else {
    $fail = $true
    Write-Host '  FAIL  no HTML report was produced' -ForegroundColor Red
}

# ---------------------------------------------------------------------------------------------
# Second pass: metadata only, as it runs against a client database. The three sampling checks must
# now appear in the not-checked grid, explaining themselves, rather than quietly producing nothing.
# A check that vanishes without a word is indistinguishable from a database with no problems.
# ---------------------------------------------------------------------------------------------
$sqlMeta = [IO.File]::ReadAllText($healthPath) -replace '(?m)^(DECLARE @RunAnyway bit = )0;', '${1}1;'
$sqlMeta = $sqlMeta -replace '(?m)^(DECLARE @MinCounterDays int = )[^;]+;', '${1}0;'
$conn2 = New-Object System.Data.SqlClient.SqlConnection $cs
$conn2.Open()
$cmd2 = $conn2.CreateCommand(); $cmd2.CommandText = $sqlMeta; $cmd2.CommandTimeout = 900
$ds2 = New-Object System.Data.DataSet
try { [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd2).Fill($ds2) } finally { $conn2.Close() }

$metaFindings = @($ds2.Tables[2] | ForEach-Object { $_['Check'] } | Sort-Object -Unique)
$metaNotRun   = @($ds2.Tables[3] | ForEach-Object { $_['Check'] } | Sort-Object -Unique)
$leaked       = @($sampleOnly | Where-Object { $_ -in $metaFindings })
$unexplained  = @($sampleOnly | Where-Object { $_ -notin $metaNotRun })

if ($leaked.Count) {
    $fail = $true
    Write-Host "  FAIL  these read data without being asked to: $($leaked -join ', ')" -ForegroundColor Red
} elseif ($unexplained.Count) {
    $fail = $true
    Write-Host "  FAIL  silently skipped with sampling off, instead of saying so: $($unexplained -join ', ')" -ForegroundColor Red
} else {
    Write-Host "  PASS  with sampling off the three data checks stand down and say why" -ForegroundColor Green
}

# ---------------------------------------------------------------------------------------------
# Third pass: the other house style. The report can be dressed as L&C for a review that goes into
# their own documentation, and the whole promise of that is that ONLY the dress changes. So this
# asserts the document between the heading and the footer is byte for byte the same as the one
# above, that the palette really did swap, that no $token$ was left unresolved in the stylesheet,
# and that the L&C one names nobody. The L&C report is delivered to be re-run and filed by them, so
# a supplier name, a contact address or a company registration leaking into it is a defect. A brand
# that could quietly change a finding would be a liability rather than a feature.
# ---------------------------------------------------------------------------------------------
function Get-ReviewHtml {
    param([string] $BrandValue)
    $t = [IO.File]::ReadAllText($healthPath) -replace '(?m)^(DECLARE @RunAnyway bit = )0;', '${1}1;'
    $t = $t -replace '(?m)^(DECLARE @MinCounterDays int = )[^;]+;', '${1}0;'
    $t = $t -replace "(?m)^(DECLARE @Brand varchar\(20\) = )'molehill';", ('${1}' + "'$BrandValue';")
    $c = New-Object System.Data.SqlClient.SqlConnection $cs
    $c.Open()
    $m = $c.CreateCommand(); $m.CommandText = $t; $m.CommandTimeout = 900
    $d = New-Object System.Data.DataSet
    try { [void](New-Object System.Data.SqlClient.SqlDataAdapter $m).Fill($d) } finally { $c.Close() }
    if ($d.Tables.Count -lt 6) { return $null }
    $g = $d.Tables | Where-Object { $_.Columns.Contains('HTML report') } | Select-Object -First 1
    if (-not $g -or $g.Rows.Count -ne 1) { return $null }
    return [string]$g.Rows[0]['HTML report']
}

$plain = Get-ReviewHtml 'molehill'
$dress = Get-ReviewHtml 'landc'
$typo  = Get-ReviewHtml 'not-a-house-style'
$brandProblems = @()

if (-not $plain -or -not $dress) {
    $brandProblems += 'one of the two house styles produced no report at all'
} else {
    $cut = { param($h)
        $a = $h.IndexOf('<h2>What was reviewed')
        $b = $h.IndexOf('<div class="foot">')
        if ($a -lt 0 -or $b -lt 0) { return $null }
        $h.Substring($a, $b - $a)
    }
    $bodyA = & $cut $plain
    $bodyB = & $cut $dress
    if ($null -eq $bodyA -or $null -eq $bodyB) { $brandProblems += 'could not find the body of one of the reports' }
    elseif ($bodyA -ne $bodyB)                 { $brandProblems += 'the findings differ between house styles, which they must never do' }

    if ($dress -match '\$[a-z]+\$')            { $brandProblems += 'the stylesheet shipped with an unresolved $token$ in it' }
    if ($plain -match '\$[a-z]+\$')            { $brandProblems += 'the Molehill stylesheet shipped with an unresolved $token$ in it' }

    # the palette really did change, and did not leave the old one behind
    foreach ($c in '#570554', '#FF0096', '#F5F2EB') {
        if ($dress -notmatch [regex]::Escape($c)) { $brandProblems += "the L&C report has no $c in it" }
    }
    foreach ($c in '#231F20', '#44C8F5', '#F4F2F1') {
        if ($dress -match [regex]::Escape($c))    { $brandProblems += "the L&C report still carries the Molehill colour $c" }
        if ($plain -notmatch [regex]::Escape($c)) { $brandProblems += "the Molehill report has lost its own colour $c" }
    }

    # the L&C report names nobody. Checked as phrases rather than the bare word, because the
    # fixture database is itself called MolehillHealthCheckFixture and that name is in the report.
    foreach ($ours in 'Molehill Data Services', 'molehilldataservices', '17219913', 'Prepared for',
                      'Catching molehills', 'jay@', 'james.parry') {
        if ($dress -match [regex]::Escape($ours)) {
            $brandProblems += "the L&C report still carries '$ours'"
        }
    }
    # and an empty tagline must not leave an empty div behind
    if ($dress -match '<div class="tag"></div>') { $brandProblems += 'the L&C hero has an empty tagline div' }
    if ($dress -match '<br />\s*?
?Database design review of') { $brandProblems += 'the L&C footer has a stray line break where the attribution was' }

    # the Molehill report keeps every word of its own attribution
    if ($plain -notmatch 'Molehill Data Services')  { $brandProblems += 'the Molehill report does not say who prepared it' }
    if ($plain -notmatch 'number 17219913')         { $brandProblems += 'the Molehill report has lost the company registration' }
    if ($plain -notmatch [regex]::Escape('james.parry@molehilldataservices.com')) { $brandProblems += 'the Molehill report has lost its contact address' }
    if ($plain -notmatch 'Catching molehills')      { $brandProblems += 'the Molehill report has lost its tagline' }

    # a typo in the setting must fall back, not ship a report with no colours in it
    if (-not $typo)                                 { $brandProblems += 'an unknown house style stopped the review' }
    elseif ($typo -notmatch [regex]::Escape('#231F20')) { $brandProblems += 'an unknown house style did not fall back to Molehill' }
}

if ($brandProblems.Count) {
    $fail = $true
    Write-Host '  FAIL  the house styles are not interchangeable:' -ForegroundColor Red
    $brandProblems | ForEach-Object { Write-Host "          $_" -ForegroundColor Red }
} else {
    Write-Host '  PASS  both house styles carry the same findings, and only ours is signed' -ForegroundColor Green
}

# ---------------------------------------------------------------------------------------------
# The sign-in block. Save-HealthCheckReport.ps1 and Get-AzureSqlDatabaseReport.ps1 both carry it
# word for word, because each has to stay a single file you can hand to somebody. Copied code
# drifts, and the half that drifts is always the half nobody is running that week, so this
# compares the two copies. It needs no database, which is why it runs even on a bad day.
# ---------------------------------------------------------------------------------------------
$startMark = '# --------------------------------------------------------------------------------- sign-in --'
$endMark   = '# ------------------------------------------------------------------------- end of shared block'
$copies = @{}
foreach ($f in 'Tools\Save-HealthCheckReport.ps1', 'Client\Get-AzureSqlDatabaseReport.ps1') {
    # Not $full: this script already has a [switch] $Full parameter, and PowerShell variable
    # names are case-insensitive, so assigning a path to it throws a cast error from the
    # parameter's own type that says nothing about where it came from.
    $copyPath = Join-Path (Split-Path $PSScriptRoot -Parent) $f
    $text = if (Test-Path $copyPath) { [IO.File]::ReadAllText($copyPath) } else { $null }
    if ($null -eq $text) { $copies[$f] = $null; continue }
    $a = $text.IndexOf($startMark)
    $b = $text.IndexOf($endMark)
    $copies[$f] = if ($a -lt 0 -or $b -lt $a) { $null } else { $text.Substring($a, $b - $a + $endMark.Length) }
}
$absent = @($copies.Keys | Where-Object { -not $copies[$_] } | Sort-Object)
if ($absent.Count) {
    $fail = $true
    Write-Host "  FAIL  no sign-in block found in: $($absent -join ', ')" -ForegroundColor Red
} elseif ($copies['Tools\Save-HealthCheckReport.ps1'] -ne $copies['Client\Get-AzureSqlDatabaseReport.ps1']) {
    $fail = $true
    Write-Host '  FAIL  the two copies of the sign-in block have drifted apart' -ForegroundColor Red
    $x = ($copies['Tools\Save-HealthCheckReport.ps1']      -split "`r?`n")
    $y = ($copies['Client\Get-AzureSqlDatabaseReport.ps1'] -split "`r?`n")
    for ($i = 0; $i -lt [Math]::Max($x.Count, $y.Count); $i++) {
        $xa = if ($i -lt $x.Count) { $x[$i] } else { '(end)' }
        $ya = if ($i -lt $y.Count) { $y[$i] } else { '(end)' }
        if ($xa -ne $ya) { Write-Host "          first difference at line $($i + 1):" -ForegroundColor Red
                           Write-Host "            Save-HealthCheckReport: $xa" -ForegroundColor Red
                           Write-Host "            Get-AzureSqlDatabaseReport: $ya" -ForegroundColor Red; break }
    }
} else {
    $lines = ($copies['Tools\Save-HealthCheckReport.ps1'] -split "`r?`n").Count
    Write-Host "  PASS  both scripts carry the same $lines-line sign-in block" -ForegroundColor Green
}

# Every Entra mode the help offers has to be a mode the connection builder actually knows, or the
# first time anybody uses it they get a connection string with no Authentication keyword in it and
# a refusal from the server that says nothing useful.
$save = [IO.File]::ReadAllText((Join-Path (Split-Path $PSScriptRoot -Parent) 'Tools\Save-HealthCheckReport.ps1'))
$offered = @([regex]::Matches($save, "'(Entra\w+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$handled = @([regex]::Matches($save, "'(Entra\w+)'\s*\{\s*'Active Directory") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$orphans = @($offered | Where-Object { $_ -notin $handled })
if ($orphans.Count) {
    $fail = $true
    Write-Host "  FAIL  offered but not translated to an Authentication keyword: $($orphans -join ', ')" -ForegroundColor Red
} else {
    Write-Host "  PASS  all $($handled.Count) Entra modes map to a real Authentication keyword" -ForegroundColor Green
}

# ---------------------------------------------------------------------------------------------
# -Set, which is how exclusions are passed from PowerShell. It used to match bit, bigint and int
# only, so @ExcludeSchemas and @ExcludePatterns - the two settings anybody actually wants to
# change - could not be set at all, and the refusal claimed they did not exist. Every part of
# that round trip is asserted here: that -ListSettings offers all of them, that a string one
# really lands in the script, that a value full of punctuation survives being quoted, and that a
# wrong name or a wrong kind of value is refused before anything connects.
# ---------------------------------------------------------------------------------------------
$saverPath = Join-Path $PSScriptRoot 'Save-HealthCheckReport.ps1'
$tmpOut = Join-Path ([IO.Path]::GetTempPath()) ('mw-settings-' + [Guid]::NewGuid().ToString('N'))
$setProblems = @()

$settingsText = [IO.File]::ReadAllText($healthPath)
$sA = $settingsText.IndexOf('-- ============================================================= SETTINGS ====')
$sB = $settingsText.IndexOf('-- ======================================================== PLATFORM GUARD ====')
if ($sA -lt 0 -or $sB -lt $sA) { $setProblems += 'cannot find the SETTINGS block in the review script' }
else {
    $declaredSettings = @([regex]::Matches($settingsText.Substring($sA, $sB - $sA), '(?m)^DECLARE @(\w+)\s') |
                          ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $listedText = (& $saverPath -ListSettings 6>&1 | Out-String)
    $absentFromList = @($declaredSettings | Where-Object { $listedText -notmatch ('(?m)^\s+' + [regex]::Escape($_) + '\s') })
    if ($absentFromList.Count) { $setProblems += "-ListSettings does not offer: $($absentFromList -join ', ')" }
    elseif ($declaredSettings.Count -lt 10) { $setProblems += "only $($declaredSettings.Count) settings found, which cannot be right" }
}

# A string setting, landing for real. Excluding both schemas empties the fixture, which is also
# the case that used to produce a NULL document: SUM over no rows is NULL, and one NULL anywhere
# in that concatenation discards the whole report.
try {
    $r = & $saverPath -Server $Server -Database $Database -RunAnyway -OutputFolder $tmpOut `
                      -Set @{ ExcludeSchemas = 'dbo,dba' } 6>&1 | Out-String
    $wrote = @(Get-ChildItem $tmpOut -Filter *.html -ErrorAction SilentlyContinue)
    if ($wrote.Count -ne 1) { $setProblems += 'excluding every schema wrote no report' }
    else {
        $body = [IO.File]::ReadAllText($wrote[0].FullName)
        if (-not $body.StartsWith('<!doctype html>'))     { $setProblems += 'the all-excluded report is not a document' }
        if ($body -match 'could not be built')            { $setProblems += 'the all-excluded report came out NULL again' }
        # Naming the schema that was passed in is the whole round trip: the value left PowerShell,
        # was quoted as a T-SQL literal, parsed, and acted on.
        foreach ($schema in 'dba', 'dbo') {
            if ($body -notmatch ('excluded schema \(' + $schema + '\)')) {
                $setProblems += "the all-excluded report never mentions the $schema schema, so the setting did not land"
            }
        }
    }
} catch { $setProblems += "setting a string setting threw: $($_.Exception.Message)" }

# Punctuation. An apostrophe has to be doubled or the script will not parse, and a dollar must not
# be read as a regex capture reference on the way in.
try { & $saverPath -Server $Server -Database $Database -RunAnyway -OutputFolder $tmpOut `
                   -Set @{ ExcludePatterns = "O'Brien`$1%,%Guid%" } 6>&1 | Out-Null }
catch { $setProblems += "a pattern with an apostrophe and a dollar in it threw: $($_.Exception.Message)" }

# And the refusals, each of which must name the problem rather than the wrong cause.
$refusals = @(
    @{ Set = @{ MinRows = 'banana' }; Expect = 'takes a number' },
    @{ Set = @{ IncludeInfo = 7 };    Expect = 'takes 0 or 1' },
    @{ Set = @{ Wibble = 1 };         Expect = 'no setting called @Wibble' }
)
foreach ($r in $refusals) {
    $got = ''
    try { & $saverPath -Server $Server -Database $Database -RunAnyway -OutputFolder $tmpOut -Set $r.Set 6>&1 | Out-Null }
    catch { $got = $_.Exception.Message }
    if (-not $got)                      { $setProblems += "$($r.Set.Keys) was accepted and should not have been" }
    elseif ($got -notlike "*$($r.Expect)*") { $setProblems += "refusing $($r.Set.Keys) did not say '$($r.Expect)': $got" }
}
if (Test-Path $tmpOut) { Remove-Item $tmpOut -Recurse -Force -ErrorAction SilentlyContinue }

if ($setProblems.Count) {
    $fail = $true
    Write-Host '  FAIL  -Set does not do what the help says:' -ForegroundColor Red
    $setProblems | ForEach-Object { Write-Host "          $_" -ForegroundColor Red }
} else {
    Write-Host '  PASS  -Set reaches every setting, quotes strings, and refuses the rest by name' -ForegroundColor Green
}

# ---------------------------------------------------------------------------------------------
# Acknowledgements. A finding somebody has read, agreed with and parked until a date leaves the
# main list and appears in a list of its own.
#
# The assertion that matters most here is not that parking hides things - it is that parking does
# NOT move the score. If it did, the number at the top of the report would measure how much had
# been acknowledged rather than how the database is built, and anybody could make a bad database
# look good without touching it. @Deduction is compared rather than the score itself because the
# fixture scores 2 either way: it is already at the floor, so the score alone would pass this test
# without proving anything.
#
# The table is created and dropped inside this pass, so the fixture is left as it was found.
# ---------------------------------------------------------------------------------------------
$ackProblems = @()
$ackSqlPath  = Join-Path (Split-Path $healthPath) 'Install-ReviewAcknowledgements.sql'

function Invoke-Fixture {
    param([string] $CommandText)
    $c = New-Object System.Data.SqlClient.SqlConnection $cs
    $c.Open()
    try {
        foreach ($batch in ($CommandText -split '(?im)^\s*GO\s*$')) {
            if ($batch.Trim() -eq '') { continue }
            $m = $c.CreateCommand(); $m.CommandText = $batch; $m.CommandTimeout = 300
            [void]$m.ExecuteNonQuery()
        }
    } finally { $c.Close() }
}

function Get-ReviewGrids {
    param([hashtable] $Settings = @{})
    $t = [IO.File]::ReadAllText($healthPath) -replace '(?m)^(DECLARE @RunAnyway bit = )0;', '${1}1;'
    foreach ($k in $Settings.Keys) {
        $t = $t -replace ('(?m)^(DECLARE @' + [regex]::Escape($k) + '\s+[^=]+= )[^;]+;'), ('${1}' + $Settings[$k] + ';')
    }
    $c = New-Object System.Data.SqlClient.SqlConnection $cs
    $c.Open(); $m = $c.CreateCommand(); $m.CommandText = $t; $m.CommandTimeout = 900
    $d = New-Object System.Data.DataSet
    try { [void](New-Object System.Data.SqlClient.SqlDataAdapter $m).Fill($d) } finally { $c.Close() }
    return $d
}

if (-not (Test-Path $ackSqlPath)) {
    $ackProblems += "Install-ReviewAcknowledgements.sql is missing from $(Split-Path $healthPath)"
} else {
    try {
        Invoke-Fixture 'IF OBJECT_ID(''dbo.DatabaseReviewAcknowledgement'', ''U'') IS NOT NULL DROP TABLE dbo.DatabaseReviewAcknowledgement;'
        $before = Get-ReviewGrids

        # Installing it twice must be safe, because somebody will.
        Invoke-Fixture ([IO.File]::ReadAllText($ackSqlPath))
        Invoke-Fixture ([IO.File]::ReadAllText($ackSqlPath))

        # One parked on a pattern over a GENERATED constraint name, which is the case the whole
        # pattern-matching design exists for: the literal name carries a hash of object ids and
        # changes between environments and across releases.
        # One expired, which must still be reported. One naming a check that does not exist.
        Invoke-Fixture @'
INSERT dbo.DatabaseReviewAcknowledgement (CheckCode, ObjectPattern, ParkedUntil, Reason) VALUES
 ('NAM-007', N'dbo.Order.DF\_\_Order\_\_Quantity\_\_%', '2099-02-15', N'Known. Bigger fish to fry.'),
 ('TYP-003', N'%',                                     NULL,         N'House standard. Settled.'),
 ('OLD-001', N'dbo.Customers\_bak\_%',                 '2000-01-01', N'Expired on purpose.'),
 ('ZZZ-999', N'%',                                     '2099-01-01', N'A check code that does not exist.');
'@
        $after = Get-ReviewGrids

        if ($after.Tables.Count -ne 7) { $ackProblems += "expected seven result sets with a parked grid, got $($after.Tables.Count)" }
        else {
            $wasFindings = @($before.Tables[2] | ForEach-Object { "$($_['Check'])|$($_['Object'])" })
            $nowFindings = @($after.Tables[2]  | ForEach-Object { "$($_['Check'])|$($_['Object'])" })
            $parked      = @($after.Tables[5]  | ForEach-Object { "$($_['Check'])|$($_['Object'])" })

            # the generated-name finding was parked, by pattern, hash and all
            $nam = @($wasFindings | Where-Object { $_ -like 'NAM-007|*DF__Order__Quantity__*' })
            if (-not $nam)                                 { $ackProblems += 'the fixture no longer produces the NAM-007 finding this pass is built on' }
            elseif ($nowFindings -contains $nam[0])        { $ackProblems += 'a parked finding is still in the main findings grid' }
            elseif ($parked -notcontains $nam[0])          { $ackProblems += 'a parked finding is in neither the findings grid nor the parked grid, so it vanished' }

            # the expired one is NOT parked
            if (-not (@($nowFindings | Where-Object { $_ -like 'OLD-001|*Customers_bak*' }))) {
                $ackProblems += 'an acknowledgement whose date has passed is still suppressing its finding'
            }

            # THE one that matters: the score did not move
            if ([decimal]$before.Tables[0].Rows[0]['Deduction'] -ne [decimal]$after.Tables[0].Rows[0]['Deduction']) {
                $ackProblems += ('parking findings changed the deduction from ' +
                                 "$($before.Tables[0].Rows[0]['Deduction']) to $($after.Tables[0].Rows[0]['Deduction']), " +
                                 'so the score can be improved without touching the database')
            }
            if ([int]$before.Tables[0].Rows[0]['Score out of 100'] -ne [int]$after.Tables[0].Rows[0]['Score out of 100']) {
                $ackProblems += 'parking findings changed the headline score'
            }

            # nothing parked is counted twice, and the header says what happened
            $both = @($parked | Where-Object { $nowFindings -contains $_ })
            if ($both.Count)                                { $ackProblems += "$($both.Count) finding(s) appear in both the findings grid and the parked grid" }
            if ([string]$after.Tables[0].Rows[0]['Parked'] -notmatch '\d+ acknowledged') { $ackProblems += 'the header does not say how many findings are parked' }

            # the review does not report on its own furniture
            if (@($nowFindings | Where-Object { $_ -like '*DatabaseReviewAcknowledgement*' })) {
                $ackProblems += 'the review reported findings against its own acknowledgement table'
            }

            # a typo'd check code is called out rather than sitting there doing nothing
            $notRunText = ($after.Tables[3] | ForEach-Object { [string]$_['Why it could not be checked'] }) -join ' '
            if ($notRunText -notmatch 'ZZZ-999')            { $ackProblems += 'an acknowledgement naming a check code that does not exist was not reported' }
            if ($notRunText -notmatch 'acknowledgement\(s\) in force') { $ackProblems += 'the report does not say how many acknowledgements were in force' }

            # the report carries the parked section, with the reason, and no truncated date text
            $ackHtml = [string]($after.Tables | Where-Object { $_.Columns.Contains('HTML report') }).Rows[0]['HTML report']
            if ($ackHtml -notmatch 'Known about, and parked')  { $ackProblems += 'the written report has no parked section' }
            if ($ackHtml -notmatch 'Bigger fish to fry')       { $ackProblems += 'the written report does not give the reason a finding was parked' }
            if ($ackHtml -match 'no date se<')                 { $ackProblems += 'the parked date fallback is truncated - ISNULL took the type of its first argument again' }
            if ($ackHtml -notmatch 'no date set')              { $ackProblems += 'an indefinite park is not labelled as having no date' }

            # and asking what it will look like after the date brings the finding back
            $future = Get-ReviewGrids @{ AsAtDate = "'2099-03-01'" }
            $futureFindings = @($future.Tables[2] | ForEach-Object { "$($_['Check'])|$($_['Object'])" })
            if ($nam -and $futureFindings -notcontains $nam[0]) {
                $ackProblems += 'a parked finding did not come back when @AsAtDate passed its date'
            }
        }

        # fails open: unreadable means report everything, never report nothing
        $broken = Get-ReviewGrids @{ AcknowledgementTable = "N'dbo.Order'" }
        $brokenText = ($broken.Tables[3] | ForEach-Object { [string]$_['Why it could not be checked'] }) -join ' '
        if ($brokenText -notmatch 'could not be read')    { $ackProblems += 'an unreadable acknowledgement table was not reported' }
        if ($broken.Tables[2].Rows.Count -lt $after.Tables[2].Rows.Count) {
            $ackProblems += 'an unreadable acknowledgement table suppressed findings, which is the one thing it must never do'
        }
    }
    catch { $ackProblems += "the acknowledgement pass threw: $($_.Exception.Message)" }
    finally {
        try { Invoke-Fixture 'IF OBJECT_ID(''dbo.DatabaseReviewAcknowledgement'', ''U'') IS NOT NULL DROP TABLE dbo.DatabaseReviewAcknowledgement;' } catch { }
    }
}

if ($ackProblems.Count) {
    $fail = $true
    Write-Host '  FAIL  acknowledged findings are not handled properly:' -ForegroundColor Red
    $ackProblems | ForEach-Object { Write-Host "          $_" -ForegroundColor Red }
} else {
    Write-Host '  PASS  parked findings leave the list, keep their score, and come back on their date' -ForegroundColor Green
}

# ---------------------------------------------------------------------------------------------
# What Impact means. It is the seriousness of the finding and nothing else - it used to be
# multiplied by the size of the table, which put a deprecated type on a small table BELOW an
# awkward column name, and that is not a defensible order however it is explained.
#
# Size still matters, but as the thing that orders findings of equal seriousness rather than as a
# multiplier hidden inside the number. These assertions pin both halves of that, because the
# attraction of folding size back into the score will come round again.
# ---------------------------------------------------------------------------------------------
$impactProblems = @()
$fGrid = $ds.Tables[2]

# Impact is a pure function of the check, so every finding of one check scores the same wherever
# it was found. Under the old formula the same check scored differently on different tables.
$spread = $fGrid | Group-Object { $_['Check'] } |
          Where-Object { @($_.Group | ForEach-Object { [int]$_['Impact'] } | Sort-Object -Unique).Count -gt 1 }
foreach ($g in $spread) {
    $seen = (@($g.Group | ForEach-Object { [int]$_['Impact'] } | Sort-Object -Unique) -join ', ')
    $impactProblems += "$($g.Name) scored $seen on different objects, so impact still varies with something other than the check"
}

# The case that started this: a type deprecated in 2005 must outrank an awkward name.
$worst = @{}
foreach ($r in $fGrid) {
    $k = [string]$r['Check']
    if (-not $worst.ContainsKey($k)) { $worst[$k] = [int]$r['Impact'] }
}
if ($worst.ContainsKey('TYP-001') -and $worst.ContainsKey('NAM-002')) {
    if ($worst['TYP-001'] -le $worst['NAM-002']) {
        $impactProblems += ("a deprecated data type (TYP-001, $($worst['TYP-001'])) does not outrank an " +
                            "awkward name (NAM-002, $($worst['NAM-002']))")
    }
} else { $impactProblems += 'the fixture no longer produces both TYP-001 and NAM-002, so the ordering rule is untested' }

# The grid carries the size rather than hiding it in the number.
if (-not $fGrid.Columns.Contains('Rows')) { $impactProblems += 'the findings grid does not show the row count the ordering uses' }

# Ordering: impact descending, and within one impact band the bigger table first, with
# whole-database findings at the top of their band.
# Class sits between impact and size in the sort, so a sized Action legitimately precedes a
# whole-database Warning of the same impact. Only compare inside one (impact, class) band.
$prevImpact = [int]::MaxValue; $prevClass = ''; $prevRank = 0; $prevRows = [long]::MaxValue
foreach ($r in $fGrid) {
    $imp   = [int]$r['Impact']
    $class = [string]$r['Class']
    $rows  = $(if ($r['Rows'] -is [DBNull]) { $null } else { [long]$r['Rows'] })
    $rank  = $(if ($null -eq $rows) { 0 } else { 1 })
    if ($imp -gt $prevImpact) {
        $impactProblems += "the findings grid is not ordered by impact: $imp came after $prevImpact"; break
    }
    if ($imp -eq $prevImpact -and $class -eq $prevClass) {
        # whole-database findings sort FIRST in the band, so the rank must never go back down
        if ($rank -lt $prevRank) {
            $impactProblems += "a whole-database finding came after a sized one at impact $imp ($class)"; break
        }
        if ($rank -eq 1 -and $prevRank -eq 1 -and $rows -gt $prevRows) {
            $impactProblems += "at impact $imp ($class) a $rows-row finding came after a $prevRows-row one"; break
        }
    }
    $prevImpact = $imp; $prevClass = $class; $prevRank = $rank
    $prevRows = $(if ($null -eq $rows) { [long]::MaxValue } else { $rows })
}

if ($impactProblems.Count) {
    $fail = $true
    Write-Host '  FAIL  impact does not mean what it says:' -ForegroundColor Red
    $impactProblems | ForEach-Object { Write-Host "          $_" -ForegroundColor Red }
} else {
    Write-Host '  PASS  impact is seriousness alone, and size orders what is equally serious' -ForegroundColor Green
}

Write-Host ''
if ($fail) { Write-Host '  FAILED' -ForegroundColor Red; exit 1 }
Write-Host '  PASSED' -ForegroundColor Green
exit 0

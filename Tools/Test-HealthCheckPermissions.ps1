#Requires -Version 5.1

<#
.SYNOPSIS
    Works out which permissions AzureSqlDatabaseHealthCheck.sql actually needs, by taking them away.

.DESCRIPTION
    Molehill Data Services | Test-HealthCheckPermissions

    Docs\Azure-Database-Health-Check.md tells a client's change board exactly what to grant. That
    is a promise, and running the script as sysadmin proves nothing about it.

    This builds a throwaway login with no permissions at all, then grants them one at a time,
    running the whole health check at each level and reporting which checks each grant buys. The
    output is the evidence behind the table in that document.

    It found three real defects the first time it was run, all of which only appear when something
    IS refused - which is to say, on a real client database and never in testing:
      * the error handler itself crashed, because a collector label was longer than the column
        it was inserted into, so one missing permission killed the whole run
      * ISNULL takes the type of its FIRST argument, so a message was silently cut short
      * the script could not be run twice in one session

    DESTRUCTIVE only in that it creates and drops one login and one database user. It runs the
    health check, which is read-only. It refuses to touch anything but the fixture database.

    .\Test-HealthCheckPermissions.ps1

    PLATFORM NOTE. This runs on SQL Server, not Azure SQL Database, and the two do not name their
    permissions the same way. Several DMVs that need VIEW SERVER STATE on-prem (split into
    VIEW SERVER PERFORMANCE STATE from SQL Server 2022) are documented as needing only
    VIEW DATABASE STATE on Azure SQL Database, because there is no server to have state. So this
    tells you with certainty which DMVs each check depends on, and which grant covers them
    on-prem. The Azure grant for those same DMVs still wants confirming on a live Azure database.
#>
[CmdletBinding()]
param(
    [string] $Server   = 'localhost',
    [string] $Database = 'MolehillHealthCheckFixture',
    [string] $Login    = 'mds_hc_permtest'
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

if ($Database -ne 'MolehillHealthCheckFixture') { throw "This only ever runs against the fixture, not $Database." }

$repo = Split-Path $PSScriptRoot -Parent
$healthPath = Join-Path $repo 'Client\AzureSqlDatabaseHealthCheck.sql'
$sql = [IO.File]::ReadAllText($healthPath) -replace '(?m)^(DECLARE @RunAnyway bit = )0;', '${1}1;'
$cs  = "Server=$Server;Database=$Database;Integrated Security=true;TrustServerCertificate=true;Encrypt=false;Pooling=false"

function New-Conn { $c = New-Object System.Data.SqlClient.SqlConnection $cs; $c.Open(); $c }
function Invoke-NonQuery($conn, [string]$text) { $k = $conn.CreateCommand(); $k.CommandText = $text; [void]$k.ExecuteNonQuery() }

# The password is generated here from a charset with no quote characters in it, is never printed,
# and is never used to authenticate: EXECUTE AS LOGIN does not need it. The login is dropped at
# the end, and the cleanup is verified rather than assumed.
$chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789_-'
$bytes = New-Object byte[] 32
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$pw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })

# Each level ADDS to the ones before it.
$levels = @(
    @{ Name = 'nothing at all';                 Grants = @() },
    @{ Name = '+ VIEW DEFINITION';              Grants = @("GRANT VIEW DEFINITION TO [$Login];") },
    @{ Name = '+ VIEW DATABASE STATE';          Grants = @("GRANT VIEW DATABASE STATE TO [$Login];") },
    @{ Name = '+ SELECT on sql_expression_dependencies'; Grants = @("GRANT SELECT ON sys.sql_expression_dependencies TO [$Login];") },
    @{ Name = '+ VIEW SERVER PERFORMANCE STATE'; Grants = @(); Server = @("GRANT VIEW SERVER PERFORMANCE STATE TO [$Login];") }
)

$admin = New-Conn
$masterCs = "Server=$Server;Database=master;Integrated Security=true;TrustServerCertificate=true;Encrypt=false;Pooling=false"
$master = New-Object System.Data.SqlClient.SqlConnection $masterCs
$master.Open()
try {
    Invoke-NonQuery $admin "IF USER_ID('$Login') IS NOT NULL DROP USER [$Login];"
    Invoke-NonQuery $admin "IF SUSER_ID('$Login') IS NOT NULL DROP LOGIN [$Login];"
    Invoke-NonQuery $admin "CREATE LOGIN [$Login] WITH PASSWORD = '$pw', CHECK_POLICY = OFF;"
    Invoke-NonQuery $admin "CREATE USER [$Login] FOR LOGIN [$Login];"

    $previous = @()
    $rows = @()
    foreach ($lvl in $levels) {
        foreach ($g in $lvl.Grants) { Invoke-NonQuery $admin $g }
        if ($lvl.ContainsKey('Server')) { foreach ($g in $lvl.Server) { Invoke-NonQuery $master $g } }

        # a fresh connection each time: a failed run can leave the session unusable
        $c = New-Conn
        $checks = @(); $notRun = 0; $findings = 0; $failed = $null
        try {
            Invoke-NonQuery $c "EXECUTE AS LOGIN = '$Login';"
            $k = $c.CreateCommand(); $k.CommandText = $sql; $k.CommandTimeout = 900
            $ds = New-Object System.Data.DataSet
            [void](New-Object System.Data.SqlClient.SqlDataAdapter $k).Fill($ds)
            $checks   = @($ds.Tables[2] | ForEach-Object { $_['Check'] } | Sort-Object -Unique)
            $findings = $ds.Tables[0].Rows[0]['Findings']
            $notRun   = $ds.Tables[3].Rows.Count
        } catch {
            $failed = ($_.Exception.Message -split "`n")[0]
        } finally {
            try { Invoke-NonQuery $c 'REVERT;' } catch { }
            $c.Close()
        }

        $gained = @($checks | Where-Object { $_ -notin $previous })
        $rows += [pscustomobject]@{
            Level    = $lvl.Name
            Ran      = if ($failed) { 'CRASHED' } else { 'yes' }
            Checks   = $checks.Count
            Findings = $findings
            NotRun   = $notRun
            Gained   = if ($gained.Count -eq 0) { '' } else { ($gained -join ', ') }
            Error    = $failed
        }
        $previous = $checks
    }

    Write-Host ''
    Write-Host "=== what each grant buys (on SQL Server; see the platform note in the header) ===" -ForegroundColor Cyan
    Write-Host ''
    foreach ($r in $rows) {
        $colour = if ($r.Ran -eq 'CRASHED') { 'Red' } else { 'Gray' }
        Write-Host ("  {0,-42} {1,-8} {2,3} checks  {3,4} findings  {4,2} not run" -f `
            $r.Level, $r.Ran, $r.Checks, $r.Findings, $r.NotRun) -ForegroundColor $colour
        if ($r.Error)  { Write-Host ("      ERROR: {0}" -f $r.Error) -ForegroundColor Red }
        if ($r.Gained) { Write-Host ("      unlocks: {0}" -f $r.Gained) -ForegroundColor Green }
    }
    Write-Host ''
    if ($rows | Where-Object { $_.Ran -eq 'CRASHED' }) {
        Write-Host '  FAILED: the script must degrade, not crash, when a permission is missing.' -ForegroundColor Red
        $exit = 1
    } else {
        Write-Host '  PASS  the script completed at every permission level, including with none at all.' -ForegroundColor Green
        $exit = 0
    }
}
finally {
    # the cleanup is checked, not assumed: a run that ends in a killed session cannot tidy up
    # after itself, and leaving a login on somebody's server is not acceptable
    $tidy = New-Conn
    try {
        Invoke-NonQuery $tidy "IF USER_ID('$Login') IS NOT NULL DROP USER [$Login];"
        Invoke-NonQuery $tidy "IF SUSER_ID('$Login') IS NOT NULL DROP LOGIN [$Login];"
        $k = $tidy.CreateCommand()
        $k.CommandText = "SELECT (SELECT COUNT(*) FROM sys.server_principals WHERE name = '$Login') + (SELECT COUNT(*) FROM sys.database_principals WHERE name = '$Login');"
        $left = [int]$k.ExecuteScalar()
        if ($left -gt 0) { Write-Host "  WARNING: [$Login] could not be removed. Drop it by hand." -ForegroundColor Red }
        else { Write-Host "  cleaned up: login and user dropped" -ForegroundColor DarkGray }
    } finally { $tidy.Close() }
    if ($admin.State -eq 'Open')  { $admin.Close() }
    if ($master.State -eq 'Open') { $master.Close() }
}
exit $exit

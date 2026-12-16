#Requires -Version 5.1

<#
.SYNOPSIS
    Runs the Azure SQL database design review and writes the HTML report to a file.

.DESCRIPTION
    Molehill Data Services | Save-HealthCheckReport

    AzureSqlDatabaseHealthCheck.sql produces the report itself, in T-SQL, as the sixth result set.
    This exists only because getting a 200 KB cell out of SSMS by hand is miserable: SSMS cuts a
    grid cell at 65,535 characters by default, so a real report comes out quietly truncated and
    looks fine until somebody scrolls to the bottom.

    It adds nothing to the review. It connects, runs the same script, and saves the cell.

    The review is READ-ONLY unless -SampleData is passed, and this script writes nothing to the
    database under any circumstances.

.PARAMETER Server
    The server. For Azure, the full name: contoso-sql.database.windows.net

.PARAMETER Database
    The database to review. Not master.

.PARAMETER SqlCredential
    SQL authentication. Omit to use the Windows account you are signed in as, or pass -AccessToken.

.PARAMETER AccessToken
    A token for https://database.windows.net/, if you already have one.

.PARAMETER Brand
    Which house style the report is dressed in: 'molehill' (default) or 'landc'. It changes the
    palette, the type and the heading. The findings, the wording and the attribution are the same
    in both, and either way the report says on its face that Molehill prepared it.

.PARAMETER SampleData
    Also read application data, to prove which columns are far wider than anything stored in them.
    Needs SELECT. Off unless asked for, and the report says so on its face when it is used.

.EXAMPLE
    .\Save-HealthCheckReport.ps1 -Server contoso-sql.database.windows.net -Database Orders -SqlCredential (Get-Credential)

.EXAMPLE
    .\Save-HealthCheckReport.ps1 -Server localhost -Database MolehillAdmin -RunAnyway -Open
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Server,
    [Parameter(Mandatory)] [string] $Database,
    [pscredential] $SqlCredential,
    [string] $AccessToken,
    [string] $OutputFolder = (Join-Path (Get-Location).Path 'DatabaseReviews'),
    [ValidateSet('molehill', 'landc')] [string] $Brand = 'molehill',
    [switch] $SampleData,
    [switch] $RunAnyway,          # testing only: the script refuses to run off Azure without it
    [switch] $Open,
    [hashtable] $Set = @{}
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$repo = Split-Path $PSScriptRoot -Parent
$path = Join-Path $repo 'Client\AzureSqlDatabaseHealthCheck.sql'
if (-not (Test-Path $path)) { throw "Cannot find the review script at $path" }

$sql = [IO.File]::ReadAllText($path)
if ($RunAnyway)  { $sql = $sql -replace '(?m)^(DECLARE @RunAnyway bit = )0;',  '${1}1;' }
if ($SampleData) { $sql = $sql -replace '(?m)^(DECLARE @SampleData bit = )0;', '${1}1;' }
if ($Brand -ne 'molehill') {
    $p = "(?m)^(DECLARE @Brand varchar\(20\) = )'molehill';"
    if ($sql -notmatch $p) { throw 'Cannot find the @Brand setting in the review script.' }
    $sql = $sql -replace $p, ('${1}' + "'$Brand';")
}
foreach ($k in $Set.Keys) {
    $p = '(?m)^(DECLARE @' + [regex]::Escape($k) + ' (?:bit|bigint|int) = )[^;]+;'
    if ($sql -notmatch $p) { throw "No setting called @$k in the review script." }
    $sql = $sql -replace $p, ('${1}' + $Set[$k] + ';')
}
if ($sql -notmatch '(?m)^DECLARE @HtmlReport bit = 1;') {
    $sql = $sql -replace '(?m)^(DECLARE @HtmlReport bit = )0;', '${1}1;'
}

$csb = "Server=$Server;Initial Catalog=$Database;Connect Timeout=30;Application Name=Molehill database design review"
if ($SqlCredential -or $AccessToken) { $csb += ';Encrypt=True;TrustServerCertificate=False' }
else { $csb += ';Integrated Security=true;TrustServerCertificate=true' }

$conn = New-Object System.Data.SqlClient.SqlConnection $csb
if ($SqlCredential) {
    $pw = $SqlCredential.Password.Copy(); $pw.MakeReadOnly()
    $conn.Credential = New-Object System.Data.SqlClient.SqlCredential($SqlCredential.UserName, $pw)
}
if ($AccessToken) { $conn.AccessToken = $AccessToken }

Write-Host "Reviewing [$Database] on $Server ..." -ForegroundColor Cyan
$conn.Open()
$messages = New-Object System.Collections.Generic.List[string]
$conn.add_InfoMessage({ param($s, $e) $messages.Add($e.Message) })
$cmd = $conn.CreateCommand(); $cmd.CommandText = $sql; $cmd.CommandTimeout = 1800
$ds = New-Object System.Data.DataSet
$sw = [Diagnostics.Stopwatch]::StartNew()
try { [void](New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($ds) }
finally { $sw.Stop(); $conn.Close() }

if ($ds.Tables.Count -eq 0) {
    # the platform guard refuses by PRINTing and returning, which produces no result sets at all
    $messages | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    throw 'The review returned nothing. If this is not an Azure SQL database, pass -RunAnyway.'
}
if ($ds.Tables.Count -lt 6) { throw "Expected six result sets and got $($ds.Tables.Count). @HtmlReport may be off." }

$header = $ds.Tables[0].Rows[0]
$report = $ds.Tables[5].Rows[0]
$html   = [string]$report['HTML report']

if ($html.Length -ne [int]$report['Characters']) {
    throw "The report came back $($html.Length) characters long but should be $($report['Characters']). It was truncated in transit."
}

if (-not (Test-Path $OutputFolder)) { [void](New-Item -ItemType Directory -Force -Path $OutputFolder) }
$file = Join-Path $OutputFolder ([string]$report['Save it as'])
[IO.File]::WriteAllText($file, $html, (New-Object Text.UTF8Encoding $false))

Write-Host ''
Write-Host ("  {0,-22} {1}" -f 'Database', $header['Database'])
Write-Host ("  {0,-22} {1} ({2})" -f 'Score', $header['Score out of 100'], $header['Band'])
Write-Host ("  {0,-22} {1}" -f 'Findings', $header['Findings'])
Write-Host ("  {0,-22} {1}" -f 'Checks not run', $header['Checks not run'])
Write-Host ("  {0,-22} {1}" -f 'Mode', $header['Mode'])
Write-Host ("  {0,-22} {1}" -f 'House style', $Brand)
Write-Host ("  {0,-22} {1:N1}s" -f 'Took', $sw.Elapsed.TotalSeconds)
Write-Host ''
Write-Host ("  Report written: {0}" -f $file) -ForegroundColor Green
Write-Host ("  {0:N0} characters, {1:N0} KB" -f $html.Length, ($html.Length / 1024)) -ForegroundColor DarkGray

if ($Open) { Start-Process $file }

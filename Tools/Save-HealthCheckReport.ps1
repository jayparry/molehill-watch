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

.PARAMETER Authentication
    How to sign in. Left out, it works out the obvious thing: -AccessToken means Token,
    -SqlCredential means Sql, and neither means Windows.

      Windows               the account you are signed in as. For a local instance
      Sql                   a SQL login, with -SqlCredential
      Token                 a token you already hold, with -AccessToken
      EntraIntegrated       the Entra identity you are already signed in to Windows as,
                            with no prompt. Needs the machine joined to the tenant, or
                            federated to it
      EntraInteractive      opens a browser and signs you in, MFA and all. This is the one
                            to use against a client's Azure database from your own laptop.
                            It needs a desktop, so it is no use in a scheduled run
      EntraPassword         an Entra account with -SqlCredential. No MFA, so it only works
                            where conditional access does not demand it
      EntraDefault          whatever the Azure identity chain finds: environment variables,
                            a managed identity, Azure CLI, Visual Studio, and so on
      EntraManagedIdentity  the managed identity of the machine this runs on, which is what
                            an Azure VM or a container should use. -EntraUser selects a
                            user-assigned one by its client id

    Every Entra mode needs Microsoft.Data.SqlClient, which arrives with the SqlServer module:

      Install-Module SqlServer -Scope CurrentUser

    Install it in the PowerShell you are actually running this in. Modules are per edition, so
    one installed for PowerShell 7 is invisible to Windows PowerShell 5.1 and the other way
    round. If you cannot install it, get a token some other way and pass -AccessToken.

.PARAMETER EntraUser
    For EntraInteractive, the account to sign in as, which skips the account picker. For
    EntraManagedIdentity, the client id of a user-assigned identity. Ignored otherwise.

.PARAMETER SqlCredential
    A SQL login, or an Entra account when -Authentication is EntraPassword. Omit to use the
    Windows account you are signed in as, or pass -AccessToken, or pick an Entra mode.

.PARAMETER AccessToken
    A token for https://database.windows.net/, if you already have one.

.PARAMETER Brand
    Which house style the report is dressed in: 'molehill' (default) or 'landc'. It changes the
    palette, the type and the heading. The findings, their order, their wording and the scores are
    identical in both. 'landc' also carries no attribution at all - no supplier name, no contact
    address, no company registration - so it reads as a corporate document about one database.

.PARAMETER Set
    Any other setting from the SETTINGS block at the top of the review script, as a hashtable.
    This is how exclusions are passed:

      -Set @{ ExcludeSchemas = 'cdc,tSQLt,HangFire,dba' }
      -Set @{ ExcludePatterns = 'dba.%,%_CT,__EFMigrationsHistory' }

    Numbers, strings and $true / $false are all accepted, and quoted correctly for T-SQL on the
    way in, so a pattern with an apostrophe in it is a pattern and not a syntax error. A name that
    is not a setting, or a value of the wrong kind, is refused before anything connects.

    -Set is applied last, so where it overlaps a dedicated switch, -Set wins.

.PARAMETER ListSettings
    Print every setting the review script has, with its type, its default and what it does, and
    stop. Read out of the script itself, so it cannot fall behind. Needs no server and connects
    to nothing.

.PARAMETER OutputFolder
    Where to write the report. Defaults to a DatabaseReviews folder beside wherever you are. It is
    created if it does not exist, and the file is named for the database and the date.

.PARAMETER Open
    Open the report in whatever handles .html once it is written.

.PARAMETER RunAnyway
    Testing only. The review refuses to run on anything that is not Azure SQL Database, because
    some of what it checks is not true elsewhere and half an answer is worse than none. This
    overrides that, and the Azure-only checks are then skipped rather than guessed.

.PARAMETER SampleData
    Also read application data, to prove which columns are far wider than anything stored in them.
    Needs SELECT. Off unless asked for, and the report says so on its face when it is used.

.EXAMPLE
    Against a client's Azure database, signing in through the browser with MFA:

    .\Save-HealthCheckReport.ps1 -Server contoso-sql.database.windows.net -Database Orders `
        -Authentication EntraInteractive -EntraUser james.parry@molehilldataservices.com -Open

.EXAMPLE
    .\Save-HealthCheckReport.ps1 -Server contoso-sql.database.windows.net -Database Orders -SqlCredential (Get-Credential)

.EXAMPLE
    Leaving other people's objects out of it. The dba schema holds Ola Hallengren and the First
    Responder Kit, and the _CT tables belong to change tracking:

    .\Save-HealthCheckReport.ps1 -Server contoso-sql.database.windows.net -Database Orders `
        -Authentication EntraInteractive `
        -Set @{ ExcludeSchemas = 'cdc,tSQLt,HangFire,dba'; ExcludePatterns = '%\_CT,__EFMigrationsHistory' }

.EXAMPLE
    See what can be set, without connecting to anything:

    .\Save-HealthCheckReport.ps1 -ListSettings

.EXAMPLE
    .\Save-HealthCheckReport.ps1 -Server localhost -Database MolehillAdmin -RunAnyway -Open

.EXAMPLE
    # What will the report look like in March, once some of what has been parked comes back?
    # Needs the acknowledgement table: see Client\Install-ReviewAcknowledgements.sql.
    .\Save-HealthCheckReport.ps1 -Server contoso.database.windows.net -Database Orders `
        -Authentication EntraInteractive -Set @{ AsAtDate = '2027-03-01' }
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Run')] [string] $Server,
    [Parameter(Mandatory, ParameterSetName = 'Run')] [string] $Database,
    [Parameter(Mandatory, ParameterSetName = 'List')] [switch] $ListSettings,
    [ValidateSet('Windows', 'Sql', 'Token',
                 'EntraIntegrated', 'EntraInteractive', 'EntraPassword',
                 'EntraDefault', 'EntraManagedIdentity')]
    [string] $Authentication,
    [string] $EntraUser,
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

# ------------------------------------------------------------------------------- settings --
# The settings are read out of the script rather than listed here. The alternative is a copy of
# the list in this file, and a copy goes stale the first time a setting is added: you find out
# when -Set tells somebody a real setting does not exist, which is what it used to do.
$SettingType = 'bit|tinyint|smallint|int|bigint|decimal\s*\([^)]*\)|date|n?varchar\s*\((?:max|\d+)\)|n?char\s*\(\d+\)'

function Get-ReviewSetting {
    param([string] $Text)
    $a = $Text.IndexOf('-- ============================================================= SETTINGS ====')
    $b = $Text.IndexOf('-- ======================================================== PLATFORM GUARD ====')
    if ($a -lt 0 -or $b -lt $a) { throw 'Cannot find the SETTINGS block in the review script.' }
    $block = $Text.Substring($a, $b - $a)
    # The explanation of a setting is the comment on its own line plus any indented comment lines
    # under it, which is where the long ones live.
    $p = '(?m)^DECLARE @(?<name>\w+)\s+(?<type>' + $SettingType + ')\s*=\s*(?<value>[^;\r\n]+);' +
         '(?<rest>[^\r\n]*)(?<more>(?:\r?\n[ \t]+--[^\r\n]*)*)'
    foreach ($m in [regex]::Matches($block, $p)) {
        $about = ($m.Groups['rest'].Value + ' ' + $m.Groups['more'].Value) -replace '--', ' '
        [pscustomobject]@{
            Name    = $m.Groups['name'].Value
            Type    = $m.Groups['type'].Value
            Default = $m.Groups['value'].Value.Trim()
            About   = ($about -replace '\s+', ' ').Trim()
        }
    }
}

function Set-ReviewSetting {
    param([string] $Text, [string] $Name, $Value)
    $p = '(?m)^DECLARE @' + [regex]::Escape($Name) + '\s+(?<type>' + $SettingType + ')\s*=\s*(?<value>[^;\r\n]+);'
    $m = [regex]::Match($Text, $p)
    if (-not $m.Success) {
        $known = ((Get-ReviewSetting $Text | ForEach-Object { $_.Name }) -join ', ')
        throw ("There is no setting called @$Name in the review script.`n`n" +
               "The settings are: $known`n`n" +
               'Run with -ListSettings to see them with their types, defaults and what they do.')
    }
    $type = $m.Groups['type'].Value
    if ($Value -is [bool])     { $Value = if ($Value) { 1 } else { 0 } }
    if ($Value -is [datetime]) { $Value = $Value.ToString('yyyy-MM-dd') }
    $v = [string]$Value
    if ($type -eq 'date') {
        # ISO only, deliberately. '03/02/2027' is two different days either side of the Atlantic,
        # and this is a date somebody reads back in six months to work out why a finding
        # reappeared when it did.
        if ($v -eq '' -or $v -eq 'NULL') { $literal = 'NULL' }
        else {
            $d = [datetime]::MinValue
            $ok = [datetime]::TryParseExact($v, 'yyyy-MM-dd',
                      [Globalization.CultureInfo]::InvariantCulture, 'None', [ref] $d)
            if (-not $ok) { throw "@$Name is a date, so it takes yyyy-MM-dd, or `$null. Got '$v'." }
            $literal = "'" + $d.ToString('yyyy-MM-dd') + "'"
        }
    }
    elseif ($type -match '^(bit|tinyint|smallint|int|bigint|decimal)') {
        if ($v -notmatch '^-?\d+(\.\d+)?$') { throw "@$Name is $type, so it takes a number. Got '$v'." }
        if ($type -eq 'bit' -and $v -notin @('0', '1')) { throw "@$Name is a bit, so it takes 0 or 1, or `$true or `$false. Got '$v'." }
        $literal = $v
    } else {
        # Quoted here rather than by whoever is calling, so a LIKE pattern containing an apostrophe
        # is a pattern and not a syntax error three thousand lines into somebody's production run.
        $literal = $(if ($type -like 'n*') { 'N' } else { '' }) + "'" + ($v -replace "'", "''") + "'"
    }
    # Spliced by position, not by -replace: a dollar in the value would be read as a capture group
    # reference, and LIKE patterns are exactly the kind of value that is full of punctuation.
    $g = $m.Groups['value']
    return $Text.Remove($g.Index, $g.Length).Insert($g.Index, $literal)
}

if ($ListSettings) {
    Write-Host ''
    Write-Host '  Settings in Client\AzureSqlDatabaseHealthCheck.sql, for -Set:' -ForegroundColor Cyan
    Write-Host ''
    foreach ($o in Get-ReviewSetting $sql) {
        Write-Host ("  {0,-22} {1,-16} {2}" -f $o.Name, $o.Type, $o.Default) -ForegroundColor White
        if ($o.About) {
            $line = ''
            foreach ($w in ($o.About -split ' ')) {
                if (($line + ' ' + $w).Length -gt 86) { Write-Host "      $line" -ForegroundColor DarkGray; $line = $w }
                else { $line = if ($line) { "$line $w" } else { $w } }
            }
            if ($line) { Write-Host "      $line" -ForegroundColor DarkGray }
        }
        Write-Host ''
    }
    Write-Host '  -Set @{ ExcludeSchemas = ''cdc,dba''; MinRows = 500; IncludeInfo = $false }' -ForegroundColor DarkGray
    Write-Host ''
    return
}

# Everything goes through the same door, including the dedicated switches, so there is one place
# that can be wrong about how a setting is written rather than four.
if ($RunAnyway)  { $sql = Set-ReviewSetting $sql 'RunAnyway'  1 }
if ($SampleData) { $sql = Set-ReviewSetting $sql 'SampleData' 1 }
if ($Brand -ne 'molehill') { $sql = Set-ReviewSetting $sql 'Brand' $Brand }
$sql = Set-ReviewSetting $sql 'HtmlReport' 1
foreach ($k in $Set.Keys) { $sql = Set-ReviewSetting $sql $k $Set[$k] }

# --------------------------------------------------------------------------------- sign-in --
# Shared, word for word, with Client\Get-AzureSqlDatabaseReport.ps1. Both of these are single
# files you hand to somebody, so it is copied rather than dot-sourced, and Tools\Test-HealthCheck.ps1
# compares the two copies and fails if they ever drift apart.
#
# System.Data.SqlClient, which is in the box, cannot do Entra. On .NET it has no interactive mode
# at all, and on .NET Framework the integrated and password modes go through ADAL, which Microsoft
# retired. So there is nothing to quietly fall back to: asking for an Entra mode without
# Microsoft.Data.SqlClient is an error that says what to install, rather than a connection that
# fails forty lines later with something unreadable about a provider.
$script:SqlNs = 'System.Data.SqlClient'


function Initialize-SqlProvider {
    param([string] $Mode)
    if ($Mode -notlike 'Entra*') { $script:SqlNs = 'System.Data.SqlClient'; return }
    if (-not ([Management.Automation.PSTypeName]'Microsoft.Data.SqlClient.SqlConnection').Type) {
        try { Import-Module SqlServer -ErrorAction Stop -Verbose:$false } catch { }
    }
    if (-not ([Management.Automation.PSTypeName]'Microsoft.Data.SqlClient.SqlConnection').Type) {
        throw ("$Mode needs Microsoft.Data.SqlClient, and this PowerShell cannot see it " +
               "($($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)).`n`n" +
               "    Install-Module SqlServer -Scope CurrentUser`n`n" +
               "Run that in the PowerShell you are running this in. Modules are per edition, so one " +
               "installed for PowerShell 7 is invisible to Windows PowerShell 5.1 and the other way " +
               "round. If you cannot install it, get a token another way and pass -AccessToken.")
    }
    $script:SqlNs = 'Microsoft.Data.SqlClient'
}

function Get-EntraKeyword {
    param([string] $Mode)
    switch ($Mode) {
        'EntraIntegrated'      { 'Active Directory Integrated' }
        'EntraInteractive'     { 'Active Directory Interactive' }
        'EntraPassword'        { 'Active Directory Password' }
        'EntraDefault'         { 'Active Directory Default' }
        'EntraManagedIdentity' { 'Active Directory Managed Identity' }
        default                { $null }
    }
}

function New-MolehillSqlConnection {
    param(
        [string] $ServerName, [string] $DatabaseName, [string] $Mode,
        [pscredential] $Credential, [string] $Token, [string] $Identity, [string] $AppName
    )
    if ($Mode -eq 'Sql'           -and -not $Credential) { throw 'Sql sign-in needs -SqlCredential.' }
    if ($Mode -eq 'EntraPassword' -and -not $Credential) { throw 'EntraPassword needs -SqlCredential holding the Entra account and its password.' }
    if ($Mode -eq 'Token'         -and -not $Token)      { throw 'Token sign-in needs -AccessToken.' }

    Initialize-SqlProvider $Mode
    $ns = $script:SqlNs
    $cs = "Server=$ServerName;Initial Catalog=$DatabaseName;Connect Timeout=30;Application Name=$AppName"
    $kw = Get-EntraKeyword $Mode

    if ($kw) {
        # Encryption is not optional against Azure, and nor is validating the certificate: a
        # review of somebody's production database is not the place to wave a certificate through.
        $cs += ";Encrypt=True;TrustServerCertificate=False;Authentication=$kw"
        # EntraPassword carries its account in the credential, so naming it here as well is a
        # conflict the driver rejects rather than something it works out.
        if ($Identity -and $Mode -ne 'EntraPassword') { $cs += ";User ID=$Identity" }
    }
    elseif ($Mode -in @('Sql', 'Token')) { $cs += ';Encrypt=True;TrustServerCertificate=False' }
    else                                 { $cs += ';Integrated Security=true;TrustServerCertificate=true' }

    $c = New-Object -TypeName "$ns.SqlConnection" -ArgumentList $cs
    if ($Credential -and $Mode -in @('Sql', 'EntraPassword')) {
        $pw = $Credential.Password.Copy(); $pw.MakeReadOnly()
        $c.Credential = New-Object -TypeName "$ns.SqlCredential" -ArgumentList $Credential.UserName, $pw
    }
    if ($Mode -eq 'Token') { $c.AccessToken = $Token }
    return $c
}

function Open-MolehillSqlConnection {
    # A failed Entra sign-in produces a paragraph of nested exception wrapped in PowerShell's own
    # "Exception calling Open with 0 arguments", and the sentence that tells you what to do next is
    # never in it. Each of these has been seen for real; the hint is what was actually wrong.
    param($Connection, [string] $Mode, [string] $ServerName, [string] $DatabaseName)
    try { $Connection.Open(); return }
    catch {
        $e = $_.Exception
        while ($e.InnerException) { $e = $e.InnerException }
        $hint = switch ($Mode) {
            'EntraIntegrated' { 'EntraIntegrated signs in as the Entra identity Windows already holds, so it needs this machine joined to the client tenant or federated to it. From your own laptop, use -Authentication EntraInteractive instead.' }
            'EntraInteractive' { 'A browser has to be able to open, so this will not work over a remote session or from a scheduled task. If the sign-in itself succeeded, the account may have no user in the database: ask them for CREATE USER [you@theirtenant] FROM EXTERNAL PROVIDER.' }
            'EntraManagedIdentity' { 'There is no managed identity unless this is running on an Azure VM, App Service, container or similar. On your own machine use EntraInteractive.' }
            'EntraDefault' { 'The identity chain found nothing to use. Sign in to the Azure CLI or Azure PowerShell first, or use EntraInteractive, which does not depend on anything being set up.' }
            'EntraPassword' { 'EntraPassword cannot satisfy MFA, and most tenants now require it. Use EntraInteractive.' }
            'Windows' { 'Windows authentication does not reach an Azure SQL database. Pick an Entra mode.' }
            'Sql' { 'Check the login exists on that server and that your address is allowed through the firewall.' }
            default { 'Check the server name, the database name, and that your address is allowed through the firewall.' }
        }
        throw ("Could not connect to [$DatabaseName] on $ServerName as $Mode.`n`n" +
               "  $($e.Message)`n`n" + $hint)
    }
}
# ------------------------------------------------------------------------- end of shared block

# Not shared: each script has its own idea of what to do when nothing was asked for. This one
# defaults to the Windows account, because it is run against a local instance as often as not.
function Resolve-AuthMode {
    param([string] $Asked, [pscredential] $Credential, [string] $Token)
    if ($Asked) { return $Asked }
    if ($Token)      { return 'Token' }
    if ($Credential) { return 'Sql' }
    return 'Windows'
}

$mode = Resolve-AuthMode $Authentication $SqlCredential $AccessToken
if ($EntraUser -and $mode -eq 'EntraPassword') {
    throw 'EntraPassword takes the account from -SqlCredential. Drop -EntraUser, or use -Authentication EntraInteractive.'
}
$conn = New-MolehillSqlConnection -ServerName $Server -DatabaseName $Database -Mode $mode `
            -Credential $SqlCredential -Token $AccessToken -Identity $EntraUser `
            -AppName $(if ($Brand -eq 'landc') { 'Database design review' }
                       else { 'Molehill database design review' })

Write-Host "Reviewing [$Database] on $Server, signing in as $mode ..." -ForegroundColor Cyan
if ($mode -eq 'EntraInteractive') { Write-Host '  A browser will open for sign-in.' -ForegroundColor DarkGray }
Open-MolehillSqlConnection -Connection $conn -Mode $mode -ServerName $Server -DatabaseName $Database
$messages = New-Object System.Collections.Generic.List[string]
$conn.add_InfoMessage({ param($s, $e) $messages.Add($e.Message) })
$cmd = $conn.CreateCommand(); $cmd.CommandText = $sql; $cmd.CommandTimeout = 1800
$ds = New-Object System.Data.DataSet
$sw = [Diagnostics.Stopwatch]::StartNew()
try { [void](New-Object -TypeName "$script:SqlNs.SqlDataAdapter" -ArgumentList $cmd).Fill($ds) }
finally { $sw.Stop(); $conn.Close() }

if ($ds.Tables.Count -eq 0) {
    # the platform guard refuses by PRINTing and returning, which produces no result sets at all
    $messages | ForEach-Object { Write-Host $_ -ForegroundColor Yellow }
    throw 'The review returned nothing. If this is not an Azure SQL database, pass -RunAnyway.'
}
# Found by the column it carries, not by its position. The review has grown a result set twice
# now, and an index hardcoded here is a silent break every time it does.
$reportTable = $ds.Tables | Where-Object { $_.Columns.Contains('HTML report') } | Select-Object -First 1
if (-not $reportTable) {
    throw ("The review returned $($ds.Tables.Count) result set(s) and none of them is the HTML " +
           'report. @HtmlReport is probably set to 0 in the review script.')
}
if ($reportTable.Rows.Count -ne 1) { throw "The HTML report grid has $($reportTable.Rows.Count) rows and should have exactly one." }

$header = $ds.Tables[0].Rows[0]
$report = $reportTable.Rows[0]
if ($report['HTML report'] -is [DBNull]) {
    throw ('The review ran but produced no report. The findings themselves are in the result ' +
           'grids, so this is a fault in the report builder rather than in the database. Run the ' +
           'script in SSMS to see grids 1 to 5.')
}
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
if ($header.Table.Columns.Contains('Parked')) {
    Write-Host ("  {0,-22} {1}" -f 'Parked', $header['Parked'])
}
Write-Host ("  {0,-22} {1}" -f 'Mode', $header['Mode'])
Write-Host ("  {0,-22} {1}" -f 'House style', $Brand)
Write-Host ("  {0,-22} {1} via {2}" -f 'Signed in', $mode, $script:SqlNs)
Write-Host ("  {0,-22} {1:N1}s" -f 'Took', $sw.Elapsed.TotalSeconds)
Write-Host ''
Write-Host ("  Report written: {0}" -f $file) -ForegroundColor Green
Write-Host ("  {0:N0} characters, {1:N0} KB" -f $html.Length, ($html.Length / 1024)) -ForegroundColor DarkGray

if ($Open) { Start-Process $file }

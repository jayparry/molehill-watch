/*
===============================================================================
 Molehill Data Services - Azure SQL Database health check
 Database design review                                        Version 0.1.0
 Molehill Data Services  -  molehilldataservices.com
-------------------------------------------------------------------------------
 Reviews how ONE Azure SQL database is BUILT, as opposed to how it is running.
 Indexing, keys, data types, naming, leftovers, code and database settings.

 This is the database-level companion to Get-AzureSqlDatabaseReport.ps1, which
 covers the operational side: service tier, throttling, backups, Query Store,
 geo-replication and cost.

 IT WRITES NOTHING. It creates no permanent object, changes no setting and
 takes no lock worth the name. The only writes are to temp tables in tempdb.

 HOW TO RUN IT
   Open in SSMS or Azure Data Studio, connect to the database you want
   reviewed (not master), edit the SETTINGS block below if you want to, and
   press F5. Read the results in the grids, in order:

     1  Run header          what was reviewed, the score, and in which mode
     2  Category summary    where the problems are concentrated
     3  Findings            the report, worst first - this is the one to read
     4  Not checked         anything that could not be reviewed, and why
     5  Fix scripts         generated statements, to READ before running
     6  Parked              findings already acknowledged, and when each returns
     7  HTML report         the whole thing as a document, to send to someone

 GETTING THE HTML REPORT OUT OF SSMS
   Grid 7 is one cell holding a complete HTML document. SSMS truncates a grid
   cell at 65,535 characters by default, which a real report will exceed, so
   either raise it (Tools > Options > Query Results > SQL Server > Results to
   Grid > Maximum Characters Retrieved: 2000000, then open a NEW query window)
   or run Tools\Save-HealthCheckReport.ps1, which runs this and writes the
   file for you. The grid itself always shows the length, so you can tell at a
   glance whether what you copied is the whole thing.

 WHICH HOUSE STYLE THE REPORT IS DRESSED IN
   @Brand picks one. 'molehill' is the default and matches every other
   document a client gets from us. 'landc' is the L&C house style, for a
   review that is going to live in their own documentation. It changes the
   palette, the type and the heading and NOTHING ELSE: same findings, same
   order, same wording, same scores. The 'landc' report carries no
   attribution of any kind - no supplier name, no contact address, no
   company registration - because it was paid for and is theirs to re-run
   and to file.

 FINDINGS YOU HAVE ALREADY DECIDED ABOUT
   A review that tells you the same thing every month, after you have read it
   and decided not to act yet, trains you to stop reading it. @AcknowledgementTable
   points at an optional table in THIS database holding findings you have parked
   until a date: "yes, we know, ask us again in February". A parked finding
   leaves the main list and appears in its own grid with the date and the reason,
   and comes back by itself when the date passes. It is still counted in the
   score, so parking things cannot flatter the database.
   Client\Install-ReviewAcknowledgements.sql creates the table. This script only
   ever READS it, and reports everything as normal if it is missing or unreadable.

 WHAT IT NEEDS
   VIEW DATABASE STATE and VIEW DEFINITION in this database. That is all, and
   it is what Docs\Health-Check-Permissions.md already asks for on Azure.
   Nothing here needs SELECT on an application table unless you deliberately
   turn @SampleData on, which is off by default and says so in grid 1.

 WHAT IT READS
   Catalog views (sys.tables, sys.columns, sys.indexes and their relatives)
   and the index DMVs. No application data in the default mode.

 ONE THING TO KNOW ABOUT RUNNING IT TWICE
   With @SampleData on, this script reads every table once. That read is
   recorded by SQL Server like any other, so on a LATER run those tables are
   no longer "never read". Within a single run it is safe - the usage figures
   are captured before the sampling starts - but the first run against a
   database is the one whose never-read findings are untouched by the act of
   looking. In the default mode nothing is read and the question does not
   arise.

 Safe to re-run, and safe to run on a production database in working hours.
===============================================================================
*/

SET NOCOUNT ON;
SET LOCK_TIMEOUT 5000;

-- ============================================================= SETTINGS ====

DECLARE @SampleData bit = 0;        -- 1 reads application data to PROVE a column is the wrong
                                    -- size. Needs SELECT. Off by default: see the header.
DECLARE @IncludeInfo bit = 1;       -- 0 hides the merely informational findings
DECLARE @MinRows bigint = 1000;     -- tables smaller than this are skipped by size-sensitive
                                    -- checks: a duplicate index on 40 rows is not a finding
DECLARE @MaxRowsToSample bigint = 5000000;  -- only with @SampleData. A table bigger than this is
                                    -- skipped rather than scanned, and said to be skipped. The
                                    -- scan is what makes the finding a proof, so it is not sampled.
DECLARE @StaleStatsDays int = 30;   -- statistics older than this, on a table that has changed
                                    -- a lot since, are worth reporting
DECLARE @MinCompressibleMB int = 500;  -- below this a table is not worth a compression discussion
DECLARE @EmptyTableDays int = 90;  -- an empty table younger than this is a new table, not an
                                    -- abandoned one, and saying so during a release would be
                                    -- wrong every time
DECLARE @MinCounterDays int = 7;    -- "this index is never read" is only worth saying once the
                                    -- usage counters have run long enough to mean something. Below
                                    -- this many days those checks are skipped and say so, rather
                                    -- than telling you to drop the index your month-end report uses.
DECLARE @MaxIndexesForPhysical int = 300;   -- the one expensive call in the script is bounded.
                                            -- Biggest indexes first; the rest are reported as
                                            -- not checked rather than quietly left out.
DECLARE @PhysicalStatsMode varchar(10) = 'LIMITED';  -- 'SAMPLED' also measures how full the pages
                                            -- actually are, which is what proves a fill factor is
                                            -- wasting space. It reads more, so it is not default.
DECLARE @ExcludeSchemas nvarchar(400) = N'cdc,tSQLt,HangFire';
                                    -- whole schemas to leave alone, comma separated. These are
                                    -- somebody else's and nothing in the report could be acted on.
DECLARE @ExcludePatterns nvarchar(max) = N'';
                                    -- LIKE patterns matched against schema.object, comma
                                    -- separated. 'dba.%' skips a schema's worth, '%\_CT' a
                                    -- naming family, '__EFMigrationsHistory' one table.
DECLARE @ExcludeKnownTools bit = 1; -- recognise third-party kit by its own signature objects and
                                    -- leave it alone: Ola Hallengren, the First Responder Kit,
                                    -- sp_WhoIsActive, EF migrations, replication, and so on. Each
                                    -- one found is named and counted in the not-checked grid.
DECLARE @AcknowledgementTable nvarchar(256) = N'dbo.DatabaseReviewAcknowledgement';
                                    -- optional; empty means do not look for one. A table in THIS
                                    -- database naming findings already read, agreed with and
                                    -- parked until a date. Parked findings leave the main grid,
                                    -- get a grid of their own with the date and the reason, and
                                    -- still count towards the score, so parking cannot flatter
                                    -- the database. Client\Install-ReviewAcknowledgements.sql
                                    -- creates it. This script only ever reads it.
DECLARE @AsAtDate date = NULL;      -- NULL means today. A future date shows what the report will
                                    -- say then, once some of what is parked has come back: what
                                    -- will the February review look like.
DECLARE @SpellingMinUses int = 5;   -- a token has to appear this often before the spelling check
                                    -- treats it as the established spelling to measure against
DECLARE @HtmlReport bit = 1;        -- 1 adds a final result set holding a complete, self-contained
                                    -- HTML report: the thing you send a client. Save the cell as
                                    -- .html. See the note on SSMS truncation in the header.
DECLARE @Brand varchar(20) = 'molehill';
                                    -- which house style the HTML report is dressed in. 'molehill'
                                    -- is the Molehill Data Services look and matches every other
                                    -- document the client gets from us. 'landc' is the L&C house
                                    -- style, for a review delivered into their own documentation.
                                    -- It changes the palette, the type and the heading only: the
                                    -- findings, the order, the wording and the scores are
                                    -- identical. 'landc' also drops the attribution entirely, so
                                    -- it reads as a corporate document about one database.
DECLARE @RunAnyway bit = 0;         -- TESTING ONLY. 1 runs this on a non-Azure instance. The
                                    -- Azure-specific checks are then skipped, not guessed.

-- ======================================================== PLATFORM GUARD ====

DECLARE @Engine int = CAST(SERVERPROPERTY('EngineEdition') AS int);
DECLARE @IsAzureDb bit = CASE WHEN @Engine = 5 THEN 1 ELSE 0 END;

IF @IsAzureDb = 0 AND @RunAnyway = 0
BEGIN
    PRINT N'';
    PRINT N'  This health check is written for Azure SQL Database, and this is not one.';
    PRINT N'';
    PRINT N'    EngineEdition  = ' + CAST(@Engine AS nvarchar(10)) + N' (Azure SQL Database is 5)';
    PRINT N'    Server         = ' + @@SERVERNAME;
    PRINT N'    Database       = ' + DB_NAME();
    PRINT N'';
    PRINT N'  Most of what it checks is schema design and would apply anywhere, but some of it is';
    PRINT N'  not true off Azure, and a health check that quietly reports half an answer is worse';
    PRINT N'  than one that stops. Set @RunAnyway = 1 to override for testing.';
    PRINT N'';
    RETURN;
END

IF @Brand NOT IN ('molehill', 'landc')
BEGIN
    -- Not worth abandoning a review over, and silently ignoring it is worse than saying so.
    PRINT N'  @Brand was ''' + @Brand + N''', which is not a house style this script knows.';
    PRINT N'  Falling back to ''molehill''. The known styles are ''molehill'' and ''landc''.';
    SET @Brand = 'molehill';
END

IF DB_NAME() IN (N'master', N'tempdb', N'model', N'msdb')
BEGIN
    PRINT N'';
    PRINT N'  Connect to the database you want reviewed, not ' + DB_NAME() + N'.';
    PRINT N'';
    RETURN;
END

DECLARE @StartedAt datetime2(3) = SYSUTCDATETIME();
DECLARE @DbCollation nvarchar(128) = CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Collation'));

-- Temp tables live for the whole SESSION, not the batch, so pressing F5 a second time in the same
-- SSMS window would otherwise fail with "There is already an object named '#Check' in the
-- database" - which is the most likely second thing anybody does with this script.
IF OBJECT_ID('tempdb..#Check')       IS NOT NULL DROP TABLE #Check;
IF OBJECT_ID('tempdb..#Finding')     IS NOT NULL DROP TABLE #Finding;
IF OBJECT_ID('tempdb..#NotChecked')  IS NOT NULL DROP TABLE #NotChecked;
IF OBJECT_ID('tempdb..#Obj')         IS NOT NULL DROP TABLE #Obj;
IF OBJECT_ID('tempdb..#Col')         IS NOT NULL DROP TABLE #Col;
IF OBJECT_ID('tempdb..#Idx')         IS NOT NULL DROP TABLE #Idx;
IF OBJECT_ID('tempdb..#TableIdx')    IS NOT NULL DROP TABLE #TableIdx;
IF OBJECT_ID('tempdb..#IdxUse')      IS NOT NULL DROP TABLE #IdxUse;
IF OBJECT_ID('tempdb..#IdxOp')       IS NOT NULL DROP TABLE #IdxOp;
IF OBJECT_ID('tempdb..#IdxPhys')     IS NOT NULL DROP TABLE #IdxPhys;
IF OBJECT_ID('tempdb..#PhysQueue')   IS NOT NULL DROP TABLE #PhysQueue;
IF OBJECT_ID('tempdb..#Sample')      IS NOT NULL DROP TABLE #Sample;
IF OBJECT_ID('tempdb..#SampleQueue') IS NOT NULL DROP TABLE #SampleQueue;
IF OBJECT_ID('tempdb..#Named')       IS NOT NULL DROP TABLE #Named;
IF OBJECT_ID('tempdb..#Mod')         IS NOT NULL DROP TABLE #Mod;
IF OBJECT_ID('tempdb..#Inline')      IS NOT NULL DROP TABLE #Inline;

-- ======================================================= CHECK CATALOGUE ====
-- Every check is declared here once: its weight, what class of thing it is, and how far it can be
-- trusted. Collectors below reference a code and nothing else, so weights change in one place and
-- a finding can be cited in writing ("STR-004 on Orders").
--
--   Class       Action   it is costing something now
--               Warning  probably wants fixing, but a human has to judge it
--               Info     no action implied, worth knowing
--   Confidence  how far the check can be trusted on its own evidence

CREATE TABLE #Check (
    CheckCode   varchar(12)   NOT NULL PRIMARY KEY,
    Category    varchar(40)   NOT NULL,
    Title       nvarchar(200) NOT NULL,
    BaseWeight  decimal(4,1)  NOT NULL,
    Class       varchar(12)   NOT NULL,
    Confidence  varchar(8)    NOT NULL
);

INSERT #Check (CheckCode, Category, Title, BaseWeight, Class, Confidence) VALUES
 ('STR-001', 'Structure', N'Heap carrying nonclustered indexes',           8.0, 'Action',  'High'),
 ('STR-002', 'Structure', N'Heap with no indexes at all',                  6.0, 'Warning', 'High'),
 ('STR-003', 'Structure', N'Table has no primary key',                     7.0, 'Action',  'High'),
 ('STR-004', 'Structure', N'Foreign key is not trusted',                   9.0, 'Action',  'High'),
 ('STR-005', 'Structure', N'Check constraint is not trusted',              8.0, 'Action',  'High'),
 ('STR-006', 'Structure', N'Foreign key is disabled',                      9.0, 'Action',  'High'),
 ('STR-007', 'Structure', N'Check constraint is disabled',                 8.0, 'Action',  'High'),
 ('STR-008', 'Structure', N'Trigger is disabled',                          5.0, 'Warning', 'High'),
 ('STR-009', 'Structure', N'Index is disabled',                            7.0, 'Action',  'High'),
 ('STR-010', 'Structure', N'Foreign key has no supporting index',          8.0, 'Warning', 'Medium'),
 ('STR-011', 'Structure', N'Identity column is running out of room',      10.0, 'Action',  'High'),
 ('STR-012', 'Structure', N'Sequence is running out of room',              8.0, 'Action',  'High'),
 ('STR-013', 'Structure', N'Wide clustering key, copied into every index', 7.0, 'Warning', 'High'),
 ('STR-014', 'Structure', N'Clustered index is not unique',                5.0, 'Info',    'High'),
 ('IDX-001', 'Indexing',  N'Duplicate index',                              9.0, 'Action',  'High'),
 ('IDX-002', 'Indexing',  N'Index is a prefix of another, so redundant',    7.0, 'Warning', 'Medium'),
 ('IDX-003', 'Indexing',  N'Index is written to but never read',            8.0, 'Warning', 'Medium'),
 ('IDX-004', 'Indexing',  N'Index costs far more to maintain than it returns', 6.0, 'Warning', 'Medium'),
 ('IDX-005', 'Indexing',  N'Missing index suggested by SQL Server',         5.0, 'Info',    'Low'),
 ('IDX-006', 'Indexing',  N'Table carries a lot of indexes',                6.0, 'Warning', 'Medium'),
 ('IDX-007', 'Indexing',  N'Index has a very wide INCLUDE list',            5.0, 'Warning', 'Medium'),
 ('IDX-008', 'Indexing',  N'Tuning Advisor index left behind',              7.0, 'Action',  'High'),
 ('IDX-009', 'Indexing',  N'Fill factor is giving away space',              6.0, 'Warning', 'Medium'),
 ('IDX-010', 'Indexing',  N'Index is splitting pages heavily',              7.0, 'Warning', 'Medium'),
 ('KEY-001', 'Keys',      N'Random GUID is the clustering key',             8.0, 'Warning', 'High'),
 ('KEY-002', 'Keys',      N'Sequential GUID is the clustering key',         4.0, 'Info',    'High'),
 ('KEY-003', 'Keys',      N'GUID in a nonclustered index key',              6.0, 'Warning', 'High'),
 ('KEY-004', 'Keys',      N'Table carries several GUID columns',            4.0, 'Info',    'High'),
 ('TYP-001', 'Data types', N'Deprecated type: text, ntext or image',        9.0, 'Action',  'High'),
 ('TYP-002', 'Data types', N'Money held in float or real',                  8.0, 'Action',  'Medium'),
 ('TYP-003', 'Data types', N'money or smallmoney',                          3.0, 'Info',    'High'),
 ('TYP-004', 'Data types', N'datetime where datetime2 is better',           4.0, 'Info',    'High'),
 ('TYP-005', 'Data types', N'Unbounded (max) column',                       6.0, 'Warning', 'Medium'),
 ('TYP-006', 'Data types', N'Unicode storage across the database',          3.0, 'Info',    'Low'),
 ('TYP-007', 'Data types', N'Fixed-width char padding variable text',       5.0, 'Warning', 'Medium'),
 ('TYP-008', 'Data types', N'Width looks like a default nobody chose',      5.0, 'Info',    'Low'),
 ('TYP-009', 'Data types', N'Single-character column that should hold more',7.0, 'Warning', 'Medium'),
 ('TYP-010', 'Data types', N'More decimal precision than anything needs',   4.0, 'Info',    'High'),
 ('TYP-011', 'Data types', N'Yes or no value not stored as a bit',          3.0, 'Info',    'Medium'),
 ('TYP-012', 'Data types', N'sql_variant',                                  6.0, 'Warning', 'High'),
 ('TYP-013', 'Data types', N'Column collation differs from the database',   8.0, 'Warning', 'High'),
 ('TYP-014', 'Data types', N'Same column name, two different collations',   8.0, 'Warning', 'High'),
 ('TYP-015', 'Data types', N'Column is far wider than anything stored in it',7.0, 'Warning', 'High'),
 ('TYP-016', 'Data types', N'Column is NULL in every single row',            6.0, 'Warning', 'High'),
 ('TYP-017', 'Data types', N'Unicode column holding nothing but ASCII',      4.0, 'Info',    'High'),
 ('NAM-001', 'Naming',    N'Reserved word used as a name',                  7.0, 'Warning', 'High'),
 ('NAM-002', 'Naming',    N'Name cannot be written without brackets',       6.0, 'Warning', 'High'),
 ('NAM-003', 'Naming',    N'Stored procedure named sp_',                    6.0, 'Warning', 'High'),
 ('NAM-004', 'Naming',    N'Type written into the name',                    2.0, 'Info',    'Low'),
 ('NAM-005', 'Naming',    N'Two naming conventions in one database',        2.0, 'Info',    'Medium'),
 ('NAM-006', 'Naming',    N'Everything is in dbo',                          2.0, 'Info',    'Low'),
 ('NAM-007', 'Naming',    N'Constraint name was generated, not chosen',     5.0, 'Warning', 'High'),
 ('NAM-008', 'Naming',    N'Name contains a character outside ASCII',       4.0, 'Warning', 'High'),
 ('NAM-009', 'Naming',    N'Name is one letter away from the one used elsewhere', 5.0, 'Warning', 'High'),
 ('NAM-010', 'Naming',    N'Name contains a commonly misspelled word',       3.0, 'Info',    'Medium'),
 ('OLD-001', 'Leftovers', N'Looks like a backup or a copy of a table',      8.0, 'Warning', 'Medium'),
 ('OLD-002', 'Leftovers', N'Two tables with identical columns',             6.0, 'Warning', 'Medium'),
 ('OLD-003', 'Leftovers', N'Empty table, and not a new one',                4.0, 'Info',    'Medium'),
 ('OLD-004', 'Leftovers', N'Table is written to but never read',            5.0, 'Warning', 'Medium'),
 ('OLD-005', 'Leftovers', N'Schema with nothing in it',                     2.0, 'Info',    'High'),
 ('COD-001', 'Code',      N'SELECT * in a view or procedure',               5.0, 'Warning', 'Medium'),
 ('COD-002', 'Code',      N'Procedure without SET NOCOUNT ON',              3.0, 'Info',    'Medium'),
 ('COD-003', 'Code',      N'Scalar function SQL Server cannot inline',      8.0, 'Warning', 'High'),
 ('COD-011', 'Code',      N'Scalar functions that can be inlined',          2.0, 'Info',    'High'),
 ('COD-004', 'Code',      N'Multi-statement table-valued function',         7.0, 'Warning', 'High'),
 ('COD-005', 'Code',      N'Cursor in a module',                            5.0, 'Warning', 'Medium'),
 ('COD-006', 'Code',      N'NOLOCK or READ UNCOMMITTED',                    7.0, 'Warning', 'Medium'),
 ('COD-007', 'Code',      N'Dynamic SQL built by concatenation',            9.0, 'Warning', 'Low'),
 ('COD-008', 'Code',      N'Views built on views built on views',           6.0, 'Warning', 'High'),
 ('COD-009', 'Code',      N'Module refers to something that is not there',  8.0, 'Action',  'High'),
 ('COD-010', 'Code',      N'WITH RECOMPILE on the whole procedure',         4.0, 'Info',    'High'),
 ('CFG-001', 'Settings',  N'Compatibility level is behind',                 5.0, 'Warning', 'High'),
 ('CFG-002', 'Settings',  N'Database setting changed from its default',     6.0, 'Warning', 'High'),
 ('CFG-003', 'Settings',  N'Automatic statistics are switched off',         9.0, 'Action',  'High'),
 ('CFG-004', 'Settings',  N'Query Store is not recording',                  7.0, 'Warning', 'High'),
 ('CFG-005', 'Settings',  N'Statistics have not been updated in a long time',6.0, 'Warning', 'Medium'),
 ('CFG-006', 'Settings',  N'Large table stored uncompressed',               6.0, 'Info',    'Medium');

-- ============================================================= FINDINGS =====

CREATE TABLE #Finding (
    FindingId      int IDENTITY(1,1) NOT NULL PRIMARY KEY,
    CheckCode      varchar(12)   NOT NULL,
    ObjectName     nvarchar(520) NULL,
    RowsForScale   bigint        NULL,      -- NULL means the finding is database-wide
    Detail         nvarchar(max) NULL,
    Evidence       nvarchar(max) NULL,
    Recommendation nvarchar(max) NULL,
    FixScript      nvarchar(max) NULL,
    Impact         int           NULL,      -- filled in by the scoring pass
    ParkedUntil    date          NULL,      -- both filled in by the acknowledgement pass. A
    ParkedReason   nvarchar(400) NULL       -- finding is parked if ParkedReason is not NULL;
);                                          -- a NULL ParkedUntil alongside it means indefinitely

CREATE TABLE #NotChecked (
    -- Wide enough for the collector labels, not just the seven-character check codes. It was
    -- varchar(12), and '(index activity)' is sixteen. That only ever gets inserted when a
    -- permission is refused, so the error handler crashed precisely when it was needed, and took
    -- the whole run with it instead of reporting one missing check. Found by running the script
    -- as a user holding only the two permissions the client document asks for.
    CheckCode varchar(40)   NOT NULL,
    Reason    nvarchar(max) NOT NULL
);

-- ====================================================== COLLECTED FACTS =====
-- Gathered once. Every check below reads these rather than going back to the catalog views
-- another seventy times.

CREATE TABLE #Obj (
    object_id      int           NOT NULL PRIMARY KEY,
    SchemaName     sysname       NOT NULL,
    TableName      sysname       NOT NULL,
    FullName       nvarchar(520) NOT NULL,
    [Rows]         bigint        NOT NULL,
    ReservedPages  bigint        NOT NULL,
    create_date    datetime      NOT NULL,
    modify_date    datetime      NOT NULL,
    IsHistoryTable bit           NOT NULL,
    HasTemporal    bit           NOT NULL
);

CREATE TABLE #Col (
    object_id      int      NOT NULL,
    column_id      int      NOT NULL,
    ColumnName     sysname  NOT NULL,
    TypeName       sysname  NOT NULL,
    max_length     smallint NOT NULL,
    [precision]    tinyint  NOT NULL,
    scale          tinyint  NOT NULL,
    is_nullable    bit      NOT NULL,
    collation_name sysname  NULL,
    is_identity    bit      NOT NULL,
    is_computed    bit      NOT NULL,
    is_user_type   bit      NOT NULL,
    is_rowguidcol  bit      NOT NULL,
    DefaultDefinition nvarchar(max) NULL,  -- '(newid())', '(newsequentialid())', NULL for none
    PRIMARY KEY (object_id, column_id)
);

CREATE TABLE #Idx (
    object_id       int           NOT NULL,
    index_id        int           NOT NULL,
    IndexName       sysname       NULL,
    type_desc       nvarchar(60)  NOT NULL,
    is_unique       bit           NOT NULL,
    is_primary_key  bit           NOT NULL,
    is_disabled       bit           NOT NULL,
    fill_factor       tinyint       NOT NULL,
    has_filter        bit           NOT NULL,
    filter_definition nvarchar(max) NULL,
    KeyColumns        nvarchar(max) NULL,
    IncludedColumns   nvarchar(max) NULL,
    KeyColumnIds      varchar(max)  NULL,   -- '3,7,' - prefix-matched, so key order matters
    IncludeColumnIds  varchar(max)  NULL,   -- sorted by column id, so two indexes compare equal
    IncludeCount      int           NOT NULL DEFAULT (0),
    IncludeBytes      int           NOT NULL DEFAULT (0),
    KeyBytes          int           NULL,
    PRIMARY KEY (object_id, index_id)
);

/*--- What is not ours, and is therefore not worth reporting ----------------------------------

      A real database is full of other people's objects: a maintenance solution, a diagnostic kit,
      a migrations table, whatever change data capture put there. Reporting on them is worse than
      useless - nobody can act on any of it, and forty findings about somebody else's schema bury
      the four about yours.

      Three ways to say so, in increasing order of bluntness: a schema, a pattern, or let the
      script recognise the tool itself. Everything excluded is COUNTED AND NAMED in the
      not-checked grid, because an exclusion that hides itself is indistinguishable from a clean
      database, which is the one thing this report must never be.                            ---*/

CREATE TABLE #Excluded (object_id int NULL, SchemaName sysname NOT NULL, ObjectName sysname NOT NULL, Reason nvarchar(200) NOT NULL);

-- The signature is what proves the tool is actually installed. Without it, excluding a table
-- called Queue or VersionInfo would quietly hide an application's own table that happens to share
-- a name with somebody's utility.
CREATE TABLE #Tool (Tool nvarchar(80) NOT NULL, Signature nvarchar(128) NOT NULL, Pattern nvarchar(128) NOT NULL);

IF @ExcludeKnownTools = 1
INSERT #Tool (Tool, Signature, Pattern) VALUES
 (N'Ola Hallengren maintenance solution', N'CommandLog', N'CommandLog'),
 (N'Ola Hallengren maintenance solution', N'CommandLog', N'CommandExecute'),
 (N'Ola Hallengren maintenance solution', N'CommandLog', N'DatabaseBackup'),
 (N'Ola Hallengren maintenance solution', N'CommandLog', N'DatabaseIntegrityCheck'),
 (N'Ola Hallengren maintenance solution', N'CommandLog', N'IndexOptimize'),
 (N'Ola Hallengren maintenance solution', N'CommandLog', N'Queue'),
 (N'Ola Hallengren maintenance solution', N'CommandLog', N'QueueDatabase'),
 (N'First Responder Kit (Brent Ozar)',    N'sp_Blitz',   N'sp\_Blitz%'),
 (N'First Responder Kit (Brent Ozar)',    N'sp_Blitz',   N'sp\_AllNightLog%'),
 (N'First Responder Kit (Brent Ozar)',    N'sp_Blitz',   N'sp\_DatabaseRestore'),
 (N'First Responder Kit (Brent Ozar)',    N'sp_Blitz',   N'sp\_foreachdb'),
 (N'First Responder Kit (Brent Ozar)',    N'sp_Blitz',   N'sp\_ineachdb'),
 (N'First Responder Kit (Brent Ozar)',    N'sp_Blitz',   N'Blitz%'),
 (N'First Responder Kit (Brent Ozar)',    N'sp_Blitz',   N'SqlServerVersions'),
 (N'sp_WhoIsActive (Adam Machanic)',      N'sp_WhoIsActive', N'sp\_WhoIsActive'),
 (N'Entity Framework migrations',         N'__EFMigrationsHistory', N'\_\_EFMigrationsHistory'),
 (N'Entity Framework migrations',         N'__MigrationHistory',    N'\_\_MigrationHistory'),
 (N'SSDT refactor log',                   N'__RefactorLog',         N'\_\_RefactorLog'),
 (N'SSMS database diagrams',              N'sysdiagrams',           N'sysdiagrams'),
 (N'SSMS database diagrams',              N'dtproperties',          N'dtproperties'),
 (N'DbUp / RoundhousE migrations',        N'SchemaVersions',        N'SchemaVersions'),
 (N'DbUp / RoundhousE migrations',        N'ScriptsRun',            N'ScriptsRun%'),
 (N'DbUp / RoundhousE migrations',        N'RoundhousE',            N'RoundhousE%'),
 (N'FluentMigrator',                      N'VersionInfo',           N'VersionInfo'),
 (N'Quartz.NET scheduler',                N'QRTZ_LOCKS',            N'QRTZ\_%'),
 (N'ASP.NET session state',               N'ASPStateTempSessions',  N'ASPStateTemp%'),
 (N'Change data capture',                 N'systranschemas',        N'systranschemas'),
 (N'Replication',                         N'MSreplication_objects', N'MSreplication\_%'),
 (N'Replication',                         N'MSreplication_objects', N'MSpeer\_%'),
 (N'Change tracking',                     N'MSchange_tracking_history', N'MSchange\_tracking\_%');

BEGIN TRY
    -- by schema
    INSERT #Excluded (object_id, SchemaName, ObjectName, Reason)
    SELECT o.object_id, s.name, o.name, N'in an excluded schema (' + s.name + N')'
    FROM sys.objects o
    JOIN sys.schemas s ON s.schema_id = o.schema_id
    WHERE o.is_ms_shipped = 0
      AND EXISTS (SELECT 1 FROM STRING_SPLIT(@ExcludeSchemas, ',') x
                  WHERE LTRIM(RTRIM(x.value)) <> N'' AND s.name = LTRIM(RTRIM(x.value)));

    -- by pattern, matched against schema.object so 'dba.%' works as naturally as '%\_CT'
    INSERT #Excluded (object_id, SchemaName, ObjectName, Reason)
    SELECT o.object_id, s.name, o.name, N'matched the excluded pattern ' + x.p
    FROM sys.objects o
    JOIN sys.schemas s ON s.schema_id = o.schema_id
    CROSS APPLY (SELECT p = LTRIM(RTRIM(value)) FROM STRING_SPLIT(@ExcludePatterns, ',')) x
    WHERE o.is_ms_shipped = 0
      AND x.p <> N''
      AND (s.name + N'.' + o.name LIKE x.p ESCAPE N'\' OR o.name LIKE x.p ESCAPE N'\')
      AND NOT EXISTS (SELECT 1 FROM #Excluded e WHERE e.object_id = o.object_id);

    -- by recognising the tool, but only where its signature object is actually present
    INSERT #Excluded (object_id, SchemaName, ObjectName, Reason)
    SELECT DISTINCT o.object_id, s.name, o.name, N'belongs to ' + t.Tool
    FROM sys.objects o
    JOIN sys.schemas s ON s.schema_id = o.schema_id
    JOIN #Tool t ON o.name LIKE t.Pattern ESCAPE N'\'
    WHERE o.is_ms_shipped = 0
      AND EXISTS (SELECT 1 FROM sys.objects sig WHERE sig.name = t.Signature)
      AND NOT EXISTS (SELECT 1 FROM #Excluded e WHERE e.object_id = o.object_id);

    -- and this review's own furniture. Reporting on the table that records what you decided about
    -- the report is the kind of thing that makes a tool look like it is not paying attention.
    --
    -- It has to LOOK like an acknowledgement table, not merely be the one @AcknowledgementTable
    -- points at. Without the column test, a typo in that setting - naming a real application
    -- table by mistake - silently took that table out of the review, and a table nobody is
    -- reviewing is worse than a table reported on twice.
    INSERT #Excluded (object_id, SchemaName, ObjectName, Reason)
    SELECT o.object_id, s.name, o.name, N'is this review''s own acknowledgement table'
    FROM sys.objects o
    JOIN sys.schemas s ON s.schema_id = o.schema_id
    WHERE o.object_id = OBJECT_ID(@AcknowledgementTable, N'U')
      AND EXISTS (SELECT 1 FROM sys.columns c WHERE c.object_id = o.object_id AND c.name = N'ObjectPattern')
      AND EXISTS (SELECT 1 FROM sys.columns c WHERE c.object_id = o.object_id AND c.name = N'ParkedUntil')
      AND NOT EXISTS (SELECT 1 FROM #Excluded e WHERE e.object_id = o.object_id);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(exclusions)', N'The exclusion list could not be built, so NOTHING was excluded and the ' +
            N'report below covers every object in the database: ' + ERROR_MESSAGE());
END CATCH

-- said out loud, per reason, so the reader can see what was left out and disagree with it
INSERT #NotChecked (CheckCode, Reason)
SELECT '(excluded)', CAST(COUNT(*) AS nvarchar(10)) + N' object(s) ' + e.Reason +
       N'. Examples: ' + LEFT(STRING_AGG(CAST(e.SchemaName + N'.' + e.ObjectName AS nvarchar(max)), N', '), 200)
FROM #Excluded e
GROUP BY e.Reason;

-- ---------------------------------------------------------------------------------------------
-- Findings somebody has already read and decided about.
--
-- This is the one place the script reads a table that is not a system view, and it is read-only
-- like everything else here. Every way it can go wrong - no setting, no table, no permission,
-- wrong columns - ends with an empty #Ack and a line in the not-checked grid. Failing OPEN is
-- deliberate: the bad outcome of a missing acknowledgement list is a report that repeats itself,
-- and the bad outcome of the opposite is a report that silently omits findings. Only one of those
-- is dangerous.
-- ---------------------------------------------------------------------------------------------
CREATE TABLE #Ack (
    CheckCode     varchar(12)   NOT NULL,
    ObjectPattern nvarchar(520) NOT NULL,
    ParkedUntil   date          NULL,
    Reason        nvarchar(400) NOT NULL
);

DECLARE @AsAt date = ISNULL(@AsAtDate, CAST(SYSUTCDATETIME() AS date));
DECLARE @AckState nvarchar(400) = N'No acknowledgement table is configured, so every finding is reported.';
DECLARE @AckLoaded int = 0, @AckLive int = 0, @AckExpired int = 0;

IF LTRIM(RTRIM(ISNULL(@AcknowledgementTable, N''))) <> N''
BEGIN
    BEGIN TRY
        DECLARE @AckObj int = OBJECT_ID(@AcknowledgementTable, N'U');
        IF @AckObj IS NULL
            SET @AckState = N'No acknowledgement table at ' + @AcknowledgementTable +
                            N', so every finding is reported. Client\Install-ReviewAcknowledgements.sql creates one.';
        ELSE
        BEGIN
            -- The name is rebuilt from the catalog rather than pasted in from the setting, so
            -- whatever @AcknowledgementTable contains, what runs is an object that exists.
            DECLARE @AckSql nvarchar(max) =
                N'SELECT CheckCode, ObjectPattern, ParkedUntil, Reason FROM ' +
                QUOTENAME(OBJECT_SCHEMA_NAME(@AckObj)) + N'.' + QUOTENAME(OBJECT_NAME(@AckObj));
            INSERT #Ack (CheckCode, ObjectPattern, ParkedUntil, Reason)
            EXEC sys.sp_executesql @AckSql;

            SELECT @AckLoaded = COUNT(*),
                   @AckLive   = SUM(CASE WHEN ParkedUntil IS NULL OR ParkedUntil >= @AsAt THEN 1 ELSE 0 END),
                   @AckExpired= SUM(CASE WHEN ParkedUntil IS NOT NULL AND ParkedUntil < @AsAt THEN 1 ELSE 0 END)
            FROM #Ack;

            SET @AckState = CAST(@AckLive AS nvarchar(10)) + N' acknowledgement(s) in force as at ' +
                            CONVERT(nvarchar(10), @AsAt, 23) +
                            CASE WHEN @AckExpired > 0
                                 THEN N', and ' + CAST(@AckExpired AS nvarchar(10)) +
                                      N' that have expired and are being reported again'
                                 ELSE N'' END + N'.';

            -- An acknowledgement naming a check code that does not exist is a typo that would
            -- otherwise sit there for a year doing nothing at all. Say so.
            IF EXISTS (SELECT 1 FROM #Ack a WHERE NOT EXISTS (SELECT 1 FROM #Check c WHERE c.CheckCode = a.CheckCode))
                INSERT #NotChecked (CheckCode, Reason)
                SELECT '(acknowledged)', N'The acknowledgement list names check code(s) this review does not have: ' +
                       STRING_AGG(CAST(a.CheckCode AS nvarchar(max)), N', ') +
                       N'. Those rows match nothing and park nothing. Check them for typos.'
                FROM (SELECT DISTINCT a.CheckCode FROM #Ack a
                      WHERE NOT EXISTS (SELECT 1 FROM #Check c WHERE c.CheckCode = a.CheckCode)) a;
        END
    END TRY
    BEGIN CATCH
        DELETE #Ack;
        SET @AckState = N'The acknowledgement table could not be read, so EVERY finding is reported ' +
                        N'below, including any that were parked: ' + ERROR_MESSAGE();
    END CATCH
END

INSERT #NotChecked (CheckCode, Reason) VALUES ('(acknowledged)', @AckState);

BEGIN TRY
    INSERT #Obj (object_id, SchemaName, TableName, FullName, [Rows], ReservedPages,
                 create_date, modify_date, IsHistoryTable, HasTemporal)
    SELECT t.object_id, s.name, t.name,
           QUOTENAME(s.name) + N'.' + QUOTENAME(t.name),
           ISNULL(p.[Rows], 0), ISNULL(p.ReservedPages, 0),
           t.create_date, t.modify_date,
           CASE WHEN t.temporal_type = 1 THEN 1 ELSE 0 END,
           CASE WHEN t.temporal_type = 2 THEN 1 ELSE 0 END
    FROM sys.tables t
    JOIN sys.schemas s ON s.schema_id = t.schema_id
    OUTER APPLY (
        SELECT [Rows]        = SUM(CASE WHEN ps.index_id IN (0, 1) THEN ps.row_count ELSE 0 END),
               ReservedPages = SUM(ps.reserved_page_count)
        FROM sys.dm_db_partition_stats ps
        WHERE ps.object_id = t.object_id
    ) p
    WHERE t.is_ms_shipped = 0
      AND t.type = 'U'
      AND NOT EXISTS (SELECT 1 FROM #Excluded e WHERE e.object_id = t.object_id);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(tables)', N'The table list could not be read, so almost nothing below ran: ' + ERROR_MESSAGE());
END CATCH

BEGIN TRY
    INSERT #Col (object_id, column_id, ColumnName, TypeName, max_length, [precision], scale,
                 is_nullable, collation_name, is_identity, is_computed, is_user_type,
                 is_rowguidcol, DefaultDefinition)
    SELECT c.object_id, c.column_id, c.name, ty.name, c.max_length, c.precision, c.scale,
           c.is_nullable, c.collation_name, c.is_identity, c.is_computed, ty.is_user_defined,
           c.is_rowguidcol, dc.definition
    FROM sys.columns c
    JOIN sys.types ty ON ty.user_type_id = c.user_type_id
    LEFT JOIN sys.default_constraints dc ON dc.object_id = c.default_object_id
    WHERE EXISTS (SELECT 1 FROM #Obj o WHERE o.object_id = c.object_id);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('(columns)', N'Columns could not be read: ' + ERROR_MESSAGE());
END CATCH

BEGIN TRY
    INSERT #Idx (object_id, index_id, IndexName, type_desc, is_unique, is_primary_key,
                 is_disabled, fill_factor, has_filter, filter_definition, KeyColumns,
                 IncludedColumns, KeyColumnIds, IncludeColumnIds, IncludeCount, IncludeBytes, KeyBytes)
    SELECT i.object_id, i.index_id, i.name, i.type_desc, i.is_unique, i.is_primary_key,
           i.is_disabled, i.fill_factor, i.has_filter, i.filter_definition,
           k.KeyColumns, inc.IncludedColumns, k.KeyColumnIds, inc.IncludeColumnIds,
           ISNULL(inc.IncludeCount, 0), ISNULL(inc.IncludeBytes, 0), k.KeyBytes
    FROM sys.indexes i
    -- keys and includes are aggregated separately: SQL Server will not accept two ordered
    -- aggregates with different ORDER BY clauses in one scope, and the key order matters here
    -- because KeyColumnIds is prefix-matched against foreign key columns in STR-010
    OUTER APPLY (
        SELECT KeyColumns = STRING_AGG(c.ColumnName + CASE WHEN ic.is_descending_key = 1 THEN N' DESC' ELSE N'' END, N', ')
                            WITHIN GROUP (ORDER BY ic.key_ordinal),
               KeyColumnIds = STRING_AGG(CAST(ic.column_id AS varchar(10)) + ',', '')
                              WITHIN GROUP (ORDER BY ic.key_ordinal),
               KeyBytes = SUM(c.max_length)
        FROM sys.index_columns ic
        JOIN #Col c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
        WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id
          AND ic.is_included_column = 0
    ) k
    OUTER APPLY (
        -- both aggregates are ordered by column id, not by position in the index: an INCLUDE list
        -- has no meaningful order, and ordering both the same way is what lets two indexes with
        -- the same includes written in a different order compare equal in IDX-001
        SELECT IncludedColumns  = STRING_AGG(c.ColumnName, N', ') WITHIN GROUP (ORDER BY ic.column_id),
               IncludeColumnIds = STRING_AGG(CAST(ic.column_id AS varchar(10)) + ',', '')
                                  WITHIN GROUP (ORDER BY ic.column_id),
               IncludeCount = COUNT(*),
               IncludeBytes = SUM(c.max_length)
        FROM sys.index_columns ic
        JOIN #Col c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
        WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id
          AND ic.is_included_column = 1
    ) inc
    WHERE EXISTS (SELECT 1 FROM #Obj o WHERE o.object_id = i.object_id)
      AND i.type IN (0, 1, 2);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('(indexes)', N'Indexes could not be read: ' + ERROR_MESSAGE());
END CATCH

-- Wanted by half the checks below, so worked out once here.
CREATE TABLE #TableIdx (
    object_id       int NOT NULL PRIMARY KEY,
    NcCount         int NOT NULL,
    HasClustered    bit NOT NULL,
    ClusterKeyBytes int NULL,
    ClusterUnique   bit NULL
);

INSERT #TableIdx (object_id, NcCount, HasClustered, ClusterKeyBytes, ClusterUnique)
SELECT o.object_id,
       NcCount         = (SELECT COUNT(*) FROM #Idx i WHERE i.object_id = o.object_id AND i.index_id > 1),
       HasClustered    = CASE WHEN EXISTS (SELECT 1 FROM #Idx i WHERE i.object_id = o.object_id AND i.index_id = 1) THEN 1 ELSE 0 END,
       ClusterKeyBytes = (SELECT TOP 1 i.KeyBytes  FROM #Idx i WHERE i.object_id = o.object_id AND i.index_id = 1),
       ClusterUnique   = (SELECT TOP 1 i.is_unique FROM #Idx i WHERE i.object_id = o.object_id AND i.index_id = 1)
FROM #Obj o;

-- ------------------------------------------------------------ index usage ---
-- How long these counters have been accumulating decides how much they are worth. They are reset
-- when the database comes online, and on Azure SQL Database that includes a failover and a change
-- of service tier - neither of which anybody necessarily noticed. An index that looks unused on a
-- database that failed over on Tuesday is not evidence of anything, and every finding below that
-- rests on these counters says so.

DECLARE @CountersSince datetime = NULL;
BEGIN TRY
    SELECT @CountersSince = sqlserver_start_time FROM sys.dm_os_sys_info;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(counters)', N'Could not tell when the index usage counters were last reset, so the ' +
                          N'"never read" findings rest on an unknown period: ' + ERROR_MESSAGE());
END CATCH

DECLARE @CounterDays int = CASE WHEN @CountersSince IS NULL THEN NULL
                                ELSE DATEDIFF(day, @CountersSince, GETUTCDATE()) END;
DECLARE @CounterNote nvarchar(400) =
    CASE WHEN @CountersSince IS NULL
         THEN N'Usage counters have been accumulating for an unknown period.'
         ELSE N'Usage counters have been accumulating for ' + CAST(@CounterDays AS nvarchar(10)) +
              N' day(s), since ' + CONVERT(nvarchar(20), @CountersSince, 120) + N' UTC. They reset ' +
              N'when the database comes online, which on Azure includes a failover or a tier change.'
    END;

CREATE TABLE #IdxUse (
    object_id        int    NOT NULL,
    index_id         int    NOT NULL,
    user_seeks       bigint NOT NULL,
    user_scans       bigint NOT NULL,
    user_lookups     bigint NOT NULL,
    user_updates     bigint NOT NULL,
    last_user_read   datetime NULL,
    last_user_update datetime NULL,
    PRIMARY KEY (object_id, index_id)
);

BEGIN TRY
    INSERT #IdxUse (object_id, index_id, user_seeks, user_scans, user_lookups, user_updates,
                    last_user_read, last_user_update)
    SELECT s.object_id, s.index_id, s.user_seeks, s.user_scans, s.user_lookups, s.user_updates,
           r.LastRead, s.last_user_update
    FROM sys.dm_db_index_usage_stats s
    CROSS APPLY (SELECT LastRead = MAX(d) FROM (VALUES (s.last_user_seek), (s.last_user_scan), (s.last_user_lookup)) v(d)) r
    WHERE s.database_id = DB_ID()
      AND EXISTS (SELECT 1 FROM #Obj o WHERE o.object_id = s.object_id);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(index usage)', N'Index usage could not be read, so nothing below can say whether an index is used: ' + ERROR_MESSAGE());
END CATCH

-- --------------------------------------------------------- index activity ---
-- Page splits live here. leaf_allocation_count counts leaf pages allocated, which is growth plus
-- splits; on a table that is not growing it is splits, and that is what a fill factor is for.

CREATE TABLE #IdxOp (
    object_id                int    NOT NULL,
    index_id                 int    NOT NULL,
    leaf_allocation_count    bigint NOT NULL,
    nonleaf_allocation_count bigint NOT NULL,
    leaf_page_merge_count    bigint NOT NULL,
    range_scan_count         bigint NOT NULL,
    singleton_lookup_count   bigint NOT NULL,
    row_lock_wait_in_ms      bigint NOT NULL,
    PRIMARY KEY (object_id, index_id)
);

BEGIN TRY
    INSERT #IdxOp (object_id, index_id, leaf_allocation_count, nonleaf_allocation_count,
                   leaf_page_merge_count, range_scan_count, singleton_lookup_count, row_lock_wait_in_ms)
    SELECT op.object_id, op.index_id,
           SUM(op.leaf_allocation_count), SUM(op.nonleaf_allocation_count),
           SUM(op.leaf_page_merge_count), SUM(op.range_scan_count),
           SUM(op.singleton_lookup_count), SUM(op.row_lock_wait_in_ms)
    FROM sys.dm_db_index_operational_stats(DB_ID(), NULL, NULL, NULL) op
    WHERE EXISTS (SELECT 1 FROM #Obj o WHERE o.object_id = op.object_id)
    GROUP BY op.object_id, op.index_id;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(index activity)', N'Index operational statistics could not be read, so page splits were not measured: ' + ERROR_MESSAGE());
END CATCH

-- -------------------------------------------------------- physical layout ---
-- The one genuinely expensive call in the script, so it is bounded: biggest indexes first, and
-- never more than @MaxIndexesForPhysical of them. Anything left out is reported as not checked
-- rather than quietly dropped. LIMITED reads only the pages above the leaf. SAMPLED also measures
-- how full the pages actually are, which is what turns "the fill factor is 70" into "and 28% of
-- this index is empty space", at the cost of reading a good deal more.

CREATE TABLE #IdxPhys (
    object_id                      int    NOT NULL,
    index_id                       int    NOT NULL,
    avg_fragmentation_in_percent   float  NULL,
    page_count                     bigint NULL,
    avg_page_space_used_in_percent float  NULL,
    record_count                   bigint NULL,
    forwarded_record_count         bigint NULL,
    PRIMARY KEY (object_id, index_id)
);

CREATE TABLE #PhysQueue (Seq int IDENTITY(1,1) PRIMARY KEY, object_id int NOT NULL, index_id int NOT NULL);

DECLARE @PhysWanted int = 0, @PhysDone int = 0, @PhysFailed int = 0;

BEGIN TRY
    SELECT @PhysWanted = COUNT(*)
    FROM #Idx i JOIN #Obj o ON o.object_id = i.object_id
    WHERE i.is_disabled = 0 AND o.[Rows] >= @MinRows;

    INSERT #PhysQueue (object_id, index_id)
    SELECT TOP (@MaxIndexesForPhysical) i.object_id, i.index_id
    FROM #Idx i JOIN #Obj o ON o.object_id = i.object_id
    WHERE i.is_disabled = 0 AND o.[Rows] >= @MinRows
    ORDER BY o.ReservedPages DESC, i.index_id;

    DECLARE @pSeq int = 1, @pMax int = (SELECT ISNULL(MAX(Seq), 0) FROM #PhysQueue), @pObj int, @pIdx int;
    WHILE @pSeq <= @pMax
    BEGIN
        SELECT @pObj = object_id, @pIdx = index_id FROM #PhysQueue WHERE Seq = @pSeq;
        BEGIN TRY
            INSERT #IdxPhys (object_id, index_id, avg_fragmentation_in_percent, page_count,
                             avg_page_space_used_in_percent, record_count, forwarded_record_count)
            SELECT ps.object_id, ps.index_id,
                   MAX(ps.avg_fragmentation_in_percent), SUM(ps.page_count),
                   AVG(ps.avg_page_space_used_in_percent), SUM(ps.record_count),
                   SUM(ps.forwarded_record_count)
            FROM sys.dm_db_index_physical_stats(DB_ID(), @pObj, @pIdx, NULL, @PhysicalStatsMode) ps
            WHERE ps.alloc_unit_type_desc = N'IN_ROW_DATA'
            GROUP BY ps.object_id, ps.index_id;
            SET @PhysDone += 1;
        END TRY
        BEGIN CATCH
            SET @PhysFailed += 1;
        END CATCH
        SET @pSeq += 1;
    END
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(physical stats)', N'The physical layout of the indexes could not be read: ' + ERROR_MESSAGE());
END CATCH

IF @PhysWanted > @MaxIndexesForPhysical
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(physical stats)', N'Only the ' + CAST(@MaxIndexesForPhysical AS nvarchar(10)) +
            N' largest of ' + CAST(@PhysWanted AS nvarchar(10)) + N' indexes were measured, to keep ' +
            N'the cost of the run down. Raise @MaxIndexesForPhysical to cover the rest.');

IF @PhysFailed > 0
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(physical stats)', CAST(@PhysFailed AS nvarchar(10)) + N' index(es) could not be measured, ' +
            N'usually because they were being rebuilt or were dropped while this ran.');

-- ------------------------------------------------------------ data sample ---
-- OFF BY DEFAULT, and the only part of this script that reads application data.
--
-- Metadata can say a column is declared nvarchar(4000). Only the data can say it has never held
-- more than eleven characters, and that difference is what turns a vague suggestion into something
-- worth acting on. It needs SELECT, which Docs\Health-Check-Permissions.md deliberately does not
-- ask for, so it is opt-in and grid 1 states in as many words that application data was read.
--
-- Each table is scanned ONCE: the columns are unpivoted with CROSS APPLY (VALUES ...) so that one
-- pass measures all of them. Nothing is sampled with TABLESAMPLE, because "never longer than 11"
-- is a claim about every row, and a sample cannot support it.

CREATE TABLE #Sample (
    object_id int    NOT NULL,
    column_id int    NOT NULL,
    [Rows]    bigint NOT NULL,
    NonNull   bigint NOT NULL,
    MaxLen    int    NULL,
    NonAscii  int    NULL,
    PRIMARY KEY (object_id, column_id)
);

DECLARE @SampledTables int = 0, @SampleFailed int = 0, @SampleSkipped int = 0;

IF @SampleData = 1
BEGIN
    CREATE TABLE #SampleQueue (Seq int IDENTITY(1,1) PRIMARY KEY, object_id int NOT NULL, FullName nvarchar(520) NOT NULL);

    INSERT #SampleQueue (object_id, FullName)
    SELECT o.object_id, o.FullName
    FROM #Obj o
    WHERE o.[Rows] >= @MinRows AND o.[Rows] <= @MaxRowsToSample AND o.IsHistoryTable = 0;

    SELECT @SampleSkipped = COUNT(*) FROM #Obj o WHERE o.[Rows] > @MaxRowsToSample;

    DECLARE @sq int = 1, @sqMax int = (SELECT ISNULL(MAX(Seq), 0) FROM #SampleQueue);
    DECLARE @sObj int, @sName nvarchar(520), @sList nvarchar(max), @sSql nvarchar(max);

    WHILE @sq <= @sqMax
    BEGIN
        SELECT @sObj = object_id, @sName = FullName FROM #SampleQueue WHERE Seq = @sq;

        SELECT @sList = STRING_AGG(CAST(
                   N'(' + CAST(c.column_id AS nvarchar(10)) +
                   N', DATALENGTH(t.' + QUOTENAME(c.ColumnName) + N')' +
                   -- The binary collation is not optional. A LIKE range follows the COLLATION'S
                   -- SORT ORDER, not code points, so under an ordinary collation like
                   -- Latin1_General_CI_AS the range [ -~] does not mean "printable ASCII" at all:
                   -- an underscore sorts outside it, and every value containing one is reported as
                   -- non-ASCII. Tested on this fixture, where the check silently found nothing
                   -- until the collation was forced to binary.
                   N', ' + CASE WHEN c.TypeName IN (N'nvarchar', N'nchar')
                                THEN N'CASE WHEN t.' + QUOTENAME(c.ColumnName) +
                                     N' COLLATE Latin1_General_BIN2 LIKE N''%[^ -~]%'' THEN 1 ELSE 0 END'
                                ELSE N'0' END + N')' AS nvarchar(max)), N', ')
        FROM #Col c
        WHERE c.object_id = @sObj
          AND c.is_computed = 0
          AND c.TypeName NOT IN (N'xml', N'geography', N'geometry', N'hierarchyid',
                                 N'sql_variant', N'text', N'ntext', N'image');

        IF @sList IS NOT NULL
        BEGIN
            SET @sSql = N'SELECT @o, v.ColId, COUNT_BIG(*), COUNT(v.Len), MAX(v.Len), MAX(v.NonAscii)' + NCHAR(13) +
                        N'FROM ' + @sName + N' AS t' + NCHAR(13) +
                        N'CROSS APPLY (VALUES ' + @sList + N') AS v(ColId, Len, NonAscii)' + NCHAR(13) +
                        N'GROUP BY v.ColId;';
            BEGIN TRY
                INSERT #Sample (object_id, column_id, [Rows], NonNull, MaxLen, NonAscii)
                EXEC sp_executesql @sSql, N'@o int', @o = @sObj;
                SET @SampledTables += 1;
            END TRY
            BEGIN CATCH
                SET @SampleFailed += 1;
            END CATCH
        END
        SET @sq += 1;
    END

    IF @SampleFailed > 0
        INSERT #NotChecked (CheckCode, Reason)
        VALUES ('(data sample)', CAST(@SampleFailed AS nvarchar(10)) + N' table(s) could not be read. ' +
                N'Almost always a missing SELECT permission: the account running this has the metadata ' +
                N'rights but not the read rights that @SampleData needs.');

    IF @SampleSkipped > 0
        INSERT #NotChecked (CheckCode, Reason)
        VALUES ('(data sample)', CAST(@SampleSkipped AS nvarchar(10)) + N' table(s) hold more than ' +
                FORMAT(@MaxRowsToSample, 'N0') + N' rows and were not scanned. Raise @MaxRowsToSample ' +
                N'to include them, bearing in mind that each one is a full scan.');
END
ELSE
BEGIN
    INSERT #NotChecked (CheckCode, Reason)
    SELECT v.Code, N'Needs @SampleData = 1, which reads application data and is off by default. ' +
           N'Without it there is no way to tell what a column actually holds, only what it was ' +
           N'declared to hold.'
    FROM (VALUES ('TYP-015'), ('TYP-016'), ('TYP-017')) v(Code);
END

-- ================================================ STRUCTURE AND INTEGRITY ===

-- STR-001 / STR-002  Heaps.
-- A heap has no clustered index, so its rows have no order and are addressed by a physical row
-- locator. Every nonclustered index on it stores that locator, and when an update makes a row too
-- big for its page the row is moved and a forwarding pointer left behind, so reading it costs an
-- extra page read for ever, until the table is rebuilt.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'STR-001', o.FullName, o.[Rows],
           N'This table is a heap: it has no clustered index, but it does have ' +
           CAST(ti.NcCount AS nvarchar(10)) + N' nonclustered index(es) built over it.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'. Nonclustered indexes: ' + CAST(ti.NcCount AS nvarchar(10)) + N'.',
           N'Give the table a clustered index. Every nonclustered index here stores an 8-byte ' +
           N'physical row locator instead of a clustering key, and an update that no longer fits ' +
           N'its page leaves a forwarding pointer behind, which costs an extra read on every ' +
           N'later lookup. The usual choice is the primary key, where it is narrow and ascending.'
    FROM #Obj o
    JOIN #TableIdx ti ON ti.object_id = o.object_id
    WHERE ti.HasClustered = 0 AND ti.NcCount > 0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-001', ERROR_MESSAGE());
END CATCH

BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'STR-002', o.FullName, o.[Rows],
           N'This table is a heap with no indexes at all, so every query against it is a full scan.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'. Reserved: ' + FORMAT(o.ReservedPages * 8 / 1024.0, 'N1') + N' MB.',
           N'If it is queried, it wants a clustered index on whatever it is looked up by. If it is ' +
           N'a staging or load table that is only ever written and then truncated, a heap is the ' +
           N'right choice and this can be ignored.'
    FROM #Obj o
    JOIN #TableIdx ti ON ti.object_id = o.object_id
    WHERE ti.HasClustered = 0 AND ti.NcCount = 0
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-002', ERROR_MESSAGE());
END CATCH

-- STR-003  No primary key. Temporal history tables are excluded: they are not meant to have one.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'STR-003', o.FullName, o.[Rows],
           N'The table has no primary key, so nothing in the database guarantees that a row can be ' +
           N'identified uniquely.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'Add a primary key. Without one there is no declared identity for a row, replication ' +
           N'and change tracking cannot be used, and an accidental duplicate has nothing to stop ' +
           N'it. Where a natural key exists and is narrow, prefer it to a new surrogate.'
    FROM #Obj o
    WHERE o.IsHistoryTable = 0
      AND NOT EXISTS (SELECT 1 FROM #Idx i WHERE i.object_id = o.object_id AND i.is_primary_key = 1);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-003', ERROR_MESSAGE());
END CATCH

-- STR-004 / STR-006  Foreign keys the optimiser does not believe.
-- An untrusted foreign key still constrains new rows, but the optimiser stops using it to
-- eliminate joins, so it costs performance and proves nothing about the data already there.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT CASE WHEN fk.is_disabled = 1 THEN 'STR-006' ELSE 'STR-004' END,
           o.FullName + N'.' + QUOTENAME(fk.name), o.[Rows],
           CASE WHEN fk.is_disabled = 1
                THEN N'This foreign key is disabled. Nothing is enforcing it, so rows that break it can be inserted right now.'
                ELSE N'This foreign key is not trusted. It is enforced for new rows, but SQL Server will not rely on it.' END,
           N'References ' + QUOTENAME(rs.name) + N'.' + QUOTENAME(rt.name) +
           N'. Disabled: ' + CASE WHEN fk.is_disabled = 1 THEN N'yes' ELSE N'no' END +
           N'. Not trusted: ' + CASE WHEN fk.is_not_trusted = 1 THEN N'yes' ELSE N'no' END + N'.',
           CASE WHEN fk.is_disabled = 1
                THEN N'Check the data for orphans, then re-enable it WITH CHECK. A disabled foreign key is usually a migration that was never finished.'
                ELSE N'Re-check it WITH CHECK. A constraint normally becomes untrusted after a bulk load, or after being disabled and switched back on without validation. Until it is trusted the optimiser cannot use it to remove a join it does not need, so this costs query performance as well as confidence in the data.' END,
           N'ALTER TABLE ' + o.FullName + N' WITH CHECK CHECK CONSTRAINT ' + QUOTENAME(fk.name) + N';'
    FROM sys.foreign_keys fk
    JOIN #Obj o         ON o.object_id = fk.parent_object_id
    JOIN sys.tables rt  ON rt.object_id = fk.referenced_object_id
    JOIN sys.schemas rs ON rs.schema_id = rt.schema_id
    WHERE fk.is_not_trusted = 1 OR fk.is_disabled = 1;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-004', ERROR_MESSAGE());
END CATCH

-- STR-005 / STR-007  The same, for check constraints.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT CASE WHEN cc.is_disabled = 1 THEN 'STR-007' ELSE 'STR-005' END,
           o.FullName + N'.' + QUOTENAME(cc.name), o.[Rows],
           CASE WHEN cc.is_disabled = 1
                THEN N'This check constraint is disabled, so the rule it describes is not being enforced at all.'
                ELSE N'This check constraint is not trusted, so SQL Server will not use it when working out a query plan.' END,
           N'Definition: ' + LEFT(ISNULL(cc.definition, N''), 400),
           CASE WHEN cc.is_disabled = 1
                THEN N'Find out whether the rule still applies. If it does, validate the existing data and re-enable it WITH CHECK; if it does not, drop it, because a disabled constraint is documentation that lies.'
                ELSE N'Re-check it WITH CHECK. An untrusted check constraint cannot be used to skip partitions or to simplify a predicate, so it is doing none of the work it could.' END,
           N'ALTER TABLE ' + o.FullName + N' WITH CHECK CHECK CONSTRAINT ' + QUOTENAME(cc.name) + N';'
    FROM sys.check_constraints cc
    JOIN #Obj o ON o.object_id = cc.parent_object_id
    WHERE cc.is_not_trusted = 1 OR cc.is_disabled = 1;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-005', ERROR_MESSAGE());
END CATCH

-- STR-008  Disabled triggers.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'STR-008', o.FullName + N'.' + QUOTENAME(tr.name), o.[Rows],
           N'This trigger is disabled, so whatever it was written to do is not happening.',
           N'Created ' + CONVERT(nvarchar(20), tr.create_date, 120) + N', last modified ' + CONVERT(nvarchar(20), tr.modify_date, 120) + N'.',
           N'Either it is still needed, in which case work out what has been missed since it was ' +
           N'switched off, or it is not, in which case drop it. Disabled triggers are usually ' +
           N'switched off for a data load and then forgotten.',
           N'ENABLE TRIGGER ' + QUOTENAME(tr.name) + N' ON ' + o.FullName + N';'
    FROM sys.triggers tr
    JOIN #Obj o ON o.object_id = tr.parent_id
    WHERE tr.is_disabled = 1;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-008', ERROR_MESSAGE());
END CATCH

-- STR-009  Disabled indexes. A disabled nonclustered index is not maintained and cannot be used,
-- but is still described in the metadata. A disabled CLUSTERED index makes the table unreadable.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'STR-009', o.FullName + N'.' + QUOTENAME(i.IndexName), o.[Rows],
           CASE WHEN i.index_id = 1
                THEN N'The CLUSTERED index on this table is disabled, which means the table itself cannot be queried at all.'
                ELSE N'This index is disabled. It is not being maintained and no query can use it, but it is still in the schema.' END,
           N'Type: ' + i.type_desc + N'. Keys: ' + ISNULL(i.KeyColumns, N'(none)') + N'.',
           CASE WHEN i.index_id = 1
                THEN N'Rebuild it now. Until it is rebuilt, every query against this table fails.'
                ELSE N'Rebuild it if it is wanted, drop it if it is not. Disabling is normally done to speed up a bulk load, and the rebuild afterwards is the step that gets missed.' END,
           N'ALTER INDEX ' + QUOTENAME(i.IndexName) + N' ON ' + o.FullName + N' REBUILD;'
    FROM #Idx i
    JOIN #Obj o ON o.object_id = i.object_id
    WHERE i.is_disabled = 1 AND i.IndexName IS NOT NULL;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-009', ERROR_MESSAGE());
END CATCH

-- STR-010  A foreign key with no index on the child side.
-- Deleting or updating a parent row makes SQL Server look for children. With no index whose
-- leading columns are the foreign key columns, that is a scan of the child table every time, and
-- on a big child table it is also where lock escalation and deadlocks start.
BEGIN TRY
    ;WITH fkcols AS (
        SELECT fkc.constraint_object_id, fkc.parent_object_id,
               ColIds   = STRING_AGG(CAST(fkc.parent_column_id AS varchar(10)) + ',', '')
                          WITHIN GROUP (ORDER BY fkc.constraint_column_id),
               ColNames = STRING_AGG(c.ColumnName, N', ') WITHIN GROUP (ORDER BY fkc.constraint_column_id)
        FROM sys.foreign_key_columns fkc
        JOIN #Col c ON c.object_id = fkc.parent_object_id AND c.column_id = fkc.parent_column_id
        GROUP BY fkc.constraint_object_id, fkc.parent_object_id
    )
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'STR-010', o.FullName + N'.' + QUOTENAME(fk.name), o.[Rows],
           N'This foreign key has no index on the child side whose leading columns match it, so ' +
           N'checking for child rows means scanning this table.',
           N'Foreign key columns: ' + f.ColNames + N'. Child table rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'Add a nonclustered index leading on the foreign key columns. Every delete, and every ' +
           N'update of the key, currently scans this table to look for children, and on a table ' +
           N'this size that is also how lock escalation and deadlocks start. An index that already ' +
           N'leads on these columns counts, so look for one that is close before adding another.',
           N'CREATE NONCLUSTERED INDEX ' +
           QUOTENAME(N'IX_' + REPLACE(REPLACE(o.TableName, N' ', N'_'), N'.', N'_') + N'_' +
                     REPLACE(REPLACE(f.ColNames, N', ', N'_'), N' ', N'')) +
           N' ON ' + o.FullName + N' (' + f.ColNames + N');'
    FROM sys.foreign_keys fk
    JOIN fkcols f ON f.constraint_object_id = fk.object_id
    JOIN #Obj o   ON o.object_id = fk.parent_object_id
    WHERE o.[Rows] >= @MinRows
      AND NOT EXISTS (
            SELECT 1 FROM #Idx i
            WHERE i.object_id = fk.parent_object_id
              AND i.is_disabled = 0
              AND i.has_filter = 0
              AND i.KeyColumnIds IS NOT NULL
              AND i.KeyColumnIds LIKE f.ColIds + '%'
          );
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-010', ERROR_MESSAGE());
END CATCH

-- STR-011  An identity column running out of room. This is the one finding in the whole script
-- that becomes an outage on a knowable date: when the last value is reached, every insert fails.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'STR-011', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This identity column has used ' + FORMAT(v.PctUsed, 'N1') + N'% of the range its data type allows.',
           N'Type: ' + c.TypeName + N'. Last value: ' + FORMAT(v.LastValue, 'N0') +
           N'. Highest possible: ' + FORMAT(v.MaxValue, 'N0') + N'.',
           CASE WHEN c.TypeName IN (N'tinyint', N'smallint', N'int')
                THEN N'Plan the change to a wider type before it runs out. When the range is exhausted every insert fails with an arithmetic overflow, and the fix at that point is an emergency. Widening the column means rewriting the table and every foreign key pointing at it, so it wants scheduling rather than discovering.'
                ELSE N'Worth knowing, although at this width the range is not a practical problem.' END
    FROM sys.identity_columns ic
    JOIN #Obj o ON o.object_id = ic.object_id
    JOIN #Col c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
    CROSS APPLY (
        SELECT LastValue = TRY_CONVERT(decimal(38,0), ic.last_value),
               MaxValue  = CASE c.TypeName
                              WHEN N'tinyint'  THEN CAST(255 AS decimal(38,0))
                              WHEN N'smallint' THEN CAST(32767 AS decimal(38,0))
                              WHEN N'int'      THEN CAST(2147483647 AS decimal(38,0))
                              WHEN N'bigint'   THEN CAST(9223372036854775807 AS decimal(38,0))
                              ELSE POWER(CAST(10 AS decimal(38,0)), c.[precision]) - 1
                           END
    ) m
    CROSS APPLY (SELECT LastValue = m.LastValue, MaxValue = m.MaxValue,
                        PctUsed = 100.0 * m.LastValue / NULLIF(m.MaxValue, 0)) v
    WHERE v.LastValue IS NOT NULL
      AND v.LastValue > 0
      AND v.PctUsed >= 70.0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-011', ERROR_MESSAGE());
END CATCH

-- STR-012  The same, for sequences.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'STR-012', QUOTENAME(s.name) + N'.' + QUOTENAME(sq.name), NULL,
           N'This sequence has used ' + FORMAT(v.PctUsed, 'N1') + N'% of its range and is not set to cycle.',
           N'Current value: ' + FORMAT(v.Cur, 'N0') + N'. Maximum: ' + FORMAT(v.Mx, 'N0') + N'.',
           N'Raise the maximum, move to a wider type, or decide that cycling is acceptable. When a ' +
           N'non-cycling sequence reaches its maximum, NEXT VALUE FOR fails and whatever depends on ' +
           N'it stops.'
    FROM sys.sequences sq
    JOIN sys.schemas s ON s.schema_id = sq.schema_id
    CROSS APPLY (SELECT Cur = TRY_CONVERT(decimal(38,0), sq.current_value),
                        Mx  = TRY_CONVERT(decimal(38,0), sq.maximum_value)) a
    CROSS APPLY (SELECT Cur = a.Cur, Mx = a.Mx, PctUsed = 100.0 * a.Cur / NULLIF(a.Mx, 0)) v
    WHERE sq.is_cycling = 0
      AND v.Cur IS NOT NULL AND v.Mx IS NOT NULL AND v.Cur > 0
      AND v.PctUsed >= 70.0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-012', ERROR_MESSAGE());
END CATCH

-- STR-013  A wide clustering key. Every nonclustered index on a table stores the clustering key in
-- place of a row pointer, so a wide one is paid for again in every one of them, in every page.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'STR-013', o.FullName, o.[Rows],
           N'The clustering key is ' + CAST(ti.ClusterKeyBytes AS nvarchar(10)) + N' bytes wide, and it ' +
           N'is copied into each of the ' + CAST(ti.NcCount AS nvarchar(10)) + N' nonclustered indexes on this table.',
           N'Clustered key: ' + ISNULL(ci.KeyColumns, N'(unknown)') + N'. Rows: ' + FORMAT(o.[Rows], 'N0') +
           N'. Roughly ' + FORMAT(CAST(ti.ClusterKeyBytes AS bigint) * o.[Rows] * ti.NcCount / 1048576.0, 'N1') +
           N' MB of nonclustered index space is the key alone.',
           N'A narrow, unique, unchanging, ascending clustering key is the one that costs least. ' +
           N'This is a trade-off rather than a defect: if the wide key is genuinely how the table is ' +
           N'read, it may be the right choice. The figure above is what it costs.'
    FROM #Obj o
    JOIN #TableIdx ti ON ti.object_id = o.object_id
    LEFT JOIN #Idx ci ON ci.object_id = o.object_id AND ci.index_id = 1
    WHERE ti.ClusterKeyBytes > 16
      AND ti.NcCount > 0
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-013', ERROR_MESSAGE());
END CATCH

-- STR-014  A non-unique clustered index. SQL Server has to be able to address a row uniquely, so
-- where the clustering key is not unique it silently adds a 4-byte uniquifier to the duplicates.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'STR-014', o.FullName, o.[Rows],
           N'The clustered index is not declared unique, so SQL Server adds a hidden 4-byte ' +
           N'uniquifier to duplicate key values.',
           N'Clustered key: ' + ISNULL(ci.KeyColumns, N'(unknown)') + N'. Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'If the key is in fact unique, declaring it unique removes the uniquifier and tells the ' +
           N'optimiser something true that it currently has to assume is false. If it is genuinely ' +
           N'not unique, this is simply the cost of the design and no action follows.'
    FROM #Obj o
    JOIN #TableIdx ti ON ti.object_id = o.object_id
    JOIN #Idx ci      ON ci.object_id = o.object_id AND ci.index_id = 1
    WHERE ti.ClusterUnique = 0
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('STR-014', ERROR_MESSAGE());
END CATCH

-- ============================================================= INDEXING =====
-- Three of these rest on the usage counters, and the usage counters rest on how long the database
-- has been up. @CounterNote is attached to every one of them for that reason: "this index has
-- never been read" means nothing at all without "...in the N days since the counters were reset".

-- IDX-001  Duplicate indexes: same key columns in the same order, same INCLUDE list, same filter.
-- Both are maintained on every insert, update and delete. Only one of them can ever be used.
BEGIN TRY
    ;WITH grp AS (
        SELECT i.object_id, i.index_id, i.IndexName, i.KeyColumns, i.IncludedColumns,
               i.KeyColumnIds, i.IncludeColumnIds, i.filter_definition,
               i.is_unique, i.is_primary_key,
               Dupes = COUNT(*) OVER (PARTITION BY i.object_id, i.KeyColumnIds,
                                      ISNULL(i.IncludeColumnIds, ''), ISNULL(i.filter_definition, N'')),
               Rn    = ROW_NUMBER() OVER (PARTITION BY i.object_id, i.KeyColumnIds,
                                          ISNULL(i.IncludeColumnIds, ''), ISNULL(i.filter_definition, N'')
                                          ORDER BY i.is_primary_key DESC, i.is_unique DESC, i.index_id)
        FROM #Idx i
        WHERE i.index_id > 0 AND i.is_disabled = 0 AND i.KeyColumnIds IS NOT NULL
    )
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'IDX-001', o.FullName + N'.' + QUOTENAME(d.IndexName), o.[Rows],
           N'This index is an exact duplicate of ' + QUOTENAME(k.IndexName) + N' on the same table: ' +
           N'the same key columns in the same order, the same INCLUDE list and the same filter.',
           N'Keys: ' + ISNULL(d.KeyColumns, N'(none)') +
           N'. Includes: ' + ISNULL(d.IncludedColumns, N'(none)') +
           N'. Duplicates in this group: ' + CAST(d.Dupes AS nvarchar(10)) + N'.',
           CASE WHEN d.is_primary_key = 1 OR d.is_unique = 1
                THEN N'Both indexes are maintained on every write, and only one of them can ever be chosen. This one is unique or backs a primary key, so check whether a constraint depends on it before dropping anything: the right statement may be ALTER TABLE ... DROP CONSTRAINT rather than DROP INDEX.'
                ELSE N'Both indexes are maintained on every insert, update and delete, and only one of them can ever be chosen by the optimiser. Drop this one and keep ' + QUOTENAME(k.IndexName) + N'. Check first that nothing names it in an index hint.' END,
           CASE WHEN d.is_primary_key = 1 OR d.is_unique = 1 THEN NULL
                ELSE N'DROP INDEX ' + QUOTENAME(d.IndexName) + N' ON ' + o.FullName + N';' END
    FROM grp d
    JOIN grp k ON k.object_id = d.object_id
              AND k.KeyColumnIds = d.KeyColumnIds
              AND ISNULL(k.IncludeColumnIds, '') = ISNULL(d.IncludeColumnIds, '')
              AND ISNULL(k.filter_definition, N'') = ISNULL(d.filter_definition, N'')
              AND k.Rn = 1
    JOIN #Obj o ON o.object_id = d.object_id
    WHERE d.Rn > 1;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-001', ERROR_MESSAGE());
END CATCH

-- IDX-002  One index whose key columns are the leading columns of another. The narrower one is
-- usually redundant, because an index on (A, B) can answer anything an index on (A) can.
-- Only flagged where the narrow one's INCLUDE columns are all present in the wider one too,
-- otherwise it is not redundant at all and saying so would be wrong.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'IDX-002', o.FullName + N'.' + QUOTENAME(a.IndexName), o.[Rows],
           N'The key columns of this index are the leading columns of ' + QUOTENAME(sup.IndexName) +
           N', which can answer anything this one can.',
           N'This index: ' + ISNULL(a.KeyColumns, N'') +
           N'. The wider one: ' + ISNULL(sup.KeyColumns, N'') +
           N'. Reads here since the counters reset: ' + FORMAT(ISNULL(u.user_seeks + u.user_scans + u.user_lookups, 0), 'N0') +
           N'. ' + @CounterNote,
           N'Consider dropping the narrower index and letting the wider one serve both. It is a ' +
           N'judgement rather than a certainty: the narrower index has fewer pages, so it is cheaper ' +
           N'to scan, and if it is doing heavy range scans that may be worth keeping. Check the read ' +
           N'counts above before acting.',
           N'DROP INDEX ' + QUOTENAME(a.IndexName) + N' ON ' + o.FullName + N';'
    FROM #Idx a
    JOIN #Obj o ON o.object_id = a.object_id
    LEFT JOIN #IdxUse u ON u.object_id = a.object_id AND u.index_id = a.index_id
    CROSS APPLY (
        SELECT TOP 1 b.IndexName, b.KeyColumns
        FROM #Idx b
        WHERE b.object_id = a.object_id
          AND b.index_id <> a.index_id
          AND b.is_disabled = 0
          AND b.KeyColumnIds IS NOT NULL
          AND LEN(b.KeyColumnIds) > LEN(a.KeyColumnIds)
          AND b.KeyColumnIds LIKE a.KeyColumnIds + '%'
          AND ISNULL(b.filter_definition, N'') = ISNULL(a.filter_definition, N'')
          AND NOT EXISTS (
                SELECT 1 FROM sys.index_columns aic
                WHERE aic.object_id = a.object_id AND aic.index_id = a.index_id
                  AND aic.is_included_column = 1
                  AND NOT EXISTS (SELECT 1 FROM sys.index_columns bic
                                  WHERE bic.object_id = b.object_id AND bic.index_id = b.index_id
                                    AND bic.column_id = aic.column_id)
              )
        ORDER BY LEN(b.KeyColumnIds), b.index_id
    ) sup
    WHERE a.index_id > 1
      AND a.is_disabled = 0
      AND a.is_unique = 0
      AND a.is_primary_key = 0
      AND a.KeyColumnIds IS NOT NULL
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-002', ERROR_MESSAGE());
END CATCH

-- IDX-003  Written to, never read. The index is being maintained on every write and has returned
-- nothing. Unique indexes and primary keys are left out: they are doing a second job.
--
-- Gated on the age of the counters, and this matters more than it looks. On a database that failed
-- over this morning EVERY index has been written and none read, so without the gate this check
-- reports the whole schema as dead weight. Telling a client to drop an index that only a month-end
-- report uses is the most expensive mistake this script could make, so it would rather say nothing.
IF ISNULL(@CounterDays, -1) < @MinCounterDays
    INSERT #NotChecked (CheckCode, Reason)
    SELECT v.Code, N'The usage counters are only ' +
           ISNULL(CAST(@CounterDays AS nvarchar(30)), N'an unknown number of') + N' day(s) old, which is ' +
           N'under the ' + CAST(@MinCounterDays AS nvarchar(10)) + N' days this check needs to mean ' +
           N'anything. Every index looks unread on a database that has just come online. Lower ' +
           N'@MinCounterDays only if you know the counters cover a full business cycle.'
    FROM (VALUES ('IDX-003'), ('IDX-004')) v(Code);

BEGIN TRY
    IF ISNULL(@CounterDays, -1) >= @MinCounterDays
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'IDX-003', o.FullName + N'.' + QUOTENAME(i.IndexName), o.[Rows],
           N'This index has been maintained ' + FORMAT(u.user_updates, 'N0') +
           N' time(s) and read none at all.',
           N'Seeks, scans and lookups: 0. Writes: ' + FORMAT(u.user_updates, 'N0') +
           N'. Last written: ' + ISNULL(CONVERT(nvarchar(20), u.last_user_update, 120), N'never') +
           N'. ' + @CounterNote,
           N'A nonclustered index that is never read is pure cost: it is maintained on every insert, ' +
           N'update and delete of the table, it takes space, and it slows down the writes. Before ' +
           N'dropping it, make sure the period above covers a full business cycle. An index used ' +
           N'only by a month-end report looks exactly like this on the 3rd of the month.',
           N'DROP INDEX ' + QUOTENAME(i.IndexName) + N' ON ' + o.FullName + N';'
    FROM #Idx i
    JOIN #Obj o    ON o.object_id = i.object_id
    JOIN #IdxUse u ON u.object_id = i.object_id AND u.index_id = i.index_id
    WHERE i.index_id > 1
      AND i.is_disabled = 0
      AND i.is_unique = 0
      AND i.is_primary_key = 0
      AND u.user_seeks + u.user_scans + u.user_lookups = 0
      AND u.user_updates > 0
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-003', ERROR_MESSAGE());
END CATCH

-- IDX-004  Read occasionally, maintained constantly. Not unused, just not worth what it costs.
-- Gated on the age of the counters for the same reason as IDX-003.
BEGIN TRY
    IF ISNULL(@CounterDays, -1) >= @MinCounterDays
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'IDX-004', o.FullName + N'.' + QUOTENAME(i.IndexName), o.[Rows],
           N'This index is written to roughly ' +
           FORMAT(u.user_updates / NULLIF(u.user_seeks + u.user_scans + u.user_lookups, 0), 'N0') +
           N' times for every one time it is read.',
           N'Reads: ' + FORMAT(u.user_seeks + u.user_scans + u.user_lookups, 'N0') +
           N'. Writes: ' + FORMAT(u.user_updates, 'N0') + N'. ' + @CounterNote,
           N'Worth asking whether the queries it serves justify the write cost, or whether they ' +
           N'would be fast enough on an index that already exists. This is a trade-off to weigh, ' +
           N'not a defect: a ratio like this is perfectly reasonable if the read it serves is the ' +
           N'one that matters.'
    FROM #Idx i
    JOIN #Obj o    ON o.object_id = i.object_id
    JOIN #IdxUse u ON u.object_id = i.object_id AND u.index_id = i.index_id
    WHERE i.index_id > 1
      AND i.is_disabled = 0
      AND i.is_unique = 0
      AND i.is_primary_key = 0
      AND u.user_seeks + u.user_scans + u.user_lookups > 0
      AND u.user_updates > 1000
      AND u.user_updates > 100 * (u.user_seeks + u.user_scans + u.user_lookups)
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-004', ERROR_MESSAGE());
END CATCH

-- IDX-005  What SQL Server wishes it had. These are SUGGESTIONS and nothing more: the engine
-- records what would have helped one query, with no idea what indexes already exist, no sense of
-- write cost, and no attempt to combine them. Acting on them unread is how a table ends up with
-- nineteen indexes. Reported Info, Confidence Low, deliberately.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT TOP (15) 'IDX-005', o.FullName, o.[Rows],
           N'SQL Server recorded that an index on ' +
           ISNULL(d.equality_columns, N'') +
           ISNULL(CASE WHEN d.equality_columns IS NOT NULL AND d.inequality_columns IS NOT NULL THEN N', ' ELSE N'' END, N'') +
           ISNULL(d.inequality_columns, N'') +
           N' would have helped queries it ran.',
           N'Estimated improvement: ' + FORMAT(gs.avg_user_impact, 'N0') + N'% on ' +
           FORMAT(gs.user_seeks + gs.user_scans, 'N0') + N' query execution(s). Average cost of ' +
           N'those queries: ' + FORMAT(gs.avg_total_user_cost, 'N2') +
           N'. Existing indexes on this table: ' + CAST(ti.NcCount AS nvarchar(10)) + N'.',
           N'Treat this as a question, not an answer. SQL Server suggests one index per query shape, ' +
           N'knows nothing about the indexes already on the table, and never counts the cost of ' +
           N'maintaining what it asks for. Look at whether an existing index could be widened by a ' +
           N'column instead, and at whether the query itself is the problem. The statement below is ' +
           N'what the engine asked for, not what should necessarily be created.',
           N'CREATE NONCLUSTERED INDEX [IX_' + REPLACE(REPLACE(REPLACE(o.TableName, N' ', N'_'), N'[', N''), N']', N'') +
           N'_suggested] ON ' + o.FullName + N' (' +
           ISNULL(d.equality_columns, N'') +
           ISNULL(CASE WHEN d.equality_columns IS NOT NULL AND d.inequality_columns IS NOT NULL THEN N', ' ELSE N'' END, N'') +
           ISNULL(d.inequality_columns, N'') + N')' +
           ISNULL(N' INCLUDE (' + d.included_columns + N')', N'') + N';'
    FROM sys.dm_db_missing_index_group_stats gs
    JOIN sys.dm_db_missing_index_groups g  ON g.index_group_handle = gs.group_handle
    JOIN sys.dm_db_missing_index_details d ON d.index_handle = g.index_handle
    JOIN #Obj o      ON o.object_id = d.object_id
    JOIN #TableIdx ti ON ti.object_id = d.object_id
    WHERE d.database_id = DB_ID()
    ORDER BY gs.avg_total_user_cost * gs.avg_user_impact * (gs.user_seeks + gs.user_scans) DESC;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-005', ERROR_MESSAGE());
END CATCH

-- IDX-006  A lot of indexes on one table. Every one of them is maintained on every write.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'IDX-006', o.FullName, o.[Rows],
           N'This table carries ' + CAST(ti.NcCount AS nvarchar(10)) + N' nonclustered indexes.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'. Writes across all its indexes since the counters ' +
           N'reset: ' + FORMAT(ISNULL(w.Writes, 0), 'N0') + N'. ' + @CounterNote,
           N'Every one of them is updated on every insert and delete, and on any update that touches ' +
           N'their columns. Read the duplicate and redundant index findings for this table first, ' +
           N'then the never-read ones: between them they usually account for most of the count.'
    FROM #Obj o
    JOIN #TableIdx ti ON ti.object_id = o.object_id
    OUTER APPLY (SELECT Writes = SUM(u.user_updates) FROM #IdxUse u WHERE u.object_id = o.object_id) w
    WHERE ti.NcCount >= 8
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-006', ERROR_MESSAGE());
END CATCH

-- IDX-007  An INCLUDE list wide enough that the index is most of a copy of the table.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'IDX-007', o.FullName + N'.' + QUOTENAME(i.IndexName), o.[Rows],
           N'This index includes ' + CAST(i.IncludeCount AS nvarchar(10)) + N' columns beyond its key, ' +
           N'adding roughly ' + CAST(i.IncludeBytes AS nvarchar(10)) + N' bytes to every row of it.',
           N'Keys: ' + ISNULL(i.KeyColumns, N'') + N'. Includes: ' + ISNULL(i.IncludedColumns, N'') + N'.',
           N'A wide INCLUDE list makes the index a second copy of much of the table, which costs ' +
           N'space and makes every write more expensive. It is sometimes exactly right, when one ' +
           N'important query needs covering. It is more often a missing-index suggestion that was ' +
           N'created without being read.'
    FROM #Idx i
    JOIN #Obj o ON o.object_id = i.object_id
    WHERE i.index_id > 1
      AND i.is_disabled = 0
      AND (i.IncludeCount >= 8 OR i.IncludeBytes >= 1000)
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-007', ERROR_MESSAGE());
END CATCH

-- IDX-008  Database Engine Tuning Advisor output, left in place. The underscore is a wildcard in
-- LIKE, hence the ESCAPE: without it this matches far more than it should.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'IDX-008', o.FullName + N'.' + QUOTENAME(i.IndexName), o.[Rows],
           N'This index was created by the Database Engine Tuning Advisor and never renamed, so it ' +
           N'is almost certainly a trial that was never cleaned up.',
           N'Keys: ' + ISNULL(i.KeyColumns, N'') + N'. Includes: ' + ISNULL(i.IncludedColumns, N'(none)') +
           N'. Reads since the counters reset: ' + FORMAT(ISNULL(u.user_seeks + u.user_scans + u.user_lookups, 0), 'N0') + N'.',
           N'Tuning Advisor recommendations are generated against a captured workload and applied ' +
           N'wholesale. Decide whether this one earns its place on the evidence of the read counts, ' +
           N'then either drop it or give it a name that says what it is for.',
           N'DROP INDEX ' + QUOTENAME(i.IndexName) + N' ON ' + o.FullName + N';'
    FROM #Idx i
    JOIN #Obj o ON o.object_id = i.object_id
    LEFT JOIN #IdxUse u ON u.object_id = i.object_id AND u.index_id = i.index_id
    WHERE i.index_id > 1
      AND i.IndexName LIKE N'\_dta\_%' ESCAPE N'\';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-008', ERROR_MESSAGE());
END CATCH

-- IDX-009  A fill factor that is giving space away for nothing. Free space left in every page is
-- the right answer for an index that splits; it is wasted storage, wasted memory and extra reads
-- for one that does not.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'IDX-009', o.FullName + N'.' + QUOTENAME(ISNULL(i.IndexName, N'(heap)')), o.[Rows],
           N'The fill factor is ' + CAST(i.fill_factor AS nvarchar(10)) + N', so ' +
           CAST(100 - i.fill_factor AS nvarchar(10)) + N'% of every page is deliberately left empty, ' +
           N'but this index is barely splitting.',
           N'Pages: ' + FORMAT(ISNULL(p.page_count, 0), 'N0') +
           N'. Leaf pages allocated since the counters reset: ' + FORMAT(ISNULL(op.leaf_allocation_count, 0), 'N0') +
           N'. Roughly ' + FORMAT(ISNULL(p.page_count, 0) * 8.0 / 1024.0 * (100 - i.fill_factor) / 100.0, 'N1') +
           N' MB is being held empty' +
           ISNULL(N'. Pages are actually ' + FORMAT(p.avg_page_space_used_in_percent, 'N1') + N'% full', N'') + N'.',
           N'Free space in a page exists to absorb an insert into the middle of the index without ' +
           N'splitting it. Where there are no splits to absorb, it costs storage, buys more pages ' +
           N'into memory for the same rows, and makes every scan read more. Raise the fill factor ' +
           N'towards 100 for an index that is appended to or read-only. Run with ' +
           N'@PhysicalStatsMode = ''SAMPLED'' to measure how full the pages really are.'
    FROM #Idx i
    JOIN #Obj o      ON o.object_id = i.object_id
    LEFT JOIN #IdxPhys p ON p.object_id = i.object_id AND p.index_id = i.index_id
    LEFT JOIN #IdxOp op  ON op.object_id = i.object_id AND op.index_id = i.index_id
    WHERE i.is_disabled = 0
      AND i.fill_factor BETWEEN 1 AND 79
      AND ISNULL(p.page_count, 0) >= 100
      AND ISNULL(op.leaf_allocation_count, 0) < ISNULL(p.page_count, 0) / 10
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-009', ERROR_MESSAGE());
END CATCH

-- IDX-010  The opposite case: an index splitting pages hard with no free space to absorb it.
-- A page split is not free. The page is read, a new one allocated, half the rows moved, both
-- pages written, and every one of those is logged. This is the measurement the GUID findings
-- rest on, so it is reported on its own first.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'IDX-010', o.FullName + N'.' + QUOTENAME(ISNULL(i.IndexName, N'(heap)')), o.[Rows],
           N'This index has allocated ' + FORMAT(op.leaf_allocation_count, 'N0') +
           N' leaf pages against a current size of ' + FORMAT(ISNULL(p.page_count, 0), 'N0') +
           N' pages, at a fill factor of ' +
           CASE WHEN i.fill_factor IN (0, 100) THEN N'100 (no free space at all)'
                ELSE CAST(i.fill_factor AS nvarchar(10)) END + N'.',
           N'Leaf allocations: ' + FORMAT(op.leaf_allocation_count, 'N0') +
           N'. Page merges: ' + FORMAT(op.leaf_page_merge_count, 'N0') +
           N'. Pages now: ' + FORMAT(ISNULL(p.page_count, 0), 'N0') +
           N'. Fragmentation: ' + FORMAT(ISNULL(p.avg_fragmentation_in_percent, 0), 'N1') + N'%. ' + @CounterNote,
           N'Pages are being allocated far faster than the index is growing, which means rows are ' +
           N'arriving in the middle of it and splitting pages that were already full. The lever is ' +
           N'the fill factor: free space in each page absorbs those inserts without a split. Work ' +
           N'out the insert rate between maintenance windows and set the fill factor to leave room ' +
           N'for it. Note that REORGANIZE removes exactly the free space that was preventing the ' +
           N'splits, so on an index like this it makes the problem worse rather than better.'
    FROM #Idx i
    JOIN #Obj o   ON o.object_id = i.object_id
    JOIN #IdxOp op ON op.object_id = i.object_id AND op.index_id = i.index_id
    JOIN #IdxPhys p ON p.object_id = i.object_id AND p.index_id = i.index_id
    WHERE i.is_disabled = 0
      AND p.page_count >= 100
      AND op.leaf_allocation_count >= 100
      -- Both conditions are needed, and the pair is the whole point. Leaf allocations alone just
      -- mean the index grew, and a clean bulk load in key order allocates a page for every page it
      -- ends up with. Fragmentation alone can be the leftovers of a delete. Pages allocated AND
      -- left out of order together mean rows arrived in the middle of a full index and split it.
      AND p.avg_fragmentation_in_percent >= 30
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('IDX-010', ERROR_MESSAGE());
END CATCH

-- ========================================================= KEYS AND GUIDS ===
-- This is a contested area and the findings below are written accordingly: they report what was
-- measured on THIS database - key width, fill factor, actual fragmentation, actual page
-- allocations, and how many indexes inherit the key - and leave the judgement with the reader.
-- "GUID keys are bad" is not a finding. What they cost here is.

-- KEY-001  A random GUID as the clustering key.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'KEY-001', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'The clustering key of this table is a uniqueidentifier with ' +
           CASE WHEN c.DefaultDefinition IS NULL
                THEN N'no default, so the values are generated by the application and arrive in no order'
                ELSE N'a default of ' + c.DefaultDefinition + N', so the values arrive in no order' END +
           N'. Every insert therefore lands in the middle of the index rather than at the end.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') +
           N'. Fill factor: ' + CASE WHEN ci.fill_factor IN (0, 100) THEN N'100, so no free space at all'
                                     ELSE CAST(ci.fill_factor AS nvarchar(10)) END +
           N'. Fragmentation: ' + FORMAT(ISNULL(p.avg_fragmentation_in_percent, 0), 'N1') + N'%' +
           N'. Leaf pages allocated since the counters reset: ' + FORMAT(ISNULL(op.leaf_allocation_count, 0), 'N0') +
           N' against ' + FORMAT(ISNULL(p.page_count, 0), 'N0') + N' pages now' +
           N'. Nonclustered indexes inheriting this 16-byte key: ' + CAST(ti.NcCount AS nvarchar(10)) +
           N', costing roughly ' + FORMAT(16.0 * o.[Rows] * ti.NcCount / 1048576.0, 'N1') +
           N' MB of index space in key alone. ' + @CounterNote,
           N'Three separate things are true here and they are worth keeping apart. ' +
           N'FIRST, THE WIDTH. A uniqueidentifier is 16 bytes against 4 for an int, and the ' +
           N'clustering key is stored in every row of every nonclustered index on the table. That ' +
           N'cost is arithmetic, it is in the evidence above, and it is not controversial. ' +
           N'SECOND, THE SPLITTING. Random values arrive in no order, so an insert lands in the ' +
           N'middle of the index, and if that page is full the page splits: it is read, a new page ' +
           N'is allocated, half the rows are moved, both are written, and all of it is logged. The ' +
           N'allocation and fragmentation figures above say whether that is actually happening here ' +
           N'or whether this is a quiet table somebody has worried about for no reason. ' +
           N'THIRD, WHAT TO DO. The lever is the fill factor, not the data type. Free space in each ' +
           N'page absorbs an insert into the middle without a split, and a fill factor matched to ' +
           N'the insert rate between maintenance windows can run a long time with very few splits. ' +
           N'Two things follow that cut against common advice. REORGANIZE removes exactly the free ' +
           N'space that was preventing the splits, so on an index like this it makes matters worse, ' +
           N'not better. And the usual 5% and 30% fragmentation thresholds are the wrong trigger ' +
           N'here, because an index like this sits at low fragmentation and then goes over a cliff. ' +
           N'If changing the key is an option, note that NEWSEQUENTIALID() removes the splitting ' +
           N'but keeps all 16 bytes of the width, and starts again from a fresh random point after ' +
           N'every restart. An int or bigint identity removes both costs and is a far larger change.'
    FROM #Obj o
    JOIN #Idx ci ON ci.object_id = o.object_id AND ci.index_id = 1
    JOIN sys.index_columns ic ON ic.object_id = o.object_id AND ic.index_id = 1 AND ic.is_included_column = 0
    JOIN #Col c  ON c.object_id = o.object_id AND c.column_id = ic.column_id
    JOIN #TableIdx ti ON ti.object_id = o.object_id
    LEFT JOIN #IdxPhys p ON p.object_id = o.object_id AND p.index_id = 1
    LEFT JOIN #IdxOp op  ON op.object_id = o.object_id AND op.index_id = 1
    WHERE c.TypeName = N'uniqueidentifier'
      AND ISNULL(c.DefaultDefinition, N'') NOT LIKE N'%newsequentialid%'
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('KEY-001', ERROR_MESSAGE());
END CATCH

-- KEY-002  A sequential GUID as the clustering key. Much the better of the two, and still 16 bytes.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'KEY-002', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'The clustering key is a uniqueidentifier defaulting to NEWSEQUENTIALID(), so inserts ' +
           N'mostly land at the end of the index rather than scattered through it.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') +
           N'. Nonclustered indexes inheriting this 16-byte key: ' + CAST(ti.NcCount AS nvarchar(10)) +
           N', costing roughly ' + FORMAT(16.0 * o.[Rows] * ti.NcCount / 1048576.0, 'N1') +
           N' MB in key alone, against ' + FORMAT(4.0 * o.[Rows] * ti.NcCount / 1048576.0, 'N1') +
           N' MB had the key been an int.',
           N'No action is implied. This is the sensible form of a GUID key and the splitting problem ' +
           N'largely goes away. Two things are worth knowing anyway. The width does not go away: ' +
           N'16 bytes is still copied into every nonclustered index. And NEWSEQUENTIALID() starts ' +
           N'from a fresh random point whenever the instance restarts, so the sequence is really a ' +
           N'series of ascending runs, each beginning at a new place in the index.'
    FROM #Obj o
    JOIN #Idx ci ON ci.object_id = o.object_id AND ci.index_id = 1
    JOIN sys.index_columns ic ON ic.object_id = o.object_id AND ic.index_id = 1 AND ic.is_included_column = 0
    JOIN #Col c  ON c.object_id = o.object_id AND c.column_id = ic.column_id
    JOIN #TableIdx ti ON ti.object_id = o.object_id
    WHERE c.TypeName = N'uniqueidentifier'
      AND ISNULL(c.DefaultDefinition, N'') LIKE N'%newsequentialid%'
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('KEY-002', ERROR_MESSAGE());
END CATCH

-- KEY-003  A GUID in the key of a nonclustered index. The same 16 bytes, the same disorder, in
-- an index that also has to carry the clustering key.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'KEY-003', o.FullName + N'.' + QUOTENAME(i.IndexName), o.[Rows],
           N'This nonclustered index is keyed on a uniqueidentifier (' + QUOTENAME(c.ColumnName) + N').',
           N'Index keys: ' + ISNULL(i.KeyColumns, N'') +
           N'. Fill factor: ' + CASE WHEN i.fill_factor IN (0, 100) THEN N'100' ELSE CAST(i.fill_factor AS nvarchar(10)) END +
           N'. Fragmentation: ' + FORMAT(ISNULL(p.avg_fragmentation_in_percent, 0), 'N1') + N'%' +
           N'. 16 bytes per row over ' + FORMAT(o.[Rows], 'N0') + N' rows is roughly ' +
           FORMAT(16.0 * o.[Rows] / 1048576.0, 'N1') + N' MB for this column in this index alone.',
           N'A nonclustered index keyed on a random GUID splits for the same reason a clustered one ' +
           N'does, and carries the clustering key as well, so it is wider still. If the index exists ' +
           N'to look a row up by its GUID then it is doing necessary work and the fill factor is the ' +
           N'lever, as above. If the GUID is a trailing column added to make the key unique, it is ' +
           N'usually unnecessary: an index key does not have to be unique.'
    FROM #Idx i
    JOIN #Obj o ON o.object_id = i.object_id
    JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
    JOIN #Col c ON c.object_id = i.object_id AND c.column_id = ic.column_id
    LEFT JOIN #IdxPhys p ON p.object_id = i.object_id AND p.index_id = i.index_id
    WHERE i.index_id > 1
      AND i.is_disabled = 0
      AND c.TypeName = N'uniqueidentifier'
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('KEY-003', ERROR_MESSAGE());
END CATCH

-- KEY-004  A table carrying several GUID columns. Nothing is wrong with any one of them; the
-- point is the row width that results, which is easy to lose sight of a column at a time.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'KEY-004', o.FullName, o.[Rows],
           N'This table has ' + CAST(g.Guids AS nvarchar(10)) + N' uniqueidentifier columns, which ' +
           N'is ' + CAST(g.Guids * 16 AS nvarchar(10)) + N' bytes of every row before anything else.',
           N'Columns: ' + g.Names + N'. Rows: ' + FORMAT(o.[Rows], 'N0') +
           N'. Roughly ' + FORMAT(g.Guids * 16.0 * o.[Rows] / 1048576.0, 'N1') + N' MB of the table ' +
           N'is these columns, against ' + FORMAT(g.Guids * 4.0 * o.[Rows] / 1048576.0, 'N1') +
           N' MB had they been ints.',
           N'Worth knowing rather than worth fixing. GUIDs are often chosen so that keys can be ' +
           N'generated away from the database, which is a real benefit and has a real price; this ' +
           N'is the price on this table. Where a column is a foreign key to a table that also has a ' +
           N'narrow surrogate key, the narrow one is usually the better thing to store.'
    FROM #Obj o
    CROSS APPLY (
        SELECT Guids = COUNT(*),
               Names = STRING_AGG(c.ColumnName, N', ') WITHIN GROUP (ORDER BY c.column_id)
        FROM #Col c
        WHERE c.object_id = o.object_id AND c.TypeName = N'uniqueidentifier'
    ) g
    WHERE g.Guids >= 3
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('KEY-004', ERROR_MESSAGE());
END CATCH

-- ============================================================ DATA TYPES ====
-- Everything here is read from the declaration, not from the data. Metadata can prove that a type
-- is deprecated or that a collation disagrees with its neighbour; it cannot prove that a
-- varchar(4000) only ever holds eleven characters. That needs @SampleData and SELECT, and the
-- checks that need it say so rather than guessing.

-- TYP-001  text, ntext and image. Deprecated since 2005, and they cannot be used with most string
-- functions, cannot be compared, and force code into READTEXT and WRITETEXT or into workarounds.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation, FixScript)
    SELECT 'TYP-001', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is ' + c.TypeName + N', which Microsoft deprecated in SQL Server 2005 and ' +
           N'has said will be removed.',
           N'Type: ' + c.TypeName + N'. Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'Change it to ' +
           CASE c.TypeName WHEN N'text' THEN N'varchar(max)' WHEN N'ntext' THEN N'nvarchar(max)' ELSE N'varbinary(max)' END +
           N'. Beyond the deprecation, these types cannot be compared, cannot be used with most ' +
           N'string functions, and cannot take part in an ORDER BY or GROUP BY, so code that touches ' +
           N'them is usually working around them. The change is an ALTER COLUMN, but read the code ' +
           N'that uses it first: anything using READTEXT, WRITETEXT or UPDATETEXT will need rewriting.',
           N'ALTER TABLE ' + o.FullName + N' ALTER COLUMN ' + QUOTENAME(c.ColumnName) + N' ' +
           CASE c.TypeName WHEN N'text' THEN N'varchar(max)' WHEN N'ntext' THEN N'nvarchar(max)' ELSE N'varbinary(max)' END +
           CASE WHEN c.is_nullable = 1 THEN N' NULL;' ELSE N' NOT NULL;' END
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.TypeName IN (N'text', N'ntext', N'image');
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-001', ERROR_MESSAGE());
END CATCH

-- TYP-002  Money in a binary floating point type. float and real cannot represent most decimal
-- fractions exactly, so sums drift and two totals of the same rows in a different order disagree.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-002', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'The name of this column suggests it holds money, and it is stored as ' + c.TypeName + N'.',
           N'Type: ' + c.TypeName + N'. Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'Use decimal with an explicit scale, normally decimal(19,4) or decimal(19,2). float and ' +
           N'real are binary floating point and cannot hold most decimal fractions exactly, so ' +
           N'0.1 + 0.2 is not 0.3, sums of the same rows in a different order can disagree, and an ' +
           N'equality test against a literal fails for no visible reason. For money that shows up as ' +
           N'a reconciliation that is out by pennies and nobody can explain. Check the name is not ' +
           N'misleading before acting: a column called Rate holding a physical measurement is fine.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.TypeName IN (N'float', N'real')
      AND (c.ColumnName LIKE N'%amount%' OR c.ColumnName LIKE N'%amt%'   OR c.ColumnName LIKE N'%price%'
        OR c.ColumnName LIKE N'%cost%'   OR c.ColumnName LIKE N'%total%' OR c.ColumnName LIKE N'%fee%'
        OR c.ColumnName LIKE N'%salary%' OR c.ColumnName LIKE N'%balance%' OR c.ColumnName LIKE N'%charge%'
        OR c.ColumnName LIKE N'%payment%' OR c.ColumnName LIKE N'%invoice%' OR c.ColumnName LIKE N'%discount%'
        OR c.ColumnName LIKE N'%tax%'    OR c.ColumnName LIKE N'%vat%'    OR c.ColumnName LIKE N'%revenue%'
        OR c.ColumnName LIKE N'%gross%'  OR c.ColumnName LIKE N'%net%'    OR c.ColumnName LIKE N'%subtotal%');
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-002', ERROR_MESSAGE());
END CATCH

-- TYP-003  money and smallmoney. Contested, so reported as information and weighted low.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-003', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is ' + c.TypeName + N'.',
           N'Type: ' + c.TypeName + N'. Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'No action is implied and plenty of good systems use it. The one thing worth knowing is ' +
           N'that money keeps four decimal places and truncates intermediate results of a division ' +
           N'to that scale, so dividing and then multiplying back does not always return what you ' +
           N'started with. Where money is divided - apportioning, unit costs, percentages - ' +
           N'decimal(19,4) does the same job without that behaviour.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.TypeName IN (N'money', N'smallmoney');
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-003', ERROR_MESSAGE());
END CATCH

-- TYP-004  datetime. Eight bytes for 3.33 millisecond accuracy, where datetime2(3) is seven for
-- exact milliseconds, and datetime2(0) is six if seconds are enough.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-004', o.FullName, o.[Rows],
           N'This table has ' + CAST(d.Cols AS nvarchar(10)) + N' datetime column(s), which take 8 ' +
           N'bytes each and round to the nearest 3.33 milliseconds.',
           N'Columns: ' + d.Names + N'. Rows: ' + FORMAT(o.[Rows], 'N0') +
           N'. Moving them to datetime2(3) would save about ' +
           FORMAT(d.Cols * 1.0 * o.[Rows] / 1048576.0, 'N1') + N' MB and stop the rounding.',
           N'datetime2(3) is a byte smaller and holds milliseconds exactly; datetime2(0) is two ' +
           N'bytes smaller again where seconds are enough. The rounding is the real point rather ' +
           N'than the byte: a datetime cannot store .997, .998 or .999, so a BETWEEN that ends at ' +
           N'23:59:59.999 quietly becomes one that ends at the next midnight. Changing the type is ' +
           N'usually easy; changing code that relies on the old rounding is the work.'
    FROM #Obj o
    CROSS APPLY (
        SELECT Cols = COUNT(*), Names = STRING_AGG(c.ColumnName, N', ') WITHIN GROUP (ORDER BY c.column_id)
        FROM #Col c WHERE c.object_id = o.object_id AND c.TypeName = N'datetime'
    ) d
    WHERE d.Cols > 0 AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-004', ERROR_MESSAGE());
END CATCH

-- TYP-005  (max) columns. They stop the table being indexable on that column, can push data
-- off-row, and are frequently a way of avoiding a decision about how long a thing actually is.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-005', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is ' + c.TypeName + N'(max), so it has no declared maximum length.',
           N'Type: ' + c.TypeName + N'(max). Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'A (max) column cannot be an index key, is stored off-row once the row will not fit, and ' +
           N'tells the optimiser nothing useful about size, so row estimates get worse. Sometimes it ' +
           N'is right: free text, documents, serialised payloads. Often it is a decision nobody made. ' +
           N'Run this script with @SampleData = 1 to find out how long the values actually are.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.TypeName IN (N'varchar', N'nvarchar', N'varbinary')
      AND c.max_length = -1
      AND o.[Rows] >= @MinRows
      -- A column called Notes or Description is exactly what (max) is FOR, and saying so ten times
      -- on a well-built database buries the one finding that matters: a (max) column called
      -- CustomerCode or EmailAddress, where somebody avoided deciding how long it should be.
      AND c.ColumnName NOT LIKE N'%note%'    AND c.ColumnName NOT LIKE N'%desc%'
      AND c.ColumnName NOT LIKE N'%comment%' AND c.ColumnName NOT LIKE N'%text%'
      AND c.ColumnName NOT LIKE N'%body%'    AND c.ColumnName NOT LIKE N'%content%'
      AND c.ColumnName NOT LIKE N'%message%' AND c.ColumnName NOT LIKE N'%summary%'
      AND c.ColumnName NOT LIKE N'%detail%'  AND c.ColumnName NOT LIKE N'%resolution%'
      AND c.ColumnName NOT LIKE N'%scope%'   AND c.ColumnName NOT LIKE N'%json%'
      AND c.ColumnName NOT LIKE N'%xml%'     AND c.ColumnName NOT LIKE N'%html%'
      AND c.ColumnName NOT LIKE N'%payload%' AND c.ColumnName NOT LIKE N'%blob%'
      AND c.ColumnName NOT LIKE N'%document%' AND c.ColumnName NOT LIKE N'%value%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-005', ERROR_MESSAGE());
END CATCH

-- TYP-006  One database-wide note on Unicode, rather than a finding per column, because flagging
-- every nvarchar in a database would be noise and would almost always be wrong.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-006', N'(whole database)', NULL,
           N'The database has ' + CAST(n.Cols AS nvarchar(10)) + N' nvarchar or nchar columns across ' +
           CAST(n.Tabs AS nvarchar(10)) + N' tables, each of which stores two bytes per character.',
           N'Widest declared: ' + CAST(n.MaxChars AS nvarchar(10)) + N' characters. Estimated ' +
           N'declared width of those columns across their rows: ' + FORMAT(n.Bytes / 1048576.0, 'N1') + N' MB.',
           N'This is information, not a recommendation. Unicode is the right default and the cost ' +
           N'of getting it wrong - storing a name that cannot be spelled - is far worse than the ' +
           N'storage. It is worth a look only where a column is known to hold machine-generated ' +
           N'ASCII: a reference, a postcode, a country code, a hash. On Azure, where storage is ' +
           N'billed, halving a few very large columns can be worth the change on its own.'
    FROM (
        SELECT Cols = COUNT(*), Tabs = COUNT(DISTINCT c.object_id),
               MaxChars = MAX(CASE WHEN c.max_length = -1 THEN 0 ELSE c.max_length / 2 END),
               Bytes = SUM(CASE WHEN c.max_length = -1 THEN 0 ELSE CAST(c.max_length AS bigint) END * o.[Rows])
        FROM #Col c JOIN #Obj o ON o.object_id = c.object_id
        WHERE c.TypeName IN (N'nvarchar', N'nchar')
    ) n
    WHERE n.Cols > 0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-006', ERROR_MESSAGE());
END CATCH

-- TYP-007  char and nchar wide enough that they are almost certainly padding variable text.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-007', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is ' + c.TypeName + N'(' + CAST(v.Chars AS nvarchar(10)) + N'), which is ' +
           N'fixed width: every row uses the full ' + CAST(c.max_length AS nvarchar(10)) +
           N' bytes however short the value is, and shorter values are padded with spaces.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'. Full declared width across them: ' +
           FORMAT(CAST(c.max_length AS bigint) * o.[Rows] / 1048576.0, 'N1') + N' MB.',
           N'Fixed width is right for something genuinely fixed - a currency code, an ISO country ' +
           N'code, a check digit - because it avoids the two-byte length overhead of a varchar. At ' +
           N'this width it is usually a name, a description or a reference, where the padding costs ' +
           N'storage and the trailing spaces cause comparison surprises. Change it to varchar or ' +
           N'nvarchar of the same length unless the width is genuinely fixed.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    CROSS APPLY (SELECT Chars = CASE WHEN c.TypeName = N'nchar' THEN c.max_length / 2 ELSE c.max_length END) v
    WHERE c.TypeName IN (N'char', N'nchar')
      AND v.Chars >= 20
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-007', ERROR_MESSAGE());
END CATCH

-- TYP-008  Widths that are the tool's default rather than anyone's decision.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-008', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is ' + c.TypeName + N'(' + CAST(v.Chars AS nvarchar(10)) + N'), which is one ' +
           N'of the widths that designers and scaffolding tools hand out when nobody has said how ' +
           N'long the value should be.',
           N'Type: ' + c.TypeName + N'(' + CAST(v.Chars AS nvarchar(10)) + N'). Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'This is a prompt to check, not a defect: the width may well be right. A declared length ' +
           N'is the only thing recording how long the value is allowed to be, it is what the ' +
           N'optimiser uses to estimate memory for sorts and hashes, and an over-wide one asks for ' +
           N'more memory than the query needs. Run with @SampleData = 1 to see the lengths actually ' +
           N'in use.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    CROSS APPLY (SELECT Chars = CASE WHEN c.TypeName IN (N'nvarchar', N'nchar') THEN c.max_length / 2 ELSE c.max_length END) v
    WHERE ((c.TypeName = N'varchar'  AND c.max_length IN (255, 8000))
        OR (c.TypeName = N'nvarchar' AND c.max_length IN (510, 8000)))
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-008', ERROR_MESSAGE());
END CATCH

-- TYP-009  A one-character string column whose name says it should hold more.
--
-- Worth being precise about why this is only Medium confidence: a column declared varchar with no
-- length AT ALL becomes varchar(1), and that is indistinguishable in the metadata from somebody
-- deliberately declaring varchar(1). The name is the only available evidence, so the check leans
-- on it rather than flagging every single-character column and burying the real ones.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-009', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column holds a single character, and its name suggests it is meant to hold more ' +
           N'than one.',
           N'Type: ' + c.TypeName + N'(1). Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'Check the declaration. Writing varchar with no length at all gives varchar(1), which ' +
           N'looks exactly like this in the catalog, and the result is silent truncation to the ' +
           N'first character on every insert. If the column genuinely holds one character, the name ' +
           N'is misleading and worth changing instead.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE ((c.TypeName IN (N'varchar', N'char')  AND c.max_length = 1)
        OR (c.TypeName IN (N'nvarchar', N'nchar') AND c.max_length = 2))
      AND (c.ColumnName LIKE N'%name%'    OR c.ColumnName LIKE N'%desc%'    OR c.ColumnName LIKE N'%code%'
        OR c.ColumnName LIKE N'%address%' OR c.ColumnName LIKE N'%email%'   OR c.ColumnName LIKE N'%text%'
        OR c.ColumnName LIKE N'%comment%' OR c.ColumnName LIKE N'%note%'    OR c.ColumnName LIKE N'%title%'
        OR c.ColumnName LIKE N'%ref%'     OR c.ColumnName LIKE N'%number%'  OR c.ColumnName LIKE N'%phone%'
        OR c.ColumnName LIKE N'%postcode%' OR c.ColumnName LIKE N'%url%'    OR c.ColumnName LIKE N'%message%');
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-009', ERROR_MESSAGE());
END CATCH

-- TYP-010  Decimal precision beyond anything real.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-010', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is ' + c.TypeName + N'(' + CAST(c.[precision] AS nvarchar(10)) + N',' +
           CAST(c.scale AS nvarchar(10)) + N'), which is ' + CAST(c.[precision] AS nvarchar(10)) +
           N' significant digits.',
           N'Storage: ' + CAST(c.max_length AS nvarchar(10)) + N' bytes per row, against 5 for ' +
           N'decimal(9,x) and 9 for decimal(19,x). Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'Precision above 28 costs 17 bytes a row rather than 9, and a value needing 29 ' +
           N'significant digits is rare outside scientific work. Reducing it is a narrowing change, ' +
           N'so the data has to be checked first, but the saving applies to every row and to every ' +
           N'index the column appears in.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.TypeName IN (N'decimal', N'numeric')
      AND c.[precision] >= 29
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-010', ERROR_MESSAGE());
END CATCH

-- TYP-011  A yes or no value that is not a bit.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-011', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'The name of this column says it holds a yes or no, and it is stored as ' + c.TypeName + N'.',
           N'Type: ' + c.TypeName + N'. Nullable: ' + CASE WHEN c.is_nullable = 1 THEN N'yes' ELSE N'no' END +
           N'. Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'A bit costs one byte for up to eight of them in the same row, and it cannot hold a ' +
           N'third value. A char(1) or an int can, and sooner or later something writes one: a ' +
           N'''Y'', a ''y'', a '' '' and a 2 all end up in the same column and every query then has ' +
           N'to know which of them count as true. Check whether a third state is in fact meaningful ' +
           N'before converting, because sometimes it is, and then the column needs a check ' +
           N'constraint rather than a new type.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.TypeName NOT IN (N'bit')
      AND c.is_computed = 0
      AND (c.ColumnName LIKE N'Is[_]%' OR c.ColumnName LIKE N'Is[A-Z]%'
        OR c.ColumnName LIKE N'Has[_]%' OR c.ColumnName LIKE N'Has[A-Z]%'
        OR c.ColumnName LIKE N'%[_]Flag' OR c.ColumnName LIKE N'%Flag')
      AND o.[Rows] >= @MinRows;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-011', ERROR_MESSAGE());
END CATCH

-- TYP-012  sql_variant: a column that does not say what it holds.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-012', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is sql_variant, so each row carries its own type and the column as a whole ' +
           N'does not declare one.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'sql_variant cannot be used in a computed column, cannot take part in LIKE, behaves ' +
           N'unpredictably in comparisons because the ordering depends on the type family of each ' +
           N'value, and defeats any useful cardinality estimate. Where it is holding settings or ' +
           N'properties of different kinds, the usual answers are one column per type with a check ' +
           N'constraint, or storing the value as a string with a separate column saying what it is.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.TypeName = N'sql_variant';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-012', ERROR_MESSAGE());
END CATCH

-- TYP-013  A column collated differently from its own database. Comparing it with a normal column
-- needs a conversion, and a conversion on the column side of a predicate stops an index seek dead.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-013', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is collated ' + c.collation_name + N', where the database is ' + @DbCollation + N'.',
           N'Column collation: ' + c.collation_name + N'. Database collation: ' + @DbCollation +
           N'. Rows: ' + FORMAT(o.[Rows], 'N0') + N'.',
           N'Joining or comparing this column with one in the database collation raises a collation ' +
           N'conflict, and the usual fix - a COLLATE clause in the predicate - is a function applied ' +
           N'to the column, which makes the predicate unsargable and turns a seek into a scan. If ' +
           N'the different collation is deliberate, for case sensitivity or a language, it is fine ' +
           N'and worth documenting. If it is an accident of a restore or a script run on the wrong ' +
           N'server, it is worth correcting before something joins to it.'
    FROM #Col c
    JOIN #Obj o ON o.object_id = c.object_id
    WHERE c.collation_name IS NOT NULL
      AND @DbCollation IS NOT NULL
      AND c.collation_name <> @DbCollation;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-013', ERROR_MESSAGE());
END CATCH

-- TYP-014  The same column name collated two different ways in two different tables. Columns with
-- the same name are the ones most likely to be joined to each other, so this is where a collation
-- conflict actually bites.
BEGIN TRY
    ;WITH mixed AS (
        SELECT c.ColumnName, Collations = COUNT(DISTINCT c.collation_name)
        FROM #Col c
        WHERE c.collation_name IS NOT NULL
        GROUP BY c.ColumnName
        HAVING COUNT(DISTINCT c.collation_name) > 1
    )
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-014', QUOTENAME(m.ColumnName) + N' (' + CAST(m.Collations AS nvarchar(10)) + N' collations)', NULL,
           N'A column called ' + QUOTENAME(m.ColumnName) + N' exists in more than one table with ' +
           N'different collations. Columns sharing a name are the ones most likely to be joined.',
           N'Where it appears: ' + w.Detail,
           N'Joining these two directly raises "cannot resolve the collation conflict". Adding a ' +
           N'COLLATE clause to make it compile applies a function to the column, which stops the ' +
           N'optimiser seeking on an index over it, so the query compiles and then scans. Settle on ' +
           N'one collation for the pair.'
    FROM mixed m
    CROSS APPLY (
        SELECT Detail = STRING_AGG(CAST(o.FullName + N' (' + c.collation_name + N')' AS nvarchar(max)), N'; ')
                        WITHIN GROUP (ORDER BY o.FullName)
        FROM #Col c JOIN #Obj o ON o.object_id = c.object_id
        WHERE c.ColumnName = m.ColumnName AND c.collation_name IS NOT NULL
    ) w;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-014', ERROR_MESSAGE());
END CATCH

-- --------------------------------------------- what the data actually says ---
-- These three only run with @SampleData = 1. Everything above is a reading of the declaration;
-- these are a reading of the rows, which is the difference between "this might be too wide" and
-- "this has never held more than eleven characters".

-- TYP-015  Declared far wider than anything in it.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-015', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'Declared ' + c.TypeName + N'(' + CAST(v.DeclChars AS nvarchar(10)) + N'), but the longest ' +
           N'value in ' + FORMAT(s.[Rows], 'N0') + N' rows is ' + CAST(v.ActualChars AS nvarchar(10)) +
           N' character(s).',
           N'Declared: ' + CAST(v.DeclChars AS nvarchar(10)) + N' characters. Longest actually stored: ' +
           CAST(v.ActualChars AS nvarchar(10)) + N'. Using ' +
           FORMAT(100.0 * v.ActualChars / NULLIF(v.DeclChars, 0), 'N0') + N'% of the declared width. ' +
           N'Rows read: ' + FORMAT(s.[Rows], 'N0') + N'.',
           N'The declared length is not just documentation. SQL Server estimates the memory a sort ' +
           N'or a hash will need from the declared width, not the actual one, so an over-wide column ' +
           N'asks for a larger memory grant than the query can use, and on a busy server that is ' +
           N'other queries waiting. It also matters for an index key, where the declared width ' +
           N'counts against the key size limit. Narrow it to something that fits the data with room ' +
           N'to spare, having checked that nothing is about to start storing longer values.'
    FROM #Sample s
    JOIN #Col c ON c.object_id = s.object_id AND c.column_id = s.column_id
    JOIN #Obj o ON o.object_id = s.object_id
    CROSS APPLY (SELECT DeclChars   = CASE WHEN c.TypeName IN (N'nvarchar', N'nchar') THEN c.max_length / 2 ELSE c.max_length END,
                        ActualChars = CASE WHEN c.TypeName IN (N'nvarchar', N'nchar') THEN s.MaxLen / 2 ELSE s.MaxLen END) v
    WHERE c.TypeName IN (N'varchar', N'nvarchar', N'char', N'nchar')
      AND c.max_length > 0                     -- not (max)
      AND v.DeclChars >= 20
      AND s.NonNull > 0
      AND v.ActualChars * 4 <= v.DeclChars;    -- using a quarter of it or less
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-015', ERROR_MESSAGE());
END CATCH

-- TYP-016  A column that is NULL in every row. Either nothing has ever written to it, or whatever
-- did has stopped. Both are worth knowing, and neither is visible in the metadata.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-016', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'This column is NULL in all ' + FORMAT(s.[Rows], 'N0') + N' rows of the table.',
           N'Type: ' + c.TypeName + N'. Rows read: ' + FORMAT(s.[Rows], 'N0') + N'. Non-null values: 0.',
           N'Either nothing has ever written to it, or something used to and no longer does. The ' +
           N'first is a column that can be dropped; the second is usually a feature that was ' +
           N'switched off, or an integration that broke quietly, and is worth tracing before the ' +
           N'column is removed. Check any code that reads it first: a column that is always NULL ' +
           N'still changes the result of a join or a COALESCE.'
    FROM #Sample s
    JOIN #Col c ON c.object_id = s.object_id AND c.column_id = s.column_id
    JOIN #Obj o ON o.object_id = s.object_id
    WHERE s.[Rows] > 0
      AND s.NonNull = 0
      AND c.is_nullable = 1;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-016', ERROR_MESSAGE());
END CATCH

-- TYP-017  An nvarchar or nchar column in which every value is plain ASCII, so it is paying two
-- bytes a character for one byte of information.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'TYP-017', o.FullName + N'.' + QUOTENAME(c.ColumnName), o.[Rows],
           N'Every value in this Unicode column is plain ASCII, so it is storing two bytes per ' +
           N'character where one would do.',
           N'Type: ' + c.TypeName + N'. Rows read: ' + FORMAT(s.[Rows], 'N0') +
           N'. Non-null values: ' + FORMAT(s.NonNull, 'N0') + N'. Rows containing a non-ASCII ' +
           N'character: none. Roughly ' + FORMAT(s.MaxLen / 2.0 * s.[Rows] / 1048576.0, 'N1') +
           N' MB could be saved at the longest observed length.',
           N'Worth a decision rather than an automatic change. If the column holds something ' +
           N'machine-generated - a reference, a code, a hash, a postcode - varchar halves it, and ' +
           N'on Azure storage is billed. If it holds anything a person typed, leave it alone: the ' +
           N'first customer whose name does not fit is a far worse problem than the storage, and ' +
           N'"we have never seen one yet" is not evidence that there will not be one.'
    FROM #Sample s
    JOIN #Col c ON c.object_id = s.object_id AND c.column_id = s.column_id
    JOIN #Obj o ON o.object_id = s.object_id
    WHERE c.TypeName IN (N'nvarchar', N'nchar')
      AND c.max_length > 0
      AND s.NonNull > 0
      AND ISNULL(s.NonAscii, 0) = 0
      AND s.MaxLen >= 8
      -- Anything a person typed stays Unicode, and the check does not even raise the question.
      -- "We have not seen a non-ASCII name yet" is not evidence that there will not be one, and
      -- the cost of being wrong about a customer's name is far higher than the storage saved.
      AND c.ColumnName NOT LIKE N'%name%'    AND c.ColumnName NOT LIKE N'%desc%'
      AND c.ColumnName NOT LIKE N'%address%' AND c.ColumnName NOT LIKE N'%comment%'
      AND c.ColumnName NOT LIKE N'%note%'    AND c.ColumnName NOT LIKE N'%title%'
      AND c.ColumnName NOT LIKE N'%text%'    AND c.ColumnName NOT LIKE N'%message%'
      AND c.ColumnName NOT LIKE N'%town%'    AND c.ColumnName NOT LIKE N'%city%'
      AND c.ColumnName NOT LIKE N'%country%' AND c.ColumnName NOT LIKE N'%subject%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('TYP-017', ERROR_MESSAGE());
END CATCH

-- ================================================ NAMING AND CONVENTIONS ====
-- Every character range below is forced to a binary collation. A LIKE range follows the
-- collation's sort order rather than code points, so under an ordinary collation
-- '%[^A-Za-z0-9_]%' does not mean what it reads as, and these checks would quietly find the
-- wrong things. That was learned the hard way on the Unicode check above.

-- Everything that can be named, in one place, so the naming checks read one list.
CREATE TABLE #Named (
    Kind       varchar(20)   NOT NULL,
    SchemaName sysname       NULL,
    ObjectName sysname       NOT NULL,
    FullName   nvarchar(520) NOT NULL
);

BEGIN TRY
    INSERT #Named (Kind, SchemaName, ObjectName, FullName)
    SELECT N'table', o.SchemaName, o.TableName, o.FullName FROM #Obj o
    UNION ALL
    SELECT N'column', o.SchemaName, c.ColumnName, o.FullName + N'.' + QUOTENAME(c.ColumnName)
    FROM #Col c JOIN #Obj o ON o.object_id = c.object_id
    UNION ALL
    SELECT CASE m.type WHEN 'P' THEN N'procedure' WHEN 'V' THEN N'view'
                       WHEN 'FN' THEN N'function' WHEN 'IF' THEN N'function'
                       WHEN 'TF' THEN N'function' ELSE N'object' END,
           s.name, m.name, QUOTENAME(s.name) + N'.' + QUOTENAME(m.name)
    FROM sys.objects m JOIN sys.schemas s ON s.schema_id = m.schema_id
    WHERE m.is_ms_shipped = 0 AND m.type IN ('P', 'V', 'FN', 'IF', 'TF')
      AND NOT EXISTS (SELECT 1 FROM #Excluded e WHERE e.object_id = m.object_id)
    UNION ALL
    SELECT N'index', o.SchemaName, i.IndexName, o.FullName + N'.' + QUOTENAME(i.IndexName)
    FROM #Idx i JOIN #Obj o ON o.object_id = i.object_id
    WHERE i.IndexName IS NOT NULL;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('(names)', N'The list of names could not be built: ' + ERROR_MESSAGE());
END CATCH

-- NAM-001  A reserved word as a name. It compiles today because it is bracketed everywhere it is
-- used; it breaks the first time somebody writes it without brackets, and it breaks tooling that
-- generates SQL.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-001', n.FullName, NULL,
           N'The ' + n.Kind + N' is called ' + QUOTENAME(n.ObjectName) + N', which is a reserved word in T-SQL.',
           N'Reserved word: ' + n.ObjectName + N'.',
           N'Every reference to it has to be bracketed, for ever, by every person and every tool ' +
           N'that touches it. The day one is missed the error is a syntax error somewhere that ' +
           N'looks unrelated. Renaming is cheap now and expensive later.'
    FROM #Named n
    JOIN (VALUES
        (N'ABSOLUTE'),(N'ACTION'),(N'ADD'),(N'ALL'),(N'ALTER'),(N'AND'),(N'ANY'),(N'AS'),(N'ASC'),
        (N'AUTHORIZATION'),(N'BACKUP'),(N'BEGIN'),(N'BETWEEN'),(N'BREAK'),(N'BROWSE'),(N'BULK'),
        (N'BY'),(N'CASCADE'),(N'CASE'),(N'CHECK'),(N'CHECKPOINT'),(N'CLOSE'),(N'CLUSTERED'),
        (N'COALESCE'),(N'COLLATE'),(N'COLUMN'),(N'COMMIT'),(N'COMPUTE'),(N'CONSTRAINT'),
        (N'CONTAINS'),(N'CONTINUE'),(N'CONVERT'),(N'CREATE'),(N'CROSS'),(N'CURRENT'),(N'CURSOR'),
        (N'DATABASE'),(N'DBCC'),(N'DEALLOCATE'),(N'DECLARE'),(N'DEFAULT'),(N'DELETE'),(N'DENY'),
        (N'DESC'),(N'DISK'),(N'DISTINCT'),(N'DOUBLE'),(N'DROP'),(N'ELSE'),(N'END'),(N'ERRLVL'),
        (N'ESCAPE'),(N'EXCEPT'),(N'EXEC'),(N'EXECUTE'),(N'EXISTS'),(N'EXIT'),(N'EXTERNAL'),
        (N'FETCH'),(N'FILE'),(N'FILLFACTOR'),(N'FOR'),(N'FOREIGN'),(N'FREETEXT'),(N'FROM'),
        (N'FULL'),(N'FUNCTION'),(N'GOTO'),(N'GRANT'),(N'GROUP'),(N'HAVING'),(N'IDENTITY'),
        (N'IF'),(N'IN'),(N'INDEX'),(N'INNER'),(N'INSERT'),(N'INTERSECT'),(N'INTO'),(N'IS'),
        (N'JOIN'),(N'KEY'),(N'KILL'),(N'LEFT'),(N'LIKE'),(N'LINENO'),(N'MERGE'),(N'NATIONAL'),
        (N'NOCHECK'),(N'NONCLUSTERED'),(N'NOT'),(N'NULL'),(N'NULLIF'),(N'OF'),(N'OFF'),(N'OFFSETS'),
        (N'ON'),(N'OPEN'),(N'OPTION'),(N'OR'),(N'ORDER'),(N'OUTER'),(N'OVER'),(N'PERCENT'),
        (N'PIVOT'),(N'PLAN'),(N'PRECISION'),(N'PRIMARY'),(N'PRINT'),(N'PROC'),(N'PROCEDURE'),
        (N'PUBLIC'),(N'RAISERROR'),(N'READ'),(N'READTEXT'),(N'RECONFIGURE'),(N'REFERENCES'),
        (N'REPLICATION'),(N'RESTORE'),(N'RESTRICT'),(N'RETURN'),(N'REVERT'),(N'REVOKE'),(N'RIGHT'),
        (N'ROLLBACK'),(N'ROWCOUNT'),(N'ROWGUIDCOL'),(N'RULE'),(N'SAVE'),(N'SCHEMA'),(N'SELECT'),
        (N'SESSION_USER'),(N'SET'),(N'SETUSER'),(N'SHUTDOWN'),(N'SOME'),(N'STATISTICS'),
        (N'SYSTEM_USER'),(N'TABLE'),(N'TABLESAMPLE'),(N'TEXTSIZE'),(N'THEN'),(N'TO'),(N'TOP'),
        (N'TRAN'),(N'TRANSACTION'),(N'TRIGGER'),(N'TRUNCATE'),(N'UNION'),(N'UNIQUE'),(N'UNPIVOT'),
        (N'UPDATE'),(N'UPDATETEXT'),(N'USE'),(N'USER'),(N'VALUES'),(N'VARYING'),(N'VIEW'),
        (N'WAITFOR'),(N'WHEN'),(N'WHERE'),(N'WHILE'),(N'WITH'),(N'WRITETEXT')
    ) w(Word) ON w.Word = n.ObjectName;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-001', ERROR_MESSAGE());
END CATCH

-- NAM-002  Names that cannot be written without brackets: spaces, punctuation, a leading digit.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-002', n.FullName, NULL,
           N'The ' + n.Kind + N' is called ' + QUOTENAME(n.ObjectName) + N', which contains ' +
           CASE WHEN n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'%[0-9]%'
                      AND n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'[0-9]%'
                THEN N'a leading digit' ELSE N'characters that are not letters, digits or underscores' END + N'.',
           N'Name: ' + n.ObjectName + N'.',
           N'A name like this has to be bracketed everywhere, which makes dynamic SQL, ORM mapping ' +
           N'and generated scripts more fragile than they need to be, and a space in particular is ' +
           N'easy to mistype and hard to see. Rename it to letters, digits and underscores.'
    FROM #Named n
    WHERE n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'%[^A-Za-z0-9_@#]%'
       OR n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'[0-9]%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-002', ERROR_MESSAGE());
END CATCH

-- NAM-003  A stored procedure called sp_something.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-003', n.FullName, NULL,
           N'This stored procedure is named with the sp_ prefix, which SQL Server treats specially.',
           N'Name: ' + n.ObjectName + N'.',
           N'sp_ is reserved for system procedures. SQL Server looks in master FIRST for anything ' +
           N'called sp_, finds nothing, and only then looks here, so every call pays for a lookup ' +
           N'that was never going to succeed. Worse, if Microsoft ever ships a system procedure of ' +
           N'the same name, theirs wins and this one silently stops being called. Rename it to ' +
           N'anything else.'
    FROM #Named n
    WHERE n.Kind = N'procedure'
      AND n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'sp[_]%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-003', ERROR_MESSAGE());
END CATCH

-- NAM-004  The type of the object written into its own name. Entirely a matter of taste, so it is
-- reported once for the database rather than once per object, and weighted accordingly.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-004', N'(whole database)', NULL,
           N'There are ' + CAST(h.N AS nvarchar(10)) + N' objects whose name begins with a prefix ' +
           N'saying what kind of object it is (tbl, vw, usp, sp, fn and so on).',
           N'Examples: ' + h.Examples + N'.',
           N'This is a matter of taste and nothing here depends on it. The argument against is that ' +
           N'the catalog already records what each object is, the prefix is one more thing to keep ' +
           N'true when a table becomes a view, and it sorts every object by its type rather than by ' +
           N'what it is about. Mentioned once, for consistency, not as a defect.'
    FROM (
        SELECT N = COUNT(*),
               Examples = STRING_AGG(CAST(n.ObjectName AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY n.ObjectName)
        FROM (SELECT TOP (8) n.ObjectName FROM #Named n
              WHERE n.Kind IN (N'table', N'view', N'procedure', N'function')
                AND (n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'tbl[_A-Z]%'
                  OR n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'vw[_A-Z]%'
                  OR n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'usp[_A-Z]%'
                  OR n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'udf[_A-Z]%'
                  OR n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'fn[_A-Z]%')
              ORDER BY n.ObjectName) n
    ) h
    WHERE h.N > 0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-004', ERROR_MESSAGE());
END CATCH

-- NAM-005  Two naming conventions in the same database, measured rather than asserted.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-005', N'(whole database)', NULL,
           N'Table names are split between two conventions: ' + CAST(m.Snake AS nvarchar(10)) +
           N' use under_scores and ' + CAST(m.Pascal AS nvarchar(10)) + N' do not.',
           N'Tables: ' + CAST(m.Total AS nvarchar(10)) + N'. With underscores: ' +
           CAST(m.Snake AS nvarchar(10)) + N'. Without: ' + CAST(m.Pascal AS nvarchar(10)) + N'.',
           N'Nothing breaks because of this. It costs a little every day, in that nobody can guess ' +
           N'a table name without looking it up, and it is usually the fingerprint of two eras of ' +
           N'development or of a merged system. Worth settling on one for anything new, rather than ' +
           N'renaming what is there.'
    FROM (
        SELECT Total  = COUNT(*),
               Snake  = SUM(CASE WHEN o.TableName COLLATE Latin1_General_BIN2 LIKE N'%[_]%' THEN 1 ELSE 0 END),
               Pascal = SUM(CASE WHEN o.TableName COLLATE Latin1_General_BIN2 LIKE N'%[_]%' THEN 0 ELSE 1 END)
        FROM #Obj o
    ) m
    WHERE m.Total >= 10
      AND m.Snake * 5 >= m.Total      -- each style is at least a fifth of the tables, so it is a
      AND m.Pascal * 5 >= m.Total;    -- genuine split rather than a handful of exceptions
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-005', ERROR_MESSAGE());
END CATCH

-- NAM-006  Every table in dbo.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-006', N'(whole database)', NULL,
           N'All ' + CAST(s.Tables AS nvarchar(10)) + N' tables are in the dbo schema.',
           N'Schemas in use: 1 (dbo). Tables: ' + CAST(s.Tables AS nvarchar(10)) + N'.',
           N'At this size, schemas are worth considering. They group tables by what they are for, ' +
           N'and more usefully they are the unit permissions are granted on, so a reporting account ' +
           N'can be given SELECT on one schema rather than on a list of tables that has to be kept ' +
           N'up to date. No action is implied for an application that is working.'
    FROM (SELECT Tables = COUNT(*), Schemas = COUNT(DISTINCT o.SchemaName) FROM #Obj o) s
    WHERE s.Schemas = 1 AND s.Tables >= 20;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-006', ERROR_MESSAGE());
END CATCH

-- NAM-007  Constraint names SQL Server invented because nobody supplied one.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-007', QUOTENAME(s.name) + N'.' + QUOTENAME(OBJECT_NAME(o.parent_object_id)) + N'.' + QUOTENAME(o.name), NULL,
           N'This constraint has a name SQL Server generated, ending in a hash of the object it was ' +
           N'created on.',
           N'Name: ' + o.name + N'. Type: ' + o.type_desc + N'.',
           N'The generated part is different in every database the schema is deployed to, because it ' +
           N'depends on object ids. That means a script that drops the constraint by name works in ' +
           N'one environment and fails in the next, comparison tools report differences that are not ' +
           N'real, and nobody can tell from the name what the constraint does. Name constraints ' +
           N'explicitly when they are created.'
    FROM sys.objects o
    JOIN sys.schemas s ON s.schema_id = o.schema_id
    WHERE o.is_ms_shipped = 0
      AND o.type IN ('D', 'C', 'PK', 'UQ', 'F')
      AND o.parent_object_id <> 0
      AND EXISTS (SELECT 1 FROM #Obj ours WHERE ours.object_id = o.parent_object_id)
      AND (o.name COLLATE Latin1_General_BIN2 LIKE N'PK[_][_]%'
        OR o.name COLLATE Latin1_General_BIN2 LIKE N'DF[_][_]%'
        OR o.name COLLATE Latin1_General_BIN2 LIKE N'UQ[_][_]%'
        OR o.name COLLATE Latin1_General_BIN2 LIKE N'CK[_][_]%'
        OR o.name COLLATE Latin1_General_BIN2 LIKE N'FK[_][_]%');
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-007', ERROR_MESSAGE());
END CATCH

-- NAM-008  A character outside ASCII in a name.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'NAM-008', n.FullName, NULL,
           N'The name of this ' + n.Kind + N' contains a character outside plain ASCII.',
           N'Name: ' + n.ObjectName + N'.',
           N'Legal, and occasionally deliberate. The risk is everything downstream: a file name, a ' +
           N'CSV export, a report header, an ORM class name, a URL. A non-breaking space or a curly ' +
           N'quotation mark pasted in from a document is the usual cause, and it is invisible in ' +
           N'most editors, so a name that looks identical to another is not.'
    FROM #Named n
    WHERE n.ObjectName COLLATE Latin1_General_BIN2 LIKE N'%[^ -~]%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-008', ERROR_MESSAGE());
END CATCH

/*--- Names that do not match the names around them --------------------------------------------

      A column called CsutomerId sitting among ninety-four CustomerIds is not a style question.
      Everybody who writes a query against it has to remember the exception, autocomplete stops
      helping, and a join written from memory fails in a way that reads like a data problem.

      The check measures the database against ITSELF rather than against a dictionary, which is
      what keeps it quiet: a name is only odd if the database as a whole disagrees with it. A
      deliberate abbreviation has nothing to disagree with, so tbl_cnt, qty and amt never appear.
      Nothing here is about any person, and the finding is written so that it reads as what it is,
      a consistency problem in the schema.                                                   ---*/

CREATE TABLE #Token (
    Kind       varchar(10)   NOT NULL,
    FullName   nvarchar(520) NOT NULL,
    ObjectName sysname       NOT NULL,
    Token      nvarchar(128) NOT NULL
);
CREATE TABLE #TokenUse (Token nvarchar(128) NOT NULL PRIMARY KEY, Uses int NOT NULL);

BEGIN TRY
    -- Names are split on underscores AND on camelCase, by rebuilding each name with an underscore
    -- inserted wherever a lower-case letter is followed by an upper-case one, then splitting on
    -- underscores. The comparison is forced to a binary collation: a LIKE or BETWEEN range follows
    -- the collation's sort order rather than code points, so [A-Z] does not mean what it reads as
    -- under an ordinary collation.
    ;WITH tally AS (SELECT TOP (140) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_objects),
    src AS (
        SELECT Kind = 'table', o.FullName, ObjectName = o.TableName, Name = o.TableName FROM #Obj o
        UNION ALL
        SELECT 'column', o.FullName + N'.' + QUOTENAME(c.ColumnName), c.ColumnName, c.ColumnName
        FROM #Col c JOIN #Obj o ON o.object_id = c.object_id
        WHERE c.is_computed = 0
    ),
    spaced AS (
        SELECT s.Kind, s.FullName, s.ObjectName,
               Normalised = STRING_AGG(CAST(
                   CASE WHEN t.n > 1
                         AND SUBSTRING(s.Name, t.n, 1) COLLATE Latin1_General_BIN2 BETWEEN 'A' AND 'Z'
                         AND SUBSTRING(s.Name, t.n - 1, 1) COLLATE Latin1_General_BIN2 BETWEEN 'a' AND 'z'
                        THEN N'_' + SUBSTRING(s.Name, t.n, 1)
                        ELSE SUBSTRING(s.Name, t.n, 1) END AS nvarchar(max)), N'')
                   WITHIN GROUP (ORDER BY t.n)
        FROM src s
        JOIN tally t ON t.n <= LEN(s.Name)
        GROUP BY s.Kind, s.FullName, s.ObjectName, s.Name
    )
    INSERT #Token (Kind, FullName, ObjectName, Token)
    SELECT sp.Kind, sp.FullName, sp.ObjectName, LOWER(v.value)
    FROM spaced sp
    CROSS APPLY STRING_SPLIT(sp.Normalised, N'_') v
    WHERE LEN(v.value) >= 5;            -- shorter than this is an abbreviation, not a word

    INSERT #TokenUse (Token, Uses) SELECT Token, COUNT(*) FROM #Token GROUP BY Token;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(names split)', N'Object names could not be broken into words, so the two spelling checks did not run: ' + ERROR_MESSAGE());
END CATCH

-- NAM-009  One adjacent transposition away from a spelling the database uses everywhere else.
BEGIN TRY
    ;WITH tally AS (SELECT TOP (140) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_objects),
    rare AS (SELECT Token, Uses FROM #TokenUse WHERE Uses <= 2 AND LEN(Token) >= 5),
    swapped AS (
        SELECT r.Token, r.Uses,
               -- both characters are taken from the ORIGINAL token, so this is a swap and not two
               -- overlapping replacements
               Candidate = STUFF(STUFF(r.Token, t.n, 1, SUBSTRING(r.Token, t.n + 1, 1)),
                                 t.n + 1, 1, SUBSTRING(r.Token, t.n, 1))
        FROM rare r
        JOIN tally t ON t.n < LEN(r.Token)
    )
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT DISTINCT 'NAM-009', tk.FullName, NULL,
           N'This name contains "' + w.Token + N'", and swapping two of its letters gives "' +
           est.Token + N'", which the rest of the database uses ' + CAST(est.Uses AS nvarchar(10)) + N' times.',
           N'"' + w.Token + N'" appears ' + CAST(w.Uses AS nvarchar(10)) + N' time(s) in this database; "' +
           est.Token + N'" appears ' + CAST(est.Uses AS nvarchar(10)) + N'.',
           N'Almost certainly meant to be the same word as everywhere else. It is worth fixing not ' +
           N'because the spelling is wrong but because the inconsistency is: autocomplete stops ' +
           N'offering the right name, a query written from memory fails for a reason that looks ' +
           N'like a data problem, and everyone who touches the table has to remember the one ' +
           N'exception for ever. Renaming a column is a breaking change, so it goes with the next ' +
           N'release of whatever reads it rather than on its own.'
    FROM swapped w
    JOIN #TokenUse est ON est.Token = w.Candidate
                      AND est.Uses >= @SpellingMinUses
                      AND LEN(est.Token) >= 5
    JOIN #Token tk ON tk.Token = w.Token
    WHERE w.Candidate <> w.Token;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-009', ERROR_MESSAGE());
END CATCH

-- NAM-010  A word the database spells wrong CONSISTENTLY, which NAM-009 cannot see because there
-- is nothing to disagree with it. A short, deliberately dull list: every entry is a misspelling
-- that genuinely turns up in column names, and none of them is a plausible abbreviation.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT DISTINCT 'NAM-010', tk.FullName, NULL,
           N'This name contains "' + tk.Token + N'", which is usually spelt "' + m.Correct + N'".',
           N'"' + tk.Token + N'" appears ' + CAST(u.Uses AS nvarchar(10)) + N' time(s) in this database.',
           N'Worth knowing rather than worth an emergency. A misspelling that is used consistently ' +
           N'costs far less than one that is not, because at least everybody learns the same wrong ' +
           N'word - which is also why it survives for years. The cost is paid by every new person, ' +
           N'and by anything generating code from the schema. Change it when the table is next ' +
           N'touched for another reason.'
    FROM #Token tk
    JOIN #TokenUse u ON u.Token = tk.Token
    JOIN (VALUES
        (N'adress', N'address'), (N'adresses', N'addresses'), (N'acount', N'account'),
        (N'accomodation', N'accommodation'), (N'aquire', N'acquire'), (N'avaliable', N'available'),
        (N'availible', N'available'), (N'calender', N'calendar'), (N'catagory', N'category'),
        (N'comitted', N'committed'), (N'contnet', N'content'), (N'curent', N'current'),
        (N'custmer', N'customer'), (N'defualt', N'default'), (N'definate', N'definite'),
        (N'desciption', N'description'), (N'discription', N'description'), (N'dicount', N'discount'),
        (N'enviroment', N'environment'), (N'existance', N'existence'), (N'exsting', N'existing'),
        (N'heigth', N'height'), (N'identifer', N'identifier'), (N'indentifier', N'identifier'),
        (N'invioce', N'invoice'), (N'invoce', N'invoice'), (N'lenght', N'length'),
        (N'maintainance', N'maintenance'), (N'maintenence', N'maintenance'), (N'managment', N'management'),
        (N'messege', N'message'), (N'occured', N'occurred'), (N'occurence', N'occurrence'),
        (N'paymnet', N'payment'), (N'permision', N'permission'), (N'priviledge', N'privilege'),
        (N'proccess', N'process'), (N'prodcut', N'product'), (N'quanity', N'quantity'),
        (N'quantitiy', N'quantity'), (N'recieve', N'receive'), (N'recieved', N'received'),
        (N'reccomend', N'recommend'), (N'refered', N'referred'), (N'refernce', N'reference'),
        (N'referece', N'reference'), (N'registor', N'register'), (N'reponse', N'response'),
        (N'reqest', N'request'), (N'sucess', N'success'), (N'succesful', N'successful'),
        (N'sucessful', N'successful'), (N'seperate', N'separate'), (N'similiar', N'similar'),
        (N'statment', N'statement'), (N'temprary', N'temporary'), (N'tempory', N'temporary'),
        (N'tranaction', N'transaction'), (N'transction', N'transaction'), (N'updatd', N'updated'),
        (N'widht', N'width'), (N'recipt', N'receipt'), (N'adddress', N'address'),
        (N'buisness', N'business'), (N'bussiness', N'business'), (N'cheque_numer', N'cheque_number'),
        (N'numer', N'number'), (N'ammount', N'amount'), (N'amont', N'amount')
    ) m (Wrong, Correct) ON m.Wrong = tk.Token;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('NAM-010', ERROR_MESSAGE());
END CATCH

-- ============================================================= LEFTOVERS ====

-- OLD-001  Tables whose name says they are a backup, a copy or a trial.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'OLD-001', o.FullName, o.[Rows],
           N'The name of this table suggests it is a backup, a copy or a one-off taken during a ' +
           N'piece of work, rather than part of the application.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'. Size: ' + FORMAT(o.ReservedPages * 8 / 1024.0, 'N1') +
           N' MB. Created: ' + CONVERT(nvarchar(20), o.create_date, 120) +
           N'. Last modified: ' + CONVERT(nvarchar(20), o.modify_date, 120) + N'.',
           N'Find out whether anything still reads it. These are made during a migration or an ' +
           N'incident, with every intention of removing them, and they survive because nobody is ' +
           N'ever quite sure. They cost storage and backup time, they confuse anyone reading the ' +
           N'schema, and a copy of a table containing personal data is a copy that nobody is ' +
           N'thinking about when retention is reviewed. If it is wanted, rename it to say why it ' +
           N'exists and when it can go.'
    FROM #Obj o
    WHERE o.TableName LIKE N'%bak%'    OR o.TableName LIKE N'%backup%'  OR o.TableName LIKE N'%[_]old%'
       OR o.TableName LIKE N'old[_]%'  OR o.TableName LIKE N'%[_]copy%' OR o.TableName LIKE N'copy[_]%'
       OR o.TableName LIKE N'copy of%' OR o.TableName LIKE N'%[_]tmp%'  OR o.TableName LIKE N'tmp[_]%'
       OR o.TableName LIKE N'%[_]temp%' OR o.TableName LIKE N'temp[_]%' OR o.TableName LIKE N'%[_]test%'
       OR o.TableName LIKE N'test[_]%' OR o.TableName LIKE N'%[_]orig%' OR o.TableName LIKE N'%[_]new'
       OR o.TableName LIKE N'%[_]delete%' OR o.TableName LIKE N'%[_]dont[_]%'
       OR o.TableName LIKE N'%[_]20[0-9][0-9]%' OR o.TableName LIKE N'%[_]v[0-9]';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('OLD-001', ERROR_MESSAGE());
END CATCH

-- OLD-002  Two tables with exactly the same columns. Columns are compared by name, so a copy
-- made in a different order is still caught.
BEGIN TRY
    ;WITH sig AS (
        SELECT c.object_id,
               Signature = STRING_AGG(CAST(c.ColumnName + N':' + c.TypeName + N':' +
                                           CAST(c.max_length AS nvarchar(10)) AS nvarchar(max)), N'|')
                           WITHIN GROUP (ORDER BY c.ColumnName),
               Cols = COUNT(*)
        FROM #Col c
        GROUP BY c.object_id
    ),
    dup AS (
        SELECT s.Signature, s.Cols, Tables = COUNT(*)
        FROM sig s GROUP BY s.Signature, s.Cols HAVING COUNT(*) > 1
    )
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'OLD-002', w.Names, w.MaxRows,
           N'These ' + CAST(d.Tables AS nvarchar(10)) + N' tables have exactly the same ' +
           CAST(d.Cols AS nvarchar(10)) + N' columns, with the same names and the same types.',
           N'Tables and row counts: ' + w.Detail + N'.',
           N'Identical structure usually means one was copied from another: before a release, ' +
           N'during a migration, or to try something. Occasionally it is deliberate, for ' +
           N'partitioning by hand or for an archive. Work out which, then either document why both ' +
           N'exist or remove the one that does not.'
    FROM dup d
    CROSS APPLY (
        SELECT Names = STRING_AGG(CAST(o.FullName AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY o.FullName),
               Detail = STRING_AGG(CAST(o.FullName + N' (' + FORMAT(o.[Rows], 'N0') + N' rows)' AS nvarchar(max)), N'; ')
                        WITHIN GROUP (ORDER BY o.FullName),
               MaxRows = MAX(o.[Rows])
        FROM sig s2 JOIN #Obj o ON o.object_id = s2.object_id
        WHERE s2.Signature = d.Signature
    ) w;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('OLD-002', ERROR_MESSAGE());
END CATCH

-- OLD-003  An empty table that is not a new one.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'OLD-003', o.FullName, NULL,
           N'This table has no rows, and it was created ' +
           CAST(DATEDIFF(day, o.create_date, GETUTCDATE()) AS nvarchar(10)) + N' days ago.',
           N'Created: ' + CONVERT(nvarchar(20), o.create_date, 120) +
           N'. Last modified: ' + CONVERT(nvarchar(20), o.modify_date, 120) + N'. Rows: 0.',
           N'An empty table that has been empty for months is usually one of three things: a feature ' +
           N'that was never finished, a feature that was removed and left its table behind, or a ' +
           N'table that is genuinely only used occasionally. The first two can go. Check for code ' +
           N'referring to it before removing it, because a missing table is a harder failure than ' +
           N'an empty one.'
    FROM #Obj o
    WHERE o.[Rows] = 0
      AND o.IsHistoryTable = 0
      AND o.create_date < DATEADD(day, -@EmptyTableDays, GETUTCDATE());
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('OLD-003', ERROR_MESSAGE());
END CATCH

-- OLD-004  A table that has been neither read nor written since the counters reset. Gated on the
-- age of those counters for the same reason the index checks are.
IF ISNULL(@CounterDays, -1) < @MinCounterDays
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('OLD-004', N'The usage counters are only ' + ISNULL(CAST(@CounterDays AS nvarchar(30)), N'an unknown number of') +
            N' day(s) old, which is under @MinCounterDays. Every table looks untouched on a database ' +
            N'that has just come online.');

BEGIN TRY
    IF ISNULL(@CounterDays, -1) >= @MinCounterDays
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'OLD-004', o.FullName, o.[Rows],
           N'Something is still writing to this table, and nothing has read it since the usage ' +
           N'counters were reset.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'. Size: ' + FORMAT(o.ReservedPages * 8 / 1024.0, 'N1') +
           N' MB. Writes: ' + FORMAT(u.Writes, 'N0') + N'. Reads: 0. ' + @CounterNote,
           N'A table that is filled and never read is paying for itself twice: the writes cost time ' +
           N'on every transaction that makes them, and the rows cost storage and backup. Audit and ' +
           N'logging tables look exactly like this and are often genuinely wanted, because the ' +
           N'reading happens during an incident rather than every day - so the question is whether ' +
           N'anyone would in fact go and look, and whether the retention is deliberate. Where the ' +
           N'answer is no, this is usually the largest easy saving in a database.'
    FROM #Obj o
    CROSS APPLY (
        SELECT Reads  = ISNULL(SUM(u.user_seeks + u.user_scans + u.user_lookups), 0),
               Writes = ISNULL(SUM(u.user_updates), 0)
        FROM #IdxUse u WHERE u.object_id = o.object_id
    ) u
    WHERE o.[Rows] >= @MinRows
      AND o.IsHistoryTable = 0
      AND u.Writes > 0
      AND u.Reads = 0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('OLD-004', ERROR_MESSAGE());
END CATCH

-- OLD-005  A schema with nothing in it.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'OLD-005', QUOTENAME(s.name), NULL,
           N'The schema ' + QUOTENAME(s.name) + N' contains no objects at all.',
           N'Owner: ' + ISNULL(USER_NAME(s.principal_id), N'(unknown)') + N'.',
           N'Usually the remains of something that was moved or removed. Harmless, but a schema is ' +
           N'a permission boundary, so an empty one that still has grants on it is a permission ' +
           N'nobody is reviewing. Drop it or document what it is waiting for.'
    FROM sys.schemas s
    -- 1 to 4 are dbo, guest, INFORMATION_SCHEMA and sys; 16384 and up are the schemas that come
    -- with the fixed database roles (db_owner, db_datareader and the rest). Those exist in every
    -- database, are always empty, and are nobody's leftovers. Only the range between is ours.
    WHERE s.schema_id BETWEEN 5 AND 16383
      AND NOT EXISTS (SELECT 1 FROM sys.objects o WHERE o.schema_id = s.schema_id)
      AND NOT EXISTS (SELECT 1 FROM sys.types t WHERE t.schema_id = s.schema_id);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('OLD-005', ERROR_MESSAGE());
END CATCH

-- ================================================================== CODE ====
-- These read the text of the modules. Text is weaker evidence than metadata: a SELECT * inside a
-- comment or a string literal reads the same as a real one, so the confidence on the text-based
-- checks is set accordingly and the findings are written as something to look at, not as facts.

CREATE TABLE #Mod (
    object_id  int           NOT NULL PRIMARY KEY,
    SchemaName sysname       NOT NULL,
    ObjectName sysname       NOT NULL,
    FullName   nvarchar(520) NOT NULL,
    Kind       varchar(10)   NOT NULL,
    Definition nvarchar(max) NULL,
    Lines      int           NULL
);

BEGIN TRY
    INSERT #Mod (object_id, SchemaName, ObjectName, FullName, Kind, Definition, Lines)
    SELECT o.object_id, s.name, o.name,
           QUOTENAME(s.name) + N'.' + QUOTENAME(o.name), o.type,
           m.definition,
           LEN(m.definition) - LEN(REPLACE(m.definition, NCHAR(10), N'')) + 1
    FROM sys.objects o
    JOIN sys.schemas s     ON s.schema_id = o.schema_id
    JOIN sys.sql_modules m ON m.object_id = o.object_id
    WHERE o.is_ms_shipped = 0
      AND o.type IN ('P', 'V', 'FN', 'IF', 'TF', 'TR')
      AND NOT EXISTS (SELECT 1 FROM #Excluded e WHERE e.object_id = o.object_id);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(modules)', N'Module definitions could not be read, so none of the code checks ran. ' +
            N'This needs VIEW DEFINITION: ' + ERROR_MESSAGE());
END CATCH

-- is_inlineable only exists from SQL Server 2019. Reading it through dynamic SQL keeps the script
-- from failing to compile on anything older, which matters only when @RunAnyway is used.
CREATE TABLE #Inline (object_id int NOT NULL PRIMARY KEY, is_inlineable bit NOT NULL);
BEGIN TRY
    IF COL_LENGTH('sys.sql_modules', 'is_inlineable') IS NOT NULL
        EXEC sp_executesql N'INSERT #Inline (object_id, is_inlineable)
                             SELECT object_id, is_inlineable FROM sys.sql_modules WHERE is_inlineable IS NOT NULL;';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('(inlineable)', N'Could not read whether scalar functions can be inlined: ' + ERROR_MESSAGE());
END CATCH

-- COD-001  SELECT * in a view or a procedure.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-001', m.FullName, NULL,
           N'The definition contains SELECT *.',
           N'Kind: ' + CASE m.Kind WHEN 'V' THEN N'view' WHEN 'P' THEN N'procedure' ELSE N'module' END +
           N'. Lines: ' + CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'In a view this is worse than it looks: the column list is fixed when the view is ' +
           N'created, so adding a column to the underlying table does not add it to the view, and ' +
           N'dropping one leaves the view broken until it is refreshed. Everywhere else it means ' +
           N'reading columns nothing wanted, which costs IO and can turn a covering index into a ' +
           N'lookup. Name the columns.'
    FROM #Mod m
    WHERE m.Kind IN ('V', 'P')
      AND (m.Definition LIKE N'%SELECT *%' OR m.Definition LIKE N'%SELECT' + NCHAR(13) + N'%*%FROM%');
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-001', ERROR_MESSAGE());
END CATCH

-- COD-002  A procedure that never says SET NOCOUNT ON.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-002', m.FullName, NULL,
           N'This procedure does not set NOCOUNT on.',
           N'Lines: ' + CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'Without it, every statement sends a "rows affected" message back to the caller. For a ' +
           N'procedure that runs a loop or a lot of small statements that is real network traffic ' +
           N'for nothing, and some client libraries treat those messages as result sets and get ' +
           N'confused by them. One line at the top of the procedure.'
    FROM #Mod m
    WHERE m.Kind = 'P'
      -- Reading text has limits and this is one of them: a COMMENT reading "no SET NOCOUNT ON
      -- here" contains the word and silences the check. Nothing short of parsing the module
      -- properly would fix that, which is why this check is Medium confidence and Info class.
      AND m.Definition NOT LIKE N'%NOCOUNT%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-002', ERROR_MESSAGE());
END CATCH

-- COD-003  Scalar functions SQL Server cannot inline. These are the expensive ones: they run once
-- per row, outside the plan, and nothing in the plan shows their cost. One finding each, because
-- each one is a separate piece of work to deal with.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-003', m.FullName, NULL,
           N'This is a scalar function, and ' +
           CASE WHEN i.object_id IS NULL
                THEN N'this version of SQL Server does not report whether it can be inlined.'
                ELSE N'SQL Server reports that it CANNOT be inlined.' END,
           N'Inlineable: ' + CASE WHEN i.object_id IS NULL THEN N'not known on this version' ELSE N'no' END +
           N'. Lines: ' + CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'A scalar function that cannot be inlined is called once per row, runs outside the ' +
           N'query plan, forces the whole query to run on a single thread, and shows no cost in the ' +
           N'plan at all - so a query that is slow for this reason looks inexplicable. Rewriting it ' +
           N'as an inline table-valued function used with CROSS APPLY is the usual fix and is often ' +
           N'dramatic. sys.dm_exec_function_stats will show how often it is actually being called, ' +
           N'which is the figure that decides whether it is worth the work.'
    FROM #Mod m
    LEFT JOIN #Inline i ON i.object_id = m.object_id
    WHERE m.Kind = 'FN'
      AND ISNULL(i.is_inlineable, 0) = 0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-003', ERROR_MESSAGE());
END CATCH

-- COD-011  The harmless kind, counted ONCE for the database rather than listed one per function.
-- There is no action attached to any of them, and a row each would be most of the findings grid
-- saying "this is fine" - which pushes the things that are not fine off the top of the page.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-011', N'(whole database)', NULL,
           N'There are ' + CAST(h.N AS nvarchar(10)) + N' scalar functions that SQL Server reports ' +
           N'it can inline, so they cost nothing like a scalar function normally does.',
           N'Count: ' + CAST(h.N AS nvarchar(10)) + N'. Examples: ' + h.Examples +
           CASE WHEN h.N > 8 THEN N', and ' + CAST(h.N - 8 AS nvarchar(10)) + N' more' ELSE N'' END + N'.',
           N'Nothing to do, and the reason to mention it at all is that it depends on a setting. ' +
           N'Inlining needs compatibility level 150 or higher; drop the database below that and all ' +
           N'of these turn back into row-by-row calls overnight, which is a performance cliff with ' +
           N'no obvious cause. Worth knowing before anybody changes the compatibility level.'
    FROM (
        SELECT N = (SELECT COUNT(*) FROM #Mod m2
                    JOIN #Inline i2 ON i2.object_id = m2.object_id
                    WHERE m2.Kind = 'FN' AND i2.is_inlineable = 1),
               Examples = (SELECT STRING_AGG(CAST(x.ObjectName AS nvarchar(max)), N', ') WITHIN GROUP (ORDER BY x.ObjectName)
                           FROM (SELECT TOP (8) m3.ObjectName
                                 FROM #Mod m3 JOIN #Inline i3 ON i3.object_id = m3.object_id
                                 WHERE m3.Kind = 'FN' AND i3.is_inlineable = 1
                                 ORDER BY m3.ObjectName) x)
    ) h
    WHERE h.N > 0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-011', ERROR_MESSAGE());
END CATCH

-- COD-004  Multi-statement table-valued functions.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-004', m.FullName, NULL,
           N'This is a multi-statement table-valued function: it fills a table variable and returns it.',
           N'Lines: ' + CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'The optimiser cannot see inside it, so it guesses the row count of the result: 1 row ' +
           N'before SQL Server 2014, 100 after, and from 2017 it may defer compilation and get it ' +
           N'right. A guess of 100 against an actual million produces a plan built for the wrong ' +
           N'problem - nested loops where a hash join was needed - and the query is slow for a ' +
           N'reason that is invisible. An inline table-valued function, one single RETURN SELECT, ' +
           N'is expanded into the calling query and estimated properly.'
    FROM #Mod m
    WHERE m.Kind = 'TF';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-004', ERROR_MESSAGE());
END CATCH

-- COD-005  Cursors.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-005', m.FullName, NULL,
           N'The definition declares a cursor.',
           N'Lines: ' + CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'Sometimes right - running a procedure per row, building a script, maintenance that has ' +
           N'to be done one object at a time. Often it is a set operation written as a loop, which ' +
           N'is the single most common reason a stored procedure is slow. If it is wanted, LOCAL ' +
           N'FAST_FORWARD is the cheapest form and is rarely what gets written by default.'
    FROM #Mod m
    WHERE m.Definition LIKE N'%DECLARE%CURSOR%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-005', ERROR_MESSAGE());
END CATCH

-- COD-006  NOLOCK. A correctness finding, not a performance one.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-006', m.FullName, NULL,
           N'The definition uses NOLOCK or READ UNCOMMITTED.',
           N'Lines: ' + CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'This is a correctness question rather than a performance one, and it is usually ' +
           N'adopted as a habit without anybody deciding. A read under NOLOCK can see rows twice, ' +
           N'miss rows entirely, and read values that were never committed - not only during the ' +
           N'write, but because a page split can move rows past the scan. On Azure SQL Database ' +
           N'read committed snapshot isolation is on by default, so readers already do not block ' +
           N'writers: the thing NOLOCK is usually reached for is already solved, and what is left ' +
           N'is only the wrong answers.'
    FROM #Mod m
    WHERE m.Definition LIKE N'%NOLOCK%' OR m.Definition LIKE N'%READ UNCOMMITTED%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-006', ERROR_MESSAGE());
END CATCH

-- COD-007  Dynamic SQL stitched together with +. Low confidence on purpose: a concatenation of
-- literals is harmless and reads the same as a concatenation of a parameter.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-007', m.FullName, NULL,
           N'The definition builds a statement by concatenation and executes it.',
           N'Uses EXEC or sp_executesql, and concatenates with +. Lines: ' +
           CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'Read this one before believing it: concatenating literals is fine, and this check ' +
           N'cannot tell those from a parameter. What matters is whether anything from outside ' +
           N'reaches the string. If it does, that is SQL injection, and the fix is to pass values ' +
           N'as parameters to sp_executesql rather than building them into the text, and to run ' +
           N'identifiers through QUOTENAME. There is also a performance side: every distinct string ' +
           N'is a separate plan in the cache.'
    FROM #Mod m
    -- the spaces are stripped before matching, because EXEC(@sql) and EXEC (@sql) are the same
    -- thing and listing the spellings is how one gets missed
    WHERE (REPLACE(m.Definition, N' ', N'') LIKE N'%EXEC(%'
        OR REPLACE(m.Definition, N' ', N'') LIKE N'%EXECUTE(%'
        OR m.Definition LIKE N'%sp_executesql%')
      AND m.Definition LIKE N'%'' + %';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-007', ERROR_MESSAGE());
END CATCH

-- COD-008  Views on views on views. Depth is computed from the real dependency graph rather than
-- guessed from the text.
BEGIN TRY
    ;WITH vdep AS (
        SELECT ViewId = d.referencing_id, OnViewId = d.referenced_id
        FROM sys.sql_expression_dependencies d
        JOIN sys.objects v1 ON v1.object_id = d.referencing_id AND v1.type = 'V'
        JOIN sys.objects v2 ON v2.object_id = d.referenced_id  AND v2.type = 'V'
        WHERE d.referenced_id IS NOT NULL AND d.referencing_id <> d.referenced_id
    ),
    walk AS (
        SELECT Root = v.ViewId, Node = v.OnViewId, Depth = 1 FROM vdep v
        UNION ALL
        SELECT w.Root, v.OnViewId, w.Depth + 1
        FROM walk w JOIN vdep v ON v.ViewId = w.Node
        WHERE w.Depth < 10
    )
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-008', m.FullName, NULL,
           N'This view is built on other views, ' + CAST(x.MaxDepth AS nvarchar(10)) + N' layers deep.',
           N'Depth below this view: ' + CAST(x.MaxDepth AS nvarchar(10)) + N'.',
           N'Each layer is expanded into the final query before it is optimised, so a predicate ' +
           N'written at the top has to survive being pushed down through all of them, and often ' +
           N'does not. The usual result is a query that reads far more than it returns, and a plan ' +
           N'nobody can read. Views are also where a filter gets applied twice, or not at all, ' +
           N'because the person writing the top layer could not see what the bottom one already did.'
    FROM (SELECT Root, MaxDepth = MAX(Depth) FROM walk GROUP BY Root) x
    JOIN #Mod m ON m.object_id = x.Root
    WHERE x.MaxDepth >= 3
    OPTION (MAXRECURSION 20);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-008', ERROR_MESSAGE());
END CATCH

-- COD-009  A module naming something that no longer exists. Deferred name resolution means this
-- compiles happily and fails only when the line is reached, which can be months later.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT DISTINCT 'COD-009', m.FullName, NULL,
           N'This module refers to ' +
           QUOTENAME(ISNULL(d.referenced_schema_name, N'dbo')) + N'.' + QUOTENAME(d.referenced_entity_name) +
           N', which does not exist in this database.',
           N'Missing object: ' + ISNULL(d.referenced_schema_name, N'dbo') + N'.' + d.referenced_entity_name + N'.',
           N'SQL Server resolves names when the statement runs, not when the module is created, so ' +
           N'this compiled without complaint and will fail the moment that line is reached. If the ' +
           N'path is rare - an error branch, a month-end step - it can sit there for a long time. ' +
           N'Either the object was dropped and this was missed, or the module was deployed ahead of ' +
           N'something that never arrived.'
    FROM sys.sql_expression_dependencies d
    JOIN #Mod m ON m.object_id = d.referencing_id
    WHERE d.referenced_id IS NULL
      AND d.referenced_server_name IS NULL
      AND d.referenced_database_name IS NULL
      AND d.is_ambiguous = 0
      AND d.referenced_entity_name IS NOT NULL
      -- Schema-qualified only, and this matters. "UPDATE i SET ... FROM dbo.Invoice i" records an
      -- unresolved dependency on the ALIAS i, because the UPDATE target is written as the alias.
      -- That idiom is everywhere, so an unqualified unresolved name is far more often an alias
      -- than a missing object, and reporting it would be wrong most of the time. The cost is that
      -- an unqualified reference to a genuinely missing object is not caught here.
      AND d.referenced_schema_name IS NOT NULL
      AND OBJECT_ID(QUOTENAME(d.referenced_schema_name) + N'.' + QUOTENAME(d.referenced_entity_name)) IS NULL
      AND TYPE_ID(d.referenced_entity_name) IS NULL;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-009', ERROR_MESSAGE());
END CATCH

-- COD-010  WITH RECOMPILE on the whole procedure.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'COD-010', m.FullName, NULL,
           N'This procedure is created WITH RECOMPILE, so its plan is rebuilt on every call.',
           N'Lines: ' + CAST(ISNULL(m.Lines, 0) AS nvarchar(10)) + N'.',
           N'Usually added to cure one statement whose plan was wrong for some parameters. It ' +
           N'applies to the whole procedure, so every statement in it pays for compilation on every ' +
           N'call, and the plans never appear in the cache where anybody could look at them. ' +
           N'OPTION (RECOMPILE) on the one statement that needs it does the same job and costs a ' +
           N'fraction as much.'
    FROM #Mod m
    WHERE m.Kind = 'P'
      AND m.Definition LIKE N'%WITH RECOMPILE%';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('COD-010', ERROR_MESSAGE());
END CATCH

-- ============================================================== SETTINGS ====

-- CFG-001  Compatibility level.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'CFG-001', N'(whole database)', NULL,
           N'The database is at compatibility level ' + CAST(d.compatibility_level AS nvarchar(10)) + N'.',
           N'Compatibility level: ' + CAST(d.compatibility_level AS nvarchar(10)) +
           N'. 150 is SQL Server 2019, 160 is 2022, 170 is 2025.',
           N'Below 150 the database does not get scalar function inlining, batch mode on rowstore, ' +
           N'table variable deferred compilation or memory grant feedback - the features that fix ' +
           N'the problems people most often blame on the database. Moving up is a setting, and the ' +
           N'work is the testing: Query Store makes that tractable, because a regression can be ' +
           N'spotted and the old plan forced while it is investigated.'
    FROM sys.databases d
    WHERE d.database_id = DB_ID()
      AND d.compatibility_level < 150;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('CFG-001', ERROR_MESSAGE());
END CATCH

-- CFG-002  Database scoped configurations that have been changed from their default.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'CFG-002', N'(setting) ' + dsc.name, NULL,
           N'The database scoped configuration ' + dsc.name + N' is set to ' +
           ISNULL(CAST(dsc.value AS nvarchar(100)), N'NULL') + N', which is not its default.',
           N'Setting: ' + dsc.name + N'. Value: ' + ISNULL(CAST(dsc.value AS nvarchar(100)), N'NULL') +
           N'. Value for secondary: ' + ISNULL(CAST(dsc.value_for_secondary AS nvarchar(100)), N'(same)') + N'.',
           N'Changed settings are rarely wrong, and they are almost always undocumented. Each one ' +
           N'was a fix for something, and the something is usually forgotten long before the ' +
           N'setting is. LEGACY_CARDINALITY_ESTIMATION in particular keeps the whole database on ' +
           N'the pre-2014 estimator, which was often the quick way out of one regression and is ' +
           N'then paid for on every query afterwards. Worth a note in the runbook saying why.'
    FROM sys.database_scoped_configurations dsc
    WHERE dsc.is_value_default = 0;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('CFG-002', ERROR_MESSAGE());
END CATCH

-- CFG-003  Automatic statistics switched off.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'CFG-003', N'(whole database)', NULL,
           N'Automatic statistics are switched off: ' +
           CASE WHEN d.is_auto_create_stats_on = 0 AND d.is_auto_update_stats_on = 0 THEN N'both creation and updating'
                WHEN d.is_auto_create_stats_on = 0 THEN N'creation'
                ELSE N'updating' END + N'.',
           N'AUTO_CREATE_STATISTICS: ' + CASE WHEN d.is_auto_create_stats_on = 1 THEN N'on' ELSE N'OFF' END +
           N'. AUTO_UPDATE_STATISTICS: ' + CASE WHEN d.is_auto_update_stats_on = 1 THEN N'on' ELSE N'OFF' END + N'.',
           N'The optimiser decides everything - join order, join type, memory, whether to seek or ' +
           N'scan - from statistics. Without automatic maintenance they go stale as the data grows, ' +
           N'and plans built on them get steadily worse in a way that looks like the server getting ' +
           N'slower. This is sometimes switched off deliberately where a maintenance job updates ' +
           N'statistics on a schedule instead; if no such job exists, switch it back on.'
    FROM sys.databases d
    WHERE d.database_id = DB_ID()
      AND (d.is_auto_create_stats_on = 0 OR d.is_auto_update_stats_on = 0);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('CFG-003', ERROR_MESSAGE());
END CATCH

-- CFG-004  Query Store not recording.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'CFG-004', N'(whole database)', NULL,
           N'Query Store is ' + q.actual_state_desc + N', where it is meant to be ' + q.desired_state_desc + N'.',
           N'Actual: ' + q.actual_state_desc + N'. Desired: ' + q.desired_state_desc +
           N'. Read-only reason code: ' + CAST(q.readonly_reason AS nvarchar(10)) +
           N'. Storage used: ' + FORMAT(q.current_storage_size_mb, 'N0') + N' MB of ' +
           FORMAT(q.max_storage_size_mb, 'N0') + N' MB.',
           N'Query Store is the only thing that remembers what a query used to do. Without it, ' +
           N'"this was fast last month" cannot be checked, a plan regression cannot be found, and ' +
           N'automatic plan correction has nothing to work from. The usual cause of it going ' +
           N'read-only is simply running out of its own storage, which is a setting rather than a ' +
           N'problem: raise the maximum, or shorten the retention, and set it back to READ_WRITE.'
    FROM sys.database_query_store_options q
    WHERE q.actual_state_desc <> N'READ_WRITE';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('CFG-004', ERROR_MESSAGE());
END CATCH

-- CFG-005  Statistics that have not been looked at in a long time on a table that has changed.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'CFG-005', o.FullName + N'.' + QUOTENAME(st.name), o.[Rows],
           N'These statistics were last updated ' +
           CAST(DATEDIFF(day, sp.last_updated, GETUTCDATE()) AS nvarchar(10)) + N' days ago, and ' +
           FORMAT(sp.modification_counter, 'N0') + N' rows have changed since.',
           N'Last updated: ' + CONVERT(nvarchar(20), sp.last_updated, 120) +
           N'. Rows when sampled: ' + FORMAT(sp.rows_sampled, 'N0') + N' of ' + FORMAT(sp.rows, 'N0') +
           N'. Changes since: ' + FORMAT(sp.modification_counter, 'N0') + N'.',
           N'The optimiser believes these numbers. When they describe a table that has since ' +
           N'changed substantially, it plans for a table that no longer exists, and the symptom is ' +
           N'a query that was fine and is now not. Updating statistics is cheap compared with ' +
           N'rebuilding an index and is usually the first thing worth trying.'
    FROM sys.stats st
    JOIN #Obj o ON o.object_id = st.object_id
    CROSS APPLY sys.dm_db_stats_properties(st.object_id, st.stats_id) sp
    WHERE o.[Rows] >= @MinRows
      AND sp.last_updated IS NOT NULL
      AND sp.last_updated < DATEADD(day, -@StaleStatsDays, GETUTCDATE())
      AND sp.modification_counter > sp.rows / 5;
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('CFG-005', N'Statistics freshness could not be read. sys.dm_db_stats_properties needs ' +
            N'more than VIEW DATABASE STATE on each table: ' + ERROR_MESSAGE());
END CATCH

-- CFG-006  Large tables with no compression. On Azure this is a bill, not just a disk.
BEGIN TRY
    INSERT #Finding (CheckCode, ObjectName, RowsForScale, Detail, Evidence, Recommendation)
    SELECT 'CFG-006', o.FullName, o.[Rows],
           N'This table is ' + FORMAT(o.ReservedPages * 8 / 1024.0, 'N0') + N' MB and is not compressed.',
           N'Rows: ' + FORMAT(o.[Rows], 'N0') + N'. Reserved: ' + FORMAT(o.ReservedPages * 8 / 1024.0, 'N0') + N' MB.',
           N'Row and page compression trade CPU for space, and on Azure SQL Database space is ' +
           N'billed directly, so the trade is usually worth making on a table this size. It also ' +
           N'means more rows per page, so more of the table fits in memory and scans read fewer ' +
           N'pages - which often makes reads faster rather than slower. sp_estimate_data_compression_savings ' +
           N'will say what this one would save before anything is changed.'
    FROM #Obj o
    WHERE o.ReservedPages * 8 / 1024.0 >= @MinCompressibleMB
      AND NOT EXISTS (
            SELECT 1 FROM sys.partitions p
            WHERE p.object_id = o.object_id AND p.data_compression > 0
          );
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('CFG-006', ERROR_MESSAGE());
END CATCH

-- ============================================================== SCORING =====
-- Impact is HOW SERIOUS THE FINDING IS, and nothing else.
--
--   Impact = BaseWeight * 10,  clamped to 1..100
--
-- It used to be multiplied by the size of the table the finding was found on, on the argument that
-- the same mistake on 200 rows and on 90 million rows is not the same problem. That argument is
-- true and the implementation was still wrong, because it multiplied two different ideas together
-- and the result measured neither. A deprecated type is a deprecated type whether the table holds
-- eight rows or eight million: Microsoft removing it does not care how full it is. Under the old
-- formula a text column on a small table scored 27 while an awkward column name scored 60, which
-- is not a defensible order however it is explained.
--
-- Size has not been thrown away. It is carried on every finding as RowsForScale, shown in its own
-- column, and used to ORDER findings that are equally serious - so the worst kind of problem is
-- always at the top, and among equals the biggest table comes first. Ranking and ordering, kept
-- apart, rather than multiplied into one number that means neither.
--
-- The decay divisor below is deliberately NOT recalibrated to keep old scores. Removing the
-- multiplier only raises the deduction for findings that were being scaled down, so the only
-- databases whose score changes are the ones the size weighting was flattering - which is exactly
-- the change being made. Moving the divisor as well would shift the score of databases where
-- nothing changed, and that would be a second, unasked-for change hidden inside the first.
-- Measured: MolehillAdmin has no size-scaled findings at all and scores 57 either way; the
-- deliberately dreadful fixture goes from a deduction of 234 to 382, and was already at the floor.

UPDATE f
SET Impact = CASE WHEN c.BaseWeight * 10.0 < 1   THEN 1
                  WHEN c.BaseWeight * 10.0 > 100 THEN 100
                  ELSE CAST(ROUND(c.BaseWeight * 10.0, 0) AS int) END
FROM #Finding f
JOIN #Check c ON c.CheckCode = f.CheckCode;

-- Findings somebody has already read and decided about. The pattern is matched against the object
-- name WITHOUT the square brackets the report wraps the parts in, so an acknowledgement is written
-- dbo.Order.DF\_\_Order\_\_% rather than [dbo].[Order].[DF__Order__%]. That is the same dialect as
-- @ExcludePatterns, ESCAPE and all, rather than a second one to learn.
--
-- Matching on a pattern rather than the literal name is not a convenience. The names most worth
-- parking are the ones NAM-007 exists to complain about - DF__Order__Quantity__0A9D95DB - and the
-- generated part of those is a hash of object ids. It differs between environments and changes
-- again the next time the constraint is recreated. An acknowledgement pinned to the literal name
-- would stop matching after the next release and nobody would notice.
UPDATE f
SET ParkedUntil = x.ParkedUntil, ParkedReason = x.Reason
FROM #Finding f
CROSS APPLY (
    SELECT TOP (1) a.ParkedUntil, a.Reason
    FROM #Ack a
    WHERE a.CheckCode = f.CheckCode
      AND REPLACE(REPLACE(ISNULL(f.ObjectName, N'(whole database)'), N'[', N''), N']', N'')
          LIKE a.ObjectPattern ESCAPE N'\'
      AND (a.ParkedUntil IS NULL OR a.ParkedUntil >= @AsAt)
    -- where two acknowledgements both match, the one that keeps it quiet longest wins
    ORDER BY CASE WHEN a.ParkedUntil IS NULL THEN 0 ELSE 1 END, a.ParkedUntil DESC
) x;

-- The overall score decays rather than subtracting, and that is deliberate. Subtracting hits zero
-- on any database with a few dozen real problems, and then it stops telling you anything: a
-- database with forty findings and one with four hundred both score nothing, when the difference
-- between them is the whole story. Decaying keeps the number meaningful at the bad end, which is
-- where it is most likely to be read.
DECLARE @Deduction decimal(10,2) = (
    SELECT ISNULL(SUM(CASE c.Class WHEN 'Action'  THEN f.Impact / 8.0
                                   WHEN 'Warning' THEN f.Impact / 30.0
                                   ELSE 0 END), 0)
    FROM #Finding f JOIN #Check c ON c.CheckCode = f.CheckCode
);
DECLARE @Score int = CAST(ROUND(100.0 * EXP(-CAST(@Deduction AS float) / 60.0), 0) AS int);
IF @Score < 1 SET @Score = 1;

-- A parked finding leaves the lists but NOT the score. If parking raised the score, the score
-- would measure how much had been acknowledged rather than how the database is built, and a bad
-- database could be made to look good without touching it. So the headline number counts
-- everything found, and the number below is offered alongside it, clearly labelled, for anyone
-- who wants to know what the work that is actually on the table would be worth.
DECLARE @ParkedCount int = (SELECT COUNT(*) FROM #Finding WHERE ParkedReason IS NOT NULL);
DECLARE @DeductionLive decimal(10,2) = (
    SELECT ISNULL(SUM(CASE c.Class WHEN 'Action'  THEN f.Impact / 8.0
                                   WHEN 'Warning' THEN f.Impact / 30.0
                                   ELSE 0 END), 0)
    FROM #Finding f JOIN #Check c ON c.CheckCode = f.CheckCode
    WHERE f.ParkedReason IS NULL
);
DECLARE @ScoreIfParked int = CAST(ROUND(100.0 * EXP(-CAST(@DeductionLive AS float) / 60.0), 0) AS int);
IF @ScoreIfParked < 1 SET @ScoreIfParked = 1;
DECLARE @Band nvarchar(30) =
    CASE WHEN @Score >= 85 THEN N'Good'
         WHEN @Score >= 70 THEN N'Fair'
         WHEN @Score >= 50 THEN N'Poor'
         ELSE N'Needs serious attention' END;

-- ========================================================= RESULT SET 1 =====

SELECT  [Health check]      = N'Azure SQL Database - database design review',
        [Database]          = DB_NAME(),
        [Server]            = @@SERVERNAME,
        [Platform]          = CASE WHEN @IsAzureDb = 1 THEN N'Azure SQL Database'
                                   ELSE N'NOT Azure (@RunAnyway was set) - Azure-only checks were skipped' END,
        [Service objective] = ISNULL(CAST(DATABASEPROPERTYEX(DB_NAME(), 'ServiceObjective') AS nvarchar(50)), N'(not applicable)'),
        [Compatibility]     = (SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID()),
        [Collation]         = CONVERT(nvarchar(128), DATABASEPROPERTYEX(DB_NAME(), 'Collation')),
        -- ISNULL because #Obj can legitimately be empty: a database whose every object is
        -- excluded, or one with no tables yet. SUM of nothing is NULL, not zero.
        [Size MB]           = (SELECT ISNULL(CAST(SUM(ReservedPages) * 8 / 1024.0 AS decimal(12,1)), 0.0) FROM #Obj),
        [Tables]            = (SELECT COUNT(*) FROM #Obj),
        [Columns]           = (SELECT COUNT(*) FROM #Col),
        [Indexes]           = (SELECT COUNT(*) FROM #Idx WHERE index_id > 0),
        [Mode]              = CASE WHEN @SampleData = 1
                                   THEN N'Metadata AND data sampling - application data WAS read'
                                   ELSE N'Metadata only - no application data was read' END,
        [Usage counters]    = @CounterNote,
        [Indexes measured]  = CAST(@PhysDone AS nvarchar(10)) + N' of ' + CAST(@PhysWanted AS nvarchar(10)) +
                              N' (' + @PhysicalStatsMode + N')',
        [Excluded]          = CAST((SELECT COUNT(*) FROM #Excluded) AS nvarchar(10)) +
                              N' object(s) deliberately not looked at' +
                              CASE WHEN (SELECT COUNT(*) FROM #Excluded) = 0 THEN N''
                                   ELSE N' - see the not-checked grid for what and why' END,
        [Score out of 100]  = @Score,
        [Band]              = @Band,
        [Deduction]         = @Deduction,
        [Findings]          = (SELECT COUNT(*) FROM #Finding WHERE ParkedReason IS NULL),
        [Parked]            = CASE WHEN @ParkedCount = 0 THEN N'none'
                                   ELSE CAST(@ParkedCount AS nvarchar(10)) +
                                        N' acknowledged, in grid 6 - still counted in the score above, ' +
                                        N'which would be ' + CAST(@ScoreIfParked AS nvarchar(10)) + N' without them' END,
        [Checks not run]    = (SELECT COUNT(*) FROM #NotChecked),
        [Run at UTC]        = @StartedAt,
        [Seconds]           = CAST(DATEDIFF(millisecond, @StartedAt, SYSUTCDATETIME()) / 1000.0 AS decimal(8,2)),
        [Note]              = N'Impact is how serious a finding is, out of 100, and does not vary ' +
                              N'with the size of the table - size orders findings that are equally ' +
                              N'serious, and is shown against each one. Score is 100 * EXP(-deduction ' +
                              N'/ 60), where each Action finding contributes its impact over 8 and ' +
                              N'each Warning its impact over 30. ' +
                              N'It summarises THESE checks and is not a verdict on the database: a ' +
                              N'high score does not mean there is nothing wrong, only that nothing ' +
                              N'here found it. Read grid 4 before trusting a good one.';

-- ========================================================= RESULT SET 2 =====

SELECT  [Category]       = c.Category,
        [Action]         = SUM(CASE WHEN c.Class = 'Action'  THEN 1 ELSE 0 END),
        [Warning]        = SUM(CASE WHEN c.Class = 'Warning' THEN 1 ELSE 0 END),
        [Info]           = SUM(CASE WHEN c.Class = 'Info'    THEN 1 ELSE 0 END),
        [Worst impact]   = MAX(f.Impact),
        [Total impact]   = SUM(f.Impact)
FROM #Finding f
JOIN #Check c ON c.CheckCode = f.CheckCode
WHERE f.ParkedReason IS NULL
GROUP BY c.Category
ORDER BY [Total impact] DESC;

-- ========================================================= RESULT SET 3 =====
-- The report. Worst first.

SELECT  [Impact]         = f.Impact,
        [Class]          = c.Class,
        [Confidence]     = c.Confidence,
        [Check]          = f.CheckCode,
        [Category]       = c.Category,
        [What]           = c.Title,
        [Object]         = f.ObjectName,
        [Rows]           = f.RowsForScale,
        [Detail]         = f.Detail,
        [Evidence]       = f.Evidence,
        [Recommendation] = f.Recommendation
FROM #Finding f
JOIN #Check c ON c.CheckCode = f.CheckCode
WHERE (@IncludeInfo = 1 OR c.Class <> 'Info')
  AND f.ParkedReason IS NULL
-- Seriousness ranks. Size orders what is equally serious, so the biggest table comes first among
-- a dozen findings of the same kind, without being allowed to outrank a more serious finding.
-- A finding with no table behind it - a database setting - sorts to the top of its band rather
-- than the bottom: it has no row count because it applies to everything, not because it is small.
ORDER BY f.Impact DESC,
         CASE c.Class WHEN 'Action' THEN 1 WHEN 'Warning' THEN 2 ELSE 3 END,
         CASE WHEN f.RowsForScale IS NULL THEN 0 ELSE 1 END, f.RowsForScale DESC,
         f.CheckCode, f.ObjectName;

-- ========================================================= RESULT SET 4 =====
-- A thin report must never be mistaken for a clean one.

SELECT  [Check] = n.CheckCode,
        [What]  = ISNULL(c.Title, N'(collecting the facts everything else needs)'),
        [Why it could not be checked] = n.Reason
FROM #NotChecked n
LEFT JOIN #Check c ON c.CheckCode = n.CheckCode
ORDER BY n.CheckCode;

-- ========================================================= RESULT SET 5 =====
-- Starting points, not instructions. Read every one before running it.

SELECT  [Impact]     = f.Impact,
        [Check]      = f.CheckCode,
        [Object]     = f.ObjectName,
        [Fix script] = f.FixScript,
        [Read this first] = N'Generated from metadata. Check it against the table, and the data, before you run it.'
FROM #Finding f
WHERE f.FixScript IS NOT NULL
  AND f.ParkedReason IS NULL
ORDER BY f.Impact DESC, CASE WHEN f.RowsForScale IS NULL THEN 0 ELSE 1 END, f.RowsForScale DESC, f.CheckCode, f.ObjectName;

-- ========================================================= RESULT SET 6 =====
-- What was found, read, agreed with and put off until a date. These are NOT hidden: they are here,
-- with the date they come back and the reason given, and they are still in the score above. A
-- review that quietly dropped them would be worth less than one that repeats itself.

SELECT  [Comes back]     = CASE WHEN f.ParkedUntil IS NULL THEN N'not until somebody removes the row'
                                        ELSE CONVERT(nvarchar(10), f.ParkedUntil, 23) END,
        [In]             = CASE WHEN f.ParkedUntil IS NULL THEN NULL
                                ELSE DATEDIFF(day, @AsAt, f.ParkedUntil) END,
        [Impact]         = f.Impact,
        [Class]          = c.Class,
        [Check]          = f.CheckCode,
        [What]           = c.Title,
        [Object]         = f.ObjectName,
        [Reason given]   = f.ParkedReason,
        [Detail]         = f.Detail
FROM #Finding f
JOIN #Check c ON c.CheckCode = f.CheckCode
WHERE f.ParkedReason IS NOT NULL
ORDER BY CASE WHEN f.ParkedUntil IS NULL THEN 1 ELSE 0 END, f.ParkedUntil, f.Impact DESC,
         CASE WHEN f.RowsForScale IS NULL THEN 0 ELSE 1 END, f.RowsForScale DESC;

-- ========================================================= RESULT SET 7 =====
-- The same findings as a document rather than a grid: one self-contained HTML file with no
-- external stylesheet, no script and no image, so it survives being e-mailed and opens anywhere.
-- It deliberately matches Get-AzureSqlDatabaseReport.ps1, because a client who receives both
-- should not be able to tell they were written at different times by different means.

IF @HtmlReport = 1
BEGIN
    -- Encoded once, here, rather than four times inside the string building below. There is no
    -- function to call: this script creates nothing permanent, so the REPLACE chain is written out.
    CREATE TABLE #Enc (
        FindingId int NOT NULL PRIMARY KEY,
        Impact int NOT NULL, RowsForScale bigint NULL,
        Class varchar(12) NOT NULL, Confidence varchar(8) NOT NULL,
        CheckCode varchar(12) NOT NULL, Category varchar(40) NOT NULL,
        Title nvarchar(400) NULL, ObjectName nvarchar(1200) NULL,
        Detail nvarchar(max) NULL, Evidence nvarchar(max) NULL,
        Recommendation nvarchar(max) NULL, FixScript nvarchar(max) NULL
    );

    INSERT #Enc (FindingId, Impact, RowsForScale, Class, Confidence, CheckCode, Category, Title, ObjectName,
                 Detail, Evidence, Recommendation, FixScript)
    SELECT f.FindingId, f.Impact, f.RowsForScale, c.Class, c.Confidence, f.CheckCode, c.Category,
           REPLACE(REPLACE(REPLACE(c.Title,            N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'),
           REPLACE(REPLACE(REPLACE(f.ObjectName,       N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'),
           REPLACE(REPLACE(REPLACE(f.Detail,           N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'),
           REPLACE(REPLACE(REPLACE(f.Evidence,         N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'),
           REPLACE(REPLACE(REPLACE(f.Recommendation,   N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'),
           REPLACE(REPLACE(REPLACE(f.FixScript,        N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;')
    FROM #Finding f
    JOIN #Check c ON c.CheckCode = f.CheckCode
    WHERE (@IncludeInfo = 1 OR c.Class <> 'Info')
      AND f.ParkedReason IS NULL;

    DECLARE @Band3 varchar(10) = CASE WHEN @Score >= 85 THEN 'green' WHEN @Score >= 70 THEN 'amber' ELSE 'red' END;
    DECLARE @Actions int  = (SELECT COUNT(*) FROM #Enc WHERE Class = 'Action');
    DECLARE @Warns int    = (SELECT COUNT(*) FROM #Enc WHERE Class = 'Warning');
    DECLARE @Infos int    = (SELECT COUNT(*) FROM #Enc WHERE Class = 'Info');
    DECLARE @NowText nvarchar(40) = CONVERT(nvarchar(20), @StartedAt, 120) + N' UTC';

    -- @H starts EMPTY and everything is appended to it. That is not a style choice. A chain of
    -- string literals is typed nvarchar(4000) however long it is, and assigning the result to an
    -- nvarchar(max) variable does not rescue it: the truncation has already happened. Building
    -- the first block as one big literal cut the document off mid-word at exactly 4,000
    -- characters and then appended the rest after the stump. Appending to a max variable makes
    -- every expression max, because one operand already is.

    -- ------------------------------------------------------------------ the house style ----
    -- The document is written once and the palette is swapped in, so a second brand is a list of
    -- colours rather than a second copy of the report. Everything that carries meaning - the
    -- findings, their wording, their order and the caveats - is the same in both.
    --
    -- The L&C values are their own published design tokens, read off www.landc.co.uk: plum
    -- #570554, fuschia #FF0096, putty #F5F2EB, black #191919, lavender grey #E8E8F7, forest
    -- #3B5249 and their error red #C62A15, with Poppins for body text. Three are derived rather
    -- than published, because the site has no token for them: the two muted greys and the amber,
    -- which has no equivalent at all in a palette with no warning state. Youth is their heading
    -- face and is licensed, so it is asked for first and falls back to Poppins, which is not.
    --
    -- No logo is embedded and nothing is fetched from their servers: the mark is set in type and
    -- the file stays self-contained. The L&C report carries no attribution at all - no supplier
    -- name, no contact address, no company registration - because it was paid for and is theirs
    -- to re-run and to file. The Molehill version keeps all of that, and is the default.
    DECLARE @cPaper     varchar(30), @cInk       varchar(30), @cOnInk   varchar(30),
            @cTag       varchar(30), @cHeroMuted varchar(30), @cAccent  varchar(30),
            @cOnAccent  varchar(30), @cCard      varchar(30), @cRule    varchar(30),
            @cText      varchar(30), @cMuted     varchar(30), @cDim     varchar(30),
            @cPreBg     varchar(30), @cRed       varchar(30), @cOnRed   varchar(30),
            @cAmber     varchar(30), @cOnAmber   varchar(30), @cGreen   varchar(30),
            @cOnGreen   varchar(30), @cRad       varchar(10), @cRadSm   varchar(10),
            @cFont      nvarchar(120), @cHeadFont nvarchar(120);
    DECLARE @BrandName nvarchar(200), @BrandTag nvarchar(400), @FootLead nvarchar(400),
            @FootTail  nvarchar(400), @FileLead nvarchar(60);

    IF @Brand = 'landc'
    BEGIN
        SELECT @cPaper = '#F5F2EB', @cInk    = '#570554', @cOnInk    = '#FFFFFF',
               @cTag   = '#FFBFE5', @cHeroMuted = '#D5C0D4',
               @cAccent= '#FF0096', @cOnAccent = '#191919',
               @cCard  = '#FFFFFF', @cRule   = '#E8E8F7', @cText     = '#191919',
               @cMuted = '#4A3A49', @cDim    = '#7A6B79', @cPreBg    = '#F7F2F6',
               @cRed   = '#C62A15', @cOnRed  = '#FFFFFF',
               @cAmber = '#E8A33D', @cOnAmber= '#191919',
               @cGreen = '#3B5249', @cOnGreen= '#FFFFFF',
               @cRad   = '14px',    @cRadSm  = '8px',
               @cFont  = N'Poppins,"Segoe UI",Arial,sans-serif',
               @cHeadFont = N'Youth,Poppins,"Segoe UI",Arial,sans-serif',
               @BrandName = N'L<span class="amp">&amp;</span>C',
               @BrandTag  = N'',
               @FootLead  = N'',
               @FootTail  = N'',
               @FileLead  = N'LandC-database-review-';
    END
    ELSE
    BEGIN
        SELECT @cPaper = '#F4F2F1', @cInk    = '#231F20', @cOnInk    = '#FFFFFF',
               @cTag   = '#44C8F5', @cHeroMuted = '#BFBBBA',
               @cAccent= '#44C8F5', @cOnAccent = '#231F20',
               @cCard  = '#FFFFFF', @cRule   = '#E2DEDD', @cText     = '#231F20',
               @cMuted = '#55504F', @cDim    = '#7A7473', @cPreBg    = '#F7F5F4',
               @cRed   = '#D64545', @cOnRed  = '#FFFFFF',
               @cAmber = '#F2A93B', @cOnAmber= '#231F20',
               @cGreen = '#3FA66B', @cOnGreen= '#FFFFFF',
               @cRad   = '0',       @cRadSm  = '0',
               @cFont  = N'"Segoe UI",Arial,sans-serif',
               @cHeadFont = N'"Segoe UI",Arial,sans-serif',
               @BrandName = N'Molehill Data Services',
               @BrandTag  = N'Catching molehills before they&#39;re mountains',
               @FootLead  = N'Molehill Data Services &#183; james.parry@molehilldataservices.com',
               @FootTail  = N' Molehill Data Services Ltd is a company registered in England and ' +
                            N'Wales, number 17219913.',
               @FileLead  = N'Molehill-database-review-';
    END

    -- Starts empty and is appended to, for the same reason @H is: a chain of string literals is
    -- typed nvarchar(4000) however long it is, and the truncation happens before the assignment.
    DECLARE @Css nvarchar(max) = N'';
    SET @Css = @Css + N'
body{margin:0;background:$paper$;font-family:$font$;color:$text$;font-size:14px;line-height:1.5}
.wrap{max-width:1040px;margin:0 auto;padding:24px}
.hero{background:$ink$;color:$onink$;padding:28px 32px;border-radius:$rad$}
.brand{font-family:$headfont$;font-size:28px;font-weight:700;letter-spacing:-0.01em}
.brand .amp{color:$tag$}
.tag{color:$tag$;font-size:14px}
.hero h1{font-family:$headfont$;font-size:20px;margin:20px 0 4px;font-weight:600}
.meta{color:$heromuted$;font-size:13px}
.rag{display:inline-block;margin-top:16px;padding:8px 16px;font-weight:700;font-size:15px;border-radius:$radsm$}
.rag-red{background:$red$;color:$onred$}.rag-amber{background:$amber$;color:$onamber$}.rag-green{background:$green$;color:$ongreen$}
h2{font-family:$headfont$;font-size:18px;border-bottom:3px solid $accent$;padding-bottom:6px;margin:34px 0 12px}
h3{font-size:15px;margin:26px 0 8px;color:$muted$;text-transform:uppercase;letter-spacing:.08em}
table{width:100%;border-collapse:collapse;background:$card$;font-size:13px;margin-bottom:10px}
th{background:$ink$;color:$onink$;text-align:left;padding:8px 10px;font-weight:600}
td{padding:7px 10px;border-bottom:1px solid $rule$;vertical-align:top}
td.num{text-align:right;white-space:nowrap}';
    SET @Css = @Css + N'
.f{background:$card$;border-left:5px solid $rule$;margin-bottom:12px;padding:12px 16px;border-radius:$rad$}
.f.action{border-left-color:$red$}.f.warning{border-left-color:$amber$}.f.info{border-left-color:$accent$}
.f .top{display:flex;flex-wrap:wrap;gap:10px;align-items:baseline}
.imp{display:inline-block;min-width:34px;text-align:center;font-weight:700;padding:2px 6px;background:$ink$;color:$onink$;border-radius:$radsm$}
.f.action .imp{background:$red$;color:$onred$}.f.warning .imp{background:$amber$;color:$onamber$}.f.info .imp{background:$accent$;color:$onaccent$}
.f .what{font-weight:700;font-size:15px}
.f .obj{font-family:Consolas,monospace;font-size:12.5px;color:$muted$;word-break:break-word}
.f .lbl{font-size:10.5px;letter-spacing:.12em;text-transform:uppercase;color:$dim$;font-weight:700;margin-top:10px}
.f p{margin:3px 0 0}
.f .ev{color:$muted$;font-size:12.5px}
.f pre{background:$prebg$;border:1px solid $rule$;padding:8px 10px;overflow-x:auto;font-size:12px;margin:4px 0 0;border-radius:$radsm$}
.note{color:$dim$;font-size:12px}
.caveat{background:$card$;border-left:5px solid $accent$;padding:12px 16px;margin-bottom:12px;border-radius:$rad$}
.foot{margin-top:40px;padding-top:12px;border-top:1px solid $rule$;color:$dim$;font-size:12px}
@media print{body{background:$card$}.wrap{max-width:none;padding:0}.f,.caveat{break-inside:avoid}}
';

    -- Every $on...$ token begins with a character the shorter token cannot match against, so the
    -- order of these is not load-bearing. Checked rather than assumed: $accent$ cannot match
    -- inside $onaccent$, because there is no dollar immediately before its "accent".
    SET @Css = REPLACE(@Css, N'$paper$',     @cPaper);
    SET @Css = REPLACE(@Css, N'$ink$',       @cInk);
    SET @Css = REPLACE(@Css, N'$onink$',     @cOnInk);
    SET @Css = REPLACE(@Css, N'$tag$',       @cTag);
    SET @Css = REPLACE(@Css, N'$heromuted$', @cHeroMuted);
    SET @Css = REPLACE(@Css, N'$accent$',    @cAccent);
    SET @Css = REPLACE(@Css, N'$onaccent$',  @cOnAccent);
    SET @Css = REPLACE(@Css, N'$card$',      @cCard);
    SET @Css = REPLACE(@Css, N'$rule$',      @cRule);
    SET @Css = REPLACE(@Css, N'$text$',      @cText);
    SET @Css = REPLACE(@Css, N'$muted$',     @cMuted);
    SET @Css = REPLACE(@Css, N'$dim$',       @cDim);
    SET @Css = REPLACE(@Css, N'$prebg$',     @cPreBg);
    SET @Css = REPLACE(@Css, N'$red$',       @cRed);
    SET @Css = REPLACE(@Css, N'$onred$',     @cOnRed);
    SET @Css = REPLACE(@Css, N'$amber$',     @cAmber);
    SET @Css = REPLACE(@Css, N'$onamber$',   @cOnAmber);
    SET @Css = REPLACE(@Css, N'$green$',     @cGreen);
    SET @Css = REPLACE(@Css, N'$ongreen$',   @cOnGreen);
    SET @Css = REPLACE(@Css, N'$radsm$',     @cRadSm);
    SET @Css = REPLACE(@Css, N'$rad$',       @cRad);
    SET @Css = REPLACE(@Css, N'$headfont$',  @cHeadFont);
    SET @Css = REPLACE(@Css, N'$font$',      @cFont);

    -- Anything left means a token was added above and not given a value, which would ship a
    -- stylesheet with "background:$paper$" in it and no obvious sign of why it looks wrong.
    IF @Css LIKE N'%$%'
    BEGIN
        RAISERROR(N'The report stylesheet still has an unresolved $token$ in it. A colour was added to the sheet without being added to the palette.', 16, 1);
        RETURN;
    END

    DECLARE @H nvarchar(max) = N'';
    SET @H = @H +
N'<!doctype html>
<html lang="en-GB"><head><meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Database design review - ' + REPLACE(DB_NAME(), N'&', N'&amp;') + N'</title><style>' + @Css + N'</style></head><body><div class="wrap">
<div class="hero">
  <div class="brand">' + @BrandName + N'</div>'
  + CASE WHEN @BrandTag = N'' THEN N'' ELSE N'
  <div class="tag">' + @BrandTag + N'</div>' END + N'
  <h1>Database design review: ' + REPLACE(DB_NAME(), N'&', N'&amp;') + N'</h1>
  <div class="meta">' + @NowText + N' &#183; '
  + CASE WHEN @IsAzureDb = 1 THEN N'Azure SQL Database' ELSE N'NOT Azure - Azure-only checks skipped' END
  + N' &#183; '
  + CASE WHEN @SampleData = 1 THEN N'metadata and data sampling' ELSE N'metadata only, no application data read' END
  + N'</div>
  <div class="rag rag-' + @Band3 + N'">' + CAST(@Score AS nvarchar(10)) + N' out of 100 &#8212; ' + @Band
  + N' &#183; ' + CAST(@Actions AS nvarchar(10)) + N' to act on, ' + CAST(@Warns AS nvarchar(10))
  + N' warning(s), ' + CAST(@Infos AS nvarchar(10)) + N' for information</div>'
  + CASE WHEN @ParkedCount = 0 THEN N'' ELSE
      N'
  <div class="meta">' + CAST(@ParkedCount AS nvarchar(10)) +
      N' further finding(s) acknowledged and parked, listed below. They are still counted in the ' +
      N'score above; without them it would be ' + CAST(@ScoreIfParked AS nvarchar(10)) + N'.</div>'
    END + N'
</div>

<h2>What was reviewed</h2>
<table>
<tr><th>Database</th><td>' + REPLACE(DB_NAME(), N'&', N'&amp;') + N'</td>
    <th>Tables</th><td class="num">' + FORMAT((SELECT COUNT(*) FROM #Obj), 'N0') + N'</td></tr>
<tr><th>Compatibility level</th><td>' + CAST((SELECT compatibility_level FROM sys.databases WHERE database_id = DB_ID()) AS nvarchar(10)) + N'</td>
    <th>Columns</th><td class="num">' + FORMAT((SELECT COUNT(*) FROM #Col), 'N0') + N'</td></tr>
<tr><th>Collation</th><td>' + ISNULL(@DbCollation, N'(unknown)') + N'</td>
    <th>Indexes</th><td class="num">' + FORMAT((SELECT COUNT(*) FROM #Idx WHERE index_id > 0), 'N0') + N'</td></tr>
<tr><th>Service objective</th><td>' + ISNULL(CAST(DATABASEPROPERTYEX(DB_NAME(), 'ServiceObjective') AS nvarchar(50)), N'(not applicable)') + N'</td>
    <th>Size</th><td class="num">' + FORMAT((SELECT ISNULL(SUM(ReservedPages), 0) * 8 / 1024.0 FROM #Obj), 'N1') + N' MB</td></tr>
<tr><th>Indexes measured</th><td>' + CAST(@PhysDone AS nvarchar(10)) + N' of ' + CAST(@PhysWanted AS nvarchar(10)) + N'</td>
    <th>Checks not run</th><td class="num">' + CAST((SELECT COUNT(*) FROM #NotChecked) AS nvarchar(10)) + N'</td></tr>
</table>
<p class="note">The score is a summary of these checks and not a verdict on the database. A high score
means nothing here found a problem, which is not the same as there being none. The list of checks
that could not be run is near the end and is worth reading before trusting a short report.</p>

<h2>Where the problems are</h2>
<table><tr><th>Area</th><th class="num">To act on</th><th class="num">Warnings</th><th class="num">Information</th><th class="num">Worst</th></tr>';

    SET @H = @H + ISNULL((
        SELECT STRING_AGG(CAST(
            N'<tr><td>' + x.Category + N'</td><td class="num">' + CAST(x.A AS nvarchar(10)) +
            N'</td><td class="num">' + CAST(x.W AS nvarchar(10)) +
            N'</td><td class="num">' + CAST(x.I AS nvarchar(10)) +
            N'</td><td class="num">' + CAST(x.Worst AS nvarchar(10)) + N'</td></tr>' AS nvarchar(max)), N'')
            WITHIN GROUP (ORDER BY x.Total DESC)
        FROM (SELECT Category,
                     A = SUM(CASE WHEN Class = 'Action' THEN 1 ELSE 0 END),
                     W = SUM(CASE WHEN Class = 'Warning' THEN 1 ELSE 0 END),
                     I = SUM(CASE WHEN Class = 'Info' THEN 1 ELSE 0 END),
                     Worst = MAX(Impact), Total = SUM(Impact)
              FROM #Enc GROUP BY Category) x
    ), N'<tr><td colspan="5">Nothing found.</td></tr>');

    SET @H = @H + N'</table>

<h2>Findings</h2>
<p class="note">Worst first. <b>Impact</b> is how serious the finding is, out of 100, and nothing
else: it does not vary with how big the table is. Where findings are equally serious the larger
table is listed first, and the row count is shown against each one so you can see it rather than
have it quietly fold into the number. <b>Act on</b> means it is costing something now;
<b>warning</b> means it probably wants fixing but needs a judgement; <b>information</b> implies no
action. <b>Confidence</b> is separate, and says how far that particular check can be trusted on its
own evidence.</p>';

    SET @H = @H + ISNULL((
        SELECT STRING_AGG(CAST(
            N'<div class="f ' + LOWER(e.Class) + N'"><div class="top">' +
            N'<span class="imp">' + CAST(e.Impact AS nvarchar(10)) + N'</span>' +
            N'<span class="what">' + e.Title + N'</span>' +
            N'<span class="note">' + e.CheckCode + N' &#183; ' + e.Category +
            N' &#183; ' + CASE e.Class WHEN 'Action' THEN N'act on' WHEN 'Warning' THEN N'warning' ELSE N'information' END +
            N' &#183; ' + LOWER(e.Confidence) + N' confidence</span></div>' +
            ISNULL(N'<div class="obj">' + e.ObjectName +
                   ISNULL(N' <span class="note">' + FORMAT(e.RowsForScale, 'N0') +
                          CASE WHEN e.RowsForScale = 1 THEN N' row</span>' ELSE N' rows</span>' END, N'') +
                   N'</div>', N'') +
            ISNULL(N'<p>' + e.Detail + N'</p>', N'') +
            ISNULL(N'<div class="lbl">Evidence</div><p class="ev">' + e.Evidence + N'</p>', N'') +
            ISNULL(N'<div class="lbl">What to do</div><p>' + e.Recommendation + N'</p>', N'') +
            ISNULL(N'<div class="lbl">Suggested statement, to read before running</div><pre>' + e.FixScript + N'</pre>', N'') +
            N'</div>' AS nvarchar(max)), N'')
            WITHIN GROUP (ORDER BY e.Impact DESC, e.Class, CASE WHEN e.RowsForScale IS NULL THEN 0 ELSE 1 END, e.RowsForScale DESC, e.CheckCode, e.ObjectName)
        FROM #Enc e
    ), N'<p>No findings.</p>');

    IF @ParkedCount > 0
    BEGIN
        SET @H = @H + N'

<h2>Known about, and parked</h2>
<p class="note">These were found, read and acknowledged, with a date to look at them again. They are
left out of the list above so it stays about what is outstanding, and they are kept here so that
nothing quietly disappears. All of them are still counted in the score.</p>
<table><tr><th>Comes back</th><th>Check</th><th>Object</th><th>Why it was parked</th></tr>';

        SET @H = @H + ISNULL((
            SELECT STRING_AGG(CAST(
                N'<tr><td>' + CASE WHEN f.ParkedUntil IS NULL THEN N'no date set'
                                        ELSE CONVERT(nvarchar(10), f.ParkedUntil, 23) END +
                N'</td><td class="obj">' + f.CheckCode +
                N'</td><td class="obj">' + ISNULL(REPLACE(REPLACE(REPLACE(f.ObjectName, N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), N'(whole database)') +
                N'</td><td>' + REPLACE(REPLACE(REPLACE(f.ParkedReason, N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;') +
                N'</td></tr>' AS nvarchar(max)), N'')
                WITHIN GROUP (ORDER BY CASE WHEN f.ParkedUntil IS NULL THEN 1 ELSE 0 END, f.ParkedUntil, f.CheckCode)
            FROM #Finding f
            WHERE f.ParkedReason IS NOT NULL
        ), N'') + N'</table>';
    END

    SET @H = @H + N'

<h2>What could not be checked</h2>
<p class="note">A short report is not the same as a clean database. Everything below was skipped,
and why.</p>';

    SET @H = @H + ISNULL((
        SELECT N'<table><tr><th>Check</th><th>Why it was skipped</th></tr>' + STRING_AGG(CAST(
            N'<tr><td class="obj">' + n.CheckCode + N'</td><td>' +
            REPLACE(REPLACE(REPLACE(n.Reason, N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;') +
            N'</td></tr>' AS nvarchar(max)), N'') WITHIN GROUP (ORDER BY n.CheckCode) + N'</table>'
        FROM #NotChecked n
    ), N'<p>Nothing. Every check ran.</p>');

    SET @H = @H + N'

<h2>How to read this</h2>
<div class="caveat"><b>Index usage counters reset when the database comes online</b>, and on Azure SQL
Database that includes a failover or a change of service tier, neither of which anybody necessarily
noticed. Anything here about an index never being read means never since that reset, and the report
says when it was. Below a week, those checks decline to make the claim at all.</div>
<div class="caveat"><b>Missing index suggestions are suggestions.</b> SQL Server records what would
have helped one query shape. It does not know what indexes already exist, never counts the cost of
maintaining what it asks for, and makes no attempt to combine its own suggestions. Acting on them
unread is how a table ends up with nineteen indexes.</div>
<div class="caveat"><b>The code findings are read from the text of the module.</b> A SELECT * inside a
comment reads the same as a real one. Those checks are marked at lower confidence for that reason,
and anything that could be read from the catalog instead of from text was.</div>
<div class="caveat"><b>Nothing here was changed.</b> This review creates nothing, alters nothing and
runs nothing it suggests. Where a statement is shown, it is a starting point for your own staff to
read, test and decide on.</div>

<div class="foot">' + CASE WHEN @FootLead = N'' THEN N'' ELSE @FootLead + N'<br />' END + N'
Database design review of ' + REPLACE(DB_NAME(), N'&', N'&amp;') + N', ' + @NowText + N'.' +
@FootTail + N'</div>
</div></body></html>';

    -- One NULL anywhere in that concatenation makes the whole document NULL, and a 200 KB
    -- report becomes an empty cell with nothing to say which expression did it. An empty
    -- #Obj did exactly that once. Cheaper to say so here than to find it in a client's inbox.
    IF @H IS NULL
        SET @H = N'<!doctype html><html lang="en-GB"><head><meta charset="utf-8" />' +
                 N'<title>Database design review</title></head><body>' +
                 N'<h1>The report could not be built</h1><p>Something in this script produced NULL ' +
                 N'while the document was being assembled, which discards all of it. The findings ' +
                 N'themselves are intact in the result grids. ' +
                 CASE WHEN @Brand = 'landc' THEN N'The' ELSE
                      N'Please send this line to Molehill Data Services: the' END +
                 N' review of ' + ISNULL(DB_NAME(), N'(unknown)') + N' built a NULL report.' +
                 N'</p></body></html>';

    SELECT  [HTML report]  = @H,
            [Characters]   = LEN(@H),
            [Save it as]   = @FileLead + REPLACE(DB_NAME(), N' ', N'-') + N'-' +
                             CONVERT(nvarchar(10), @StartedAt, 23) + N'.html',
            [If it looks truncated] = N'SSMS cuts a grid cell at 65,535 characters by default. Raise it under ' +
                             N'Tools > Options > Query Results > SQL Server > Results to Grid, then open a NEW ' +
                             N'query window, or use Tools\Save-HealthCheckReport.ps1 which writes the file for you.';
END

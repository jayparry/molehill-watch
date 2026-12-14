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

 WHAT IT NEEDS
   VIEW DATABASE STATE and VIEW DEFINITION in this database. That is all, and
   it is what Docs\Health-Check-Permissions.md already asks for on Azure.
   Nothing here needs SELECT on an application table unless you deliberately
   turn @SampleData on, which is off by default and says so in grid 1.

 WHAT IT READS
   Catalog views (sys.tables, sys.columns, sys.indexes and their relatives)
   and the index DMVs. No application data in the default mode.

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

IF DB_NAME() IN (N'master', N'tempdb', N'model', N'msdb')
BEGIN
    PRINT N'';
    PRINT N'  Connect to the database you want reviewed, not ' + DB_NAME() + N'.';
    PRINT N'';
    RETURN;
END

DECLARE @StartedAt datetime2(3) = SYSUTCDATETIME();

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
 ('STR-014', 'Structure', N'Clustered index is not unique',                5.0, 'Info',    'High');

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
    Impact         int           NULL       -- filled in by the scoring pass
);

CREATE TABLE #NotChecked (
    CheckCode varchar(12)   NOT NULL,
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
    PRIMARY KEY (object_id, column_id)
);

CREATE TABLE #Idx (
    object_id       int           NOT NULL,
    index_id        int           NOT NULL,
    IndexName       sysname       NULL,
    type_desc       nvarchar(60)  NOT NULL,
    is_unique       bit           NOT NULL,
    is_primary_key  bit           NOT NULL,
    is_disabled     bit           NOT NULL,
    fill_factor     tinyint       NOT NULL,
    has_filter      bit           NOT NULL,
    KeyColumns      nvarchar(max) NULL,
    IncludedColumns nvarchar(max) NULL,
    KeyColumnIds    varchar(max)  NULL,     -- '3,7,' - used for prefix matching
    KeyBytes        int           NULL,
    PRIMARY KEY (object_id, index_id)
);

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
      AND t.type = 'U';
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason)
    VALUES ('(tables)', N'The table list could not be read, so almost nothing below ran: ' + ERROR_MESSAGE());
END CATCH

BEGIN TRY
    INSERT #Col (object_id, column_id, ColumnName, TypeName, max_length, [precision], scale,
                 is_nullable, collation_name, is_identity, is_computed, is_user_type)
    SELECT c.object_id, c.column_id, c.name, ty.name, c.max_length, c.precision, c.scale,
           c.is_nullable, c.collation_name, c.is_identity, c.is_computed, ty.is_user_defined
    FROM sys.columns c
    JOIN sys.types ty ON ty.user_type_id = c.user_type_id
    WHERE EXISTS (SELECT 1 FROM #Obj o WHERE o.object_id = c.object_id);
END TRY
BEGIN CATCH
    INSERT #NotChecked (CheckCode, Reason) VALUES ('(columns)', N'Columns could not be read: ' + ERROR_MESSAGE());
END CATCH

BEGIN TRY
    INSERT #Idx (object_id, index_id, IndexName, type_desc, is_unique, is_primary_key,
                 is_disabled, fill_factor, has_filter, KeyColumns, IncludedColumns,
                 KeyColumnIds, KeyBytes)
    SELECT i.object_id, i.index_id, i.name, i.type_desc, i.is_unique, i.is_primary_key,
           i.is_disabled, i.fill_factor, i.has_filter,
           k.KeyColumns, inc.IncludedColumns, k.KeyColumnIds, k.KeyBytes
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
        SELECT IncludedColumns = STRING_AGG(c.ColumnName, N', ') WITHIN GROUP (ORDER BY ic.index_column_id)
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
           N'. Roughly ' + FORMAT(CAST(ti.ClusterKeyBytes AS bigint) * o.[Rows] * ti.NcCount / 1048576.0, 'N0') +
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

-- ============================================================== SCORING =====
-- Impact is not the same thing as how bad the check is. The same mistake on a 200-row lookup table
-- and on a 90-million-row table is not the same problem, so weight is scaled by the size of what it
-- was found on. A finding with no table behind it (a database setting, say) stays at full weight.
--
--   Impact = BaseWeight * 10 * Scale,  clamped to 1..100
--   Scale  = 0.3 + 0.7 * (LOG10(rows + 10) / 8.0),  clamped to 0.3..1.0

UPDATE f
SET Impact = CASE WHEN v.Raw < 1   THEN 1
                  WHEN v.Raw > 100 THEN 100
                  ELSE CAST(ROUND(v.Raw, 0) AS int) END
FROM #Finding f
JOIN #Check c ON c.CheckCode = f.CheckCode
CROSS APPLY (SELECT Unclamped = 0.3 + 0.7 * (LOG10(CAST(ISNULL(f.RowsForScale, 0) AS float) + 10.0) / 8.0)) u
CROSS APPLY (SELECT Scale = CASE WHEN f.RowsForScale IS NULL THEN 1.0
                                 WHEN u.Unclamped > 1.0 THEN 1.0
                                 WHEN u.Unclamped < 0.3 THEN 0.3
                                 ELSE u.Unclamped END) s
CROSS APPLY (SELECT Raw = CAST(c.BaseWeight AS float) * 10.0 * s.Scale) v;

DECLARE @Deduction decimal(10,2) = (
    SELECT ISNULL(SUM(CASE c.Class WHEN 'Action'  THEN f.Impact / 8.0
                                   WHEN 'Warning' THEN f.Impact / 30.0
                                   ELSE 0 END), 0)
    FROM #Finding f JOIN #Check c ON c.CheckCode = f.CheckCode
);
DECLARE @Score int = CASE WHEN @Deduction >= 100 THEN 0 ELSE CAST(ROUND(100 - @Deduction, 0) AS int) END;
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
        [Size MB]           = (SELECT CAST(SUM(ReservedPages) * 8 / 1024.0 AS decimal(12,1)) FROM #Obj),
        [Tables]            = (SELECT COUNT(*) FROM #Obj),
        [Columns]           = (SELECT COUNT(*) FROM #Col),
        [Indexes]           = (SELECT COUNT(*) FROM #Idx WHERE index_id > 0),
        [Mode]              = CASE WHEN @SampleData = 1
                                   THEN N'Metadata AND data sampling - application data WAS read'
                                   ELSE N'Metadata only - no application data was read' END,
        [Score out of 100]  = @Score,
        [Band]              = @Band,
        [Deduction]         = @Deduction,
        [Findings]          = (SELECT COUNT(*) FROM #Finding),
        [Checks not run]    = (SELECT COUNT(*) FROM #NotChecked),
        [Run at UTC]        = @StartedAt,
        [Seconds]           = CAST(DATEDIFF(millisecond, @StartedAt, SYSUTCDATETIME()) / 1000.0 AS decimal(8,2)),
        [Note]              = N'The score summarises THESE checks. It is not a verdict on the database, and a high score does not mean there is nothing wrong.';

-- ========================================================= RESULT SET 2 =====

SELECT  [Category]       = c.Category,
        [Action]         = SUM(CASE WHEN c.Class = 'Action'  THEN 1 ELSE 0 END),
        [Warning]        = SUM(CASE WHEN c.Class = 'Warning' THEN 1 ELSE 0 END),
        [Info]           = SUM(CASE WHEN c.Class = 'Info'    THEN 1 ELSE 0 END),
        [Worst impact]   = MAX(f.Impact),
        [Total impact]   = SUM(f.Impact)
FROM #Finding f
JOIN #Check c ON c.CheckCode = f.CheckCode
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
        [Detail]         = f.Detail,
        [Evidence]       = f.Evidence,
        [Recommendation] = f.Recommendation
FROM #Finding f
JOIN #Check c ON c.CheckCode = f.CheckCode
WHERE (@IncludeInfo = 1 OR c.Class <> 'Info')
ORDER BY f.Impact DESC,
         CASE c.Class WHEN 'Action' THEN 1 WHEN 'Warning' THEN 2 ELSE 3 END,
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
ORDER BY f.Impact DESC, f.CheckCode, f.ObjectName;

/*
===============================================================================
 Molehill Data Services - health check fixture database
 A database that is wrong on purpose                           Version 0.1.0
-------------------------------------------------------------------------------
 Builds MolehillHealthCheckFixture: a small database containing one known
 instance of every fault Client\AzureSqlDatabaseHealthCheck.sql looks for.

 It exists so the health check can be tested properly. "I ran it and it found
 some things" is not a test. This gives a known answer to compare against, so
 a check that silently stops firing is caught rather than assumed to be fine.

 Every object below is commented with the check code it is there to trigger.
 dbo.Control is the opposite case: a correctly built table that must produce
 NO findings at all. A health check that cries wolf is worse than none.

 DESTRUCTIVE, and deliberately so: it drops and recreates the fixture database
 every time, so the starting point is always the same. It touches nothing else
 and refuses to run against a database with any other name.

   sqlcmd -S localhost -E -i Tools\Build-HealthCheckFixture.sql

 Takes a few seconds. Safe to re-run.
===============================================================================
*/

USE master;
GO

IF DB_ID('MolehillHealthCheckFixture') IS NOT NULL
BEGIN
    ALTER DATABASE MolehillHealthCheckFixture SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE MolehillHealthCheckFixture;
END
GO

CREATE DATABASE MolehillHealthCheckFixture;
GO
ALTER DATABASE MolehillHealthCheckFixture SET RECOVERY SIMPLE;
GO

USE MolehillHealthCheckFixture;
GO

-- ---------------------------------------------------------------------------
-- The control. Correctly built, big enough that no size gate excuses it.
-- Expected findings: NONE. Anything reported against this table is a bug in
-- the check that reported it.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.Control (
    ControlId   int IDENTITY(1,1) NOT NULL CONSTRAINT PK_Control PRIMARY KEY CLUSTERED,
    Name        nvarchar(100) NOT NULL,
    CreatedUtc  datetime2(3)  NOT NULL CONSTRAINT DF_Control_CreatedUtc DEFAULT (SYSUTCDATETIME())
);
GO
INSERT dbo.Control (Name)
SELECT TOP (2000) LEFT(REPLICATE(a.name + N'-', 30), 100)
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- A correctly built child of it: foreign key present, trusted, and indexed.
CREATE TABLE dbo.ControlChild (
    ControlChildId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_ControlChild PRIMARY KEY CLUSTERED,
    ControlId      int NOT NULL,
    Amount         decimal(10,2) NOT NULL,
    CONSTRAINT FK_ControlChild_Control FOREIGN KEY (ControlId) REFERENCES dbo.Control (ControlId),
    CONSTRAINT CK_ControlChild_Amount CHECK (Amount >= 0)
);
GO
CREATE NONCLUSTERED INDEX IX_ControlChild_ControlId ON dbo.ControlChild (ControlId);
GO
INSERT dbo.ControlChild (ControlId, Amount)
SELECT TOP (2000) c.ControlId, 1.00 FROM dbo.Control c;
GO

-- ---------------------------------------------------------------------------
-- STR-001  Heap carrying nonclustered indexes.
-- The primary key is deliberately NONCLUSTERED, so the table is still a heap
-- but STR-003 (no primary key) has nothing to say about it.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.HeapWithIndexes (
    HeapId   int IDENTITY(1,1) NOT NULL CONSTRAINT PK_HeapWithIndexes PRIMARY KEY NONCLUSTERED,
    Code     varchar(20) NOT NULL,
    Payload  nvarchar(200) NULL
);
GO
CREATE NONCLUSTERED INDEX IX_HeapWithIndexes_Code ON dbo.HeapWithIndexes (Code);
GO
INSERT dbo.HeapWithIndexes (Code, Payload)
SELECT TOP (2000) LEFT(a.name, 20), LEFT(a.name, 200) FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- STR-002  Heap with no indexes at all (and STR-003, since it has no key).
-- Needs to be over @MinRows or the check correctly ignores it.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.StagingHeap (
    LoadedUtc datetime2(3) NOT NULL,
    RawLine   nvarchar(400) NULL
);
GO
INSERT dbo.StagingHeap (LoadedUtc, RawLine)
SELECT TOP (1500) SYSUTCDATETIME(), LEFT(a.name, 400) FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- STR-003  No primary key. The clustered index is UNIQUE so that STR-014 is
-- not also triggered here: one fault per table wherever it can be arranged.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.NoPrimaryKey (
    RowId  int NOT NULL,
    Note   nvarchar(100) NULL
);
GO
CREATE UNIQUE CLUSTERED INDEX CIX_NoPrimaryKey ON dbo.NoPrimaryKey (RowId);
GO

-- ---------------------------------------------------------------------------
-- STR-004  Untrusted foreign key, and STR-005 untrusted check constraint.
-- WITH NOCHECK is how both get into this state in the wild: a bulk load that
-- someone did not want validated.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.ChildUntrusted (
    ChildUntrustedId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_ChildUntrusted PRIMARY KEY CLUSTERED,
    ControlId        int NOT NULL,
    Quantity         int NOT NULL
);
GO
CREATE NONCLUSTERED INDEX IX_ChildUntrusted_ControlId ON dbo.ChildUntrusted (ControlId);
GO
ALTER TABLE dbo.ChildUntrusted WITH NOCHECK
    ADD CONSTRAINT FK_ChildUntrusted_Control FOREIGN KEY (ControlId) REFERENCES dbo.Control (ControlId);
GO
ALTER TABLE dbo.ChildUntrusted WITH NOCHECK
    ADD CONSTRAINT CK_ChildUntrusted_Quantity CHECK (Quantity > 0);
GO

-- ---------------------------------------------------------------------------
-- STR-006  Disabled foreign key, and STR-007 disabled check constraint.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.ChildDisabled (
    ChildDisabledId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_ChildDisabled PRIMARY KEY CLUSTERED,
    ControlId       int NOT NULL,
    Quantity        int NOT NULL,
    CONSTRAINT FK_ChildDisabled_Control FOREIGN KEY (ControlId) REFERENCES dbo.Control (ControlId),
    CONSTRAINT CK_ChildDisabled_Quantity CHECK (Quantity > 0)
);
GO
CREATE NONCLUSTERED INDEX IX_ChildDisabled_ControlId ON dbo.ChildDisabled (ControlId);
GO
ALTER TABLE dbo.ChildDisabled NOCHECK CONSTRAINT FK_ChildDisabled_Control;
ALTER TABLE dbo.ChildDisabled NOCHECK CONSTRAINT CK_ChildDisabled_Quantity;
GO

-- ---------------------------------------------------------------------------
-- STR-008  Disabled trigger. On a table of its own: hanging it on dbo.Control
-- would make the control table produce a finding, which is exactly what the
-- control table is there to prove does not happen.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.HasDisabledTrigger (
    HasDisabledTriggerId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_HasDisabledTrigger PRIMARY KEY CLUSTERED,
    Note                 nvarchar(100) NULL
);
GO
CREATE TRIGGER dbo.TR_HasDisabledTrigger_Audit ON dbo.HasDisabledTrigger AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    -- deliberately does nothing: the point is that it is switched off
    RETURN;
END
GO
DISABLE TRIGGER dbo.TR_HasDisabledTrigger_Audit ON dbo.HasDisabledTrigger;
GO

-- ---------------------------------------------------------------------------
-- STR-009  Disabled index. The classic: disabled for a load, never rebuilt.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.HasDisabledIndex (
    HasDisabledIndexId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_HasDisabledIndex PRIMARY KEY CLUSTERED,
    Lookup             varchar(50) NOT NULL
);
GO
CREATE NONCLUSTERED INDEX IX_HasDisabledIndex_Lookup ON dbo.HasDisabledIndex (Lookup);
GO
ALTER INDEX IX_HasDisabledIndex_Lookup ON dbo.HasDisabledIndex DISABLE;
GO

-- ---------------------------------------------------------------------------
-- STR-010  Foreign key with no supporting index on the child side, on a table
-- big enough for it to matter.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.OrderLineNoFkIndex (
    OrderLineId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_OrderLineNoFkIndex PRIMARY KEY CLUSTERED,
    ControlId   int NOT NULL,
    LineTotal   decimal(10,2) NOT NULL,
    CONSTRAINT FK_OrderLineNoFkIndex_Control FOREIGN KEY (ControlId) REFERENCES dbo.Control (ControlId)
);
GO
INSERT dbo.OrderLineNoFkIndex (ControlId, LineTotal)
SELECT TOP (2000) c.ControlId, 9.99 FROM dbo.Control c;
GO

-- ---------------------------------------------------------------------------
-- STR-011  Identity column nearly out of room. 2,000,000,000 of a possible
-- 2,147,483,647 is 93% gone, which is an outage with a date on it.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.RunningOutOfInts (
    RunningOutId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_RunningOutOfInts PRIMARY KEY CLUSTERED,
    Note         nvarchar(50) NULL
);
GO
DBCC CHECKIDENT ('dbo.RunningOutOfInts', RESEED, 2000000000) WITH NO_INFOMSGS;
GO
INSERT dbo.RunningOutOfInts (Note) VALUES (N'the next one is 2,000,000,001');
GO

-- ---------------------------------------------------------------------------
-- STR-012  Sequence nearly out of room, and not set to cycle.
-- ---------------------------------------------------------------------------
CREATE SEQUENCE dbo.SeqNearlyDone AS int START WITH 950 INCREMENT BY 1 MINVALUE 1 MAXVALUE 1000 NO CYCLE;
GO

-- ---------------------------------------------------------------------------
-- STR-013  Wide clustering key copied into every nonclustered index.
-- 10 + 10 + 4 = 24 bytes, against two nonclustered indexes, over 2000 rows.
-- Declared UNIQUE so that STR-014 does not also fire on it.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.WideClusterKey (
    RegionCode   char(10) NOT NULL,
    BranchCode   char(10) NOT NULL,
    SequenceNo   int      NOT NULL,
    Description  nvarchar(200) NULL,
    Amount       decimal(10,2) NULL
);
GO
CREATE UNIQUE CLUSTERED INDEX CIX_WideClusterKey ON dbo.WideClusterKey (RegionCode, BranchCode, SequenceNo);
CREATE NONCLUSTERED INDEX IX_WideClusterKey_Description ON dbo.WideClusterKey (Description);
CREATE NONCLUSTERED INDEX IX_WideClusterKey_Amount ON dbo.WideClusterKey (Amount);
GO
INSERT dbo.WideClusterKey (RegionCode, BranchCode, SequenceNo, Description, Amount)
SELECT TOP (2000) 'REGION', 'BRANCH', ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), LEFT(a.name, 200), 1.00
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- STR-014  Clustered index that is not unique, so every duplicate key value
-- quietly carries a 4-byte uniquifier.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.NonUniqueCluster (
    GroupId  int NOT NULL,
    Detail   nvarchar(100) NULL
);
GO
CREATE CLUSTERED INDEX CIX_NonUniqueCluster ON dbo.NonUniqueCluster (GroupId);
GO
INSERT dbo.NonUniqueCluster (GroupId, Detail)
SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 20, LEFT(a.name, 100)
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- IDX-001  Two indexes that are the same index: same keys in the same order,
-- same INCLUDE list. Both maintained on every write, only one ever usable.
-- IDX-002  And a third whose key is the leading column of the other two, so
-- it is redundant: anything it can answer, they can answer.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.DuplicateIndexes (
    DuplicateIndexId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_DuplicateIndexes PRIMARY KEY CLUSTERED,
    CustomerId       int NOT NULL,
    OrderDate        date NOT NULL,
    Status           varchar(20) NOT NULL,
    Total            decimal(10,2) NOT NULL
);
GO
CREATE NONCLUSTERED INDEX IX_DuplicateIndexes_A ON dbo.DuplicateIndexes (CustomerId, OrderDate) INCLUDE (Total);
CREATE NONCLUSTERED INDEX IX_DuplicateIndexes_B ON dbo.DuplicateIndexes (CustomerId, OrderDate) INCLUDE (Total);
CREATE NONCLUSTERED INDEX IX_DuplicateIndexes_Prefix ON dbo.DuplicateIndexes (CustomerId);
GO
INSERT dbo.DuplicateIndexes (CustomerId, OrderDate, Status, Total)
SELECT TOP (2000) ABS(CHECKSUM(NEWID())) % 500, '2026-01-01', 'Open', 1.00
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- IDX-003  An index that is written to on every insert and never read.
-- IDX-007  ...and one with an INCLUDE list wide enough to be a second copy of
-- the table.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.UnusedIndexes (
    UnusedIndexId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_UnusedIndexes PRIMARY KEY CLUSTERED,
    ColA varchar(50) NOT NULL, ColB varchar(50) NOT NULL, ColC varchar(50) NOT NULL,
    ColD varchar(50) NOT NULL, ColE varchar(50) NOT NULL, ColF varchar(50) NOT NULL,
    ColG varchar(50) NOT NULL, ColH varchar(50) NOT NULL, ColI varchar(50) NOT NULL
);
GO
CREATE NONCLUSTERED INDEX IX_UnusedIndexes_NeverRead ON dbo.UnusedIndexes (ColA);
CREATE NONCLUSTERED INDEX IX_UnusedIndexes_WideInclude ON dbo.UnusedIndexes (ColB)
    INCLUDE (ColC, ColD, ColE, ColF, ColG, ColH, ColI, ColA);
GO
INSERT dbo.UnusedIndexes (ColA, ColB, ColC, ColD, ColE, ColF, ColG, ColH, ColI)
SELECT TOP (2000) 'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'i'
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- IDX-006  A table carrying a lot of indexes, every one maintained on every
-- write.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.OverIndexed (
    OverIndexedId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_OverIndexed PRIMARY KEY CLUSTERED,
    C1 int NOT NULL, C2 int NOT NULL, C3 int NOT NULL, C4 int NOT NULL, C5 int NOT NULL,
    C6 int NOT NULL, C7 int NOT NULL, C8 int NOT NULL, C9 int NOT NULL
);
GO
CREATE NONCLUSTERED INDEX IX_OverIndexed_C1 ON dbo.OverIndexed (C1);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C2 ON dbo.OverIndexed (C2);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C3 ON dbo.OverIndexed (C3);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C4 ON dbo.OverIndexed (C4);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C5 ON dbo.OverIndexed (C5);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C6 ON dbo.OverIndexed (C6);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C7 ON dbo.OverIndexed (C7);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C8 ON dbo.OverIndexed (C8);
CREATE NONCLUSTERED INDEX IX_OverIndexed_C9 ON dbo.OverIndexed (C9);
GO
INSERT dbo.OverIndexed (C1, C2, C3, C4, C5, C6, C7, C8, C9)
SELECT TOP (2000) 1, 2, 3, 4, 5, 6, 7, 8, 9 FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- IDX-008  Database Engine Tuning Advisor output, applied and never cleaned up.
-- The name is the giveaway and nothing else is.
-- ---------------------------------------------------------------------------
CREATE NONCLUSTERED INDEX [_dta_index_OverIndexed_5_1234567__K2_K3] ON dbo.OverIndexed (C1, C2);
GO

-- ---------------------------------------------------------------------------
-- IDX-009  A fill factor giving away a fifth of every page on an index that
-- never splits, because nothing is ever inserted into the middle of it.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.WastefulFillFactor (
    WastefulId int IDENTITY(1,1) NOT NULL,
    Payload    char(200) NOT NULL
);
GO
CREATE UNIQUE CLUSTERED INDEX CIX_WastefulFillFactor ON dbo.WastefulFillFactor (WastefulId) WITH (FILLFACTOR = 60);
GO
INSERT dbo.WastefulFillFactor (Payload)
SELECT TOP (20000) 'x' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- IDX-010  An index splitting pages hard: a random GUID clustered key with no
-- free space in any page to absorb an insert into the middle of it. Rows are
-- inserted in random key order, which is the whole point.
--
-- This one is also the fixture for the GUID and fill factor checks to come.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.GuidClusteredRandom (
    Id        uniqueidentifier NOT NULL CONSTRAINT DF_GuidClusteredRandom_Id DEFAULT (NEWID()),
    Created   datetime2(3) NOT NULL CONSTRAINT DF_GuidClusteredRandom_Created DEFAULT (SYSUTCDATETIME()),
    Payload   char(300) NOT NULL
);
GO
CREATE UNIQUE CLUSTERED INDEX CIX_GuidClusteredRandom ON dbo.GuidClusteredRandom (Id) WITH (FILLFACTOR = 100);
CREATE NONCLUSTERED INDEX IX_GuidClusteredRandom_Created ON dbo.GuidClusteredRandom (Created);
GO
-- Fill it first, THEN insert in small batches. This matters and is the flaw in
-- most published GUID tests: one bulk INSERT ... SELECT of 30,000 rows gets
-- sorted on the way in and fills pages in key order, so almost nothing splits
-- and the test proves the opposite of what it claims. Pages only split when a
-- row arrives in the middle of an index that is already there and already full.
INSERT dbo.GuidClusteredRandom (Payload)
SELECT TOP (10000) 'y' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO
DECLARE @b int = 0;
WHILE @b < 1500
BEGIN
    INSERT dbo.GuidClusteredRandom (Payload) VALUES ('y'), ('y'), ('y'), ('y'), ('y');
    SET @b += 1;
END
GO

-- ---------------------------------------------------------------------------
-- IDX-004  An index written to constantly and read almost never. Note that
-- user_updates counts STATEMENTS, not rows, so one INSERT of 2000 rows counts
-- once: the only way to make this look like a busy OLTP table is to run a lot
-- of separate statements, which is also what a busy OLTP table actually does.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.ChurnedIndex (
    ChurnedId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_ChurnedIndex PRIMARY KEY CLUSTERED,
    LookupKey int NOT NULL,
    Payload   varchar(100) NOT NULL
);
GO
CREATE NONCLUSTERED INDEX IX_ChurnedIndex_LookupKey ON dbo.ChurnedIndex (LookupKey);
GO
DECLARE @c int = 0;
WHILE @c < 1200
BEGIN
    INSERT dbo.ChurnedIndex (LookupKey, Payload) VALUES (@c % 97, 'z');
    SET @c += 1;
END
GO
-- read it twice, so it is "barely read" rather than "never read"
DECLARE @sink0 int;
SELECT @sink0 = COUNT(*) FROM dbo.ChurnedIndex WHERE LookupKey = 5;
SELECT @sink0 = COUNT(*) FROM dbo.ChurnedIndex WHERE LookupKey = 6;
GO

-- ---------------------------------------------------------------------------
-- IDX-005  A table big enough, and a predicate selective enough, that SQL
-- Server records a missing index. The column must be genuinely unindexed and
-- the query must return few rows, or the optimiser decides a scan is fine and
-- records nothing at all.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.NeedsAnIndex (
    NeedsAnIndexId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_NeedsAnIndex PRIMARY KEY CLUSTERED,
    SearchKey      int NOT NULL,
    Payload        varchar(200) NOT NULL,
    OtherColumn    varchar(200) NOT NULL
);
GO
INSERT dbo.NeedsAnIndex (SearchKey, Payload, OtherColumn)
SELECT TOP (150000) ABS(CHECKSUM(NEWID())) % 50000, REPLICATE('p', 200), REPLICATE('o', 200)
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO
-- The aggregate and the second predicate are deliberate. A simple
-- "SELECT @v = col FROM t WHERE key = @k" gets a TRIVIAL plan, and SQL Server
-- does not record a missing index for a trivial plan, so the DMV stays empty
-- and the check looks broken when it is working perfectly.
DECLARE @sink3 varchar(200), @k int = 0;
WHILE @k < 40
BEGIN
    SELECT @sink3 = MAX(Payload) FROM dbo.NeedsAnIndex WHERE SearchKey = @k AND OtherColumn <> 'zzz';
    SET @k += 1;
END
GO

-- ---------------------------------------------------------------------------
-- KEY-002  The sensible form of a GUID key: sequential, so inserts land at the
-- end. Still 16 bytes copied into every nonclustered index, which is the only
-- thing the check should have to say about it.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.GuidClusteredSequential (
    Id      uniqueidentifier NOT NULL CONSTRAINT DF_GuidSeq_Id DEFAULT (NEWSEQUENTIALID()),
    Created datetime2(3) NOT NULL CONSTRAINT DF_GuidSeq_Created DEFAULT (SYSUTCDATETIME()),
    Payload char(100) NOT NULL
);
GO
CREATE UNIQUE CLUSTERED INDEX CIX_GuidClusteredSequential ON dbo.GuidClusteredSequential (Id);
CREATE NONCLUSTERED INDEX IX_GuidClusteredSequential_Created ON dbo.GuidClusteredSequential (Created);
GO
INSERT dbo.GuidClusteredSequential (Payload)
SELECT TOP (3000) 'q' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- KEY-003  A GUID in the key of a NONCLUSTERED index, which splits for the
-- same reason and carries the clustering key as well.
-- KEY-004  ...on a table that stores several GUID columns, where the row width
-- is the point rather than any one of them.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.GuidHeavy (
    GuidHeavyId   int IDENTITY(1,1) NOT NULL CONSTRAINT PK_GuidHeavy PRIMARY KEY CLUSTERED,
    ExternalRef   uniqueidentifier NOT NULL CONSTRAINT DF_GuidHeavy_ExternalRef DEFAULT (NEWID()),
    TenantRef     uniqueidentifier NOT NULL CONSTRAINT DF_GuidHeavy_TenantRef DEFAULT (NEWID()),
    CorrelationId uniqueidentifier NOT NULL CONSTRAINT DF_GuidHeavy_CorrelationId DEFAULT (NEWID()),
    SessionId     uniqueidentifier NULL,
    Payload       varchar(100) NOT NULL
);
GO
CREATE NONCLUSTERED INDEX IX_GuidHeavy_ExternalRef ON dbo.GuidHeavy (ExternalRef);
GO
INSERT dbo.GuidHeavy (Payload)
SELECT TOP (3000) 'g' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- The data type museum: one column per fault, so a check that stops firing is
-- obvious rather than lost among the others.
--   TYP-001  text, ntext, image
--   TYP-002  money held in float
--   TYP-003  money and smallmoney
--   TYP-004  datetime where datetime2 is smaller and exact
--   TYP-005  (max) with no declared length
--   TYP-007  char wide enough to be padding a name
--   TYP-008  widths a tool handed out: 255, 4000, 8000
--   TYP-009  varchar(1) called something that clearly holds more
--   TYP-010  decimal(38,4)
--   TYP-011  a yes or no that is not a bit
--   TYP-012  sql_variant
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.TypeMuseum (
    TypeMuseumId     int IDENTITY(1,1) NOT NULL CONSTRAINT PK_TypeMuseum PRIMARY KEY CLUSTERED,
    LegacyNotes      text NULL,
    LegacyUnicode    ntext NULL,
    LegacyPicture    image NULL,
    InvoiceAmount    float NOT NULL CONSTRAINT DF_TypeMuseum_InvoiceAmount DEFAULT (0),
    DiscountRate     real  NOT NULL CONSTRAINT DF_TypeMuseum_DiscountRate DEFAULT (0),
    LedgerValue      money NOT NULL CONSTRAINT DF_TypeMuseum_LedgerValue DEFAULT (0),
    PettyCash        smallmoney NOT NULL CONSTRAINT DF_TypeMuseum_PettyCash DEFAULT (0),
    CreatedOn        datetime NOT NULL CONSTRAINT DF_TypeMuseum_CreatedOn DEFAULT (GETDATE()),
    ModifiedOn       datetime NOT NULL CONSTRAINT DF_TypeMuseum_ModifiedOn DEFAULT (GETDATE()),
    CustomerReference         varchar(max) NULL,
    CustomerName     char(60) NULL,
    AddressLine      varchar(255) NULL,
    LongDescription  nvarchar(4000) NULL,
    EverythingElse   varchar(8000) NULL,
    CustomerCode     varchar(1) NULL,          -- declared varchar with no length at all
    HugePrecision    decimal(38,4) NULL,
    IsActive         char(1) NOT NULL CONSTRAINT DF_TypeMuseum_IsActive DEFAULT ('Y'),
    HasConsent       int NOT NULL CONSTRAINT DF_TypeMuseum_HasConsent DEFAULT (0),
    AnythingAtAll    sql_variant NULL,
    ExternalSystemRef nvarchar(50) NULL   -- machine-generated, ASCII only: TYP-017
);
GO
INSERT dbo.TypeMuseum (LegacyNotes, CustomerReference, CustomerName, AddressLine, CustomerCode, ExternalSystemRef)
SELECT TOP (2000) 'note', 'free text', 'a name', 'an address', 'x',
       N'SYS-' + RIGHT(N'0000000000' + CAST(ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS nvarchar(10)), 10)
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- TYP-013  A column collated differently from its own database.
-- TYP-014  ...and the same column name collated two different ways in two
-- different tables, which is where a collation conflict actually bites,
-- because columns sharing a name are the ones that get joined.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.CollationA (
    CollationAId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_CollationA PRIMARY KEY CLUSTERED,
    AccountRef   varchar(50) COLLATE SQL_Latin1_General_CP1_CS_AS NOT NULL
);
GO
CREATE TABLE dbo.CollationB (
    CollationBId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_CollationB PRIMARY KEY CLUSTERED,
    AccountRef   varchar(50) NOT NULL
);
GO
INSERT dbo.CollationA (AccountRef) SELECT TOP (1200) 'ref' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
INSERT dbo.CollationB (AccountRef) SELECT TOP (1200) 'ref' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- Naming. One object per fault.
--   NAM-001  a reserved word as a name
--   NAM-002  a name that cannot be written without brackets
--   NAM-003  sp_ on a stored procedure
--   NAM-004  the type written into the name
--   NAM-007  a constraint SQL Server had to name itself
--   NAM-008  a character outside ASCII in a name
-- NAM-005 (two conventions) and NAM-006 (everything in dbo) are properties of
-- the whole database, and the fixture satisfies both by being what it is.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.[Order] (                      -- NAM-001: ORDER is reserved
    [Order Id]   int IDENTITY(1,1) NOT NULL,    -- NAM-002: a space in the name
    [Select]     varchar(20) NULL,              -- NAM-001 again, on a column
    [Caf* Name]  nvarchar(50) NULL,             -- NAM-002: punctuation
    Quantity     int NOT NULL DEFAULT (0)       -- NAM-007: unnamed default constraint
);
GO
-- NAM-008: a non-breaking space (U+00A0) in a column name, which is invisible
-- in most editors and is exactly why the check is worth having
DECLARE @nbsp nvarchar(max) = N'ALTER TABLE dbo.[Order] ADD [Unit' + NCHAR(160) + N'Price] decimal(10,2) NULL;';
EXEC sp_executesql @nbsp;
GO
CREATE PROCEDURE dbo.sp_GetOrder                -- NAM-003: master is searched first
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (1) Quantity FROM dbo.[Order];
END
GO
CREATE VIEW dbo.vw_OrderSummary AS              -- NAM-004: type written into the name
    SELECT Quantity FROM dbo.[Order];
GO
CREATE TABLE dbo.tbl_Legacy_Audit_Log (         -- NAM-004, and under_scores for NAM-005
    tbl_Legacy_Audit_LogId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_tbl_Legacy_Audit_Log PRIMARY KEY CLUSTERED,
    logged_at datetime2(3) NOT NULL,
    log_text  nvarchar(200) NULL
);
GO

-- ---------------------------------------------------------------------------
-- Leftovers.
--   OLD-001  names that say backup, copy, temporary or dated
--   OLD-002  two tables with exactly the same columns
--   OLD-003  an empty table that is not a new one (create_date is faked below)
--   OLD-004  a table nothing has read or written
--   OLD-005  a schema with nothing in it
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.Customers_bak_20231104 (
    CustomerId int NOT NULL,
    FullName   nvarchar(100) NULL
);
GO
CREATE TABLE dbo.Invoice_old (
    InvoiceId int NOT NULL,
    Total     decimal(10,2) NULL
);
GO
INSERT dbo.Customers_bak_20231104 (CustomerId, FullName)
SELECT TOP (1200) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), N'a customer'
FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- OLD-002: same columns, same names, same types, different table
CREATE TABLE dbo.ProductCatalogue (
    ProductId   int NOT NULL,
    ProductName nvarchar(100) NOT NULL,
    ListPrice   decimal(10,2) NOT NULL
);
GO
CREATE TABLE dbo.ProductCatalogue_Copy (
    ProductId   int NOT NULL,
    ProductName nvarchar(100) NOT NULL,
    ListPrice   decimal(10,2) NOT NULL
);
GO

-- OLD-004: rows, but nothing ever touches it. It is filled here and then never
-- read, which is the whole point, so it must be left out of the read loop below.
CREATE TABLE dbo.NobodyTouchesThis (
    NobodyId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_NobodyTouchesThis PRIMARY KEY CLUSTERED,
    Payload  varchar(50) NOT NULL
);
GO
INSERT dbo.NobodyTouchesThis (Payload)
SELECT TOP (1500) 'nobody' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- OLD-005: a schema with nothing in it
CREATE SCHEMA reporting;
GO

-- NAM-005 wants a database genuinely split between two naming conventions,
-- which means enough of each to be a convention rather than an exception.
-- These are the older, snake_case era.
CREATE TABLE dbo.customer_account (customer_account_id int NOT NULL CONSTRAINT PK_customer_account PRIMARY KEY, account_ref varchar(30) NULL);
CREATE TABLE dbo.customer_address (customer_address_id int NOT NULL CONSTRAINT PK_customer_address PRIMARY KEY, line_one varchar(80) NULL);
CREATE TABLE dbo.order_header    (order_header_id int NOT NULL CONSTRAINT PK_order_header PRIMARY KEY, placed_on date NULL);
CREATE TABLE dbo.order_line      (order_line_id int NOT NULL CONSTRAINT PK_order_line PRIMARY KEY, line_total decimal(10,2) NULL);
CREATE TABLE dbo.stock_movement  (stock_movement_id int NOT NULL CONSTRAINT PK_stock_movement PRIMARY KEY, moved_on date NULL);
CREATE TABLE dbo.price_band      (price_band_id int NOT NULL CONSTRAINT PK_price_band PRIMARY KEY, band_name varchar(30) NULL);
GO

-- OLD-003 wants an EMPTY table that is not a new one, and everything here was
-- created seconds ago. sys.tables.create_date cannot be set, so the check is
-- given a table that is empty and the age is the one thing the fixture cannot
-- fake. It is asserted against MolehillAdmin instead, where the tables are old.
CREATE TABLE dbo.AbandonedFeature (
    AbandonedFeatureId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_AbandonedFeature PRIMARY KEY CLUSTERED,
    Note nvarchar(100) NULL
);
GO

-- ---------------------------------------------------------------------------
-- Other people's objects, made DELIBERATELY AWFUL.
--
-- Every table below is a heap with no primary key and an nvarchar(max) column,
-- and every procedure is an sp_ with a SELECT * and no SET NOCOUNT ON. If the
-- health check looked at them it would have a great deal to say. The whole
-- point is that it must say NOTHING: they belong to Ola Hallengren's
-- maintenance solution, the First Responder Kit and Entity Framework, and
-- nobody running this report can do anything about any of it.
--
-- CommandLog, sp_Blitz and __EFMigrationsHistory are the signature objects the
-- script looks for before it excludes anything, so a database that merely has
-- a table called Queue is not quietly stripped of it.
-- ---------------------------------------------------------------------------
CREATE SCHEMA dba;
GO
CREATE TABLE dba.CommandLog (
    ID           int NOT NULL,
    DatabaseName nvarchar(max) NULL,
    CommandType  varchar(60) NULL,
    ErrorNumber  int NULL
);
CREATE TABLE dba.Queue (
    QueueID      int NULL,
    SchemaName   nvarchar(max) NULL,
    ObjectName   nvarchar(max) NULL
);
GO
CREATE PROCEDURE dba.IndexOptimize AS
BEGIN
    SELECT * FROM dba.CommandLog WITH (NOLOCK);
END
GO
CREATE PROCEDURE dbo.sp_Blitz AS
BEGIN
    SELECT * FROM dba.CommandLog WITH (NOLOCK);
END
GO
CREATE PROCEDURE dbo.sp_BlitzIndex AS
BEGIN
    SELECT * FROM dba.Queue;
END
GO
CREATE TABLE dbo.BlitzCache (
    ID          int NULL,
    QueryText   nvarchar(max) NULL,
    QueryPlan   nvarchar(max) NULL
);
GO
CREATE TABLE dbo.__EFMigrationsHistory (
    MigrationId    nvarchar(150) NOT NULL,
    ProductVersion nvarchar(32)  NOT NULL
);
GO
INSERT dba.CommandLog (ID, DatabaseName, CommandType)
SELECT TOP (1500) 1, N'x', 'y' FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

-- ---------------------------------------------------------------------------
-- Spelling.
--   NAM-009  "csutomer" is one swapped pair away from "customer", which these
--            tables use many times over. Measured against the database itself,
--            so no dictionary is involved and no abbreviation is at risk.
--   NAM-010  "adress" is on the short list of misspellings that actually turn
--            up in column names. It is spelt wrong consistently, so NAM-009
--            has nothing to compare it against and would never see it.
-- tbl_cnt is here as the control: it must NOT be reported. It is a deliberate
-- abbreviation, and every token in it is under five characters.
-- ---------------------------------------------------------------------------
CREATE TABLE dbo.CustomerOrder (
    CustomerOrderId   int IDENTITY(1,1) NOT NULL CONSTRAINT PK_CustomerOrder PRIMARY KEY CLUSTERED,
    CustomerId        int NOT NULL,
    CustomerName      nvarchar(100) NOT NULL,
    CustomerReference varchar(50) NULL,
    CustomerStatus    varchar(20) NULL
);
GO
CREATE TABLE dbo.CustomerNote (
    CustomerNoteId  int IDENTITY(1,1) NOT NULL CONSTRAINT PK_CustomerNote PRIMARY KEY CLUSTERED,
    CustomerId      int NOT NULL,
    CsutomerComment nvarchar(200) NULL,   -- NAM-009
    DeliveryAdress  nvarchar(200) NULL,   -- NAM-010
    tbl_cnt         int NULL              -- the control: an abbreviation, never reported
);
GO

-- ---------------------------------------------------------------------------
-- Make the database look USED, not merely new.
--
-- Without this every index in the fixture has been written to and never read,
-- which is exactly what a database looks like the morning after a failover,
-- and the never-read check would report the whole schema as dead weight. The
-- reads below are what stop dbo.Control and its index looking abandoned.
-- dbo.UnusedIndexes is deliberately left out: it is the one that should look
-- abandoned, because it is.
-- ---------------------------------------------------------------------------
DECLARE @sink int, @loop int = 0;
WHILE @loop < 30
BEGIN
    SELECT @sink = COUNT(*) FROM dbo.ControlChild WHERE ControlId = @loop;
    SELECT @sink = COUNT(*) FROM dbo.Control WHERE ControlId = @loop;
    SELECT @sink = COUNT(*) FROM dbo.DuplicateIndexes WHERE CustomerId = @loop;
    SELECT @sink = COUNT(*) FROM dbo.ChildUntrusted WHERE ControlId = @loop;
    SELECT @sink = COUNT(*) FROM dbo.ChildDisabled WHERE ControlId = @loop;
    SELECT @sink = COUNT(*) FROM dbo.GuidClusteredRandom WHERE Created > '2020-01-01';
    SET @loop += 1;
END
GO

-- IDX-005  Provoke a missing index suggestion. Filtering a wide-ish table on a
-- column nothing indexes is what puts a row in the missing index DMVs.
DECLARE @sink2 int, @n int = 0;
WHILE @n < 25
BEGIN
    SELECT @sink2 = COUNT(*) FROM dbo.OverIndexed WHERE C9 = @n AND C8 = @n;
    SELECT @sink2 = COUNT(*) FROM dbo.WastefulFillFactor WHERE Payload = 'nothing matches this';
    SET @n += 1;
END
GO

-- ---------------------------------------------------------------------------
-- Code. One module per fault.
--   COD-001  SELECT * in a view
--   COD-002  a procedure that never sets NOCOUNT
--   COD-003  a scalar function SQL Server cannot inline (the WHILE loop is why)
--   COD-004  a multi-statement table-valued function
--   COD-005  a cursor
--   COD-006  NOLOCK
--   COD-007  dynamic SQL built by concatenating a parameter
--   COD-008  views three deep
--   COD-009  a module naming a table that no longer exists
--   COD-010  WITH RECOMPILE on the whole procedure
-- ---------------------------------------------------------------------------
CREATE VIEW dbo.SelectStarView AS
    SELECT * FROM dbo.Control;
GO

CREATE PROCEDURE dbo.NoisyProcedure
AS
BEGIN
    -- deliberately missing the setting, so every statement reports its row count
    SELECT TOP (1) ControlId FROM dbo.Control;
END
GO

CREATE FUNCTION dbo.fnSlowScalar (@n int)
RETURNS int
AS
BEGIN
    -- a WHILE loop is one of the things that stops SQL Server inlining a scalar
    -- function, which is what makes this the expensive kind
    DECLARE @total int = 0, @i int = 0;
    WHILE @i < @n
    BEGIN
        SET @total += @i;
        SET @i += 1;
    END
    RETURN @total;
END
GO

-- COD-011: the harmless kind. One expression, no loop, so SQL Server can fold
-- it into the calling query and it costs nothing.
CREATE FUNCTION dbo.fnInlineableScalar (@a int, @b int)
RETURNS int
AS
BEGIN
    RETURN ISNULL(@a, 0) + ISNULL(@b, 0);
END
GO

CREATE FUNCTION dbo.fnMultiStatementTable (@n int)
RETURNS @result TABLE (Value int NOT NULL)
AS
BEGIN
    INSERT @result (Value) SELECT TOP (@n) ControlId FROM dbo.Control;
    RETURN;
END
GO

CREATE PROCEDURE dbo.LoopOverRows
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @id int;
    DECLARE row_walker CURSOR LOCAL FAST_FORWARD FOR SELECT ControlId FROM dbo.Control;
    OPEN row_walker;
    FETCH NEXT FROM row_walker INTO @id;
    WHILE @@FETCH_STATUS = 0 FETCH NEXT FROM row_walker INTO @id;
    CLOSE row_walker; DEALLOCATE row_walker;
END
GO

CREATE PROCEDURE dbo.ReadDirty
AS
BEGIN
    SET NOCOUNT ON;
    SELECT ControlId FROM dbo.Control WITH (NOLOCK);
END
GO

CREATE PROCEDURE dbo.SearchByName @Name nvarchar(100)
AS
BEGIN
    SET NOCOUNT ON;
    -- the parameter goes straight into the text, which is the injection
    DECLARE @sql nvarchar(max) = N'SELECT ControlId FROM dbo.Control WHERE Name = ''' + @Name + N'''';
    EXEC (@sql);
END
GO

CREATE VIEW dbo.LayerOne   AS SELECT ControlId, Name FROM dbo.Control;
GO
CREATE VIEW dbo.LayerTwo   AS SELECT ControlId, Name FROM dbo.LayerOne;
GO
CREATE VIEW dbo.LayerThree AS SELECT ControlId, Name FROM dbo.LayerTwo;
GO
CREATE VIEW dbo.LayerFour  AS SELECT ControlId, Name FROM dbo.LayerThree;
GO

-- COD-009: created against a table that is then dropped. Deferred name
-- resolution means this compiles and keeps compiling; it fails only when run.
CREATE TABLE dbo.AboutToVanish (VanishId int NOT NULL);
GO
CREATE PROCEDURE dbo.ReadsAMissingTable
AS
BEGIN
    SET NOCOUNT ON;
    SELECT VanishId FROM dbo.AboutToVanish;
END
GO
DROP TABLE dbo.AboutToVanish;
GO

CREATE PROCEDURE dbo.AlwaysRecompiles
WITH RECOMPILE
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (1) ControlId FROM dbo.Control;
END
GO

-- ---------------------------------------------------------------------------
-- Settings.
--   CFG-001  compatibility level behind
--   CFG-002  a scoped configuration changed from its default
--   CFG-003  automatic statistics switched off
--   CFG-004  Query Store not recording (off by default off Azure, so free)
--   CFG-005  statistics not updated since the table changed substantially
-- CFG-006 wants a table of 500 MB, which this fixture is not going to build;
-- the test lowers @MinCompressibleMB instead.
-- ---------------------------------------------------------------------------
ALTER DATABASE MolehillHealthCheckFixture SET COMPATIBILITY_LEVEL = 140;
GO
ALTER DATABASE MolehillHealthCheckFixture SET AUTO_UPDATE_STATISTICS OFF;
GO
ALTER DATABASE SCOPED CONFIGURATION SET LEGACY_CARDINALITY_ESTIMATION = ON;
GO
-- SQL Server 2022 and Azure both switch Query Store on for a new database, so
-- it has to be turned off deliberately to give the check something to find.
ALTER DATABASE MolehillHealthCheckFixture SET QUERY_STORE = OFF;
GO

-- CFG-005: sample the statistics while the table is small, then make it much
-- bigger. The statistics now describe a table that no longer exists, which is
-- exactly the situation the check is for.
CREATE TABLE dbo.StaleStatistics (
    StaleId int IDENTITY(1,1) NOT NULL CONSTRAINT PK_StaleStatistics PRIMARY KEY CLUSTERED,
    Grouping int NOT NULL
);
GO
INSERT dbo.StaleStatistics (Grouping) SELECT TOP (100) 1 FROM sys.all_objects;
GO
CREATE NONCLUSTERED INDEX IX_StaleStatistics_Grouping ON dbo.StaleStatistics (Grouping);
UPDATE STATISTICS dbo.StaleStatistics;
GO
INSERT dbo.StaleStatistics (Grouping)
SELECT TOP (20000) 2 FROM sys.all_objects a CROSS JOIN sys.all_objects b;
GO

PRINT N'';
PRINT N'MolehillHealthCheckFixture built. It is wrong on purpose.';
PRINT N'';
GO

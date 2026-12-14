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
SELECT TOP (2000) LEFT(a.name, 100) FROM sys.all_objects a CROSS JOIN sys.all_objects b;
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

PRINT N'';
PRINT N'MolehillHealthCheckFixture built. It is wrong on purpose.';
PRINT N'';
GO

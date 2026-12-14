/*
===============================================================================
 Molehill Watch - SQL Server Support Package
 Molehill Admin: clients, engagements, tickets, time and billing  Version 2.9.0
 Molehill Data Services  -  james.parry@molehilldataservices.com
-------------------------------------------------------------------------------
 Runs on YOUR OWN SQL Server (Express is fine), not on client servers.
 Requires SQL Server 2017 or later.

 Everything the business invoices hangs off an ENGAGEMENT:
   * Monitoring  - a Molehill Watch support agreement, billed on its own cycle
                   (fees in advance, support in arrears) as set out below
   * Consultancy - project or advisory work for a client, billed at an agreed
                   day rate (or hourly, or a fixed price) every two weeks from
                   the day the work started
 A client can have any number of both. Each engagement is invoiced separately;
 free-text invoices cover anything that fits neither.

 Implements the commercial terms of the Molehill Watch agreement:
   * pricing: GBP 450 1st/2nd server, GBP 375 3rd+, GBP 225 AG/standby secondaries,
     FCI billed per instance, non-production only by agreed fee
   * 3 included business-hours support hours per billing cycle (no roll-over)
   * GBP 75/h business hours, GBP 115/h out of hours, 1 hour minimum per ticket
   * ticket SLA: Critical same business day, Standard within 1 full business day
     (Mon-Fri 09:00-17:30 UK time, excluding bank holidays)
   * >1 hour work flagged for an estimate before continuing
   * billing cycles from the client start date, fees in advance, extra support
     in arrears, 14 day payment terms, no VAT (configurable)
   * 3 month initial term, then 1 full calendar month's notice ending at the close
     of the billing cycle; price changes max once a year with 1 month's notice
   * onboarding checklist, weekly report tracking, unsupported-version risk records

 EASIEST: run Install-MolehillAdmin.ps1.   MANUAL: run in SSMS (F5).
 Safe to re-run: objects are upgraded in place and data is kept.
 Everyday use: see Docs\Admin-Guide.md.
===============================================================================
*/
SET NOCOUNT ON;
GO
IF CONVERT(int, PARSENAME(CONVERT(varchar(32), SERVERPROPERTY('ProductVersion')), 4)) < 14
    RAISERROR('Molehill Admin requires SQL Server 2017 or later (Express edition is fine). Installation stopped.', 20, 1) WITH LOG;
GO
USE master;
GO
IF DB_ID(N'MolehillAdmin') IS NULL
BEGIN
    CREATE DATABASE MolehillAdmin;
    PRINT 'Created database MolehillAdmin.';
END
GO
ALTER DATABASE MolehillAdmin SET AUTO_CLOSE OFF;
GO
USE MolehillAdmin;
GO

/*=============================================================================
  1. TABLES
=============================================================================*/
IF OBJECT_ID(N'dbo.InstallHistory') IS NULL
CREATE TABLE dbo.InstallHistory (
    InstallId   int IDENTITY(1,1) CONSTRAINT PK_InstallHistory PRIMARY KEY,
    Version     varchar(20)  NOT NULL,
    InstalledAt datetime2(0) NOT NULL CONSTRAINT DF_InstallHistory_At DEFAULT SYSDATETIME());

IF OBJECT_ID(N'dbo.Setting') IS NULL
CREATE TABLE dbo.Setting (
    Name        varchar(100)   NOT NULL CONSTRAINT PK_Setting PRIMARY KEY,
    Value       nvarchar(max)  NULL,        -- big enough for the logo, held as a data: URI
    Description nvarchar(1000) NULL);

IF OBJECT_ID(N'dbo.BankHoliday') IS NULL
CREATE TABLE dbo.BankHoliday (
    HolidayDate date          NOT NULL CONSTRAINT PK_BankHoliday PRIMARY KEY,
    Name        nvarchar(100) NOT NULL);

IF OBJECT_ID(N'dbo.ProductLifecycle') IS NULL
CREATE TABLE dbo.ProductLifecycle (
    ProductName   nvarchar(100) NOT NULL CONSTRAINT PK_ProductLifecycle PRIMARY KEY,
    VersionKey    varchar(20)   NOT NULL,  -- what you type in Instance.SqlVersion, e.g. '2016'
    MainstreamEnd date          NULL,
    ExtendedEnd   date          NULL);

IF OBJECT_ID(N'dbo.PriceList') IS NULL
CREATE TABLE dbo.PriceList (
    PriceListId           int IDENTITY(1,1) CONSTRAINT PK_PriceList PRIMARY KEY,
    Name                  nvarchar(100) NOT NULL CONSTRAINT UQ_PriceList_Name UNIQUE,
    EffectiveFrom         date          NOT NULL,
    IsStandard            bit           NOT NULL CONSTRAINT DF_PriceList_IsStandard DEFAULT 1,
    ServerFee             decimal(9,2)  NOT NULL,   -- 1st and 2nd production instance
    ServerFeeTiered       decimal(9,2)  NOT NULL,   -- from TierFromServerNumber onwards
    TierFromServerNumber  int           NOT NULL,
    SecondaryReplicaFee   decimal(9,2)  NOT NULL,
    IncludedHoursPerCycle decimal(5,2)  NOT NULL,
    BusinessHoursRate     decimal(9,2)  NOT NULL,
    OutOfHoursRate        decimal(9,2)  NOT NULL,
    MinimumChargeHours    decimal(5,2)  NOT NULL,
    InitialTermMonths     int           NOT NULL);

IF OBJECT_ID(N'dbo.Client') IS NULL
CREATE TABLE dbo.Client (
    ClientId     int IDENTITY(1,1) CONSTRAINT PK_Client PRIMARY KEY,
    ClientName   nvarchar(200) NOT NULL CONSTRAINT UQ_Client_Name UNIQUE,
    Address      nvarchar(500) NULL,
    Notes        nvarchar(max) NULL,
    CreatedAt    datetime2(0)  NOT NULL CONSTRAINT DF_Client_CreatedAt DEFAULT SYSDATETIME());

IF OBJECT_ID(N'dbo.Contact') IS NULL
CREATE TABLE dbo.Contact (
    ContactId        int IDENTITY(1,1) CONSTRAINT PK_Contact PRIMARY KEY,
    ClientId         int           NOT NULL CONSTRAINT FK_Contact_Client REFERENCES dbo.Client (ClientId),
    FullName         nvarchar(200) NOT NULL,
    Email            nvarchar(320) NULL,
    Phone            nvarchar(50)  NULL,
    IsNamedContact   bit           NOT NULL CONSTRAINT DF_Contact_Named DEFAULT 0,   -- raises tickets (named point of contact)
    IsBillingContact bit           NOT NULL CONSTRAINT DF_Contact_Billing DEFAULT 0, -- receives invoices (the only billing setting)
    IsActive         bit           NOT NULL CONSTRAINT DF_Contact_Active DEFAULT 1);

/*---------------------------------------------------------------------------
  2.9.0: what the business sells, as rows rather than as branches in code.

  Until now nothing recorded what a piece of work WAS. A health check was
  recognised as "EngagementType = 'Consultancy' AND BillingMode =
  'PerInstance'" wherever it mattered, which means anything else ever sold by
  the server would have earned health-check credit against a support
  agreement by accident. Selling a fourth thing needed a schema change.

  A service is the identity; BillingMode stays exactly as it was and still
  decides how the work is invoiced. The two are different questions: a
  retainer and a block of days are both DayRate, and the same service could
  be sold either by the day or at a fixed price.

  EarnsAgreementCredit is the one that was a guess. UnitNoun is what lets
  something else be sold by the unit, because the invoice wording for a
  per-instance line is otherwise hard-coded to SQL Server instances.
  RefPrefix replaces the single ConsultancyRefPrefix setting, so each service
  can take its own reference series.
---------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.Service') IS NULL
CREATE TABLE dbo.Service (
    ServiceId            int IDENTITY(1,1) CONSTRAINT PK_Service PRIMARY KEY,
    ServiceCode          varchar(30)   NOT NULL CONSTRAINT UQ_Service_Code UNIQUE,
    Name                 nvarchar(200) NOT NULL,        -- what appears on an invoice line
    -- what the form offers first. A DEFAULT, never a second axis to test against: every
    -- decision about when work is invoiced reads Engagement.BillingMode, as it always has.
    DefaultBillingMode   varchar(20)   NOT NULL CONSTRAINT CK_Service_Mode
                         CHECK (DefaultBillingMode IN ('AgreementCycle', 'DayRate', 'Hourly', 'FixedPrice', 'PerInstance')),
    UnitNoun             nvarchar(50)  NULL,            -- 'SQL Server instance'; NULL = not sold by the unit
    RefPrefix            varchar(10)   NULL,            -- 'CON' -> CON-0001. NULL = the house default
    TicketPrefix         varchar(10)   NULL,            -- 2.10.0: a ticket on this service's work is
                                                        -- referenced with this. Monitoring issues its
                                                        -- agreements as MWA- and its tickets as MW-,
                                                        -- so one prefix per service is not enough.
    -- whether finishing this work earns credit against a support agreement the client then signs.
    -- This is the flag that replaces the sniff; see fn_HealthCheckCredit.
    EarnsAgreementCredit bit           NOT NULL CONSTRAINT DF_Service_Credit DEFAULT 0,
    Active               bit           NOT NULL CONSTRAINT DF_Service_Active DEFAULT 1,
    SortOrder            int           NOT NULL CONSTRAINT DF_Service_Sort DEFAULT 100);

-- 2.0.0: an engagement is anything the business bills a client for. A Molehill Watch
-- support agreement is one kind (details in dbo.Agreement); consultancy work is another.
IF OBJECT_ID(N'dbo.Engagement') IS NULL
CREATE TABLE dbo.Engagement (
    EngagementId   int IDENTITY(1,1) CONSTRAINT PK_Engagement PRIMARY KEY,
    EngagementRef  varchar(30)   NOT NULL CONSTRAINT UQ_Engagement_Ref UNIQUE,
    ClientId       int           NOT NULL CONSTRAINT FK_Engagement_Client REFERENCES dbo.Client (ClientId),
    EngagementType varchar(20)   NOT NULL CONSTRAINT CK_Engagement_Type CHECK (EngagementType IN ('Monitoring', 'Consultancy')),
    Name           nvarchar(200) NOT NULL,
    BillingMode    varchar(20)   NOT NULL CONSTRAINT CK_Engagement_Mode
                   CHECK (BillingMode IN ('AgreementCycle', 'DayRate', 'Hourly', 'FixedPrice')),
    DayRate        decimal(9,2)  NULL,          -- DayRate mode: agreed rate for a full day
    HourlyRate     decimal(9,2)  NULL,          -- Hourly mode
    OutOfHoursRate decimal(9,2)  NULL,          -- optional: hourly rate for out-of-hours consultancy
    FixedPrice     decimal(10,2) NULL,          -- FixedPrice mode: invoiced when the work is marked complete
    -- PerInstance mode adds UnitCount, FirstUnitPrice, ExtraUnitPrice, PriceCap and the UnitTotal
    -- they come to. They are added in the upgrade section below, as every column added after 1.0 is,
    -- so the price is worked out in exactly one place.
    DayRounding    varchar(10)   NULL CONSTRAINT CK_Engagement_Rounding CHECK (DayRounding IN ('HalfDay', 'WholeDay', 'Exact')),
    PurchaseOrder  nvarchar(100) NULL,          -- client PO number, printed on the invoice
    Status         varchar(15)   NOT NULL CONSTRAINT DF_Engagement_Status DEFAULT 'Active'
                   CONSTRAINT CK_Engagement_Status CHECK (Status IN ('Active', 'OnHold', 'Completed', 'Cancelled')),
    StartDate      date          NULL,
    EndDate        date          NULL,
    CompletedOn    date          NULL,
    Notes          nvarchar(max) NULL,
    CreatedAt      datetime2(0)  NOT NULL CONSTRAINT DF_Engagement_CreatedAt DEFAULT SYSDATETIME(),
    CONSTRAINT CK_Engagement_Rates CHECK (
        (BillingMode = 'DayRate'    AND DayRate    IS NOT NULL) OR
        (BillingMode = 'Hourly'     AND HourlyRate IS NOT NULL) OR
        (BillingMode = 'FixedPrice' AND FixedPrice IS NOT NULL) OR
         BillingMode = 'AgreementCycle'));

IF OBJECT_ID(N'dbo.Agreement') IS NULL
CREATE TABLE dbo.Agreement (
    AgreementId          int IDENTITY(1,1) CONSTRAINT PK_Agreement PRIMARY KEY,
    AgreementRef         varchar(30)   NOT NULL CONSTRAINT UQ_Agreement_Ref UNIQUE,
    ClientId             int           NOT NULL CONSTRAINT FK_Agreement_Client REFERENCES dbo.Client (ClientId),
    SignedDate           date          NULL,
    StartDate            date          NOT NULL,     -- billing cycles run from this date
    InitialTermMonths    int           NOT NULL,
    PriceListId          int           NOT NULL CONSTRAINT FK_Agreement_PriceList REFERENCES dbo.PriceList (PriceListId),
    TicketChannel        nvarchar(300) NOT NULL,
    InitialReviewDoneDate date         NULL,
    InitialReviewNotes   nvarchar(max) NULL,
    NoticeGivenDate      date          NULL,
    NoticeGivenBy        varchar(20)   NULL CONSTRAINT CK_Agreement_NoticeBy CHECK (NoticeGivenBy IN ('Client', 'Molehill')),
    EndDate              date          NULL,
    ConfidentialityAgreement bit       NOT NULL CONSTRAINT DF_Agreement_NDA DEFAULT 0,
    DataProcessingAgreement  bit       NOT NULL CONSTRAINT DF_Agreement_DPA DEFAULT 0,
    OutOfHoursCoverNotes nvarchar(500) NULL,         -- separate written emergency cover, if any
    SupportPausedFrom    date          NULL,         -- late payment
    Notes                nvarchar(max) NULL,
    CreatedAt            datetime2(0)  NOT NULL CONSTRAINT DF_Agreement_CreatedAt DEFAULT SYSDATETIME());

IF OBJECT_ID(N'dbo.Instance') IS NULL
CREATE TABLE dbo.Instance (
    InstanceId               int IDENTITY(1,1) CONSTRAINT PK_Instance PRIMARY KEY,
    AgreementId              int           NOT NULL CONSTRAINT FK_Instance_Agreement REFERENCES dbo.Agreement (AgreementId),
    InstanceName             nvarchar(128) NOT NULL,
    Environment              varchar(20)   NOT NULL CONSTRAINT DF_Instance_Env DEFAULT 'Production'
                             CONSTRAINT CK_Instance_Env CHECK (Environment IN ('Production', 'NonProduction')),
    Role                     varchar(30)   NOT NULL CONSTRAINT DF_Instance_Role DEFAULT 'Standalone'
                             CONSTRAINT CK_Instance_Role CHECK (Role IN ('Standalone', 'AGPrimary', 'AGSecondary', 'LogShippingSecondary', 'MirrorSecondary', 'FCI', 'GeoReplica')),
    PricedAsFullInstance     bit           NOT NULL CONSTRAINT DF_Instance_Full DEFAULT 0,  -- busy readable secondary quoted as full
    AgreedMonthlyFee         decimal(9,2)  NULL,      -- bespoke price; required for non-production
    AvailabilityGroup        nvarchar(128) NULL,
    PrimaryInstanceId        int           NULL CONSTRAINT FK_Instance_Primary REFERENCES dbo.Instance (InstanceId),
    FciNodes                 nvarchar(400) NULL,
    SqlVersion               varchar(20)   NULL,      -- e.g. '2019'
    Edition                  nvarchar(100) NULL,
    OsVersion                nvarchar(100) NULL,
    UnsupportedRiskAcceptedBy   nvarchar(200) NULL,
    UnsupportedRiskAcceptedDate date       NULL,
    HasExtendedSecurityUpdates  bit        NOT NULL CONSTRAINT DF_Instance_ESU DEFAULT 0,
    CoveredFrom              date          NOT NULL,
    CoveredTo                date          NULL,
    MonitoringInstalledDate  date          NULL,
    Notes                    nvarchar(max) NULL,
    CONSTRAINT CK_Instance_NonProdFee CHECK (Environment = 'Production' OR AgreedMonthlyFee IS NOT NULL));

-- Azure SQL (agreement update): platform, database count for Azure SQL Database units, geo-replica role
IF COL_LENGTH(N'dbo.Instance', N'Platform') IS NULL
    ALTER TABLE dbo.Instance ADD Platform varchar(40) NOT NULL CONSTRAINT DF_Instance_Platform DEFAULT 'SqlServer'
        CONSTRAINT CK_Instance_Platform CHECK (Platform IN ('SqlServer', 'AzureSqlManagedInstance', 'AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool'));
IF COL_LENGTH(N'dbo.Instance', N'DatabaseCount') IS NULL
    ALTER TABLE dbo.Instance ADD DatabaseCount int NULL;     -- Azure SQL Database logical server / elastic pool only
IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Instance_Role' AND definition NOT LIKE N'%GeoReplica%')
BEGIN
    ALTER TABLE dbo.Instance DROP CONSTRAINT CK_Instance_Role;
    ALTER TABLE dbo.Instance ADD CONSTRAINT CK_Instance_Role
        CHECK (Role IN ('Standalone', 'AGPrimary', 'AGSecondary', 'LogShippingSecondary', 'MirrorSecondary', 'FCI', 'GeoReplica'));
END
IF COL_LENGTH(N'dbo.PriceList', N'AzureSqlDbUnitFee') IS NULL
    ALTER TABLE dbo.PriceList ADD
        AzureSqlDbUnitFee           decimal(9,2) NOT NULL CONSTRAINT DF_PriceList_AzureUnit DEFAULT 300,   -- per logical server / elastic pool
        AzureSqlDbIncludedDatabases int          NOT NULL CONSTRAINT DF_PriceList_AzureIncl DEFAULT 5,     -- databases covered by the unit fee
        AzureSqlDbExtraDatabaseFee  decimal(9,2) NOT NULL CONSTRAINT DF_PriceList_AzureExtra DEFAULT 40;   -- each database beyond that
GO
IF NOT EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Instance_AzureDbCount')
    ALTER TABLE dbo.Instance ADD CONSTRAINT CK_Instance_AzureDbCount
        CHECK (Platform NOT IN ('AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool') OR Role = 'GeoReplica' OR DatabaseCount >= 1);
GO

-- Contact history: one row per period someone was a contact (removed and re-added = two rows).
-- Contact.IsActive is kept in step: 1 while the contact has an open period (EndDate NULL).
IF OBJECT_ID(N'dbo.ContactPeriod') IS NULL
BEGIN
    CREATE TABLE dbo.ContactPeriod (
        ContactPeriodId int IDENTITY(1,1) CONSTRAINT PK_ContactPeriod PRIMARY KEY,
        ContactId       int           NOT NULL CONSTRAINT FK_ContactPeriod_Contact REFERENCES dbo.Contact (ContactId),
        StartDate       date          NOT NULL,
        EndDate         date          NULL,      -- last day as a contact; NULL = current
        EndReason       nvarchar(400) NULL,
        CONSTRAINT CK_ContactPeriod_Dates CHECK (EndDate IS NULL OR EndDate >= StartDate));
    CREATE UNIQUE INDEX UX_ContactPeriod_Open ON dbo.ContactPeriod (ContactId) WHERE EndDate IS NULL;

    -- contacts from before the history was kept: a contact since the client was set up
    INSERT dbo.ContactPeriod (ContactId, StartDate, EndDate, EndReason)
    SELECT ct.ContactId, CAST(c.CreatedAt AS date),
           CASE WHEN ct.IsActive = 0 THEN CAST(SYSDATETIME() AS date) END,
           CASE WHEN ct.IsActive = 0 THEN N'Already inactive when contact history started' END
    FROM dbo.Contact ct JOIN dbo.Client c ON c.ClientId = ct.ClientId;
END
GO

-- 1.3.0: who receives invoices is set only on contacts. A client-level billing e-mail from an earlier version
-- becomes a contact that receives invoices but doesn't raise tickets (or marks the contact that already has it).
IF COL_LENGTH(N'dbo.Client', N'BillingEmail') IS NOT NULL
BEGIN
    EXEC (N'
    UPDATE ct SET IsBillingContact = 1
    FROM dbo.Contact ct JOIN dbo.Client c ON c.ClientId = ct.ClientId
    WHERE ct.IsActive = 1 AND ct.Email = LTRIM(RTRIM(c.BillingEmail));

    DECLARE @m TABLE (ClientId int, Email nvarchar(320), Since date);
    INSERT @m
    SELECT c.ClientId, LTRIM(RTRIM(c.BillingEmail)), CAST(c.CreatedAt AS date) FROM dbo.Client c
    WHERE NULLIF(LTRIM(RTRIM(c.BillingEmail)), N'''') IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dbo.Contact ct WHERE ct.ClientId = c.ClientId AND ct.IsActive = 1 AND ct.Email = LTRIM(RTRIM(c.BillingEmail)));

    DECLARE @new TABLE (ContactId int, ClientId int);
    INSERT dbo.Contact (ClientId, FullName, Email, IsNamedContact, IsBillingContact)
    OUTPUT inserted.ContactId, inserted.ClientId INTO @new
    SELECT m.ClientId,
           CASE WHEN EXISTS (SELECT 1 FROM dbo.Contact x WHERE x.ClientId = m.ClientId AND x.FullName = N''Accounts'') THEN N''Accounts (billing)'' ELSE N''Accounts'' END,
           m.Email, 0, 1
    FROM @m m;
    INSERT dbo.ContactPeriod (ContactId, StartDate) SELECT n.ContactId, m.Since FROM @new n JOIN @m m ON m.ClientId = n.ClientId;
    IF @@ROWCOUNT > 0 PRINT N''Billing e-mails moved to contacts that receive invoices (called Accounts).'';

    ALTER TABLE dbo.Client DROP COLUMN BillingEmail;');
END
GO

IF OBJECT_ID(N'dbo.OnboardingItem') IS NULL
CREATE TABLE dbo.OnboardingItem (
    AgreementId   int           NOT NULL CONSTRAINT FK_OnboardingItem_Agreement REFERENCES dbo.Agreement (AgreementId),
    ItemCode      varchar(30)   NOT NULL,
    SortOrder     int           NOT NULL,
    Description   nvarchar(400) NOT NULL,
    IsRequired    bit           NOT NULL,
    CompletedDate date          NULL,
    Notes         nvarchar(1000) NULL,
    CONSTRAINT PK_OnboardingItem PRIMARY KEY (AgreementId, ItemCode));

IF OBJECT_ID(N'dbo.PriceChange') IS NULL
CREATE TABLE dbo.PriceChange (
    PriceChangeId  int IDENTITY(1,1) CONSTRAINT PK_PriceChange PRIMARY KEY,
    AgreementId    int  NOT NULL CONSTRAINT FK_PriceChange_Agreement REFERENCES dbo.Agreement (AgreementId),
    NewPriceListId int  NOT NULL CONSTRAINT FK_PriceChange_PriceList REFERENCES dbo.PriceList (PriceListId),
    NotifiedDate   date NOT NULL,
    EffectiveDate  date NOT NULL);

IF OBJECT_ID(N'dbo.Ticket') IS NULL
CREATE TABLE dbo.Ticket (
    TicketId           int IDENTITY(1,1) CONSTRAINT PK_Ticket PRIMARY KEY,
    -- 2.10.0: was a PERSISTED computed column reading ('MW-' + ...). It is a real column now,
    -- because the prefix belongs to the service and a computed column can only see its own row;
    -- the service is two joins away. usp_Ticket_Open fills it in, the way usp_Agreement_Create
    -- always has for AgreementRef. Existing references were carried across unchanged.
    TicketRef          varchar(30)   NOT NULL,
    AgreementId        int           NOT NULL CONSTRAINT FK_Ticket_Agreement REFERENCES dbo.Agreement (AgreementId),
    InstanceId         int           NULL CONSTRAINT FK_Ticket_Instance REFERENCES dbo.Instance (InstanceId),
    ContactId          int           NULL CONSTRAINT FK_Ticket_Contact REFERENCES dbo.Contact (ContactId),
    Severity           varchar(10)   NOT NULL CONSTRAINT CK_Ticket_Severity CHECK (Severity IN ('Critical', 'Standard')),
    WorkType           varchar(20)   NOT NULL CONSTRAINT DF_Ticket_WorkType DEFAULT 'Support'
                       CONSTRAINT CK_Ticket_WorkType CHECK (WorkType IN ('Support', 'PlannedOutOfHours', 'Project')),
    Title              nvarchar(200) NOT NULL,
    Description        nvarchar(max) NULL,
    Channel            nvarchar(50)  NULL,
    RaisedAt           datetime2(0)  NOT NULL,
    ResponseDueAt      datetime2(0)  NOT NULL,
    FirstResponseAt    datetime2(0)  NULL,
    Status             varchar(30)   NOT NULL CONSTRAINT DF_Ticket_Status DEFAULT 'Open'
                       CONSTRAINT CK_Ticket_Status CHECK (Status IN ('Open', 'InProgress', 'AwaitingClient', 'AwaitingEstimateApproval', 'Resolved', 'Closed')),
    EstimateHours      decimal(6,2)  NULL,
    EstimateSentAt     datetime2(0)  NULL,
    EstimateApprovedAt datetime2(0)  NULL,
    ResolvedAt         datetime2(0)  NULL,
    Resolution         nvarchar(max) NULL,
    CreatedAt          datetime2(0)  NOT NULL CONSTRAINT DF_Ticket_CreatedAt DEFAULT SYSDATETIME());

IF OBJECT_ID(N'dbo.Invoice') IS NULL
CREATE TABLE dbo.Invoice (
    InvoiceId   int IDENTITY(1,1) CONSTRAINT PK_Invoice PRIMARY KEY,
    InvoiceNo   varchar(30)   NOT NULL CONSTRAINT UQ_Invoice_No UNIQUE,
    ClientId    int           NOT NULL CONSTRAINT FK_Invoice_Client REFERENCES dbo.Client (ClientId),
    EngagementId int          NULL CONSTRAINT FK_Invoice_Engagement REFERENCES dbo.Engagement (EngagementId),  -- NULL = a free-text invoice for the client
    InvoiceDate date          NOT NULL,
    DueDate     date          NOT NULL,
    SubTotal    decimal(10,2) NOT NULL CONSTRAINT DF_Invoice_SubTotal DEFAULT 0,
    VatRatePct  decimal(5,2)  NOT NULL CONSTRAINT DF_Invoice_VatRate DEFAULT 0,
    VatAmount   decimal(10,2) NOT NULL CONSTRAINT DF_Invoice_Vat DEFAULT 0,
    Total       decimal(10,2) NOT NULL CONSTRAINT DF_Invoice_Total DEFAULT 0,
    Status      varchar(10)   NOT NULL CONSTRAINT DF_Invoice_Status DEFAULT 'Draft'
                CONSTRAINT CK_Invoice_Status CHECK (Status IN ('Draft', 'Sent', 'Paid', 'Void')),
    SentAt      date          NULL,
    PaidAt      date          NULL,
    Notes       nvarchar(1000) NULL,
    CreatedAt   datetime2(0)  NOT NULL CONSTRAINT DF_Invoice_CreatedAt DEFAULT SYSDATETIME());

IF OBJECT_ID(N'dbo.BillingCycle') IS NULL
CREATE TABLE dbo.BillingCycle (
    BillingCycleId     int IDENTITY(1,1) CONSTRAINT PK_BillingCycle PRIMARY KEY,
    AgreementId        int          NOT NULL CONSTRAINT FK_BillingCycle_Agreement REFERENCES dbo.Agreement (AgreementId),
    CycleNumber        int          NOT NULL,
    StartDate          date         NOT NULL,
    EndDate            date         NOT NULL,
    PriceListId        int          NOT NULL CONSTRAINT FK_BillingCycle_PriceList REFERENCES dbo.PriceList (PriceListId),
    IncludedHours      decimal(5,2) NOT NULL,
    IncludedHoursUsed  decimal(6,2) NOT NULL CONSTRAINT DF_BillingCycle_Used DEFAULT 0,
    FeeInvoiceId       int          NULL CONSTRAINT FK_BillingCycle_FeeInvoice REFERENCES dbo.Invoice (InvoiceId),
    ArrearsProcessedAt datetime2(0) NULL,
    CONSTRAINT UQ_BillingCycle UNIQUE (AgreementId, CycleNumber));

IF OBJECT_ID(N'dbo.InvoiceLine') IS NULL
CREATE TABLE dbo.InvoiceLine (
    InvoiceLineId  int IDENTITY(1,1) CONSTRAINT PK_InvoiceLine PRIMARY KEY,
    InvoiceId      int           NOT NULL CONSTRAINT FK_InvoiceLine_Invoice REFERENCES dbo.Invoice (InvoiceId),
    LineType       varchar(20)   NOT NULL CONSTRAINT CK_InvoiceLine_Type CHECK (LineType IN ('MonthlyFee', 'BusinessHours', 'OutOfHours', 'Project', 'Adjustment', 'Info', 'PrepaidPurchase', 'PrepaidDrawn', 'Consultancy', 'FixedFee', 'CapDiscount', 'Other')),
    BillingCycleId int           NULL,
    WorkDate       date          NULL,          -- consultancy lines: the day the work was done
    RateType       varchar(20)   NULL,          -- which rate band the line was charged at
    InstanceId     int           NULL,
    TicketId       int           NULL,
    Description    nvarchar(500) NOT NULL,
    Quantity       decimal(9,2)  NOT NULL,
    UnitPrice      decimal(9,2)  NOT NULL,
    Amount         decimal(10,2) NOT NULL);

IF OBJECT_ID(N'dbo.TimeEntry') IS NULL
CREATE TABLE dbo.TimeEntry (
    TimeEntryId  int IDENTITY(1,1) CONSTRAINT PK_TimeEntry PRIMARY KEY,
    EngagementId int          NOT NULL CONSTRAINT FK_TimeEntry_Engagement REFERENCES dbo.Engagement (EngagementId),
    TicketId    int           NULL CONSTRAINT FK_TimeEntry_Ticket REFERENCES dbo.Ticket (TicketId),
    WorkStart   datetime2(0)  NOT NULL,
    Minutes     int           NOT NULL CONSTRAINT CK_TimeEntry_Minutes CHECK (Minutes > 0),
    RateType    varchar(20)   NOT NULL CONSTRAINT CK_TimeEntry_Rate CHECK (RateType IN ('BusinessHours', 'OutOfHours')),
    Description nvarchar(1000) NOT NULL,
    IsBillable  bit           NOT NULL CONSTRAINT DF_TimeEntry_Billable DEFAULT 1,
    InvoiceId   int           NULL CONSTRAINT FK_TimeEntry_Invoice REFERENCES dbo.Invoice (InvoiceId),
    CreatedAt   datetime2(0)  NOT NULL CONSTRAINT DF_TimeEntry_CreatedAt DEFAULT SYSDATETIME());

IF OBJECT_ID(N'dbo.WeeklyReportLog') IS NULL
CREATE TABLE dbo.WeeklyReportLog (
    WeeklyReportLogId int IDENTITY(1,1) CONSTRAINT PK_WeeklyReportLog PRIMARY KEY,
    InstanceId        int           NOT NULL CONSTRAINT FK_WeeklyReportLog_Instance REFERENCES dbo.Instance (InstanceId),
    WeekEnding        date          NOT NULL,
    SentAt            datetime2(0)  NOT NULL,
    OverallStatus     varchar(10)   NULL CONSTRAINT CK_WeeklyReportLog_Status CHECK (OverallStatus IN ('Red', 'Amber', 'Green')),
    CriticalCount     int           NULL,
    WarningCount      int           NULL,
    FollowUpTicketId  int           NULL CONSTRAINT FK_WeeklyReportLog_Ticket REFERENCES dbo.Ticket (TicketId),
    Notes             nvarchar(max) NULL,
    CONSTRAINT UQ_WeeklyReportLog UNIQUE (InstanceId, WeekEnding));

IF OBJECT_ID(N'dbo.Quote') IS NULL
CREATE TABLE dbo.Quote (
    QuoteId        int IDENTITY(1,1) CONSTRAINT PK_Quote PRIMARY KEY,
    QuoteRef       AS ('MQ-' + RIGHT('0000' + CONVERT(varchar(10), QuoteId), 4)) PERSISTED,
    ClientId       int           NOT NULL CONSTRAINT FK_Quote_Client REFERENCES dbo.Client (ClientId),
    TicketId       int           NULL CONSTRAINT FK_Quote_Ticket REFERENCES dbo.Ticket (TicketId),
    Title          nvarchar(200) NOT NULL,
    Scope          nvarchar(max) NULL,
    EstimatedHours decimal(7,2)  NULL,
    Price          decimal(10,2) NULL,
    Status         varchar(10)   NOT NULL CONSTRAINT DF_Quote_Status DEFAULT 'Draft'
                   CONSTRAINT CK_Quote_Status CHECK (Status IN ('Draft', 'Sent', 'Accepted', 'Declined', 'Invoiced')),
    SentDate       date          NULL,
    DecisionDate   date          NULL,
    CreatedAt      datetime2(0)  NOT NULL CONSTRAINT DF_Quote_CreatedAt DEFAULT SYSDATETIME());
GO

-- 2.8.0: an instance is the CLIENT'S server, and an agreement or a piece of work COVERS some of
-- them. Before this, dbo.Instance required an AgreementId, so a health check sold per instance had
-- nowhere to name the instances it checked and stored a bare UnitCount instead - which is why the
-- health-check credit on the price sheet ("provided the agreement covers the same instances") could
-- not be computed at all. These two tables are what make it expressible.

-- What one support agreement covers, and on what terms. PricedAsFullInstance and AgreedMonthlyFee
-- live here rather than on dbo.Instance because they are terms of a coverage, not facts about the
-- server: "this busy readable secondary is quoted as a full instance" is something an agreement
-- says, and the same server re-covered later is free to say something else.
--
-- Append-only on the pricing columns: repricing closes the row and opens a new one
-- (usp_Agreement_RepriceInstance), so a past billing cycle always re-derives the fee it charged.
IF OBJECT_ID(N'dbo.AgreementInstance') IS NULL
BEGIN
    CREATE TABLE dbo.AgreementInstance (
        AgreementInstanceId  int IDENTITY(1,1) CONSTRAINT PK_AgreementInstance PRIMARY KEY,
        AgreementId          int          NOT NULL CONSTRAINT FK_AgreementInstance_Agreement REFERENCES dbo.Agreement (AgreementId),
        InstanceId           int          NOT NULL CONSTRAINT FK_AgreementInstance_Instance REFERENCES dbo.Instance (InstanceId),
        CoveredFrom          date         NOT NULL,
        CoveredTo            date         NULL,      -- last day covered; NULL = still covered
        PricedAsFullInstance bit          NOT NULL CONSTRAINT DF_AgreementInstance_Full DEFAULT 0,
        AgreedMonthlyFee     decimal(9,2) NULL,      -- bespoke price; required for non-production
        CONSTRAINT CK_AgreementInstance_Dates CHECK (CoveredTo IS NULL OR CoveredTo >= CoveredFrom));
    CREATE INDEX IX_AgreementInstance_Agreement ON dbo.AgreementInstance (AgreementId);
    CREATE INDEX IX_AgreementInstance_Instance ON dbo.AgreementInstance (InstanceId);
END
GO

-- Which instances a piece of work looked at. A health check priced per instance derives its unit
-- count from this rather than being told a number, and the health-check credit is the intersection
-- of this and what the agreement covers.
IF OBJECT_ID(N'dbo.EngagementInstance') IS NULL
CREATE TABLE dbo.EngagementInstance (
    EngagementId int NOT NULL CONSTRAINT FK_EngagementInstance_Engagement REFERENCES dbo.Engagement (EngagementId),
    InstanceId   int NOT NULL CONSTRAINT FK_EngagementInstance_Instance REFERENCES dbo.Instance (InstanceId),
    CONSTRAINT PK_EngagementInstance PRIMARY KEY (EngagementId, InstanceId));
GO

-- What a quote is made of. usp_Quote_Add still takes a single title and price for the simple case;
-- lines are for a quote that itemises, and they are what usp_Quote_Html prints.
IF OBJECT_ID(N'dbo.QuoteLine') IS NULL
CREATE TABLE dbo.QuoteLine (
    QuoteLineId int IDENTITY(1,1) CONSTRAINT PK_QuoteLine PRIMARY KEY,
    QuoteId     int           NOT NULL CONSTRAINT FK_QuoteLine_Quote REFERENCES dbo.Quote (QuoteId),
    SortOrder   int           NOT NULL CONSTRAINT DF_QuoteLine_Sort DEFAULT 0,
    Description nvarchar(400) NOT NULL,
    Quantity    decimal(9,2)  NULL,
    UnitPrice   decimal(10,2) NULL,
    Amount      decimal(10,2) NULL);
GO

-- When work is done, and what that multiplies the rate by. Rows rather than columns so the bands
-- and their multipliers are changeable without a schema change; the clock boundaries that decide
-- which band a time falls in are settings, beside BusinessHoursStart and BusinessHoursEnd.
IF OBJECT_ID(N'dbo.RateBand') IS NULL
CREATE TABLE dbo.RateBand (
    Band               varchar(20)   NOT NULL CONSTRAINT PK_RateBand PRIMARY KEY,
    Description        nvarchar(200) NOT NULL,
    Multiplier         decimal(5,2)  NOT NULL CONSTRAINT CK_RateBand_Multiplier CHECK (Multiplier > 0),
    CountsAsOutOfHours bit           NOT NULL,
    SortOrder          int           NOT NULL);
GO

-- 1.4.0: pre-paid support hours, bought as an add-on at a negotiated rate.
-- They cover business-hours support only; out-of-hours work is always billed at the out-of-hours rate.
IF OBJECT_ID(N'dbo.PrepaidPackage') IS NULL
CREATE TABLE dbo.PrepaidPackage (
    PackageId       int IDENTITY(1,1) CONSTRAINT PK_PrepaidPackage PRIMARY KEY,
    PackageRef      AS ('PH-' + RIGHT('0000' + CONVERT(varchar(10), PackageId), 4)) PERSISTED,
    AgreementId     int           NOT NULL CONSTRAINT FK_PrepaidPackage_Agreement REFERENCES dbo.Agreement (AgreementId),
    PurchasedOn     date          NOT NULL,
    Hours           decimal(7,2)  NOT NULL CONSTRAINT CK_PrepaidPackage_Hours CHECK (Hours > 0),
    HourlyRate      decimal(9,2)  NOT NULL CONSTRAINT CK_PrepaidPackage_Rate CHECK (HourlyRate >= 0),
    Price           AS (CAST(Hours * HourlyRate AS decimal(10,2))) PERSISTED,
    StartsOn        date          NOT NULL,      -- first day the hours can be used
    ExpiresOn       date          NULL,          -- last day they can be used; NULL = no expiry
    InvoiceId       int           NULL CONSTRAINT FK_PrepaidPackage_Invoice REFERENCES dbo.Invoice (InvoiceId),
    Status          varchar(10)   NOT NULL CONSTRAINT DF_PrepaidPackage_Status DEFAULT 'Active'
                    CONSTRAINT CK_PrepaidPackage_Status CHECK (Status IN ('Active', 'Cancelled')),
    Notes           nvarchar(1000) NULL,
    CreatedAt       datetime2(0)  NOT NULL CONSTRAINT DF_PrepaidPackage_CreatedAt DEFAULT SYSDATETIME(),
    CONSTRAINT CK_PrepaidPackage_Dates CHECK (ExpiresOn IS NULL OR ExpiresOn >= StartsOn));

-- 1.4.1: packages never cover out-of-hours work (1.4.0 had an optional ratio)
IF COL_LENGTH(N'dbo.PrepaidPackage', N'OutOfHoursRatio') IS NOT NULL
BEGIN
    IF OBJECT_ID(N'dbo.CK_PrepaidPackage_Ooh') IS NOT NULL ALTER TABLE dbo.PrepaidPackage DROP CONSTRAINT CK_PrepaidPackage_Ooh;
    ALTER TABLE dbo.PrepaidPackage DROP COLUMN OutOfHoursRatio;
END

-- hours taken from a package by an arrears invoice (voiding that invoice gives them back)
IF OBJECT_ID(N'dbo.PrepaidUsage') IS NULL
CREATE TABLE dbo.PrepaidUsage (
    UsageId        int IDENTITY(1,1) CONSTRAINT PK_PrepaidUsage PRIMARY KEY,
    PackageId      int          NOT NULL CONSTRAINT FK_PrepaidUsage_Package REFERENCES dbo.PrepaidPackage (PackageId),
    InvoiceId      int          NOT NULL CONSTRAINT FK_PrepaidUsage_Invoice REFERENCES dbo.Invoice (InvoiceId),
    BillingCycleId int          NULL,
    TicketId       int          NULL CONSTRAINT FK_PrepaidUsage_Ticket REFERENCES dbo.Ticket (TicketId),
    RateType       varchar(20)  NOT NULL,        -- always BusinessHours
    WorkedHours    decimal(9,2) NOT NULL,        -- chargeable support time covered
    HoursUsed      decimal(9,2) NOT NULL,        -- pre-paid hours taken (the same)
    CreatedAt      datetime2(0) NOT NULL CONSTRAINT DF_PrepaidUsage_CreatedAt DEFAULT SYSDATETIME());

-- 1.5.0: each ticket has a rate. Time logged on it is charged at that rate unless the time entry says otherwise.
-- BusinessHours | OutOfHours | ByTimeOfWork (each time entry rated by when the work was done)
IF COL_LENGTH(N'dbo.Ticket', N'RateType') IS NULL
BEGIN
    ALTER TABLE dbo.Ticket ADD RateType varchar(20) NOT NULL CONSTRAINT DF_Ticket_RateType DEFAULT 'BusinessHours'
        CONSTRAINT CK_Ticket_RateType CHECK (RateType IN ('BusinessHours', 'OutOfHours', 'ByTimeOfWork'));
    -- tickets from before keep the old behaviour: rated by the time of work (planned out-of-hours work: out of hours)
    EXEC (N'UPDATE dbo.Ticket SET RateType = CASE WHEN WorkType = ''PlannedOutOfHours'' THEN ''OutOfHours'' ELSE ''ByTimeOfWork'' END;');
END

IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_InvoiceLine_Type' AND definition NOT LIKE N'%Consultancy%')
BEGIN
    ALTER TABLE dbo.InvoiceLine DROP CONSTRAINT CK_InvoiceLine_Type;
    ALTER TABLE dbo.InvoiceLine ADD CONSTRAINT CK_InvoiceLine_Type
        CHECK (LineType IN ('MonthlyFee', 'BusinessHours', 'OutOfHours', 'Project', 'Adjustment', 'Info', 'PrepaidPurchase', 'PrepaidDrawn', 'Consultancy', 'FixedFee', 'Other'));
END

/*---------------------------------------------------------------------------
  2.9.0: a price cap is part of the price, not an adjustment.

  A capped per-instance engagement had its cap discount written as a negative
  'Adjustment' line carrying the engagement's id - which is exactly the shape
  the health-check credit looks for when it works out how much credit has
  already been handed over. fn_HealthCheckClawback, usp_Agreement_HealthCheckCredit
  and usp_Agreement_ApplyHealthCheckCredit all read "LineType = 'Adjustment'
  AND Amount < 0" against the engagement, because that is how the credit
  itself is written.

  So a capped health check had its cap discount counted as credit already
  given: @Give = @Earned - @Allowed under-credited the client by the size of
  the discount, and the clawback over-stated what was owed back by the same
  figure. Nothing caught it because the two tests pass either side and never
  meet - the credit tests price 1450 + 350x2 under a 3500 cap, so no cap line
  is ever written, and the cap test is a different engagement that credit is
  never applied to. The cap and the credit are both promises on page 1 of the
  price sheet, so the first estate large enough to cap that then signs an
  agreement is the sale it would have bitten on.

  The line keeps its wording, its amount, its position in the document and
  its place in the invoice total. Only its type changes, so no invoice moves.
---------------------------------------------------------------------------*/
IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_InvoiceLine_Type' AND definition NOT LIKE N'%CapDiscount%')
BEGIN
    ALTER TABLE dbo.InvoiceLine DROP CONSTRAINT CK_InvoiceLine_Type;
    ALTER TABLE dbo.InvoiceLine ADD CONSTRAINT CK_InvoiceLine_Type
        CHECK (LineType IN ('MonthlyFee', 'BusinessHours', 'OutOfHours', 'Project', 'Adjustment', 'Info', 'PrepaidPurchase', 'PrepaidDrawn', 'Consultancy', 'FixedFee', 'CapDiscount', 'Other'));
    -- cap lines already written are reclassified, so an upgraded database stops mis-reading its
    -- own history. The wording is generated in exactly one place (usp_Billing_Run below), so
    -- matching on it cannot catch an adjustment somebody typed by hand.
    UPDATE dbo.InvoiceLine SET LineType = 'CapDiscount'
    WHERE LineType = 'Adjustment' AND Amount < 0 AND Description LIKE N'Estate price capped at %';
END

-- 2.6.0: invoice numbers only ever go up. The counter remembers the highest number
-- handed out for a year, so deleting an invoice leaves a gap instead of freeing its number.
IF OBJECT_ID(N'dbo.InvoiceNumber') IS NULL
CREATE TABLE dbo.InvoiceNumber (
    SeriesYear int NOT NULL CONSTRAINT PK_InvoiceNumber PRIMARY KEY,
    LastNumber int NOT NULL CONSTRAINT CK_InvoiceNumber_Last CHECK (LastNumber >= 0));
GO
-- start it from the invoices already there
INSERT dbo.InvoiceNumber (SeriesYear, LastNumber)
SELECT YEAR(i.InvoiceDate), MAX(TRY_CONVERT(int, RIGHT(i.InvoiceNo, 4)))
FROM dbo.Invoice i
WHERE TRY_CONVERT(int, RIGHT(i.InvoiceNo, 4)) IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.InvoiceNumber n WHERE n.SeriesYear = YEAR(i.InvoiceDate))
GROUP BY YEAR(i.InvoiceDate);
GO

-- 2.4.0: settings hold the logo now, so Value has to be long
IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Setting') AND name = N'Value' AND max_length <> -1)
    ALTER TABLE dbo.Setting ALTER COLUMN Value nvarchar(max) NULL;

-- 2.3.0: how a pre-paid package is billed, and each engagement's own billing rhythm
IF COL_LENGTH(N'dbo.PrepaidPackage', N'BillingMethod') IS NULL
BEGIN
    ALTER TABLE dbo.PrepaidPackage ADD BillingMethod varchar(20) NOT NULL
        CONSTRAINT DF_PrepaidPackage_BillingMethod DEFAULT 'NextCycle'
        CONSTRAINT CK_PrepaidPackage_BillingMethod CHECK (BillingMethod IN ('NextCycle', 'OwnInvoice', 'NotBilled'));
    -- packages already on an invoice were billed on their own; the rest are waiting to go on a cycle invoice
    EXEC (N'UPDATE dbo.PrepaidPackage SET BillingMethod = CASE WHEN InvoiceId IS NOT NULL THEN ''OwnInvoice''
                                                               WHEN Status = ''Cancelled'' THEN ''NotBilled''
                                                               ELSE ''NextCycle'' END;');
END

/*---------------------------------------------------------------------------
  2.7.1: usp_Agreement_Create takes @InitialTermMonths. The term used to come
  only from the price list, so every agreement got the standard three months.
  The health check credit is given against a six-month term, which needs one
  agreement to differ from the price list without inventing a second one.
---------------------------------------------------------------------------*/

IF COL_LENGTH(N'dbo.Engagement', N'BillingEveryDays') IS NULL
    ALTER TABLE dbo.Engagement ADD BillingEveryDays int NULL
        CONSTRAINT CK_Engagement_BillingEveryDays CHECK (BillingEveryDays IS NULL OR BillingEveryDays BETWEEN 1 AND 365);

/*---------------------------------------------------------------------------
  2.7.0: per-instance pricing. Productised work - a health check across an
  estate - is sold by the instance rather than by the day, so that automating
  the work makes it more profitable instead of less. The columns go on first,
  then the two constraints are replaced to let the new mode through.
---------------------------------------------------------------------------*/
IF COL_LENGTH(N'dbo.Engagement', N'FirstUnitPrice') IS NULL
    ALTER TABLE dbo.Engagement ADD
        UnitCount      int           NULL,
        FirstUnitPrice decimal(10,2) NULL,
        ExtraUnitPrice decimal(10,2) NULL,
        PriceCap       decimal(10,2) NULL,
        CONSTRAINT CK_Engagement_Units CHECK (
            (UnitCount      IS NULL OR UnitCount      >= 1) AND
            (FirstUnitPrice IS NULL OR FirstUnitPrice >= 0) AND
            (ExtraUnitPrice IS NULL OR ExtraUnitPrice >= 0) AND
            (PriceCap       IS NULL OR PriceCap       >  0));
GO

IF COL_LENGTH(N'dbo.Engagement', N'UnitTotal') IS NULL
    ALTER TABLE dbo.Engagement ADD
        UnitTotal AS (CASE WHEN FirstUnitPrice IS NULL THEN NULL
                           WHEN PriceCap IS NOT NULL
                                AND FirstUnitPrice + ISNULL(ExtraUnitPrice, 0) * (ISNULL(UnitCount, 1) - 1) > PriceCap
                                THEN PriceCap
                           ELSE FirstUnitPrice + ISNULL(ExtraUnitPrice, 0) * (ISNULL(UnitCount, 1) - 1) END) PERSISTED;
GO

IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Engagement_Mode' AND definition NOT LIKE N'%PerInstance%')
BEGIN
    ALTER TABLE dbo.Engagement DROP CONSTRAINT CK_Engagement_Mode;
    ALTER TABLE dbo.Engagement ADD CONSTRAINT CK_Engagement_Mode
        CHECK (BillingMode IN ('AgreementCycle', 'DayRate', 'Hourly', 'FixedPrice', 'PerInstance'));
END

IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Engagement_Rates' AND definition NOT LIKE N'%FirstUnitPrice%')
BEGIN
    ALTER TABLE dbo.Engagement DROP CONSTRAINT CK_Engagement_Rates;
    ALTER TABLE dbo.Engagement ADD CONSTRAINT CK_Engagement_Rates CHECK (
        (BillingMode = 'DayRate'     AND DayRate        IS NOT NULL) OR
        (BillingMode = 'Hourly'      AND HourlyRate     IS NOT NULL) OR
        (BillingMode = 'FixedPrice'  AND FixedPrice     IS NOT NULL) OR
        (BillingMode = 'PerInstance' AND FirstUnitPrice IS NOT NULL) OR
         BillingMode = 'AgreementCycle');
END

/*---------------------------------------------------------------------------
  2.0.0: engagements. Databases from 1.x hang everything off the agreement;
  from here an agreement is one kind of engagement and invoices, time and
  billing hang off the engagement instead. Existing data is moved across.
---------------------------------------------------------------------------*/
IF COL_LENGTH(N'dbo.Agreement', N'EngagementId') IS NULL
    ALTER TABLE dbo.Agreement ADD EngagementId int NULL CONSTRAINT FK_Agreement_Engagement REFERENCES dbo.Engagement (EngagementId);

IF COL_LENGTH(N'dbo.InvoiceLine', N'WorkDate') IS NULL
    ALTER TABLE dbo.InvoiceLine ADD WorkDate date NULL;

IF COL_LENGTH(N'dbo.InvoiceLine', N'RateType') IS NULL
    ALTER TABLE dbo.InvoiceLine ADD RateType varchar(20) NULL;

IF COL_LENGTH(N'dbo.InvoiceLine', N'EngagementId') IS NULL
    ALTER TABLE dbo.InvoiceLine ADD EngagementId int NULL CONSTRAINT FK_InvoiceLine_Engagement REFERENCES dbo.Engagement (EngagementId);

IF COL_LENGTH(N'dbo.Invoice', N'ClientId') IS NULL
    ALTER TABLE dbo.Invoice ADD ClientId int NULL CONSTRAINT FK_Invoice_Client REFERENCES dbo.Client (ClientId),
                                EngagementId int NULL CONSTRAINT FK_Invoice_Engagement REFERENCES dbo.Engagement (EngagementId);

IF COL_LENGTH(N'dbo.TimeEntry', N'EngagementId') IS NULL
    ALTER TABLE dbo.TimeEntry ADD EngagementId int NULL CONSTRAINT FK_TimeEntry_Engagement REFERENCES dbo.Engagement (EngagementId);
GO

-- every agreement becomes a monitoring engagement, keeping its own reference
INSERT dbo.Engagement (EngagementRef, ClientId, EngagementType, Name, BillingMode, Status, StartDate, EndDate)
SELECT a.AgreementRef, a.ClientId, 'Monitoring', N'Molehill Watch SQL Server support', 'AgreementCycle',
       CASE WHEN a.EndDate IS NOT NULL AND a.EndDate < CAST(SYSDATETIME() AS date) THEN 'Completed' ELSE 'Active' END,
       a.StartDate, a.EndDate
FROM dbo.Agreement a
WHERE a.EngagementId IS NULL AND NOT EXISTS (SELECT 1 FROM dbo.Engagement e WHERE e.EngagementRef = a.AgreementRef);

UPDATE a SET a.EngagementId = e.EngagementId
FROM dbo.Agreement a JOIN dbo.Engagement e ON e.EngagementRef = a.AgreementRef
WHERE a.EngagementId IS NULL;
GO

-- invoices and time move from the agreement to its engagement
IF COL_LENGTH(N'dbo.Invoice', N'AgreementId') IS NOT NULL
    EXEC(N'UPDATE i SET i.ClientId = a.ClientId, i.EngagementId = a.EngagementId
           FROM dbo.Invoice i JOIN dbo.Agreement a ON a.AgreementId = i.AgreementId WHERE i.ClientId IS NULL;');

-- 2.8.0 note: wrapped and guarded, because Ticket.AgreementId is dropped further down. Where the
-- column has gone there is nothing left for this to do - either 2.0.0 ran long ago or this is a
-- fresh install - but unguarded it stops the whole upgrade from compiling.
IF COL_LENGTH(N'dbo.Ticket', N'AgreementId') IS NOT NULL
    EXEC(N'UPDATE e SET e.EngagementId = a.EngagementId
           FROM dbo.TimeEntry e JOIN dbo.Ticket t ON t.TicketId = e.TicketId JOIN dbo.Agreement a ON a.AgreementId = t.AgreementId
           WHERE e.EngagementId IS NULL;');
GO

IF COL_LENGTH(N'dbo.Invoice', N'AgreementId') IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dbo.Invoice WHERE ClientId IS NULL)
BEGIN
    DECLARE @fk sysname = (SELECT name FROM sys.foreign_keys WHERE parent_object_id = OBJECT_ID(N'dbo.Invoice') AND name LIKE N'FK_Invoice_Agreement%');
    IF @fk IS NOT NULL EXEC(N'ALTER TABLE dbo.Invoice DROP CONSTRAINT ' + @fk);
    ALTER TABLE dbo.Invoice DROP COLUMN AgreementId;
    PRINT N'Invoices moved from agreements to engagements.';
END
GO

-- once everything is across, the new links are required
IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Agreement') AND name = N'EngagementId' AND is_nullable = 1)
   AND NOT EXISTS (SELECT 1 FROM dbo.Agreement WHERE EngagementId IS NULL)
BEGIN
    ALTER TABLE dbo.Agreement ALTER COLUMN EngagementId int NOT NULL;
    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UQ_Agreement_Engagement' AND object_id = OBJECT_ID(N'dbo.Agreement'))
        CREATE UNIQUE INDEX UQ_Agreement_Engagement ON dbo.Agreement (EngagementId);
END

IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Invoice') AND name = N'ClientId' AND is_nullable = 1)
   AND NOT EXISTS (SELECT 1 FROM dbo.Invoice WHERE ClientId IS NULL)
    ALTER TABLE dbo.Invoice ALTER COLUMN ClientId int NOT NULL;

IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.TimeEntry') AND name = N'EngagementId' AND is_nullable = 1)
   AND NOT EXISTS (SELECT 1 FROM dbo.TimeEntry WHERE EngagementId IS NULL)
    ALTER TABLE dbo.TimeEntry ALTER COLUMN EngagementId int NOT NULL;

-- consultancy time has no ticket
IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.TimeEntry') AND name = N'TicketId' AND is_nullable = 0)
    ALTER TABLE dbo.TimeEntry ALTER COLUMN TicketId int NULL;
GO

/*-----------------------------------------------------------------------------
  2.8.0: instances and tickets move from the agreement to the client.

  An instance is the client's server. An agreement covers some of them
  (dbo.AgreementInstance) and a piece of work looks at some of them
  (dbo.EngagementInstance). A ticket belongs to the client and names the piece of
  work that bills it.

  Two things to know before reading the rest.

  First, the pre-flight below cannot stop the script. Deciding which of two
  agreements owns a duplicated instance needs a person, and an installer that
  runs as one file has no way to stop, ask and carry on. The only hard stop in
  this script is the RAISERROR WITH LOG at the top, which kills the connection
  and needs sysadmin, and would leave a half-applied upgrade with nothing said
  about why. So a failed check records itself in #MhBlock, prints loudly, and
  the steps that cannot be undone are skipped.

  Second, and because of the first: the half-migrated shape - both AgreementId
  and ClientId present, AgreementInstance filled in - has to be a shape the
  whole application works in, because somebody could be sitting in it for a
  while. Everything from here on reads the new columns and never needs the old
  ones to be gone.
-----------------------------------------------------------------------------*/

IF OBJECT_ID(N'tempdb..#MhBlock') IS NOT NULL DROP TABLE #MhBlock;
CREATE TABLE #MhBlock (Reason nvarchar(200), Detail nvarchar(1000));
GO

-- 1. Two live instances of the same name for one client, which the unique index below cannot hold.
--    Checked case-INSENSITIVELY on purpose: the default collation means ST-SQL01 and st-sql01 are
--    not duplicates today, because they sit on different agreements and are never compared, but
--    they will collide the moment the index is created. Reported separately or it reads as a
--    false positive.
IF COL_LENGTH(N'dbo.Instance', N'AgreementId') IS NOT NULL
EXEC(N'
INSERT #MhBlock (Reason, Detail)
SELECT N''Same instance name covered twice for one client'',
       c.ClientName + N'': "'' + MIN(i.InstanceName) + N''" on '' + CONVERT(nvarchar(10), COUNT(*)) + N'' agreements ('' +
       STUFF((SELECT N'', '' + a2.AgreementRef FROM dbo.Instance i2
              JOIN dbo.Agreement a2 ON a2.AgreementId = i2.AgreementId
              WHERE a2.ClientId = c.ClientId AND i2.InstanceName = MIN(i.InstanceName) AND i2.CoveredTo IS NULL
              ORDER BY a2.AgreementRef FOR XML PATH(N''''), TYPE).value(N''.'', N''nvarchar(max)''), 1, 2, N'''') + N'')''
FROM dbo.Instance i
JOIN dbo.Agreement a ON a.AgreementId = i.AgreementId
JOIN dbo.Client c ON c.ClientId = a.ClientId
WHERE i.CoveredTo IS NULL
GROUP BY c.ClientId, c.ClientName, UPPER(i.InstanceName)
HAVING COUNT(DISTINCT i.AgreementId) > 1;');
GO

-- 2. An instance that would end up covered by two agreements at once. The filtered index catches
--    the open case; this also reports ranges that overlapped in the PAST, which the index cannot
--    see and which mean one server''s monthly fee was on two agreements'' invoices for those
--    months. That is a warning about data that already exists, not something this change causes.
IF COL_LENGTH(N'dbo.Instance', N'AgreementId') IS NOT NULL
EXEC(N'
INSERT #MhBlock (Reason, Detail)
SELECT DISTINCT N''Instance covered by two agreements over the same dates'',
       c.ClientName + N'': "'' + i.InstanceName + N''" on '' + a.AgreementRef + N'' and '' + a2.AgreementRef
FROM dbo.Instance i
JOIN dbo.Agreement a ON a.AgreementId = i.AgreementId
JOIN dbo.Client c ON c.ClientId = a.ClientId
JOIN dbo.Instance i2 ON i2.InstanceName = i.InstanceName AND i2.InstanceId > i.InstanceId
JOIN dbo.Agreement a2 ON a2.AgreementId = i2.AgreementId AND a2.ClientId = a.ClientId AND a2.AgreementId <> a.AgreementId
WHERE i.CoveredFrom <= ISNULL(i2.CoveredTo, ''9999-12-31'')
  AND i2.CoveredFrom <= ISNULL(i.CoveredTo, ''9999-12-31'');');
GO

-- 3. A ticket whose agreement has no engagement to point it at. Should be impossible - the 2.0.0
--    block made Agreement.EngagementId NOT NULL - but it only did so when every agreement already
--    had one, so a database that failed that backfill is still legal and still nullable. Without
--    this check the NOT NULL below would quietly skip and leave tickets no billing path can find.
IF COL_LENGTH(N'dbo.Ticket', N'AgreementId') IS NOT NULL
EXEC(N'
INSERT #MhBlock (Reason, Detail)
SELECT N''Ticket on an agreement with no engagement'', t.TicketRef + N'' on '' + a.AgreementRef
FROM dbo.Ticket t JOIN dbo.Agreement a ON a.AgreementId = t.AgreementId
WHERE a.EngagementId IS NULL;');
GO

-- 4. Time whose engagement disagrees with its ticket''s. usp_Time_Log derives one from the other,
--    so this should be empty; it matters because after this change the ticket carries the
--    engagement, so a row that disagrees today would change which engagement bills that work -
--    and for time already invoiced, which engagement a past invoice looks like it belongs to.
IF COL_LENGTH(N'dbo.Ticket', N'AgreementId') IS NOT NULL
EXEC(N'
INSERT #MhBlock (Reason, Detail)
SELECT N''Time entry disagrees with its ticket about the engagement'',
       N''TimeEntry '' + CONVERT(nvarchar(10), e.TimeEntryId) + N'' on '' + t.TicketRef
FROM dbo.TimeEntry e
JOIN dbo.Ticket t ON t.TicketId = e.TicketId
JOIN dbo.Agreement a ON a.AgreementId = t.AgreementId
WHERE e.EngagementId <> a.EngagementId;');
GO

-- 5. Invoice lines pointing at instances or tickets that are not there. InvoiceLine.InstanceId and
--    .TicketId are plain ints with no foreign key, so this can already be true. Reported, never
--    blocking, and NO foreign keys are added here: doing that would turn old bad data into a
--    failed upgrade.
INSERT #MhBlock (Reason, Detail)
SELECT N'Invoice line points at an instance that is gone (reported only)',
       N'Invoice line ' + CONVERT(nvarchar(10), l.InvoiceLineId)
FROM dbo.InvoiceLine l
WHERE l.InstanceId IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dbo.Instance i WHERE i.InstanceId = l.InstanceId);

INSERT #MhBlock (Reason, Detail)
SELECT N'Invoice line points at a ticket that is gone (reported only)',
       N'Invoice line ' + CONVERT(nvarchar(10), l.InvoiceLineId)
FROM dbo.InvoiceLine l
WHERE l.TicketId IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dbo.Ticket t WHERE t.TicketId = l.TicketId);
GO

-- say what was found, loudly, because nothing else will
IF EXISTS (SELECT 1 FROM #MhBlock)
BEGIN
    PRINT N'';
    PRINT N'*** 2.8.0 upgrade: the data needs tidying before instances and tickets can finish moving.';
    PRINT N'*** Everything below that cannot be undone has been SKIPPED. Nothing is lost and the';
    PRINT N'*** application works as it is; fix these and run the upgrade again.';
    PRINT N'';
    DECLARE @r nvarchar(200), @d nvarchar(1000), @last nvarchar(200) = N'';
    DECLARE mh CURSOR LOCAL FAST_FORWARD FOR SELECT Reason, Detail FROM #MhBlock ORDER BY Reason, Detail;
    OPEN mh; FETCH NEXT FROM mh INTO @r, @d;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @r <> @last BEGIN PRINT N'  ' + @r + N':'; SET @last = @r; END
        PRINT N'      ' + @d;
        FETCH NEXT FROM mh INTO @r, @d;
    END
    CLOSE mh; DEALLOCATE mh;
    PRINT N'';
END
GO

-- reported-only rows must not block anything
DELETE FROM #MhBlock WHERE Reason LIKE N'%(reported only)';
GO

/*--- add, all nullable first, exactly as Invoice.ClientId was in 2.0.0 ---*/

-- 2.8.0: RateType now names a band, so the check that only allowed two values has to widen.
IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_TimeEntry_Rate' AND definition NOT LIKE N'%Saturday%')
BEGIN
    ALTER TABLE dbo.TimeEntry DROP CONSTRAINT CK_TimeEntry_Rate;
    ALTER TABLE dbo.TimeEntry ADD CONSTRAINT CK_TimeEntry_Rate
        CHECK (RateType IN ('BusinessHours', 'OutOfHours', 'Evening', 'Saturday', 'Overnight', 'Sunday', 'BankHoliday'));
END

-- and the same for a ticket's own rate type, which is the default band for time logged on it.
-- usp_Ticket_Open validates it against dbo.RateBand, so without this a ticket opened as
-- Saturday work passes the procedure's check and is then refused by the table.
IF EXISTS (SELECT 1 FROM sys.check_constraints WHERE name = N'CK_Ticket_RateType' AND definition NOT LIKE N'%Saturday%')
BEGIN
    ALTER TABLE dbo.Ticket DROP CONSTRAINT CK_Ticket_RateType;
    ALTER TABLE dbo.Ticket ADD CONSTRAINT CK_Ticket_RateType
        CHECK (RateType IN ('BusinessHours', 'OutOfHours', 'Evening', 'Saturday', 'Overnight', 'Sunday', 'BankHoliday', 'ByTimeOfWork'));
END

IF COL_LENGTH(N'dbo.Instance', N'ClientId') IS NULL
    ALTER TABLE dbo.Instance ADD ClientId int NULL CONSTRAINT FK_Instance_Client REFERENCES dbo.Client (ClientId);

IF COL_LENGTH(N'dbo.Ticket', N'ClientId') IS NULL
    ALTER TABLE dbo.Ticket ADD ClientId int NULL CONSTRAINT FK_Ticket_Client REFERENCES dbo.Client (ClientId),
                               EngagementId int NULL CONSTRAINT FK_Ticket_Engagement REFERENCES dbo.Engagement (EngagementId);

-- a rate this client gets instead of the house one, because what we charge is ours to decide.
-- NULL means "whatever the price list or the settings say".
IF COL_LENGTH(N'dbo.Client', N'DayRate') IS NULL
    ALTER TABLE dbo.Client ADD DayRate           decimal(9,2) NULL,
                               HourlyRate        decimal(9,2) NULL,
                               BusinessHoursRate decimal(9,2) NULL,
                               OutOfHoursRate    decimal(9,2) NULL;

-- what this piece of time was actually charged at, decided when it was logged. ChargeRate is
-- stored rather than worked out again later, so changing how a rate is resolved - or how the
-- multiplier rounds - can never move a figure on an invoice already sent.
IF COL_LENGTH(N'dbo.TimeEntry', N'ChargeRate') IS NULL
    ALTER TABLE dbo.TimeEntry ADD RateBand       varchar(20)  NULL,
                                  BaseRate       decimal(9,2) NULL,
                                  RateMultiplier decimal(5,2) NULL,
                                  ChargeRate     decimal(9,2) NULL,
                                  RateSource     varchar(20)  NULL;   -- which rule gave the rate, for explaining an old invoice

IF COL_LENGTH(N'dbo.Quote', N'EngagementId') IS NULL
    ALTER TABLE dbo.Quote ADD EngagementId  int           NULL CONSTRAINT FK_Quote_Engagement REFERENCES dbo.Engagement (EngagementId),
                              ExpiresOn     date          NULL,
                              DeclineReason nvarchar(400) NULL;
GO

-- the old column stops being required, so an instance can be added for a client who has no
-- agreement at all. It is dropped further down once everything is across.
IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Instance') AND name = N'AgreementId' AND is_nullable = 0)
    ALTER TABLE dbo.Instance ALTER COLUMN AgreementId int NULL;

IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Ticket') AND name = N'AgreementId' AND is_nullable = 0)
    ALTER TABLE dbo.Ticket ALTER COLUMN AgreementId int NULL;
GO

/*--- backfill. Wrapped in EXEC where it names a column a later batch drops, as 2.0.0 does. ---*/

IF COL_LENGTH(N'dbo.Instance', N'AgreementId') IS NOT NULL
    EXEC(N'UPDATE i SET i.ClientId = a.ClientId
           FROM dbo.Instance i JOIN dbo.Agreement a ON a.AgreementId = i.AgreementId
           WHERE i.ClientId IS NULL;');

IF COL_LENGTH(N'dbo.Ticket', N'AgreementId') IS NOT NULL
    EXEC(N'UPDATE t SET t.ClientId = a.ClientId, t.EngagementId = a.EngagementId
           FROM dbo.Ticket t JOIN dbo.Agreement a ON a.AgreementId = t.AgreementId
           WHERE t.ClientId IS NULL;');
GO

-- every instance''s existing coverage becomes a row. Inserted in (AgreementId, CoveredFrom,
-- InstanceId) order so that even AgreementInstanceId comes out aligned with InstanceId - nothing
-- orders by it, and nothing should, but if anything ever does it will be right.
IF COL_LENGTH(N'dbo.Instance', N'AgreementId') IS NOT NULL
    EXEC(N'INSERT dbo.AgreementInstance (AgreementId, InstanceId, CoveredFrom, CoveredTo, PricedAsFullInstance, AgreedMonthlyFee)
           SELECT i.AgreementId, i.InstanceId, i.CoveredFrom, i.CoveredTo, i.PricedAsFullInstance, i.AgreedMonthlyFee
           FROM dbo.Instance i
           WHERE i.AgreementId IS NOT NULL
             AND NOT EXISTS (SELECT 1 FROM dbo.AgreementInstance ai
                             WHERE ai.AgreementId = i.AgreementId AND ai.InstanceId = i.InstanceId)
           ORDER BY i.AgreementId, i.CoveredFrom, i.InstanceId;');
GO

-- a monitoring engagement looks at everything its agreement covers. Consultancy engagements get
-- nothing: there is no record of what an old health check examined, and inventing one would create
-- health-check credit out of nothing.
-- Two things wrong with this step, both found by running the install twice over a database that
-- had been used, which is what every upgrade does.
--
-- DISTINCT, because dbo.AgreementInstance holds one row per coverage PERIOD:
-- UQ_AgreementInstance is on (AgreementId, InstanceId, CoveredFrom), so a server taken off cover
-- and put back has two rows, which is a workflow usp_Instance_Add deliberately allows. Without it
-- this SELECT offers the same (EngagementId, InstanceId) pair twice and PK_EngagementInstance
-- rejects the second, failing an install the app itself describes to the user as safe to re-run.
-- The NOT EXISTS below only rules out pairs that are already there; it cannot see a duplicate
-- inside the set being inserted.
--
-- And the COL_LENGTH guard, which the three steps above it have and this one did not. Without it
-- this is not a migration at all, it is a rule enforced on every install: coverage added through
-- the app months later would be linked here the next time the script ran, because nothing else
-- maintains these rows for a monitoring engagement. On a used database that silently added rows
-- the application would never have created. Guarded, it does what the others do - fill the new
-- shape in while the old one is still there, once.
IF COL_LENGTH(N'dbo.Instance', N'AgreementId') IS NOT NULL
    INSERT dbo.EngagementInstance (EngagementId, InstanceId)
    SELECT DISTINCT a.EngagementId, ai.InstanceId
    FROM dbo.AgreementInstance ai
    JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId
    WHERE a.EngagementId IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dbo.EngagementInstance ei
                      WHERE ei.EngagementId = a.EngagementId AND ei.InstanceId = ai.InstanceId);
GO

-- a consultancy day is 8 hours, which is what the price sheet sells. Only touched where it is still
-- the old 7.5, so a figure somebody has deliberately set is left alone.
UPDATE dbo.Setting SET Value = N'8' WHERE Name = 'DayHours' AND Value IN (N'7.5', N'7.50');
GO


/*--- tighten. Each guarded the way 2.0.0 guards its own: only when the column is still
      nullable AND nothing is left unfilled, so a database the pre-flight stopped is left
      working rather than half-changed. ---*/

IF NOT EXISTS (SELECT 1 FROM #MhBlock)
BEGIN
    IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Instance') AND name = N'ClientId' AND is_nullable = 1)
       AND NOT EXISTS (SELECT 1 FROM dbo.Instance WHERE ClientId IS NULL)
        ALTER TABLE dbo.Instance ALTER COLUMN ClientId int NOT NULL;

    IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Ticket') AND name = N'ClientId' AND is_nullable = 1)
       AND NOT EXISTS (SELECT 1 FROM dbo.Ticket WHERE ClientId IS NULL)
        ALTER TABLE dbo.Ticket ALTER COLUMN ClientId int NOT NULL;

    -- a ticket must name the work that bills it, or nothing can ever invoice it
    IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Ticket') AND name = N'EngagementId' AND is_nullable = 1)
       AND NOT EXISTS (SELECT 1 FROM dbo.Ticket WHERE EngagementId IS NULL)
        ALTER TABLE dbo.Ticket ALTER COLUMN EngagementId int NOT NULL;
END
GO

IF NOT EXISTS (SELECT 1 FROM #MhBlock)
BEGIN
    -- One live server of each name per client. Filtered, so the remove-and-re-add history that
    -- usp_Instance_Add has always allowed is kept: only the open rows have to be unique.
    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UQ_Instance_Open' AND object_id = OBJECT_ID(N'dbo.Instance'))
        CREATE UNIQUE INDEX UQ_Instance_Open ON dbo.Instance (ClientId, InstanceName) WHERE CoveredTo IS NULL;

    -- and one live coverage per server, which is decision 3 said declaratively. The procedural
    -- guard in usp_Agreement_CoverInstance catches the overlapping-history case this cannot see.
    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UQ_AgreementInstance_Open' AND object_id = OBJECT_ID(N'dbo.AgreementInstance'))
        CREATE UNIQUE INDEX UQ_AgreementInstance_Open ON dbo.AgreementInstance (InstanceId) WHERE CoveredTo IS NULL;

    IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UQ_AgreementInstance' AND object_id = OBJECT_ID(N'dbo.AgreementInstance'))
        CREATE UNIQUE INDEX UQ_AgreementInstance ON dbo.AgreementInstance (AgreementId, InstanceId, CoveredFrom);
END
GO

/*--- drop. Last, and only once everything above has happened. ---*/

IF NOT EXISTS (SELECT 1 FROM #MhBlock)
   AND COL_LENGTH(N'dbo.Instance', N'AgreementId') IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM dbo.Instance WHERE ClientId IS NULL)
BEGIN
    -- this check cannot follow the columns onto AgreementInstance: a CHECK constraint there cannot
    -- see Instance.Environment. usp_Instance_Add still refuses, and the dashboard reports any that
    -- arrive by a direct INSERT.
    IF OBJECT_ID(N'dbo.CK_Instance_NonProdFee', 'C') IS NOT NULL
        ALTER TABLE dbo.Instance DROP CONSTRAINT CK_Instance_NonProdFee;

    -- by lookup, because an old install may have let SQL Server name it
    DECLARE @fkI sysname = (SELECT name FROM sys.foreign_keys
                            WHERE parent_object_id = OBJECT_ID(N'dbo.Instance') AND name LIKE N'FK_Instance_Agreement%');
    IF @fkI IS NOT NULL EXEC(N'ALTER TABLE dbo.Instance DROP CONSTRAINT ' + @fkI);
    ALTER TABLE dbo.Instance DROP COLUMN AgreementId;
    ALTER TABLE dbo.Instance DROP CONSTRAINT DF_Instance_Full;
    ALTER TABLE dbo.Instance DROP COLUMN PricedAsFullInstance, AgreedMonthlyFee;
    PRINT N'Instances now belong to the client; what an agreement covers, and on what terms, is in dbo.AgreementInstance.';
END
GO

IF NOT EXISTS (SELECT 1 FROM #MhBlock)
   AND COL_LENGTH(N'dbo.Ticket', N'AgreementId') IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM dbo.Ticket WHERE ClientId IS NULL OR EngagementId IS NULL)
BEGIN
    DECLARE @fkT sysname = (SELECT name FROM sys.foreign_keys
                            WHERE parent_object_id = OBJECT_ID(N'dbo.Ticket') AND name LIKE N'FK_Ticket_Agreement%');
    IF @fkT IS NOT NULL EXEC(N'ALTER TABLE dbo.Ticket DROP CONSTRAINT ' + @fkT);
    ALTER TABLE dbo.Ticket DROP COLUMN AgreementId;
    PRINT N'Tickets now belong to the client and name the work that bills them.';
END
GO

/*--- 2.10.0: dbo.Service gains the ticket prefix BEFORE the seed below, which sets it.
      On an upgrade the seed runs while the table already exists without the column, so adding
      it later in the file is too late: the seed fails with "Invalid column name". Caught by
      running the upgrade against a restored copy of live rather than only installing fresh. ---*/
IF COL_LENGTH(N'dbo.Service', N'TicketPrefix') IS NULL
    ALTER TABLE dbo.Service ADD TicketPrefix varchar(10) NULL;
GO

/*-----------------------------------------------------------------------------
  2.9.0: every piece of work names the service it is, and every quote names
  the service being quoted for.

  Placed here, at the end of the region rather than at the top with the other
  2.9.0 change, for one reason: the check below asks whether a per-instance
  engagement recorded the servers it looked at, and the rows that answer that
  only exist once 2.8.0 above has moved instances off the agreement. Run any
  earlier and a database coming from 2.7 reports every health check it has as
  unclassifiable, which would be a false alarm about the one thing this
  migration is most careful with.

  The seed cannot use dbo.fn_Setting: functions are created in section 3, long
  after this runs, so it reads dbo.Setting directly and falls back to the
  shipped default on a fresh install where section 2 has not run yet.
-----------------------------------------------------------------------------*/

-- The three things sold today. WHERE NOT EXISTS on the code, so re-running changes nothing and
-- anything edited by hand afterwards is left alone: this is a catalogue, not a fixed list.
INSERT dbo.Service (ServiceCode, Name, DefaultBillingMode, UnitNoun, RefPrefix, TicketPrefix, EarnsAgreementCredit, SortOrder)
SELECT v.ServiceCode, v.Name, v.DefaultBillingMode, v.UnitNoun, v.RefPrefix, v.TicketPrefix, v.EarnsAgreementCredit, v.SortOrder
FROM (VALUES
    -- the monitoring agreement. Its fees are per instance per month, but they come from the price
    -- list and the coverage rows, not from a unit count on the engagement, so it has no UnitNoun.
    -- 2.10.0: MWA- and MW- were literals in the schema until now. They are data.
    ('MOLEHILL_WATCH', N'Molehill Watch SQL Server support', 'AgreementCycle', NULL, 'MWA', 'MW', CONVERT(bit, 0), 10),
    -- the only thing that earns credit against an agreement, which was previously worked out by
    -- looking at the engagement's type and billing mode
    ('HEALTH_CHECK',   N'SQL Server health check',           'PerInstance',    N'SQL Server instance',
        ISNULL(NULLIF((SELECT Value FROM dbo.Setting WHERE Name = 'ConsultancyRefPrefix'), N''), 'CON'),
        ISNULL(NULLIF((SELECT Value FROM dbo.Setting WHERE Name = 'ConsultancyRefPrefix'), N''), 'CON'), CONVERT(bit, 1), 20),
    ('PROJECT',        N'Project work',                      'DayRate',        NULL,
        ISNULL(NULLIF((SELECT Value FROM dbo.Setting WHERE Name = 'ConsultancyRefPrefix'), N''), 'CON'),
        ISNULL(NULLIF((SELECT Value FROM dbo.Setting WHERE Name = 'ConsultancyRefPrefix'), N''), 'CON'), CONVERT(bit, 0), 30)
    ) v (ServiceCode, Name, DefaultBillingMode, UnitNoun, RefPrefix, TicketPrefix, EarnsAgreementCredit, SortOrder)
WHERE NOT EXISTS (SELECT 1 FROM dbo.Service s WHERE s.ServiceCode = v.ServiceCode);
GO

-- Nullable first, which is the rule stated further up this file: a column added NOT NULL with a
-- default fills every existing row with the default and calls it fact.
IF COL_LENGTH(N'dbo.Engagement', N'ServiceId') IS NULL
    ALTER TABLE dbo.Engagement ADD ServiceId int NULL CONSTRAINT FK_Engagement_Service REFERENCES dbo.Service (ServiceId);
IF COL_LENGTH(N'dbo.Quote', N'ServiceId') IS NULL
    ALTER TABLE dbo.Quote ADD ServiceId int NULL CONSTRAINT FK_Quote_Service REFERENCES dbo.Service (ServiceId);
GO

/*--- classify what is already there. Only rows with nothing recorded yet, never a
      re-classification: run this twice and the second run must change nothing, or a service
      somebody corrected by hand would be overwritten by the guess it was corrected from. ---*/
UPDATE e SET ServiceId = s.ServiceId
FROM dbo.Engagement e
JOIN dbo.Service s ON s.ServiceCode = CASE WHEN e.EngagementType = 'Monitoring'  THEN 'MOLEHILL_WATCH'
                                           WHEN e.BillingMode    = 'PerInstance' THEN 'HEALTH_CHECK'
                                           ELSE 'PROJECT' END
WHERE e.ServiceId IS NULL;

-- Every quote written so far was a project quote: the form that makes one is called "Project
-- quote" and there has never been anywhere to say otherwise.
UPDATE q SET ServiceId = s.ServiceId
FROM dbo.Quote q JOIN dbo.Service s ON s.ServiceCode = 'PROJECT'
WHERE q.ServiceId IS NULL;
GO

-- Per-instance work that never recorded which servers it looked at is called a health check here,
-- because that is the only thing sold that way, but it cannot be one in any useful sense: the
-- credit is worked out per server and there are none. Reported rather than blocking - it is a
-- question about old data, not a reason to stop - using the same "(reported only)" suffix the
-- 2.8.0 pre-flight uses.
INSERT #MhBlock (Reason, Detail)
SELECT N'Per-instance work with no servers recorded, called a health check (reported only)',
       c.ClientName + N': ' + e.EngagementRef + N' ' + e.Name
FROM dbo.Engagement e
JOIN dbo.Client c ON c.ClientId = e.ClientId
WHERE e.BillingMode = 'PerInstance'
  AND NOT EXISTS (SELECT 1 FROM dbo.EngagementInstance ei WHERE ei.EngagementId = e.EngagementId);
GO

IF EXISTS (SELECT 1 FROM #MhBlock WHERE Reason LIKE N'%called a health check (reported only)')
BEGIN
    PRINT N' ';
    PRINT N'*** 2.9.0: some per-instance work has no servers recorded against it. It has been';
    PRINT N'    classified as a health check, which is the only thing sold that way, but the';
    PRINT N'    agreement credit cannot be worked out for it until the servers are recorded';
    PRINT N'    (usp_Engagement_CoverInstance). Nothing is blocked.';
    DECLARE svc CURSOR LOCAL FAST_FORWARD FOR
        SELECT Detail FROM #MhBlock WHERE Reason LIKE N'%called a health check (reported only)' ORDER BY Detail;
    DECLARE @svcDetail nvarchar(1000);
    OPEN svc;
    FETCH NEXT FROM svc INTO @svcDetail;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        PRINT N'      - ' + @svcDetail;
        FETCH NEXT FROM svc INTO @svcDetail;
    END
    CLOSE svc; DEALLOCATE svc;
    PRINT N' ';
    DELETE FROM #MhBlock WHERE Reason LIKE N'%called a health check (reported only)';
END
GO

/*--- tighten, the same way everything above tightens: only while the column is still nullable,
      only once nothing is unfilled, and only when nothing is blocking. A row left in #MhBlock
      here is a 2.8.0 block, which means the database is half-migrated and should be left
      working rather than constrained further. ---*/
IF NOT EXISTS (SELECT 1 FROM #MhBlock)
BEGIN
    IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Engagement') AND name = N'ServiceId' AND is_nullable = 1)
       AND NOT EXISTS (SELECT 1 FROM dbo.Engagement WHERE ServiceId IS NULL)
        ALTER TABLE dbo.Engagement ALTER COLUMN ServiceId int NOT NULL;

    IF EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Quote') AND name = N'ServiceId' AND is_nullable = 1)
       AND NOT EXISTS (SELECT 1 FROM dbo.Quote WHERE ServiceId IS NULL)
        ALTER TABLE dbo.Quote ALTER COLUMN ServiceId int NOT NULL;
END
GO

/*--- 2.10.0: the product's own name stops being part of the schema. ----------------------------

      2.9.0 made what we sell a row in dbo.Service, so a fourth service is an INSERT. Two things
      still said "Molehill Watch" in the structure rather than in the data: the reference prefixes
      MWA- and MW-, which were string literals.

      NOTHING ALREADY ISSUED CHANGES. MW-00001 is in somebody's inbox and MWA-0001 is printed on a
      signed agreement, so the migration carries every existing value across byte for byte and
      only changes how the NEXT one is made.                                                 ---*/

/*--- The prefixes monitoring has always used, written down where a fourth service can have its
      own. Only filled where empty, so a prefix somebody has deliberately set is never stomped. ---*/
UPDATE dbo.Service SET RefPrefix    = 'MWA' WHERE ServiceCode = 'MOLEHILL_WATCH' AND ISNULL(RefPrefix, '') = '';
UPDATE dbo.Service SET TicketPrefix = 'MW'  WHERE ServiceCode = 'MOLEHILL_WATCH' AND ISNULL(TicketPrefix, '') = '';
UPDATE dbo.Service SET TicketPrefix = RefPrefix
WHERE ISNULL(TicketPrefix, '') = '' AND ISNULL(RefPrefix, '') <> '';
GO

/*--- Ticket.TicketRef: a PERSISTED computed column reading ('MW-' + ...) becomes a real column.

      It has to stop being computed. A computed column can only see its own row, and the service
      is two joins away (Ticket -> Engagement -> Service), so there is no expression that could
      produce the right prefix.

      The order below is the whole point. The values are copied out of the computed column BEFORE
      it is dropped, so every existing reference survives exactly as it was. EXEC is needed around
      the statements that read the new column: a column added in this batch is not visible to the
      rest of it, which is the same deferred-resolution rule that makes a procedure compile against
      a table that does not exist yet.                                                       ---*/
IF EXISTS (SELECT 1 FROM sys.computed_columns
           WHERE object_id = OBJECT_ID(N'dbo.Ticket') AND name = N'TicketRef')
BEGIN
    PRINT N'  Ticket.TicketRef: computed column -> real column, keeping every existing reference.';

    ALTER TABLE dbo.Ticket ADD TicketRefKeep varchar(30) NULL;
    EXEC(N'UPDATE dbo.Ticket SET TicketRefKeep = TicketRef;');

    DECLARE @carried int = 0, @lost int = 0;
    EXEC sp_executesql N'SELECT @c = COUNT(*), @l = SUM(CASE WHEN TicketRefKeep IS NULL THEN 1 ELSE 0 END) FROM dbo.Ticket;',
                       N'@c int OUTPUT, @l int OUTPUT', @c = @carried OUTPUT, @l = @lost OUTPUT;
    IF ISNULL(@lost, 0) > 0
    BEGIN
        ALTER TABLE dbo.Ticket DROP COLUMN TicketRefKeep;
        RAISERROR(N'Could not carry %d ticket reference(s) across. Nothing was changed.', 16, 1, @lost);
    END
    ELSE
    BEGIN
        ALTER TABLE dbo.Ticket DROP COLUMN TicketRef;
        EXEC sp_rename N'dbo.Ticket.TicketRefKeep', N'TicketRef', 'COLUMN';
        EXEC(N'ALTER TABLE dbo.Ticket ALTER COLUMN TicketRef varchar(30) NOT NULL;');
        PRINT N'  ' + CAST(ISNULL(@carried, 0) AS nvarchar(10)) + N' ticket reference(s) carried across unchanged.';
    END
END
GO

/*=============================================================================
  2. REFERENCE DATA
=============================================================================*/
INSERT dbo.Setting (Name, Value, Description)
SELECT v.Name, v.Value, v.Description
FROM (VALUES
    ('BusinessName',        N'Molehill Data Services',         N'Shown on invoices and the dashboard.'),
    ('BusinessEmail',       N'james.parry@molehilldataservices.com', N'Shown on invoices.'),
    ('BusinessWebsite',     N'molehilldataservices.com',       N'Shown on invoices.'),
    ('BusinessAddress',     N'',                               N'Your postal address for invoices.'),
    ('PaymentDetails',      N'',                               N'Bank / payment details printed on invoices, one per line as "Label: value" (account name, sort code, account number, bank).'),
    ('BusinessTradingName', N'',                               N'A trading name, if you trade under something other than your registered name. Printed under it on invoices.'),
    ('BusinessRegisteredName', N'',                            N'The registered company name, if it differs from the name at the top of invoices (e.g. the one ending Ltd). Used in the small print.'),
    ('BusinessCompanyNumber', N'',                             N'Company registration number, printed on invoices as a limited company must.'),
    ('BusinessRegisteredIn', N'England and Wales',             N'Where the company is registered, for the line on invoices.'),
    ('BusinessRegisteredOffice', N'',                          N'Registered office address, printed on invoices when set. Nothing is printed while it is blank.'),
    ('BusinessVatNumber',    N'',                              N'VAT registration number, printed once VatRegistered is 1.'),
    ('BusinessContact',     N'',                               N'Who to ask for - printed with your details on invoices.'),
    ('BusinessPhone',       N'',                               N'Printed with your details on invoices.'),
    ('LogoDataUri',         N'',                               N'Your logo for invoices, as a data: URI. Set it in Molehill Manager (File > Business and invoice details).'),
    ('InvoicePrefix',       N'MDS',                            N'Invoice numbers look like MDS-2026-0001.'),
    ('PaymentTermsDays',    N'14',                             N'Days from invoice date to due date.'),
    ('VatRegistered',       N'0',                              N'1 once VAT registered (notify clients in advance).'),
    ('VatRatePct',          N'20',                             N'VAT rate applied when VatRegistered = 1.'),
    ('BusinessHoursStart',  N'09:00',                          N'UK local time.'),
    ('BusinessHoursEnd',    N'17:30',                          N'UK local time.'),
    ('DayHours',            N'8',                              N'Hours in a consultancy day. Used to turn logged time into days and back.'),
    ('ConsultancyBillingDays', N'14',                          N'How often consultancy work is invoiced, counted from the engagement''s start date. 14 = every two weeks.'),
    ('DayRateRounding',     N'HalfDay',                        N'How a day-rate engagement rounds each day worked: HalfDay, WholeDay or Exact.'),
    ('ConsultancyRefPrefix',N'CON',                            N'Consultancy engagement references look like CON-0001.'),
    ('CombineInvoicesPerClient', N'0',                         N'0 = one invoice per engagement (recommended). 1 = one invoice per client per run.'),
    ('MinimumChargeMode',   N'Fair',                           N'Fair = included hours are used at actual time, and a ticket is charged so its total is at least the minimum. Strict = the 1 hour minimum per ticket also applies before included hours are deducted.'),
    ('EstimateThresholdMinutes', N'60',                        N'Flag tickets for an estimate once logged time passes this.'),
    ('OvernightFrom',       N'22:00',                          N'When the evening band becomes the overnight one. UK local time.'),
    ('HealthCheckCreditDays', N'60',                      N'A health check done within this many days before an agreement starts earns its fee back as credit.'),
    ('HealthCheckCreditTermMonths', N'6',                  N'The minimum term the health-check credit is conditional on. End inside it and the credit falls due again.'),
    ('ReportGraceDays',     N'2',                              N'Days after the week ends (Sunday) before a missing weekly report is flagged.'),
    ('ReviewReminderDays',  N'21',                             N'Days before the end of the initial term to flag the review.'),
    ('AlertEmailProfile',   N'',                               N'Database Mail profile for the daily dashboard e-mail (not available on Express).'),
    ('AlertEmailRecipients',N'',                               N'Recipients for the daily dashboard e-mail.')
) v (Name, Value, Description)
WHERE NOT EXISTS (SELECT 1 FROM dbo.Setting s WHERE s.Name = v.Name);

IF NOT EXISTS (SELECT 1 FROM dbo.PriceList)
    INSERT dbo.PriceList (Name, EffectiveFrom, IsStandard, ServerFee, ServerFeeTiered, TierFromServerNumber, SecondaryReplicaFee,
                          IncludedHoursPerCycle, BusinessHoursRate, OutOfHoursRate, MinimumChargeHours, InitialTermMonths)
    VALUES (N'Standard 2026', '2026-01-01', 1, 450, 375, 3, 225, 3, 75, 115, 1, 3);

-- When work is done, and what that multiplies the rate by. These are the price sheet's own bands:
-- time and a half on weekday evenings and Saturdays, double time overnight, Sundays and bank
-- holidays. An explicit out-of-hours rate on an engagement or a price list still wins over the
-- multiplier, so nothing already set up is re-priced by this.
MERGE dbo.RateBand AS t
USING (VALUES
    ('BusinessHours', N'Business hours',                1.00, 0, 1),
    ('Evening',       N'Weekday evening',               1.50, 1, 2),
    ('Saturday',      N'Saturday',                      1.50, 1, 3),
    ('Overnight',     N'Overnight',                     2.00, 1, 4),
    ('Sunday',        N'Sunday',                        2.00, 1, 5),
    ('BankHoliday',   N'Bank holiday',                  2.00, 1, 6),
    ('OutOfHours',    N'Out of hours',                  1.00, 1, 7)
) AS v (Band, Description, Multiplier, CountsAsOutOfHours, SortOrder)
ON t.Band = v.Band
WHEN NOT MATCHED THEN INSERT (Band, Description, Multiplier, CountsAsOutOfHours, SortOrder)
     VALUES (v.Band, v.Description, v.Multiplier, v.CountsAsOutOfHours, v.SortOrder);

-- corrects only the wording first seeded, never a description someone has since written themselves
UPDATE dbo.RateBand SET Description = N'Out of hours'
WHERE Band = 'OutOfHours' AND Description = N'Out of hours (not banded)';
GO

-- England & Wales bank holidays (source: gov.uk/bank-holidays). Add future years as they are published.
MERGE dbo.BankHoliday AS t
USING (VALUES
    ('2025-01-01', N'New Year''s Day'), ('2025-04-18', N'Good Friday'), ('2025-04-21', N'Easter Monday'), ('2025-05-05', N'Early May bank holiday'),
    ('2025-05-26', N'Spring bank holiday'), ('2025-08-25', N'Summer bank holiday'), ('2025-12-25', N'Christmas Day'), ('2025-12-26', N'Boxing Day'),
    ('2026-01-01', N'New Year''s Day'), ('2026-04-03', N'Good Friday'), ('2026-04-06', N'Easter Monday'), ('2026-05-04', N'Early May bank holiday'),
    ('2026-05-25', N'Spring bank holiday'), ('2026-08-31', N'Summer bank holiday'), ('2026-12-25', N'Christmas Day'), ('2026-12-28', N'Boxing Day (substitute day)'),
    ('2027-01-01', N'New Year''s Day'), ('2027-03-26', N'Good Friday'), ('2027-03-29', N'Easter Monday'), ('2027-05-03', N'Early May bank holiday'),
    ('2027-05-31', N'Spring bank holiday'), ('2027-08-30', N'Summer bank holiday'), ('2027-12-27', N'Christmas Day (substitute day)'), ('2027-12-28', N'Boxing Day (substitute day)'),
    ('2028-01-03', N'New Year''s Day (substitute day)'), ('2028-04-14', N'Good Friday'), ('2028-04-17', N'Easter Monday'), ('2028-05-01', N'Early May bank holiday'),
    ('2028-05-29', N'Spring bank holiday'), ('2028-08-28', N'Summer bank holiday'), ('2028-12-25', N'Christmas Day'), ('2028-12-26', N'Boxing Day'),
    ('2029-01-01', N'New Year''s Day'), ('2029-03-30', N'Good Friday'), ('2029-04-02', N'Easter Monday'), ('2029-05-07', N'Early May bank holiday'),
    ('2029-05-28', N'Spring bank holiday'), ('2029-08-27', N'Summer bank holiday'), ('2029-12-25', N'Christmas Day'), ('2029-12-26', N'Boxing Day'),
    ('2030-01-01', N'New Year''s Day'), ('2030-04-19', N'Good Friday'), ('2030-04-22', N'Easter Monday'), ('2030-05-06', N'Early May bank holiday'),
    ('2030-05-27', N'Spring bank holiday'), ('2030-08-26', N'Summer bank holiday'), ('2030-12-25', N'Christmas Day'), ('2030-12-26', N'Boxing Day')
) AS s (HolidayDate, Name)
ON t.HolidayDate = s.HolidayDate
WHEN NOT MATCHED THEN INSERT (HolidayDate, Name) VALUES (s.HolidayDate, s.Name);

-- Microsoft lifecycle (verify at learn.microsoft.com/lifecycle)
MERGE dbo.ProductLifecycle AS t
USING (VALUES
    (N'SQL Server 2008 R2', '2008R2', '2014-07-08', '2019-07-09'), (N'SQL Server 2008', '2008', '2014-07-08', '2019-07-09'),
    (N'SQL Server 2012', '2012', '2017-07-11', '2022-07-12'), (N'SQL Server 2014', '2014', '2019-07-09', '2024-07-09'),
    (N'SQL Server 2016', '2016', '2021-07-13', '2026-07-14'), (N'SQL Server 2017', '2017', '2022-10-11', '2027-10-12'),
    (N'SQL Server 2019', '2019', '2025-02-28', '2030-01-08'), (N'SQL Server 2022', '2022', '2028-01-11', '2033-01-11'),
    (N'SQL Server 2025', '2025', NULL, NULL)
) AS s (ProductName, VersionKey, MainstreamEnd, ExtendedEnd)
ON t.ProductName = s.ProductName
WHEN NOT MATCHED THEN INSERT (ProductName, VersionKey, MainstreamEnd, ExtendedEnd) VALUES (s.ProductName, s.VersionKey, s.MainstreamEnd, s.ExtendedEnd);
GO

/*=============================================================================
  3. FUNCTIONS
=============================================================================*/
CREATE OR ALTER FUNCTION dbo.fn_Setting (@Name varchar(100))
RETURNS nvarchar(max)      -- max: the logo lives in a setting, as a data: URI
AS
BEGIN
    RETURN (SELECT Value FROM dbo.Setting WHERE Name = @Name);
END
GO

-- Current UK local time (handles GMT/BST), whatever the server's time zone
CREATE OR ALTER FUNCTION dbo.fn_UkNow ()
RETURNS datetime2(0)
AS
BEGIN
    RETURN CONVERT(datetime2(0), SYSUTCDATETIME() AT TIME ZONE 'UTC' AT TIME ZONE 'GMT Standard Time');
END
GO

CREATE OR ALTER FUNCTION dbo.fn_IsBusinessDay (@d date)
RETURNS bit
AS
BEGIN
    -- 1900-01-01 was a Monday, so % 7 gives 0 = Monday ... 5 = Saturday, 6 = Sunday (independent of DATEFIRST)
    IF DATEDIFF(day, '19000101', @d) % 7 >= 5 RETURN 0;
    IF EXISTS (SELECT 1 FROM dbo.BankHoliday WHERE HolidayDate = @d) RETURN 0;
    RETURN 1;
END
GO

CREATE OR ALTER FUNCTION dbo.fn_NextBusinessDay (@d date)
RETURNS date
AS
BEGIN
    DECLARE @n date = DATEADD(day, 1, @d);
    WHILE dbo.fn_IsBusinessDay(@n) = 0 SET @n = DATEADD(day, 1, @n);
    RETURN @n;
END
GO

CREATE OR ALTER FUNCTION dbo.fn_IsBusinessHours (@At datetime2(0))
RETURNS bit
AS
BEGIN
    DECLARE @t time(0) = CAST(@At AS time(0));
    IF dbo.fn_IsBusinessDay(CAST(@At AS date)) = 1
       AND @t >= CONVERT(time(0), dbo.fn_Setting('BusinessHoursStart'))
       AND @t <  CONVERT(time(0), dbo.fn_Setting('BusinessHoursEnd'))
        RETURN 1;
    RETURN 0;
END
GO

/* Target response time from the agreement:
   Critical = end of the same business day; Standard = end of the next full business day.
   A ticket raised outside business hours is treated as received at the start of the next business day. */
CREATE OR ALTER FUNCTION dbo.fn_ResponseDue (@RaisedAt datetime2(0), @Severity varchar(10))
RETURNS datetime2(0)
AS
BEGIN
    DECLARE @end time(0) = CONVERT(time(0), dbo.fn_Setting('BusinessHoursEnd'));
    DECLARE @d date = CAST(@RaisedAt AS date);
    IF dbo.fn_IsBusinessDay(@d) = 0 OR CAST(@RaisedAt AS time(0)) >= @end
        SET @d = dbo.fn_NextBusinessDay(@d);
    IF @Severity = 'Standard'
        SET @d = dbo.fn_NextBusinessDay(@d);
    RETURN DATEADD(second, DATEDIFF(second, CAST('00:00' AS time(0)), @end), CAST(@d AS datetime2(0)));
END
GO

CREATE OR ALTER FUNCTION dbo.fn_CycleStart (@AgreementStart date, @CycleNumber int)
RETURNS date
AS
BEGIN
    RETURN DATEADD(month, @CycleNumber - 1, @AgreementStart);
END
GO

CREATE OR ALTER FUNCTION dbo.fn_CycleNumberForDate (@AgreementStart date, @d date)
RETURNS int
AS
BEGIN
    IF @d < @AgreementStart RETURN 0;
    DECLARE @n int = DATEDIFF(month, @AgreementStart, @d) + 1;
    IF dbo.fn_CycleStart(@AgreementStart, @n) > @d SET @n = @n - 1;
    RETURN @n;
END
GO

CREATE OR ALTER FUNCTION dbo.fn_AgreementId (@Client nvarchar(200))   -- agreement ref or client name
RETURNS int
AS
BEGIN
    RETURN COALESCE(
        (SELECT AgreementId FROM dbo.Agreement WHERE AgreementRef = @Client),
        (SELECT TOP (1) a.AgreementId FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
         WHERE c.ClientName = @Client ORDER BY a.StartDate DESC));
END
GO

-- Work is only ever billed if it falls inside one of the agreement's billing cycles: from the start date,
-- and not after the agreement ends. Anything outside that is never invoiced.
-- When a piece of work can be billed for. Monitoring takes the agreement's dates, because that is
-- what the client is paying for a cycle at a time; consultancy takes the engagement's own. One
-- definition, so the test and the message that explains a failed test cannot disagree.
CREATE OR ALTER FUNCTION dbo.fn_BillableWindow (@EngagementId int)
RETURNS TABLE
AS
RETURN
    SELECT EngagementType = e.EngagementType,
           WindowStart = CASE WHEN e.EngagementType = 'Monitoring' THEN a.StartDate ELSE e.StartDate END,
           WindowEnd   = CASE WHEN e.EngagementType = 'Monitoring' THEN a.EndDate   ELSE e.EndDate   END
    FROM dbo.Engagement e
    LEFT JOIN dbo.Agreement a ON a.EngagementId = e.EngagementId
    WHERE e.EngagementId = @EngagementId;
GO

-- 2.8.0: renamed from fn_IsBillablePeriod(@AgreementId, @WorkStart), and the old name is dropped
-- on purpose. Both parameters are int, so a caller left on the old name would have gone on
-- compiling and gone on returning a plausible wrong answer about whether work can be invoiced.
-- Dropping it makes every stale caller fail instead.
DROP FUNCTION IF EXISTS dbo.fn_IsBillablePeriod;
GO

CREATE OR ALTER FUNCTION dbo.fn_IsBillableWhen (@EngagementId int, @WorkStart datetime2(0))
RETURNS bit
AS
BEGIN
    DECLARE @Type varchar(20), @Start date, @End date;
    SELECT @Type = EngagementType, @Start = WindowStart, @End = WindowEnd
    FROM dbo.fn_BillableWindow(@EngagementId);
    IF @Type IS NULL RETURN 0;
    -- a support agreement with no start date has no billing window yet. Consultancy with no start
    -- date is billable whenever the work was done: usp_Billing_Run takes the earliest entry as the
    -- start, so refusing here would strand the work instead.
    IF @Start IS NULL RETURN CASE WHEN @Type = 'Monitoring' THEN 0 ELSE 1 END;
    RETURN CASE WHEN CAST(@WorkStart AS date) >= @Start AND (@End IS NULL OR CAST(@WorkStart AS date) <= @End) THEN 1 ELSE 0 END;
END
GO

CREATE OR ALTER FUNCTION dbo.fn_PriceListIdOn (@AgreementId int, @d date)
RETURNS int
AS
BEGIN
    RETURN COALESCE(
        (SELECT TOP (1) NewPriceListId FROM dbo.PriceChange WHERE AgreementId = @AgreementId AND EffectiveDate <= @d ORDER BY EffectiveDate DESC, PriceChangeId DESC),
        (SELECT PriceListId FROM dbo.Agreement WHERE AgreementId = @AgreementId));
END
GO

-- hours in a consultancy day, and how each day worked is rounded
CREATE OR ALTER FUNCTION dbo.fn_DayHours ()
RETURNS decimal(5,2)
AS
BEGIN
    RETURN ISNULL(NULLIF(TRY_CONVERT(decimal(5,2), dbo.fn_Setting('DayHours')), 0), 8);
END
GO

CREATE OR ALTER FUNCTION dbo.fn_DaysWorked (@Minutes int, @Rounding varchar(10))
RETURNS decimal(9,2)
AS
BEGIN
    DECLARE @Exact decimal(18,6) = @Minutes / 60.0 / dbo.fn_DayHours();
    SET @Rounding = ISNULL(@Rounding, NULLIF(dbo.fn_Setting('DayRateRounding'), N''));
    RETURN CASE @Rounding
             WHEN 'Exact'    THEN CAST(@Exact AS decimal(9,2))
             WHEN 'WholeDay' THEN CAST(CEILING(@Exact) AS decimal(9,2))
             ELSE CAST(CEILING(@Exact * 2) / 2.0 AS decimal(9,2))   -- HalfDay
           END;
END
GO

-- consultancy billing periods: fixed-length runs of days from the engagement's start
-- date (a fortnight by default). Work dated before the start belongs to the first one.
-- The window a health check has to be inside, and the term the credit is conditional on. Both are
-- the house's to change, like every other figure, so they are settings rather than constants.
CREATE OR ALTER FUNCTION dbo.fn_HealthCheckCreditDays ()
RETURNS int
AS
BEGIN
    RETURN ISNULL(NULLIF(TRY_CONVERT(int, dbo.fn_Setting('HealthCheckCreditDays')), 0), 60);
END
GO

CREATE OR ALTER FUNCTION dbo.fn_HealthCheckCreditTerm ()
RETURNS int
AS
BEGIN
    RETURN ISNULL(NULLIF(TRY_CONVERT(int, dbo.fn_Setting('HealthCheckCreditTermMonths')), 0), 6);
END
GO

CREATE OR ALTER FUNCTION dbo.fn_ConsultancyBillingDays ()
RETURNS int
AS
BEGIN
    RETURN ISNULL(NULLIF(TRY_CONVERT(int, dbo.fn_Setting('ConsultancyBillingDays')), 0), 14);
END
GO

-- how often this engagement is invoiced: its own setting, else the house default
CREATE OR ALTER FUNCTION dbo.fn_EngagementBillingDays (@EngagementId int)
RETURNS int
AS
BEGIN
    RETURN ISNULL((SELECT BillingEveryDays FROM dbo.Engagement WHERE EngagementId = @EngagementId), dbo.fn_ConsultancyBillingDays());
END
GO

CREATE OR ALTER FUNCTION dbo.fn_ConsultancyPeriod (@StartDate date, @WorkDate date, @Days int)
RETURNS int
AS
BEGIN
    SET @Days = ISNULL(NULLIF(@Days, 0), dbo.fn_ConsultancyBillingDays());
    RETURN CASE WHEN @WorkDate <= @StartDate THEN 0 ELSE DATEDIFF(day, @StartDate, @WorkDate) / @Days END;
END
GO

CREATE OR ALTER FUNCTION dbo.fn_ConsultancyPeriodStart (@StartDate date, @Period int, @Days int)
RETURNS date
AS
BEGIN
    RETURN DATEADD(day, @Period * ISNULL(NULLIF(@Days, 0), dbo.fn_ConsultancyBillingDays()), @StartDate);
END
GO

-- consultancy work, a line per day worked (out-of-hours work on its own line when
-- the engagement has an out-of-hours rate). Quantity is days, or hours when billed hourly.
-- Whether a rate type counts as out of hours. One definition, because the alternative is the same
-- literal comparison written out in six places and only five of them remembered when a band is
-- added.
-- Which band a moment falls in. The multipliers live in dbo.RateBand and the boundaries in
-- dbo.Setting, so both are changeable without a schema change.
--
-- The price sheet sells two out-of-hours bands: time and a half on weekday evenings and
-- Saturdays, double time overnight, on Sundays and on bank holidays. 55 x 1.5 = 82.50 and
-- 55 x 2 = 110, which are the published hourly figures, and 400 x 1.5 = 600 and 400 x 2 = 800 the
-- published daily ones - so a multiplier is the honest way to hold them rather than six more
-- columns that could disagree with each other.
CREATE OR ALTER FUNCTION dbo.fn_RateBand (@At datetime2(0))
RETURNS varchar(20)
AS
BEGIN
    IF @At IS NULL RETURN 'BusinessHours';
    DECLARE @d date = CAST(@At AS date);
    DECLARE @t time(0) = CAST(@At AS time(0));
    DECLARE @dow int = ((DATEPART(weekday, @d) + @@DATEFIRST - 2) % 7) + 1;   -- 1 = Monday, 7 = Sunday
    DECLARE @bh bit = CASE WHEN EXISTS (SELECT 1 FROM dbo.BankHoliday WHERE HolidayDate = @d) THEN 1 ELSE 0 END;

    DECLARE @start time(0) = TRY_CONVERT(time(0), dbo.fn_Setting('BusinessHoursStart'));
    DECLARE @end   time(0) = TRY_CONVERT(time(0), dbo.fn_Setting('BusinessHoursEnd'));
    DECLARE @night time(0) = TRY_CONVERT(time(0), dbo.fn_Setting('OvernightFrom'));
    SET @start = ISNULL(@start, '09:00');
    SET @end   = ISNULL(@end,   '17:30');
    SET @night = ISNULL(@night, '22:00');

    IF @bh = 1 RETURN 'BankHoliday';
    IF @dow = 7 RETURN 'Sunday';
    -- overnight runs from the evening boundary round to the start of business, on any day
    IF @t >= @night OR @t < @start RETURN 'Overnight';
    IF @dow = 6 RETURN 'Saturday';
    IF @t >= @end RETURN 'Evening';
    RETURN 'BusinessHours';
END
GO

-- What to call a band on screen and on paper. ByTimeOfWork is not a band - it is a ticket saying
-- "work it out from when the work was done" - so it gets its own wording, and an unrecognised
-- value shows itself rather than being quietly relabelled as business hours.
CREATE OR ALTER FUNCTION dbo.fn_RateBandName (@Band varchar(20))
RETURNS nvarchar(40)
AS
BEGIN
    IF @Band IS NULL RETURN NULL;
    IF @Band = 'ByTimeOfWork' RETURN N'By time';
    RETURN ISNULL((SELECT Description FROM dbo.RateBand WHERE Band = @Band), CAST(@Band AS nvarchar(40)));
END
GO

CREATE OR ALTER FUNCTION dbo.fn_IsOutOfHoursRate (@RateType varchar(20))
RETURNS bit
AS
BEGIN
    RETURN CASE WHEN @RateType IS NULL THEN 0
                WHEN EXISTS (SELECT 1 FROM dbo.RateBand WHERE Band = @RateType AND CountsAsOutOfHours = 1) THEN 1
                WHEN @RateType = 'OutOfHours' THEN 1
                ELSE 0 END;
END
GO

-- What an hour or a day of work is charged at, and where that figure came from.
--
-- Resolved in one place, in one order: the engagement's own figure, then this client's rate, then
-- the agreement's price list, then the house setting. Before 2.8.0 a consultancy rate existed only
-- on the engagement and the last resort was ISNULL(DayRate, 0) - so a missing rate priced the work
-- at nothing and said so to no one.
--
-- The answer is stamped onto the time entry when it is logged, not worked out again at invoicing,
-- so an invoice already sent cannot move when a rate changes.
CREATE OR ALTER FUNCTION dbo.fn_ChargeRate
(
    @EngagementId int,
    @RateType     varchar(20),      -- BusinessHours | OutOfHours
    @Unit         varchar(10),      -- 'day' | 'hour'
    @AsOf         date
)
RETURNS TABLE
AS
RETURN
    WITH src AS (
        SELECT e.EngagementId, e.BillingMode, e.DayRate, e.HourlyRate, e.OutOfHoursRate,
               c.ClientId,
               ClientDay   = c.DayRate,
               ClientHour  = c.HourlyRate,
               ClientBh    = c.BusinessHoursRate,
               ClientOoh   = c.OutOfHoursRate,
               a.AgreementId,
               ListBh      = p.BusinessHoursRate,
               ListOoh     = p.OutOfHoursRate
        FROM dbo.Engagement e
        JOIN dbo.Client c ON c.ClientId = e.ClientId
        LEFT JOIN dbo.Agreement a ON a.EngagementId = e.EngagementId
        LEFT JOIN dbo.PriceList p ON p.PriceListId = dbo.fn_PriceListIdOn(a.AgreementId, @AsOf)
        WHERE e.EngagementId = @EngagementId),
    picked AS (
        SELECT *,
               Ooh = dbo.fn_IsOutOfHoursRate(@RateType),
               -- an out-of-hours rate somebody has actually set. It is already a premium figure, so
               -- the band's multiplier must NOT be applied on top of it: 82.50 is what an evening
               -- hour costs, not 82.50 times one and a half.
               EngOoh  = OutOfHoursRate,
               CliOoh  = ClientOoh,
               ListOohRate = CASE WHEN @Unit = 'hour' THEN ListOoh END,
               -- and the ordinary rate for the unit, which the multiplier DOES apply to
               EngPlain  = CASE WHEN @Unit = 'hour' THEN HourlyRate ELSE DayRate END,
               CliPlain  = CASE WHEN @Unit = 'hour' THEN COALESCE(ClientHour, ClientBh) ELSE ClientDay END,
               ListPlain = CASE WHEN @Unit = 'hour' THEN ListBh END
        FROM src),
    answered AS (
        SELECT *,
               Explicit = CASE WHEN Ooh = 1 THEN COALESCE(EngOoh, CliOoh, ListOohRate) END,
               Plain    = COALESCE(EngPlain, CliPlain, ListPlain),
               ExplicitSource = CASE WHEN Ooh = 1 THEN CASE WHEN EngOoh IS NOT NULL THEN 'Engagement'
                                                            WHEN CliOoh IS NOT NULL THEN 'ClientOverride'
                                                            WHEN ListOohRate IS NOT NULL THEN 'PriceList' END END,
               PlainSource = CASE WHEN EngPlain IS NOT NULL THEN 'Engagement'
                                  WHEN CliPlain IS NOT NULL THEN 'ClientOverride'
                                  WHEN ListPlain IS NOT NULL THEN 'PriceList' END
        FROM picked)
    SELECT EngagementId, ClientId, AgreementId,
           BaseRate = COALESCE(Explicit, Plain),
           -- 0 where the figure is already an out-of-hours rate, 1 where the band has to make it one
           AppliesMultiplier = CASE WHEN Explicit IS NOT NULL THEN 0 ELSE 1 END,
           RateSource = CASE WHEN Explicit IS NOT NULL THEN ExplicitSource
                             WHEN Plain IS NOT NULL THEN PlainSource
                             ELSE 'None' END
    FROM answered;
GO


CREATE OR ALTER FUNCTION dbo.fn_ConsultancyWork (@EngagementId int, @UnbilledOnly bit)
RETURNS TABLE
AS
RETURN
    SELECT EngagementId = e.EngagementId,
           WorkDate     = CAST(te.WorkStart AS date),
           te.RateType,
           Minutes      = SUM(te.Minutes),
           Hours        = CAST(SUM(te.Minutes) / 60.0 AS decimal(9,2)),
           Days         = dbo.fn_DaysWorked(SUM(te.Minutes), e.DayRounding),
           Unit         = CASE WHEN e.BillingMode = 'Hourly' OR (dbo.fn_IsOutOfHoursRate(te.RateType) = 1 AND e.OutOfHoursRate IS NOT NULL) THEN 'hour' ELSE 'day' END,
           Quantity     = CASE WHEN e.BillingMode = 'Hourly' OR (dbo.fn_IsOutOfHoursRate(te.RateType) = 1 AND e.OutOfHoursRate IS NOT NULL)
                               THEN CAST(SUM(te.Minutes) / 60.0 AS decimal(9,2))
                               ELSE dbo.fn_DaysWorked(SUM(te.Minutes), e.DayRounding) END,
           -- what the work was charged at when it was logged, not what the engagement says now
           UnitPrice    = te.ChargeRate,
           WorkDone     = STRING_AGG(CONVERT(nvarchar(max), te.Description), N'; ') WITHIN GROUP (ORDER BY te.WorkStart)
    FROM dbo.Engagement e
    JOIN dbo.TimeEntry te ON te.EngagementId = e.EngagementId
    WHERE e.EngagementId = @EngagementId AND te.IsBillable = 1 AND (@UnbilledOnly = 0 OR te.InvoiceId IS NULL)
    -- grouped by the charge rate as well, so a day worked at two different rates becomes two lines
    -- instead of quietly averaging into one
    GROUP BY e.EngagementId, CAST(te.WorkStart AS date), te.RateType, te.ChargeRate, e.DayRounding, e.BillingMode, e.OutOfHoursRate;
GO

CREATE OR ALTER FUNCTION dbo.fn_InitialTermEnd (@AgreementId int)
RETURNS date
AS
BEGIN
    RETURN (SELECT DATEADD(day, -1, DATEADD(month, InitialTermMonths, StartDate)) FROM dbo.Agreement WHERE AgreementId = @AgreementId);
END
GO

/* Earliest end date for notice given on @NoticeDate: one full calendar month's notice, ending at the
   close of the billing cycle current at the end of that month, and never before the initial term ends. */
CREATE OR ALTER FUNCTION dbo.fn_EndDateForNotice (@AgreementId int, @NoticeDate date)
RETURNS date
AS
BEGIN
    DECLARE @start date = (SELECT StartDate FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    DECLARE @noticeExpires date = EOMONTH(@NoticeDate, 1);
    DECLARE @cycle int = dbo.fn_CycleNumberForDate(@start, @noticeExpires);
    DECLARE @end date = DATEADD(day, -1, dbo.fn_CycleStart(@start, @cycle + 1));
    DECLARE @termEnd date = dbo.fn_InitialTermEnd(@AgreementId);
    RETURN CASE WHEN @end < @termEnd THEN @termEnd ELSE @end END;
END
GO

/* Monthly fee for everything covered on @AsOf:
   - SQL Server instances and Azure SQL Managed Instances rank together for the multi-server tiers:
     1st & 2nd at ServerFee, then ServerFeeTiered. An FCI is one instance whatever its node count.
   - AG / log shipping / mirroring secondaries (and Managed Instance failover-group secondaries) at SecondaryReplicaFee,
     unless priced as a full instance.
   - Azure SQL Database, per logical server or elastic pool: AzureSqlDbUnitFee for up to AzureSqlDbIncludedDatabases
     databases, plus AzureSqlDbExtraDatabaseFee for each one beyond. Failover-group secondaries / geo-replicas included.
     These are flat rates and do not count towards the tiers.
   - An AgreedMonthlyFee overrides everything and does not count towards the tiers. */
CREATE OR ALTER FUNCTION dbo.fn_AgreementFees (@AgreementId int, @AsOf date)
RETURNS TABLE
AS
RETURN
    WITH inst AS (
        -- AgreedMonthlyFee, PricedAsFullInstance and the covered dates come from the COVERAGE:
        -- they are terms of what this agreement agreed, not facts about the server.
        SELECT i.InstanceId, i.InstanceName, i.Role, i.Environment, ai.AgreedMonthlyFee, ai.CoveredFrom, i.Platform, i.DatabaseCount,
               p.ServerFee, p.ServerFeeTiered, p.TierFromServerNumber, p.SecondaryReplicaFee,
               p.AzureSqlDbUnitFee, p.AzureSqlDbIncludedDatabases, p.AzureSqlDbExtraDatabaseFee,
               IsAzureDb   = CASE WHEN i.Platform IN ('AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool') THEN 1 ELSE 0 END,
               IsSecondary = CASE WHEN i.Role IN ('AGSecondary', 'LogShippingSecondary', 'MirrorSecondary', 'GeoReplica') AND ai.PricedAsFullInstance = 0 THEN 1 ELSE 0 END
        FROM dbo.AgreementInstance ai
        JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
        JOIN dbo.PriceList p ON p.PriceListId = dbo.fn_PriceListIdOn(@AgreementId, @AsOf)
        WHERE ai.AgreementId = @AgreementId AND ai.CoveredFrom <= @AsOf AND (ai.CoveredTo IS NULL OR ai.CoveredTo >= @AsOf)),
    ranked AS (
        -- Untouched on purpose. The PARTITION BY splits "counts towards the multi-server tiers"
        -- from the rest; tiers stay per agreement because the WHERE above confines this to one.
        -- The tiebreaker must stay InstanceId: those values survive the move, so this reproduces
        -- the old order exactly, where the coverage table's identity would be a fresh sequence
        -- and could reverse which server is the 2nd and which the 3rd - which is the price.
        SELECT *, TierRank = ROW_NUMBER() OVER (PARTITION BY CASE WHEN AgreedMonthlyFee IS NULL AND IsSecondary = 0 AND IsAzureDb = 0 THEN 1 ELSE 0 END
                                                ORDER BY CoveredFrom, InstanceId),
                  ExtraDatabases = CASE WHEN DatabaseCount > AzureSqlDbIncludedDatabases THEN DatabaseCount - AzureSqlDbIncludedDatabases ELSE 0 END
        FROM inst)
    SELECT InstanceId, InstanceName, Role, Environment, Platform, DatabaseCount,
           PricingBasis = CASE WHEN AgreedMonthlyFee IS NOT NULL THEN 'Agreed fee'
                               WHEN IsAzureDb = 1 AND IsSecondary = 1 THEN 'Azure SQL Database geo-replica, included'
                               WHEN IsAzureDb = 1 THEN 'Azure SQL Database ' + CASE WHEN Platform = 'AzureSqlDatabaseElasticPool' THEN 'elastic pool' ELSE 'logical server' END
                                                       + ', ' + CONVERT(varchar(10), ISNULL(DatabaseCount, 0)) + ' database' + CASE WHEN DatabaseCount = 1 THEN '' ELSE 's' END
                                                       + CASE WHEN ExtraDatabases > 0 THEN ' (' + CONVERT(varchar(10), ExtraDatabases) + ' beyond the ' + CONVERT(varchar(10), AzureSqlDbIncludedDatabases) + ' included)' ELSE '' END
                               WHEN IsSecondary = 1 THEN 'Secondary replica' + CASE WHEN Platform = 'AzureSqlManagedInstance' THEN ', Azure SQL Managed Instance' ELSE '' END
                               WHEN TierRank < TierFromServerNumber THEN 'Server ' + CONVERT(varchar(5), TierRank) + CASE WHEN Platform = 'AzureSqlManagedInstance' THEN ', Azure SQL Managed Instance' ELSE '' END
                               ELSE 'Server ' + CONVERT(varchar(5), TierRank) + ', multi-server rate' + CASE WHEN Platform = 'AzureSqlManagedInstance' THEN ', Azure SQL Managed Instance' ELSE '' END END,
           MonthlyFee = CAST(CASE WHEN AgreedMonthlyFee IS NOT NULL THEN AgreedMonthlyFee
                                  WHEN IsAzureDb = 1 AND IsSecondary = 1 THEN 0
                                  WHEN IsAzureDb = 1 THEN AzureSqlDbUnitFee + ExtraDatabases * AzureSqlDbExtraDatabaseFee
                                  WHEN IsSecondary = 1 THEN SecondaryReplicaFee
                                  WHEN TierRank < TierFromServerNumber THEN ServerFee
                                  ELSE ServerFeeTiered END AS decimal(9,2))
    FROM ranked;
GO

/*=============================================================================
  3b. VIEWS
=============================================================================*/
GO
-- every invoice with who it is for and what it is for (agreement columns are
-- NULL for consultancy and free-text invoices)
CREATE OR ALTER VIEW dbo.vw_Invoice
AS
SELECT i.InvoiceId, i.InvoiceNo, i.InvoiceDate, i.DueDate, i.SubTotal, i.VatRatePct, i.VatAmount, i.Total,
       i.Status, i.SentAt, i.PaidAt, i.Notes, i.CreatedAt,
       i.ClientId, c.ClientName,
       i.EngagementId, e.EngagementRef, e.EngagementType, EngagementName = e.Name, e.PurchaseOrder,
       a.AgreementId, a.AgreementRef, a.SupportPausedFrom
FROM dbo.Invoice i
JOIN dbo.Client c ON c.ClientId = i.ClientId
LEFT JOIN dbo.Engagement e ON e.EngagementId = i.EngagementId
LEFT JOIN dbo.Agreement a ON a.EngagementId = i.EngagementId;
GO

/*=============================================================================
  4. CLIENTS, AGREEMENTS AND INSTANCES
=============================================================================*/
-- Who receives invoices is set on contacts (usp_Contact_Add @IsBillingContact = 1), not on the client.
CREATE OR ALTER PROCEDURE dbo.usp_Client_Add
    @ClientName   nvarchar(200),
    @Address      nvarchar(500) = NULL,
    @Notes        nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF EXISTS (SELECT 1 FROM dbo.Client WHERE ClientName = @ClientName)
    BEGIN
        UPDATE dbo.Client SET Address = ISNULL(@Address, Address), Notes = ISNULL(@Notes, Notes)
        WHERE ClientName = @ClientName;
        PRINT N'Updated client ' + @ClientName;
    END
    ELSE
    BEGIN
        INSERT dbo.Client (ClientName, Address, Notes) VALUES (@ClientName, @Address, @Notes);
        PRINT N'Added client ' + @ClientName + N'. Add contacts next: who raises tickets, and who receives invoices.';
    END
END
GO

CREATE OR ALTER FUNCTION dbo.fn_ClientId (@Client nvarchar(200))   -- client name, agreement ref or engagement ref
RETURNS int
AS
BEGIN
    RETURN COALESCE((SELECT ClientId FROM dbo.Client WHERE ClientName = @Client),
                    (SELECT ClientId FROM dbo.Agreement WHERE AgreementRef = @Client),
                    (SELECT ClientId FROM dbo.Engagement WHERE EngagementRef = @Client));
END
GO

-- The one covered instance of that name for a client, or NULL when there is none. Returns -1 when
-- there is more than one, which the callers refuse rather than guess at: the three UPDATEs that
-- used to key on (AgreementId, InstanceName) checked only for no rows, never for too many, and
-- would silently have changed both.
CREATE OR ALTER FUNCTION dbo.fn_InstanceId (@Client nvarchar(200), @InstanceName nvarchar(128))
RETURNS int
AS
BEGIN
    DECLARE @ClientId int = dbo.fn_ClientId(@Client);
    IF @ClientId IS NULL RETURN NULL;
    DECLARE @n int = (SELECT COUNT(*) FROM dbo.Instance
                      WHERE ClientId = @ClientId AND InstanceName = @InstanceName AND CoveredTo IS NULL);
    IF @n = 0 RETURN NULL;
    IF @n > 1 RETURN -1;
    RETURN (SELECT InstanceId FROM dbo.Instance
            WHERE ClientId = @ClientId AND InstanceName = @InstanceName AND CoveredTo IS NULL);
END
GO

-- engagement ref, agreement ref, or a client name when that client has exactly one engagement
CREATE OR ALTER FUNCTION dbo.fn_EngagementId (@Engagement nvarchar(200))
RETURNS int
AS
BEGIN
    RETURN COALESCE(
        (SELECT EngagementId FROM dbo.Engagement WHERE EngagementRef = @Engagement),
        (SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @Engagement),
        (SELECT MIN(e.EngagementId) FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId
         WHERE c.ClientName = @Engagement AND e.Status IN ('Active', 'OnHold')
         HAVING COUNT(*) = 1));
END
GO


CREATE OR ALTER FUNCTION dbo.fn_LooksLikeEmail (@Email nvarchar(320))
RETURNS bit
AS
BEGIN
    RETURN CASE WHEN @Email LIKE N'%_@_%._%' AND @Email NOT LIKE N'% %' AND @Email NOT LIKE N'%@%@%'
                     AND @Email NOT LIKE N'%..%' AND @Email NOT LIKE N'%.' AND @Email NOT LIKE N'%@.%' THEN 1 ELSE 0 END;
END
GO

-- Finds a contact by id, or by client (name or agreement ref) + full name.
CREATE OR ALTER PROCEDURE dbo.usp_Contact_Resolve
    @ContactId int = NULL OUTPUT,
    @Client    nvarchar(200) = NULL,
    @FullName  nvarchar(200) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @ContactId IS NOT NULL
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dbo.Contact WHERE ContactId = @ContactId)
        BEGIN RAISERROR(N'Contact %d not found.', 16, 1, @ContactId); RETURN 1; END
        RETURN 0;
    END
    DECLARE @ClientId int = dbo.fn_ClientId(@Client);
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client or agreement "%s" not found.', 16, 1, @Client); RETURN 1; END
    IF (SELECT COUNT(*) FROM dbo.Contact WHERE ClientId = @ClientId AND FullName = @FullName) > 1
    BEGIN RAISERROR(N'More than one contact called "%s" - use @ContactId (see usp_Contact_Show).', 16, 1, @FullName); RETURN 1; END
    SET @ContactId = (SELECT ContactId FROM dbo.Contact WHERE ClientId = @ClientId AND FullName = @FullName);
    IF @ContactId IS NULL BEGIN RAISERROR(N'"%s" is not a contact for %s.', 16, 1, @FullName, @Client); RETURN 1; END
    RETURN 0;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Contact_Add
    @ClientName       nvarchar(200),            -- client name or agreement ref
    @FullName         nvarchar(200),
    @Email            nvarchar(320) = NULL,
    @Phone            nvarchar(50)  = NULL,
    @IsNamedContact   bit = NULL,               -- raises tickets. NULL = no (new contact) / unchanged (someone being re-added)
    @IsBillingContact bit = NULL,               -- receives invoices (e.g. a shared accounts@ address with tickets off)
    @StartDate        date = NULL               -- first day as a contact; default today
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @ClientId int = dbo.fn_ClientId(@ClientName);
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client "%s" not found.', 16, 1, @ClientName); RETURN; END
    SET @FullName = LTRIM(RTRIM(@FullName));
    IF ISNULL(@FullName, N'') = N'' BEGIN RAISERROR(N'Give the contact''s name.', 16, 1); RETURN; END
    SET @Email = NULLIF(LTRIM(RTRIM(@Email)), N'');
    IF @Email IS NOT NULL AND dbo.fn_LooksLikeEmail(@Email) = 0 BEGIN RAISERROR(N'"%s" does not look like an e-mail address.', 16, 1, @Email); RETURN; END
    SET @StartDate = ISNULL(@StartDate, CAST(dbo.fn_UkNow() AS date));

    DECLARE @Existing int, @ExistingActive bit;
    SELECT TOP (1) @Existing = ContactId, @ExistingActive = IsActive FROM dbo.Contact
    WHERE ClientId = @ClientId AND FullName = @FullName ORDER BY IsActive DESC, ContactId DESC;
    IF @ExistingActive = 1
    BEGIN RAISERROR(N'%s is already a contact for this client. Use usp_Contact_Update to change their details.', 16, 1, @FullName); RETURN; END
    IF @Existing IS NOT NULL
    BEGIN
        -- removed earlier: bring the same person back with a new period, keeping their history
        EXEC dbo.usp_Contact_Reinstate @ContactId = @Existing, @StartDate = @StartDate, @Email = @Email, @Phone = @Phone,
             @IsNamedContact = @IsNamedContact, @IsBillingContact = @IsBillingContact;
        RETURN;
    END

    BEGIN TRAN;
    INSERT dbo.Contact (ClientId, FullName, Email, Phone, IsNamedContact, IsBillingContact)
    VALUES (@ClientId, @FullName, @Email, NULLIF(LTRIM(RTRIM(@Phone)), N''), ISNULL(@IsNamedContact, 0), ISNULL(@IsBillingContact, 0));
    DECLARE @ContactId int = SCOPE_IDENTITY();
    INSERT dbo.ContactPeriod (ContactId, StartDate) VALUES (@ContactId, @StartDate);
    COMMIT;
    IF @IsNamedContact = 1
        UPDATE dbo.OnboardingItem SET CompletedDate = ISNULL(CompletedDate, CAST(dbo.fn_UkNow() AS date))
        WHERE ItemCode = 'NAMED_CONTACT' AND AgreementId IN (SELECT AgreementId FROM dbo.Agreement WHERE ClientId = @ClientId);
    PRINT N'Added contact ' + @FullName + N' from ' + CONVERT(nvarchar(11), @StartDate, 106) + N'.';
END
GO

-- Change a contact's details. NULL = leave as is; '' clears the e-mail or phone.
CREATE OR ALTER PROCEDURE dbo.usp_Contact_Update
    @ContactId        int           = NULL,
    @Client           nvarchar(200) = NULL,     -- with @FullName, instead of @ContactId
    @FullName         nvarchar(200) = NULL,
    @NewFullName      nvarchar(200) = NULL,
    @Email            nvarchar(320) = NULL,
    @Phone            nvarchar(50)  = NULL,
    @IsNamedContact   bit           = NULL,
    @IsBillingContact bit           = NULL
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @rc int;
    EXEC @rc = dbo.usp_Contact_Resolve @ContactId = @ContactId OUTPUT, @Client = @Client, @FullName = @FullName;
    IF @rc <> 0 OR @ContactId IS NULL RETURN;

    DECLARE @ClientId int, @OldName nvarchar(200), @IsActive bit;
    SELECT @ClientId = ClientId, @OldName = FullName, @IsActive = IsActive FROM dbo.Contact WHERE ContactId = @ContactId;
    SET @NewFullName = NULLIF(LTRIM(RTRIM(@NewFullName)), N'');
    IF @NewFullName IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.Contact WHERE ClientId = @ClientId AND FullName = @NewFullName AND ContactId <> @ContactId)
    BEGIN RAISERROR(N'This client already has a contact called %s.', 16, 1, @NewFullName); RETURN; END
    IF NULLIF(LTRIM(RTRIM(@Email)), N'') IS NOT NULL AND dbo.fn_LooksLikeEmail(LTRIM(RTRIM(@Email))) = 0
    BEGIN DECLARE @e nvarchar(320) = LTRIM(RTRIM(@Email)); RAISERROR(N'"%s" does not look like an e-mail address.', 16, 1, @e); RETURN; END

    UPDATE dbo.Contact
    SET FullName         = ISNULL(@NewFullName, FullName),
        Email            = CASE WHEN @Email IS NULL THEN Email ELSE NULLIF(LTRIM(RTRIM(@Email)), N'') END,
        Phone            = CASE WHEN @Phone IS NULL THEN Phone ELSE NULLIF(LTRIM(RTRIM(@Phone)), N'') END,
        IsNamedContact   = ISNULL(@IsNamedContact, IsNamedContact),
        IsBillingContact = ISNULL(@IsBillingContact, IsBillingContact)
    WHERE ContactId = @ContactId;

    IF @IsNamedContact = 1 AND @IsActive = 1
        UPDATE dbo.OnboardingItem SET CompletedDate = ISNULL(CompletedDate, CAST(dbo.fn_UkNow() AS date))
        WHERE ItemCode = 'NAMED_CONTACT' AND AgreementId IN (SELECT AgreementId FROM dbo.Agreement WHERE ClientId = @ClientId);
    PRINT N'Updated ' + ISNULL(@NewFullName, @OldName) + CASE WHEN @IsActive = 0 THEN N' (no longer a current contact; their details were still corrected).' ELSE N'.' END;
    SELECT ContactId, FullName, Email, Phone, IsNamedContact, IsBillingContact, IsActive FROM dbo.Contact WHERE ContactId = @ContactId;
END
GO

-- Soft delete: ends the contact's current period. Their record, history and tickets are kept.
CREATE OR ALTER PROCEDURE dbo.usp_Contact_Remove
    @ContactId int           = NULL,
    @Client    nvarchar(200) = NULL,            -- with @FullName, instead of @ContactId
    @FullName  nvarchar(200) = NULL,
    @EndDate   date          = NULL,            -- their last day as a contact; default today
    @Reason    nvarchar(400) = NULL
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @rc int;
    EXEC @rc = dbo.usp_Contact_Resolve @ContactId = @ContactId OUTPUT, @Client = @Client, @FullName = @FullName;
    IF @rc <> 0 OR @ContactId IS NULL RETURN;

    DECLARE @Today date = CAST(dbo.fn_UkNow() AS date);
    SET @EndDate = ISNULL(@EndDate, @Today);
    DECLARE @Name nvarchar(200), @ClientId int, @Named bit, @Billing bit;
    SELECT @Name = FullName, @ClientId = ClientId, @Named = IsNamedContact, @Billing = IsBillingContact FROM dbo.Contact WHERE ContactId = @ContactId;
    DECLARE @PeriodId int, @From date;
    SELECT @PeriodId = ContactPeriodId, @From = StartDate FROM dbo.ContactPeriod WHERE ContactId = @ContactId AND EndDate IS NULL;
    IF @PeriodId IS NULL
    BEGIN
        DECLARE @Last nvarchar(11) = (SELECT CONVERT(nvarchar(11), MAX(EndDate), 106) FROM dbo.ContactPeriod WHERE ContactId = @ContactId);
        RAISERROR(N'%s is not a current contact (removed %s).', 16, 1, @Name, @Last); RETURN;
    END
    IF @EndDate > @Today BEGIN RAISERROR(N'The end date is in the future. Record the removal on or after their last day.', 16, 1); RETURN; END
    IF @EndDate < @From
    BEGIN DECLARE @f nvarchar(11) = CONVERT(nvarchar(11), @From, 106); RAISERROR(N'%s only became a contact on %s; the end date cannot be before that.', 16, 1, @Name, @f); RETURN; END

    BEGIN TRAN;
    UPDATE dbo.ContactPeriod SET EndDate = @EndDate, EndReason = NULLIF(LTRIM(RTRIM(@Reason)), N'') WHERE ContactPeriodId = @PeriodId;
    UPDATE dbo.Contact SET IsActive = 0 WHERE ContactId = @ContactId;
    COMMIT;

    PRINT N'Removed ' + @Name + N' as a contact (last day ' + CONVERT(nvarchar(11), @EndDate, 106) + N'). Their history and tickets are kept; add them again with usp_Contact_Add or usp_Contact_Reinstate.';
    IF @Named = 1 AND NOT EXISTS (SELECT 1 FROM dbo.Contact WHERE ClientId = @ClientId AND IsActive = 1 AND IsNamedContact = 1)
        PRINT N'WARNING: ' + @Name + N' was the client''s only named point of contact. The agreement needs one: add another, or mark an existing contact as named.';
    IF @Billing = 1 AND NOT EXISTS (SELECT 1 FROM dbo.Contact WHERE ClientId = @ClientId AND IsActive = 1 AND IsBillingContact = 1)
        PRINT N'WARNING: ' + @Name + N' was the only contact receiving invoices. Add another (a shared accounts address can be a contact that only receives invoices).';
END
GO

-- Brings a removed contact back, with a new period. Details can be changed at the same time (NULL = unchanged).
CREATE OR ALTER PROCEDURE dbo.usp_Contact_Reinstate
    @ContactId        int           = NULL,
    @Client           nvarchar(200) = NULL,     -- with @FullName, instead of @ContactId
    @FullName         nvarchar(200) = NULL,
    @StartDate        date          = NULL,     -- first day back; default today
    @Email            nvarchar(320) = NULL,
    @Phone            nvarchar(50)  = NULL,
    @IsNamedContact   bit           = NULL,
    @IsBillingContact bit           = NULL
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @rc int;
    EXEC @rc = dbo.usp_Contact_Resolve @ContactId = @ContactId OUTPUT, @Client = @Client, @FullName = @FullName;
    IF @rc <> 0 OR @ContactId IS NULL RETURN;

    SET @StartDate = ISNULL(@StartDate, CAST(dbo.fn_UkNow() AS date));
    DECLARE @Name nvarchar(200) = (SELECT FullName FROM dbo.Contact WHERE ContactId = @ContactId);
    IF EXISTS (SELECT 1 FROM dbo.ContactPeriod WHERE ContactId = @ContactId AND EndDate IS NULL)
    BEGIN RAISERROR(N'%s is already a current contact.', 16, 1, @Name); RETURN; END
    DECLARE @LastEnd date = (SELECT MAX(EndDate) FROM dbo.ContactPeriod WHERE ContactId = @ContactId);
    IF @StartDate <= @LastEnd
    BEGIN DECLARE @l nvarchar(11) = CONVERT(nvarchar(11), @LastEnd, 106); RAISERROR(N'%s was a contact until %s; the new start date must be after that.', 16, 1, @Name, @l); RETURN; END

    BEGIN TRAN;
    INSERT dbo.ContactPeriod (ContactId, StartDate) VALUES (@ContactId, @StartDate);
    UPDATE dbo.Contact SET IsActive = 1 WHERE ContactId = @ContactId;
    COMMIT;
    IF @Email IS NOT NULL OR @Phone IS NOT NULL OR @IsNamedContact IS NOT NULL OR @IsBillingContact IS NOT NULL
        EXEC dbo.usp_Contact_Update @ContactId = @ContactId, @Email = @Email, @Phone = @Phone,
             @IsNamedContact = @IsNamedContact, @IsBillingContact = @IsBillingContact;
    IF (SELECT IsNamedContact FROM dbo.Contact WHERE ContactId = @ContactId) = 1
        UPDATE dbo.OnboardingItem SET CompletedDate = ISNULL(CompletedDate, CAST(dbo.fn_UkNow() AS date))
        WHERE ItemCode = 'NAMED_CONTACT' AND AgreementId IN (SELECT AgreementId FROM dbo.Agreement WHERE ClientId = (SELECT ClientId FROM dbo.Contact WHERE ContactId = @ContactId));
    PRINT @Name + N' is a contact again from ' + CONVERT(nvarchar(11), @StartDate, 106) + N' (previously until ' + CONVERT(nvarchar(11), @LastEnd, 106) + N').';
END
GO

-- A client's contacts with their periods. @IncludeRemoved = 0 shows current contacts only.
CREATE OR ALTER PROCEDURE dbo.usp_Contact_Show
    @Client         nvarchar(200),
    @IncludeRemoved bit = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ClientId int = dbo.fn_ClientId(@Client);
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client or agreement "%s" not found.', 16, 1, @Client); RETURN; END
    SELECT ct.ContactId, ct.FullName, ct.Email, ct.Phone,
           RaisesTickets = CASE WHEN ct.IsNamedContact = 1 THEN 'Yes' ELSE '' END,
           ReceivesInvoices = CASE WHEN ct.IsBillingContact = 1 THEN 'Yes' ELSE '' END,
           Status = CASE WHEN ct.IsActive = 1 THEN 'Current' ELSE 'Removed' END,
           Periods = STRING_AGG(CONVERT(nvarchar(11), p.StartDate, 106) + N' - ' + ISNULL(CONVERT(nvarchar(11), p.EndDate, 106), N'now'), N'; ')
                     WITHIN GROUP (ORDER BY p.StartDate)
    FROM dbo.Contact ct LEFT JOIN dbo.ContactPeriod p ON p.ContactId = ct.ContactId
    WHERE ct.ClientId = @ClientId AND (@IncludeRemoved = 1 OR ct.IsActive = 1)
    GROUP BY ct.ContactId, ct.FullName, ct.Email, ct.Phone, ct.IsNamedContact, ct.IsBillingContact, ct.IsActive
    ORDER BY ct.IsActive DESC, ct.IsNamedContact DESC, ct.FullName;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Agreement_Create
    @ClientName    nvarchar(200),
    @StartDate     date,
    @SignedDate    date          = NULL,
    @TicketChannel nvarchar(300) = N'E-mail to james.parry@molehilldataservices.com',
    @AgreementRef  varchar(30)   = NULL,     -- default MWA-0001 style
    @PriceListName nvarchar(100) = NULL,     -- default: latest standard price list effective at the start date
    @InitialTermMonths int       = NULL      -- default: the price list's term. 6 for a health-check credit deal,
                                             -- where the credit is only given against a six-month term
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ClientId int = (SELECT ClientId FROM dbo.Client WHERE ClientName = @ClientName);
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client "%s" not found. Run usp_Client_Add first.', 16, 1, @ClientName); RETURN; END

    DECLARE @PriceListId int = CASE WHEN @PriceListName IS NOT NULL THEN (SELECT PriceListId FROM dbo.PriceList WHERE Name = @PriceListName)
                                    ELSE (SELECT TOP (1) PriceListId FROM dbo.PriceList WHERE IsStandard = 1 AND EffectiveFrom <= @StartDate ORDER BY EffectiveFrom DESC) END;
    IF @PriceListId IS NULL SET @PriceListId = (SELECT TOP (1) PriceListId FROM dbo.PriceList WHERE IsStandard = 1 ORDER BY EffectiveFrom);
    IF @PriceListId IS NULL BEGIN RAISERROR(N'No price list found.', 16, 1); RETURN; END
    IF @InitialTermMonths IS NOT NULL AND @InitialTermMonths < 1
        BEGIN RAISERROR(N'The initial term must be at least one month.', 16, 1); RETURN; END

    BEGIN TRAN;
    -- the agreement is a monitoring engagement; both share one reference
    -- 2.10.0: the name came from a literal here. dbo.Service already holds it, and for monitoring
    -- the two are the same string, so this changes nothing today and is right for a second
    -- recurring service tomorrow.
    DECLARE @MwName nvarchar(200) = ISNULL((SELECT sv.Name FROM dbo.Service sv WHERE sv.ServiceCode = 'MOLEHILL_WATCH'),
                                           N'Molehill Watch SQL Server support');
    DECLARE @TempRef varchar(30) = ISNULL(@AgreementRef, 'TMP-' + LEFT(CONVERT(varchar(36), NEWID()), 20));
    INSERT dbo.Engagement (EngagementRef, ClientId, EngagementType, Name, BillingMode, Status, StartDate, ServiceId)
    VALUES (@TempRef, @ClientId, 'Monitoring', @MwName, 'AgreementCycle', 'Active', @StartDate,
            (SELECT ServiceId FROM dbo.Service WHERE ServiceCode = 'MOLEHILL_WATCH'));
    DECLARE @EngagementId int = SCOPE_IDENTITY();

    INSERT dbo.Agreement (AgreementRef, ClientId, EngagementId, SignedDate, StartDate, InitialTermMonths, PriceListId, TicketChannel)
    SELECT @TempRef, @ClientId, @EngagementId, @SignedDate, @StartDate,
           ISNULL(@InitialTermMonths, InitialTermMonths), @PriceListId, @TicketChannel
    FROM dbo.PriceList WHERE PriceListId = @PriceListId;
    DECLARE @AgreementId int = SCOPE_IDENTITY();
    IF @AgreementRef IS NULL
    BEGIN
        -- 2.10.0: 'MWA' was a literal here. It is dbo.Service.RefPrefix now, so a second
        -- recurring service issues its own series instead of borrowing monitoring's.
        DECLARE @AgrPrefix varchar(10) = ISNULL(NULLIF((SELECT sv.RefPrefix FROM dbo.Service sv
                                                        WHERE sv.ServiceCode = 'MOLEHILL_WATCH'), ''), 'MWA');
        DECLARE @NewRef varchar(30) = @AgrPrefix + '-' + RIGHT('0000' + CONVERT(varchar(10), @AgreementId), 4);
        UPDATE dbo.Agreement SET AgreementRef = @NewRef WHERE AgreementId = @AgreementId;
        UPDATE dbo.Engagement SET EngagementRef = @NewRef WHERE EngagementId = @EngagementId;
    END

    INSERT dbo.OnboardingItem (AgreementId, ItemCode, SortOrder, Description, IsRequired, CompletedDate)
    VALUES (@AgreementId, 'SIGNED',          1, N'Agreement signed and start date confirmed', 1, @SignedDate),
           (@AgreementId, 'NAMED_CONTACT',   2, N'Named point of contact for support ticket queries', 1,
                CASE WHEN EXISTS (SELECT 1 FROM dbo.Contact WHERE ClientId = @ClientId AND IsNamedContact = 1 AND IsActive = 1) THEN CAST(dbo.fn_UkNow() AS date) END),
           (@AgreementId, 'TICKET_CHANNEL',  3, N'Agreed channel for raising support tickets', 1, NULL),
           (@AgreementId, 'REMOTE_ACCESS',   4, N'Remote access to each covered SQL Server (VPN, Azure Bastion or agreed equivalent)', 1, NULL),
           (@AgreementId, 'SSMS_ACCESS',     5, N'SSMS or equivalent tooling with access to each instance (jump box preferred)', 1, NULL),
           (@AgreementId, 'PERMISSIONS',     6, N'Account with permissions to review server health, jobs and performance data', 1, NULL),
           (@AgreementId, 'MONITORING',      7, N'Molehill Watch installed on every covered instance (and every AG replica)', 1, NULL),
           (@AgreementId, 'VERSION_REVIEW',  8, N'SQL Server / OS versions recorded; unsupported-version risk acceptance obtained where needed', 1, NULL),
           (@AgreementId, 'FIRST_REPORT',    9, N'First weekly status report delivered', 1, NULL),
           (@AgreementId, 'CONFIDENTIALITY',10, N'Confidentiality agreement / Data Processing Agreement (only if requested)', 0, NULL);
    COMMIT;

    SELECT a.AgreementRef, c.ClientName, a.StartDate, InitialTermEnds = dbo.fn_InitialTermEnd(a.AgreementId), PriceList = p.Name, a.TicketChannel
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId JOIN dbo.PriceList p ON p.PriceListId = a.PriceListId
    WHERE a.AgreementId = @AgreementId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Instance_Add
    @Client               nvarchar(200),            -- agreement ref or client name
    @InstanceName         nvarchar(128),
    @Role                 varchar(30)   = 'Standalone', -- Standalone | AGPrimary | AGSecondary | LogShippingSecondary | MirrorSecondary | FCI | GeoReplica
    @Platform             varchar(40)   = 'SqlServer',  -- SqlServer | AzureSqlManagedInstance | AzureSqlDatabaseServer | AzureSqlDatabaseElasticPool
    @DatabaseCount        int           = NULL,         -- Azure SQL Database logical server / elastic pool: databases in it
    @Environment          varchar(20)   = 'Production',
    @SqlVersion           varchar(20)   = NULL,     -- e.g. '2019'
    @Edition              nvarchar(100) = NULL,
    @OsVersion            nvarchar(100) = NULL,
    @AvailabilityGroup    nvarchar(128) = NULL,
    @PrimaryInstanceName  nvarchar(128) = NULL,
    @FciNodes             nvarchar(400) = NULL,
    @PricedAsFullInstance bit           = 0,
    @AgreedMonthlyFee     decimal(9,2)  = NULL,
    @CoveredFrom          date          = NULL      -- default: agreement start until its first invoice (onboarding), then today
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Client); RETURN; END
    DECLARE @OwningClientId int = (SELECT ClientId FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    -- 2.8.0: an instance is the client's, so the name has to be free across the whole client and not
    -- just this agreement. Checked case-insensitively, because the unique index that will enforce
    -- it is: ST-SQL01 and st-sql01 on two agreements do not collide today, and will.
    IF EXISTS (SELECT 1 FROM dbo.Instance
               WHERE ClientId = @OwningClientId AND UPPER(InstanceName) = UPPER(@InstanceName) AND CoveredTo IS NULL)
    BEGIN RAISERROR(N'This client already has a covered instance called "%s".', 16, 1, @InstanceName); RETURN; END

    IF @Platform NOT IN ('SqlServer', 'AzureSqlManagedInstance', 'AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool')
    BEGIN RAISERROR(N'@Platform must be SqlServer, AzureSqlManagedInstance, AzureSqlDatabaseServer or AzureSqlDatabaseElasticPool.', 16, 1); RETURN; END
    IF @Role = 'GeoReplica' AND @Platform = 'SqlServer'
    BEGIN RAISERROR(N'GeoReplica is for Azure SQL failover-group secondaries and geo-replicas. Use AGSecondary, LogShippingSecondary or MirrorSecondary for SQL Server.', 16, 1); RETURN; END
    IF @Platform IN ('AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool') AND @Role <> 'GeoReplica' AND ISNULL(@DatabaseCount, 0) < 1
    BEGIN RAISERROR(N'Azure SQL Database is billed per logical server or elastic pool: give @DatabaseCount (the number of databases in it).', 16, 1); RETURN; END
    IF @Platform IN ('AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool') AND @Role NOT IN ('Standalone', 'GeoReplica')
    BEGIN RAISERROR(N'For Azure SQL Database use @Role = Standalone (the server or pool) or GeoReplica (a failover-group secondary).', 16, 1); RETURN; END
    IF @Environment = 'NonProduction' AND @AgreedMonthlyFee IS NULL
    BEGIN RAISERROR(N'Non-production instances are included at an agreed fee: give @AgreedMonthlyFee.', 16, 1); RETURN; END

    DECLARE @Start date = (SELECT StartDate FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    DECLARE @Today date = CAST(dbo.fn_UkNow() AS date);
    -- servers named while onboarding (before the first fee invoice) are covered from the start date;
    -- later additions from today, so they are charged from the next cycle start (no pro-rata)
    SET @CoveredFrom = ISNULL(@CoveredFrom,
        CASE WHEN @Start > @Today THEN @Start
             WHEN NOT EXISTS (SELECT 1 FROM dbo.BillingCycle WHERE AgreementId = @AgreementId AND FeeInvoiceId IS NOT NULL) THEN @Start
             ELSE @Today END);

    DECLARE @PrimaryId int = (SELECT TOP (1) InstanceId FROM dbo.Instance WHERE ClientId = @OwningClientId AND InstanceName = @PrimaryInstanceName AND CoveredTo IS NULL);
    IF @PrimaryInstanceName IS NOT NULL AND @PrimaryId IS NULL
        PRINT N'Note: primary instance "' + @PrimaryInstanceName + N'" not found on this agreement; add it first to link the secondary.';

    INSERT dbo.Instance (ClientId, InstanceName, Environment, Role, Platform, DatabaseCount, AvailabilityGroup, PrimaryInstanceId,
                         FciNodes, SqlVersion, Edition, OsVersion, CoveredFrom)
    VALUES (@OwningClientId, @InstanceName, @Environment, @Role, @Platform, @DatabaseCount, @AvailabilityGroup, @PrimaryId,
            @FciNodes, @SqlVersion, @Edition, @OsVersion, @CoveredFrom);
    -- and the coverage row, which carries what this agreement charges for it
    DECLARE @NewInstanceId int = CONVERT(int, SCOPE_IDENTITY());
    INSERT dbo.AgreementInstance (AgreementId, InstanceId, CoveredFrom, PricedAsFullInstance, AgreedMonthlyFee)
    VALUES (@AgreementId, @NewInstanceId, @CoveredFrom, @PricedAsFullInstance, @AgreedMonthlyFee);
    IF @Platform = 'AzureSqlManagedInstance'
        PRINT N'Azure SQL Managed Instance: priced as a standard production instance and counts towards the multi-server tiers.';
    IF @Platform IN ('AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool') AND @Role = 'GeoReplica'
        PRINT N'Azure SQL Database geo-replica / failover-group secondary: included at no charge.';
    ELSE IF @Platform IN ('AzureSqlDatabaseServer', 'AzureSqlDatabaseElasticPool')
        PRINT N'Azure SQL Database: flat rate per logical server or elastic pool; does not count towards the multi-server tiers. Update @DatabaseCount with usp_Instance_Update when databases are added or removed.';

    DECLARE @Ext date = (SELECT ExtendedEnd FROM dbo.ProductLifecycle WHERE VersionKey = @SqlVersion);
    IF @Ext < @Today
        PRINT N'WARNING: SQL Server ' + @SqlVersion + N' is out of Microsoft support (since ' + CONVERT(nvarchar(11), @Ext, 106)
            + N'). Record the client''s risk acceptance with usp_Instance_RecordRiskAcceptance and recommend an upgrade.';
    IF @Role IN ('AGSecondary', 'LogShippingSecondary', 'MirrorSecondary') AND @PricedAsFullInstance = 0
        PRINT N'Priced as a secondary replica. If it carries a significant reporting/application workload, re-add with @PricedAsFullInstance = 1.';
    IF @Environment = 'NonProduction'
        PRINT N'Non-production instance included at the agreed fee.';

    PRINT N'Fee schedule from ' + CONVERT(nvarchar(11), @CoveredFrom, 106) + N' (applies from the next billing cycle start - no pro-rata):';
    SELECT InstanceName, Platform, Role, Environment, PricingBasis, MonthlyFee FROM dbo.fn_AgreementFees(@AgreementId, @CoveredFrom) ORDER BY MonthlyFee DESC, InstanceName;
    SELECT TotalMonthlyFee = SUM(MonthlyFee) FROM dbo.fn_AgreementFees(@AgreementId, @CoveredFrom);
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Instance_Remove
    @Client       nvarchar(200),
    @InstanceName nvarchar(128),
    @CoveredTo    date = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    DECLARE @Ends date = ISNULL(@CoveredTo, CAST(dbo.fn_UkNow() AS date));
    DECLARE @InstanceId int = dbo.fn_InstanceId(@Client, @InstanceName);
    IF @InstanceId IS NULL BEGIN RAISERROR(N'Covered instance "%s" not found.', 16, 1, @InstanceName); RETURN; END
    IF @InstanceId = -1 BEGIN RAISERROR(N'More than one covered instance is called "%s" for this client; nothing was changed.', 16, 1, @InstanceName); RETURN; END

    UPDATE dbo.AgreementInstance SET CoveredTo = @Ends
    WHERE AgreementId = @AgreementId AND InstanceId = @InstanceId AND CoveredTo IS NULL;
    IF @@ROWCOUNT = 0 BEGIN RAISERROR(N'"%s" is not covered by that agreement.', 16, 1, @InstanceName); RETURN; END

    -- the server itself is only out of scope once nothing covers it any more: a client with two
    -- agreements can stop covering it on one and still be paying for it on the other
    IF NOT EXISTS (SELECT 1 FROM dbo.AgreementInstance ai WHERE ai.InstanceId = @InstanceId AND ai.CoveredTo IS NULL)
        UPDATE dbo.Instance SET CoveredTo = @Ends WHERE InstanceId = @InstanceId AND CoveredTo IS NULL;
    PRINT N'Coverage ended for ' + @InstanceName + N'. Remember: the monthly fee for a cycle is set by what is covered at the cycle start.';
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Instance_Update
    @Client                  nvarchar(200),
    @InstanceName            nvarchar(128),
    @SqlVersion              varchar(20)   = NULL,
    @Edition                 nvarchar(100) = NULL,
    @OsVersion               nvarchar(100) = NULL,
    @MonitoringInstalledDate date          = NULL,
    @Notes                   nvarchar(max) = NULL,
    @DatabaseCount           int           = NULL     -- Azure SQL Database: databases now in the server / pool
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    DECLARE @InstanceId int = dbo.fn_InstanceId(@Client, @InstanceName);
    IF @InstanceId IS NULL BEGIN RAISERROR(N'Covered instance "%s" not found.', 16, 1, @InstanceName); RETURN; END
    IF @InstanceId = -1 BEGIN RAISERROR(N'More than one covered instance is called "%s" for this client; nothing was changed.', 16, 1, @InstanceName); RETURN; END

    UPDATE dbo.Instance
    SET SqlVersion = ISNULL(@SqlVersion, SqlVersion), Edition = ISNULL(@Edition, Edition), OsVersion = ISNULL(@OsVersion, OsVersion),
        MonitoringInstalledDate = ISNULL(@MonitoringInstalledDate, MonitoringInstalledDate), Notes = ISNULL(@Notes, Notes),
        DatabaseCount = ISNULL(@DatabaseCount, DatabaseCount)
    WHERE InstanceId = @InstanceId;

    -- tick the onboarding item once every instance this agreement covers has monitoring installed
    UPDATE o SET CompletedDate = CAST(dbo.fn_UkNow() AS date)
    FROM dbo.OnboardingItem o
    WHERE o.AgreementId = @AgreementId AND o.ItemCode = 'MONITORING' AND o.CompletedDate IS NULL
      AND EXISTS (SELECT 1 FROM dbo.AgreementInstance ai WHERE ai.AgreementId = @AgreementId AND ai.CoveredTo IS NULL)
      AND NOT EXISTS (SELECT 1 FROM dbo.AgreementInstance ai
                      JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
                      WHERE ai.AgreementId = @AgreementId AND ai.CoveredTo IS NULL AND i.MonitoringInstalledDate IS NULL);
    PRINT N'Updated ' + @InstanceName;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Instance_RecordRiskAcceptance
    @Client       nvarchar(200),
    @InstanceName nvarchar(128),
    @AcceptedBy   nvarchar(200),
    @AcceptedDate date = NULL,
    @HasExtendedSecurityUpdates bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @InstanceId int = dbo.fn_InstanceId(@Client, @InstanceName);
    IF @InstanceId IS NULL BEGIN RAISERROR(N'Covered instance "%s" not found.', 16, 1, @InstanceName); RETURN; END
    IF @InstanceId = -1 BEGIN RAISERROR(N'More than one covered instance is called "%s" for this client; nothing was changed.', 16, 1, @InstanceName); RETURN; END
    UPDATE dbo.Instance
    SET UnsupportedRiskAcceptedBy = @AcceptedBy, UnsupportedRiskAcceptedDate = ISNULL(@AcceptedDate, CAST(dbo.fn_UkNow() AS date)),
        HasExtendedSecurityUpdates = @HasExtendedSecurityUpdates
    WHERE InstanceId = @InstanceId;
    PRINT N'Risk acceptance recorded. Also run this on the client server, in its Molehill Watch database, so it shows in weekly reports:';
    PRINT N'  EXEC mw.usp_Configure @UnsupportedRiskAccepted = N''' + REPLACE(@AcceptedBy, N'''', N'''''') + N', '
          + CONVERT(nvarchar(11), ISNULL(@AcceptedDate, CAST(dbo.fn_UkNow() AS date)), 106) + N''';';
END
GO

-- Cover a server this client already has under an agreement. Used when a server moves between a
-- client's agreements, or comes back into scope after cover was ended. usp_Instance_Add is for a
-- server the client has never had.
-- What this client is charged instead of the house rates. NULL leaves a rate as it is; pass
-- @Clear = 1 to put one back to the standard. Changing a rate re-stamps the client's work that
-- has not been invoiced yet, and leaves everything already invoiced exactly as it was.
CREATE OR ALTER PROCEDURE dbo.usp_Client_SetRates
    @Client            nvarchar(200),
    @DayRate           decimal(9,2) = NULL,
    @HourlyRate        decimal(9,2) = NULL,
    @BusinessHoursRate decimal(9,2) = NULL,
    @OutOfHoursRate    decimal(9,2) = NULL,
    @Clear             bit          = 0        -- 1 = back to the house rates for every figure given as NULL
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @ClientId int = dbo.fn_ClientId(@Client);
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client "%s" not found.', 16, 1, @Client); RETURN; END

    UPDATE dbo.Client
    SET DayRate           = CASE WHEN @Clear = 1 THEN @DayRate           ELSE ISNULL(@DayRate, DayRate) END,
        HourlyRate        = CASE WHEN @Clear = 1 THEN @HourlyRate        ELSE ISNULL(@HourlyRate, HourlyRate) END,
        BusinessHoursRate = CASE WHEN @Clear = 1 THEN @BusinessHoursRate ELSE ISNULL(@BusinessHoursRate, BusinessHoursRate) END,
        OutOfHoursRate    = CASE WHEN @Clear = 1 THEN @OutOfHoursRate    ELSE ISNULL(@OutOfHoursRate, OutOfHoursRate) END
    WHERE ClientId = @ClientId;

    EXEC dbo.usp_Time_Restamp @ClientId = @ClientId;

    SELECT ClientName, DayRate, HourlyRate, BusinessHoursRate, OutOfHoursRate
    FROM dbo.Client WHERE ClientId = @ClientId;
    PRINT N'Rates set. Work already invoiced keeps what it was charged at; anything not yet invoiced has been re-priced.';
END
GO

-- Put the charge rate back on time that has not been invoiced yet.
--
-- The rate is stamped when work is logged, but it has to stay changeable until the work is billed:
-- usp_Engagement_Update has always promised that a new rate applies to everything not yet
-- invoiced, and the write suite holds it to that. So the invariant is not "stamped and frozen", it
-- is "stamped, changeable while InvoiceId IS NULL, frozen the moment billing sets it". Voiding an
-- invoice clears InvoiceId, which correctly makes that work re-stampable again.
CREATE OR ALTER PROCEDURE dbo.usp_Time_Restamp
    @EngagementId int = NULL,
    @ClientId     int = NULL,
    @TimeEntryId  int = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @EngagementId IS NULL AND @ClientId IS NULL AND @TimeEntryId IS NULL
    BEGIN RAISERROR(N'Say which work to re-price: @TimeEntryId, @EngagementId or @ClientId.', 16, 1); RETURN; END

    UPDATE te
    SET te.BaseRate   = r.BaseRate,
        te.RateSource = r.RateSource,
        -- the band only multiplies a rate that is not already an out-of-hours one
        te.RateMultiplier = CASE WHEN r.AppliesMultiplier = 1 THEN ISNULL(b.Multiplier, 1) ELSE 1 END,
        te.ChargeRate = CAST(ROUND(r.BaseRate * CASE WHEN r.AppliesMultiplier = 1 THEN ISNULL(b.Multiplier, 1) ELSE 1 END, 2) AS decimal(9,2)),
        te.RateBand   = ISNULL(te.RateBand, te.RateType)
    FROM dbo.TimeEntry te
    JOIN dbo.Engagement e ON e.EngagementId = te.EngagementId
    CROSS APPLY dbo.fn_ChargeRate(te.EngagementId, te.RateType,
                                  -- the same rule fn_ConsultancyWork uses, plus: support time is
                                  -- always billed by the hour, through usp_Invoice_AddArrears
                                  CASE WHEN EXISTS (SELECT 1 FROM dbo.Agreement a WHERE a.EngagementId = te.EngagementId)
                                            OR e.BillingMode = 'Hourly'
                                            OR (dbo.fn_IsOutOfHoursRate(te.RateType) = 1 AND e.OutOfHoursRate IS NOT NULL)
                                       THEN 'hour' ELSE 'day' END,
                                  CAST(te.WorkStart AS date)) r
    -- on the band as it will be, not as it is: this same UPDATE is what sets RateBand, so joining
    -- on the column read it as NULL for a new entry and every multiplier came out as 1
    LEFT JOIN dbo.RateBand b ON b.Band = ISNULL(te.RateBand, te.RateType)
    WHERE te.InvoiceId IS NULL
      AND (@TimeEntryId IS NULL OR te.TimeEntryId = @TimeEntryId)
      AND (@EngagementId IS NULL OR te.EngagementId = @EngagementId)
      AND (@ClientId IS NULL OR e.ClientId = @ClientId);
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Agreement_CoverInstance
    @Agreement    nvarchar(200),
    @InstanceName nvarchar(128),
    @CoveredFrom  date = NULL              -- default: today
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Agreement);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Agreement); RETURN; END
    DECLARE @ClientId int = (SELECT ClientId FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    SET @CoveredFrom = ISNULL(@CoveredFrom, CAST(dbo.fn_UkNow() AS date));

    -- including servers whose cover has ended, which is the point of this procedure
    DECLARE @n int = (SELECT COUNT(*) FROM dbo.Instance WHERE ClientId = @ClientId AND InstanceName = @InstanceName);
    IF @n = 0 BEGIN RAISERROR(N'This client has no server called "%s". Add it with usp_Instance_Add.', 16, 1, @InstanceName); RETURN; END
    IF @n > 1 BEGIN RAISERROR(N'This client has more than one server called "%s"; nothing was changed.', 16, 1, @InstanceName); RETURN; END
    DECLARE @InstanceId int = (SELECT InstanceId FROM dbo.Instance WHERE ClientId = @ClientId AND InstanceName = @InstanceName);

    -- one live coverage at a time, or the same server's monthly fee lands on two agreements'
    -- invoices for the same months and nothing says so
    DECLARE @Other varchar(30) = (SELECT TOP (1) a.AgreementRef FROM dbo.AgreementInstance ai
                                  JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId
                                  WHERE ai.InstanceId = @InstanceId AND ai.CoveredTo IS NULL);
    IF @Other IS NOT NULL
    BEGIN RAISERROR(N'"%s" is already covered by %s. End that cover first (usp_Instance_Remove).', 16, 1, @InstanceName, @Other); RETURN; END

    INSERT dbo.AgreementInstance (AgreementId, InstanceId, CoveredFrom)
    VALUES (@AgreementId, @InstanceId, @CoveredFrom);
    -- back in scope, so the server stops being a closed record
    UPDATE dbo.Instance SET CoveredTo = NULL WHERE InstanceId = @InstanceId AND CoveredTo IS NOT NULL;
    DECLARE @Ref varchar(30) = (SELECT AgreementRef FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    PRINT N'"' + @InstanceName + N'" is covered by ' + @Ref
        + N' from ' + CONVERT(nvarchar(11), @CoveredFrom, 106)
        + N'. The monthly fee for a cycle is set by what is covered at the cycle start.';
    SELECT InstanceName, PricingBasis, MonthlyFee FROM dbo.fn_AgreementFees(@AgreementId, @CoveredFrom) ORDER BY InstanceName;
END
GO

-- Change what an agreement charges for a server. The old coverage is CLOSED and a new one opened
-- rather than the figures being overwritten, so every billing cycle that has already run still
-- re-derives the fee it actually charged. That is the whole reason coverage is a row and not a
-- column, and it is also the only way an agreed fee can be changed at all - usp_Instance_Update
-- has never been able to.
CREATE OR ALTER PROCEDURE dbo.usp_Agreement_RepriceInstance
    @Agreement            nvarchar(200),
    @InstanceName         nvarchar(128),
    @PricedAsFullInstance bit          = NULL,     -- NULL = leave as it is
    @AgreedMonthlyFee     decimal(9,2) = NULL,     -- NULL = leave as it is
    @ClearAgreedFee       bit          = 0,        -- 1 = back to the price list
    @From                 date         = NULL      -- default: today
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Agreement);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Agreement); RETURN; END
    DECLARE @InstanceId int = dbo.fn_InstanceId(@Agreement, @InstanceName);
    IF @InstanceId IS NULL BEGIN RAISERROR(N'Covered instance "%s" not found.', 16, 1, @InstanceName); RETURN; END
    IF @InstanceId = -1 BEGIN RAISERROR(N'More than one covered instance is called "%s" for this client; nothing was changed.', 16, 1, @InstanceName); RETURN; END
    SET @From = ISNULL(@From, CAST(dbo.fn_UkNow() AS date));

    DECLARE @OldFrom date, @Full bit, @Fee decimal(9,2);
    SELECT @OldFrom = CoveredFrom, @Full = PricedAsFullInstance, @Fee = AgreedMonthlyFee
    FROM dbo.AgreementInstance
    WHERE AgreementId = @AgreementId AND InstanceId = @InstanceId AND CoveredTo IS NULL;
    IF @OldFrom IS NULL BEGIN RAISERROR(N'"%s" is not covered by that agreement.', 16, 1, @InstanceName); RETURN; END
    IF @From <= @OldFrom
    BEGIN
        DECLARE @Began nvarchar(11) = CONVERT(nvarchar(11), @OldFrom, 106);
        RAISERROR(N'The new price must start after the current cover began (%s). Covering it again from earlier would leave two coverages over the same days.', 16, 1, @Began);
        RETURN;
    END

    DECLARE @NewFull bit = ISNULL(@PricedAsFullInstance, @Full);
    DECLARE @NewFee decimal(9,2) = CASE WHEN @ClearAgreedFee = 1 THEN NULL ELSE ISNULL(@AgreedMonthlyFee, @Fee) END;
    DECLARE @Env varchar(20) = (SELECT Environment FROM dbo.Instance WHERE InstanceId = @InstanceId);
    IF @Env = 'NonProduction' AND @NewFee IS NULL
    BEGIN RAISERROR(N'Non-production servers are included at an agreed fee, so it cannot be cleared.', 16, 1); RETURN; END

    UPDATE dbo.AgreementInstance SET CoveredTo = DATEADD(day, -1, @From)
    WHERE AgreementId = @AgreementId AND InstanceId = @InstanceId AND CoveredTo IS NULL;
    INSERT dbo.AgreementInstance (AgreementId, InstanceId, CoveredFrom, PricedAsFullInstance, AgreedMonthlyFee)
    VALUES (@AgreementId, @InstanceId, @From, @NewFull, @NewFee);

    PRINT N'"' + @InstanceName + N'" repriced from ' + CONVERT(nvarchar(11), @From, 106)
        + N'. What it charged before that date is unchanged.';
    SELECT InstanceName, PricingBasis, MonthlyFee FROM dbo.fn_AgreementFees(@AgreementId, @From) ORDER BY InstanceName;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Onboarding_Complete
    @Client        nvarchar(200),
    @ItemCode      varchar(30),        -- see usp_Onboarding_Show
    @CompletedDate date = NULL,
    @Notes         nvarchar(1000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    UPDATE dbo.OnboardingItem SET CompletedDate = ISNULL(@CompletedDate, CAST(dbo.fn_UkNow() AS date)), Notes = ISNULL(@Notes, Notes)
    WHERE AgreementId = @AgreementId AND ItemCode = @ItemCode;
    IF @@ROWCOUNT = 0 BEGIN RAISERROR(N'Onboarding item "%s" not found for that agreement.', 16, 1, @ItemCode); RETURN; END
    IF @ItemCode = 'CONFIDENTIALITY' UPDATE dbo.Agreement SET ConfidentialityAgreement = 1, DataProcessingAgreement = 1 WHERE AgreementId = @AgreementId;
    EXEC dbo.usp_Onboarding_Show @Client = @Client;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Onboarding_Show
    @Client nvarchar(200)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    SELECT ItemCode, Description, Required = CASE WHEN IsRequired = 1 THEN 'Yes' ELSE 'Optional' END,
           Status = CASE WHEN CompletedDate IS NOT NULL THEN 'Done' ELSE 'Outstanding' END, CompletedDate, Notes
    FROM dbo.OnboardingItem WHERE AgreementId = @AgreementId ORDER BY SortOrder;

    SELECT InstanceName, Role, SqlVersion, MonitoringInstalled = MonitoringInstalledDate,
           SupportStatus = CASE WHEN l.ExtendedEnd < CAST(dbo.fn_UkNow() AS date) THEN 'UNSUPPORTED' WHEN l.ExtendedEnd IS NULL THEN '?' ELSE 'Supported' END,
           RiskAccepted = CASE WHEN i.UnsupportedRiskAcceptedDate IS NOT NULL THEN i.UnsupportedRiskAcceptedBy + ' ' + CONVERT(varchar(11), i.UnsupportedRiskAcceptedDate, 106) END
    FROM dbo.AgreementInstance ai
    JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
    LEFT JOIN dbo.ProductLifecycle l ON l.VersionKey = i.SqlVersion
    WHERE ai.AgreementId = @AgreementId AND ai.CoveredTo IS NULL
    ORDER BY i.InstanceName;
END
GO

/*=============================================================================
  4b. ENGAGEMENTS (CONSULTANCY AND OTHER BILLABLE WORK)
=============================================================================*/
CREATE OR ALTER PROCEDURE dbo.usp_Engagement_Add
    @Client         nvarchar(200),               -- client name
    @Name           nvarchar(200),               -- what the work is, e.g. 'Data warehouse migration'
    @BillingMode    varchar(20)   = 'DayRate',   -- DayRate | Hourly | FixedPrice | PerInstance
    @DayRate        decimal(9,2)  = NULL,        -- agreed day rate
    @HourlyRate     decimal(9,2)  = NULL,        -- Hourly mode
    @OutOfHoursRate decimal(9,2)  = NULL,        -- optional hourly rate for out-of-hours work
    @FixedPrice     decimal(10,2) = NULL,        -- FixedPrice mode
    @UnitCount      int           = NULL,        -- PerInstance mode: how many instances it covers (blank = 1)
    @FirstUnitPrice decimal(10,2) = NULL,        -- PerInstance mode: the first instance
    @ExtraUnitPrice decimal(10,2) = NULL,        -- each instance after the first; blank = included
    @PriceCap       decimal(10,2) = NULL,        -- the most it can come to, whatever the count
    @StartDate      date          = NULL,
    @EndDate        date          = NULL,
    @PurchaseOrder  nvarchar(100) = NULL,        -- the client's PO number, printed on invoices
    @DayRounding    varchar(10)   = NULL,        -- HalfDay (default) | WholeDay | Exact
    @BillingEveryDays int         = NULL,        -- how often it is invoiced; blank = the house default (14)
    @Notes          nvarchar(max) = NULL,
    @EngagementRef  varchar(30)   = NULL,        -- default CON-0001 style
    @Service        varchar(30)   = NULL         -- a dbo.Service code; blank = worked out from the billing mode
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ClientId int = dbo.fn_ClientId(@Client);
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client "%s" not found. Run usp_Client_Add first.', 16, 1, @Client); RETURN; END
    IF @BillingMode NOT IN ('DayRate', 'Hourly', 'FixedPrice', 'PerInstance')
    BEGIN
        RAISERROR(N'@BillingMode must be DayRate, Hourly, FixedPrice or PerInstance. A Molehill Watch support agreement is set up with usp_Agreement_Create instead.', 16, 1);
        RETURN;
    END
    IF @BillingMode = 'DayRate'    AND ISNULL(@DayRate, 0)    <= 0 BEGIN RAISERROR(N'A day-rate engagement needs @DayRate.', 16, 1); RETURN; END
    IF @BillingMode = 'Hourly'     AND ISNULL(@HourlyRate, 0) <= 0 BEGIN RAISERROR(N'An hourly engagement needs @HourlyRate.', 16, 1); RETURN; END
    IF @BillingMode = 'FixedPrice' AND ISNULL(@FixedPrice, 0) <= 0 BEGIN RAISERROR(N'A fixed-price engagement needs @FixedPrice.', 16, 1); RETURN; END
    IF @BillingMode = 'PerInstance' AND ISNULL(@FirstUnitPrice, 0) <= 0
    BEGIN RAISERROR(N'A per-instance engagement needs @FirstUnitPrice - the price for the first instance.', 16, 1); RETURN; END
    IF @UnitCount IS NOT NULL AND @UnitCount < 1 BEGIN RAISERROR(N'@UnitCount must be 1 or more.', 16, 1); RETURN; END
    IF @ExtraUnitPrice IS NOT NULL AND @ExtraUnitPrice < 0 BEGIN RAISERROR(N'@ExtraUnitPrice cannot be negative.', 16, 1); RETURN; END
    IF @PriceCap IS NOT NULL AND @PriceCap <= 0 BEGIN RAISERROR(N'@PriceCap must be more than 0.', 16, 1); RETURN; END
    IF @DayRounding IS NOT NULL AND @DayRounding NOT IN ('HalfDay', 'WholeDay', 'Exact')
    BEGIN RAISERROR(N'@DayRounding must be HalfDay, WholeDay or Exact.', 16, 1); RETURN; END
    IF @BillingEveryDays IS NOT NULL AND @BillingEveryDays NOT BETWEEN 1 AND 365
    BEGIN RAISERROR(N'@BillingEveryDays must be between 1 and 365 (7 = weekly, 14 = fortnightly, 28 = four-weekly).', 16, 1); RETURN; END

    /* Which service this is - said, now, rather than guessed. Blank still falls back to the old
       derivation (per instance means a health check, anything else is project work) so that an
       unmoved form, a scripted call and usp_Quote_Decide all keep working; naming one is how
       anything else gets sold. */
    DECLARE @ServiceId int, @ServiceMode varchar(20), @ServiceName nvarchar(200);
    IF @Service IS NULL
        SELECT @ServiceId = ServiceId, @ServiceMode = DefaultBillingMode, @ServiceName = Name
        FROM dbo.Service
        WHERE ServiceCode = CASE WHEN @BillingMode = 'PerInstance' THEN 'HEALTH_CHECK' ELSE 'PROJECT' END;
    ELSE
        SELECT @ServiceId = ServiceId, @ServiceMode = DefaultBillingMode, @ServiceName = Name
        FROM dbo.Service WHERE ServiceCode = @Service;

    IF @ServiceId IS NULL AND @Service IS NOT NULL
    BEGIN
        DECLARE @Known nvarchar(1000) = (SELECT STRING_AGG(ServiceCode, ', ') WITHIN GROUP (ORDER BY SortOrder, ServiceCode)
                                         FROM dbo.Service WHERE Active = 1);
        RAISERROR(N'There is no service called "%s". The ones on sale are: %s.', 16, 1, @Service, @Known);
        RETURN;
    END
    IF @ServiceId IS NULL
    BEGIN RAISERROR(N'The service catalogue (dbo.Service) is empty, so this work has nothing to be. Re-run the install script.', 16, 1); RETURN; END
    IF @Service IS NOT NULL AND EXISTS (SELECT 1 FROM dbo.Service WHERE ServiceId = @ServiceId AND Active = 0)
    BEGIN RAISERROR(N'"%s" is no longer on sale. Work already sold under it is untouched; set Active back to 1 in dbo.Service to sell it again.', 16, 1, @Service); RETURN; END

    /* A service billed by the agreement's monthly cycle cannot be created here, because the thing
       that invoices it is a billing cycle, and cycles hang off dbo.Agreement. An engagement with
       that billing mode and no Agreement row is invoiced by NOBODY: the agreement loop drives off
       the Agreement table so it never sees it, and the consultancy loop only covers DayRate,
       Hourly, FixedPrice and PerInstance, so it falls straight through in silence. usp_Dashboard
       raises a priority 1 alert for any that exist; this is what stops another being made.

       It has to be refused here rather than in the form, because this is the chokepoint: the WPF
       form, the terminal form, usp_Quote_Decide and SSMS all arrive through this one procedure,
       and usp_Quote_Decide validates nothing itself. */
    IF @ServiceMode = 'AgreementCycle'
    BEGIN
        RAISERROR(N'"%s" is sold on a recurring agreement, which has to exist before the work can: nothing would ever invoice it otherwise. Use usp_Agreement_Create, which makes the agreement and its work together.', 16, 1, @ServiceName);
        RETURN;
    END

    -- the reference series belongs to the service now, so each one can have its own. Both of
    -- today's consultancy services are seeded with the ConsultancyRefPrefix setting's value, so
    -- nothing about the numbering changes.
    DECLARE @Prefix varchar(10) = ISNULL(NULLIF((SELECT RefPrefix FROM dbo.Service WHERE ServiceId = @ServiceId), ''),
                                         ISNULL(NULLIF(dbo.fn_Setting('ConsultancyRefPrefix'), N''), 'CON'));
    IF @EngagementRef IS NULL
    BEGIN
        DECLARE @Seq int = ISNULL((SELECT MAX(TRY_CONVERT(int, RIGHT(EngagementRef, 4))) FROM dbo.Engagement WHERE EngagementRef LIKE @Prefix + '-%'), 0) + 1;
        SET @EngagementRef = @Prefix + '-' + RIGHT('0000' + CONVERT(varchar(10), @Seq), 4);
    END
    IF EXISTS (SELECT 1 FROM dbo.Engagement WHERE EngagementRef = @EngagementRef)
    BEGIN RAISERROR(N'Engagement %s already exists.', 16, 1, @EngagementRef); RETURN; END

    INSERT dbo.Engagement (EngagementRef, ClientId, EngagementType, Name, BillingMode, DayRate, HourlyRate, OutOfHoursRate,
                           FixedPrice, UnitCount, FirstUnitPrice, ExtraUnitPrice, PriceCap,
                           DayRounding, BillingEveryDays, PurchaseOrder, Status, StartDate, EndDate, Notes, ServiceId)
    VALUES (@EngagementRef, @ClientId, 'Consultancy', @Name, @BillingMode, @DayRate, @HourlyRate, @OutOfHoursRate,
            @FixedPrice, @UnitCount, @FirstUnitPrice, @ExtraUnitPrice, @PriceCap,
            @DayRounding, @BillingEveryDays, @PurchaseOrder, 'Active', ISNULL(@StartDate, CAST(dbo.fn_UkNow() AS date)), @EndDate, @Notes, @ServiceId);

    PRINT N'Engagement ' + @EngagementRef + N' created. Log work with usp_Work_Log, then usp_Billing_Run invoices it '
        + CASE WHEN @BillingMode IN ('FixedPrice', 'PerInstance') THEN N'when you mark it complete (usp_Engagement_Complete).'
               ELSE N'every ' + CONVERT(nvarchar(10), ISNULL(@BillingEveryDays, dbo.fn_ConsultancyBillingDays())) + N' days from the start date.' END;

    IF @BillingMode = 'PerInstance'
    BEGIN
        DECLARE @Priced decimal(10,2) = (SELECT UnitTotal FROM dbo.Engagement WHERE EngagementRef = @EngagementRef);
        PRINT N'Priced at ' + NCHAR(163) + FORMAT(@Priced, 'N2') + N' for ' + CONVERT(nvarchar(10), ISNULL(@UnitCount, 1))
            + N' instance(s). Correct the count with usp_Engagement_Update @UnitCount once the estate is confirmed.';
        IF @PriceCap IS NOT NULL AND @PriceCap < @FirstUnitPrice
            PRINT N'Note: the cap is below the price of the first instance, so the cap is all this can ever charge.';
    END

    SELECT e.EngagementRef, c.ClientName, e.Name, e.BillingMode,
           Rate = CASE e.BillingMode WHEN 'DayRate' THEN NCHAR(163) + FORMAT(e.DayRate, 'N2') + N'/day'
                                     WHEN 'Hourly'  THEN NCHAR(163) + FORMAT(e.HourlyRate, 'N2') + N'/hour'
                                     WHEN 'PerInstance' THEN NCHAR(163) + FORMAT(e.UnitTotal, 'N2') + N' for '
                                          + CONVERT(nvarchar(10), ISNULL(e.UnitCount, 1)) + N' instance(s)'
                                     ELSE NCHAR(163) + FORMAT(e.FixedPrice, 'N2') + N' fixed' END,
           e.UnitCount, e.FirstUnitPrice, e.ExtraUnitPrice, e.PriceCap, e.UnitTotal,
           e.OutOfHoursRate, e.Status, e.StartDate, e.EndDate, e.PurchaseOrder
    FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId WHERE e.EngagementRef = @EngagementRef;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Engagement_Update       -- NULL = leave as it is
    @Engagement     nvarchar(200),
    @Name           nvarchar(200) = NULL,
    @DayRate        decimal(9,2)  = NULL,
    @HourlyRate     decimal(9,2)  = NULL,
    @OutOfHoursRate decimal(9,2)  = NULL,
    @FixedPrice     decimal(10,2) = NULL,
    @UnitCount      int           = NULL,       -- PerInstance mode: how many instances it covers
    @FirstUnitPrice decimal(10,2) = NULL,
    @ExtraUnitPrice decimal(10,2) = NULL,
    @PriceCap       decimal(10,2) = NULL,
    @StartDate      date          = NULL,
    @EndDate        date          = NULL,
    @PurchaseOrder  nvarchar(100) = NULL,
    @DayRounding    varchar(10)   = NULL,
    @BillingEveryDays int         = NULL,
    @Notes          nvarchar(max) = NULL,
    @Status         varchar(15)   = NULL         -- Active | OnHold
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Id int = dbo.fn_EngagementId(@Engagement);
    IF @Id IS NULL BEGIN RAISERROR(N'Engagement "%s" not found.', 16, 1, @Engagement); RETURN; END
    IF (SELECT EngagementType FROM dbo.Engagement WHERE EngagementId = @Id) = 'Monitoring'
    BEGIN RAISERROR(N'That is a Molehill Watch agreement - change it with the agreement procedures (usp_PriceChange_Schedule, usp_Notice_Give).', 16, 1); RETURN; END
    IF @Status IS NOT NULL AND @Status NOT IN ('Active', 'OnHold')
    BEGIN RAISERROR(N'@Status must be Active or OnHold (use usp_Engagement_Complete or usp_Engagement_Cancel to finish it).', 16, 1); RETURN; END
    IF @DayRounding IS NOT NULL AND @DayRounding NOT IN ('HalfDay', 'WholeDay', 'Exact')
    BEGIN RAISERROR(N'@DayRounding must be HalfDay, WholeDay or Exact.', 16, 1); RETURN; END
    IF @BillingEveryDays IS NOT NULL AND @BillingEveryDays NOT BETWEEN 1 AND 365
    BEGIN RAISERROR(N'@BillingEveryDays must be between 1 and 365.', 16, 1); RETURN; END
    IF @UnitCount IS NOT NULL AND @UnitCount < 1 BEGIN RAISERROR(N'@UnitCount must be 1 or more.', 16, 1); RETURN; END
    IF @ExtraUnitPrice IS NOT NULL AND @ExtraUnitPrice < 0 BEGIN RAISERROR(N'@ExtraUnitPrice cannot be negative.', 16, 1); RETURN; END
    IF @PriceCap IS NOT NULL AND @PriceCap <= 0 BEGIN RAISERROR(N'@PriceCap must be more than 0.', 16, 1); RETURN; END

    UPDATE dbo.Engagement
    SET Name = ISNULL(NULLIF(LTRIM(RTRIM(@Name)), N''), Name),
        DayRate = ISNULL(@DayRate, DayRate), HourlyRate = ISNULL(@HourlyRate, HourlyRate),
        OutOfHoursRate = ISNULL(@OutOfHoursRate, OutOfHoursRate), FixedPrice = ISNULL(@FixedPrice, FixedPrice),
        UnitCount = ISNULL(@UnitCount, UnitCount), FirstUnitPrice = ISNULL(@FirstUnitPrice, FirstUnitPrice),
        ExtraUnitPrice = ISNULL(@ExtraUnitPrice, ExtraUnitPrice), PriceCap = ISNULL(@PriceCap, PriceCap),
        StartDate = ISNULL(@StartDate, StartDate), EndDate = ISNULL(@EndDate, EndDate),
        PurchaseOrder = ISNULL(@PurchaseOrder, PurchaseOrder), DayRounding = ISNULL(@DayRounding, DayRounding),
        BillingEveryDays = ISNULL(@BillingEveryDays, BillingEveryDays),
        Notes = ISNULL(@Notes, Notes), Status = ISNULL(@Status, Status)
    WHERE EngagementId = @Id;

    -- the promise in that message is now kept by re-stamping rather than by looking the rate up
    -- again at invoicing: work already invoiced keeps what it was charged, and everything else
    -- takes the new figure
    IF @DayRate IS NOT NULL OR @HourlyRate IS NOT NULL OR @OutOfHoursRate IS NOT NULL
    BEGIN
        EXEC dbo.usp_Time_Restamp @EngagementId = @Id;
        IF EXISTS (SELECT 1 FROM dbo.TimeEntry WHERE EngagementId = @Id AND InvoiceId IS NULL AND IsBillable = 1)
            PRINT N'Note: the new rate applies to all time that has not been invoiced yet, including work already logged.';
    END

    IF (@UnitCount IS NOT NULL OR @FirstUnitPrice IS NOT NULL OR @ExtraUnitPrice IS NOT NULL OR @PriceCap IS NOT NULL)
       AND (SELECT BillingMode FROM dbo.Engagement WHERE EngagementId = @Id) = 'PerInstance'
    BEGIN
        IF EXISTS (SELECT 1 FROM dbo.Invoice i JOIN dbo.InvoiceLine l ON l.InvoiceId = i.InvoiceId
                   WHERE i.EngagementId = @Id AND l.LineType = 'FixedFee' AND i.Status <> 'Void')
            PRINT N'Note: this has already been invoiced, so the new price changes nothing. Void that invoice first if it was wrong.';
        ELSE
        BEGIN
            -- PRINT takes an expression, not a subquery, so read the new figures out first
            DECLARE @NowTotal decimal(10,2), @NowUnits int;
            SELECT @NowTotal = UnitTotal, @NowUnits = ISNULL(UnitCount, 1) FROM dbo.Engagement WHERE EngagementId = @Id;
            PRINT N'Now ' + NCHAR(163) + FORMAT(@NowTotal, 'N2') + N' for ' + CONVERT(nvarchar(10), @NowUnits) + N' instance(s).';
        END
    END

    EXEC dbo.usp_Engagement_Show @Engagement = @Engagement;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Engagement_Complete
    @Engagement  nvarchar(200),
    @CompletedOn date = NULL        -- default: the engagement's end date, or today if it has none
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Id int = dbo.fn_EngagementId(@Engagement);
    IF @Id IS NULL BEGIN RAISERROR(N'Engagement "%s" not found.', 16, 1, @Engagement); RETURN; END
    DECLARE @Type varchar(20), @End date;
    SELECT @Type = EngagementType, @End = EndDate FROM dbo.Engagement WHERE EngagementId = @Id;
    IF @Type = 'Monitoring'
    BEGIN RAISERROR(N'A Molehill Watch agreement ends by giving notice (usp_Notice_Give).', 16, 1); RETURN; END
    DECLARE @Today date = CAST(dbo.fn_UkNow() AS date);
    SET @CompletedOn = COALESCE(@CompletedOn, @End, @Today);
    IF @CompletedOn > @Today
        PRINT N'Note: finished on ' + CONVERT(nvarchar(11), @CompletedOn, 106) + N' (the end date on the engagement), which is in the future - its invoice will be dated then too.';
    UPDATE dbo.Engagement SET Status = 'Completed', CompletedOn = @CompletedOn, EndDate = ISNULL(EndDate, @CompletedOn) WHERE EngagementId = @Id;
    PRINT N'Engagement marked complete. The next billing run invoices whatever is outstanding.';
    EXEC dbo.usp_Engagement_Show @Engagement = @Engagement;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Engagement_Cancel
    @Engagement nvarchar(200),
    @Reason     nvarchar(500) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Id int = dbo.fn_EngagementId(@Engagement);
    IF @Id IS NULL BEGIN RAISERROR(N'Engagement "%s" not found.', 16, 1, @Engagement); RETURN; END
    IF EXISTS (SELECT 1 FROM dbo.Invoice WHERE EngagementId = @Id AND Status <> 'Void')
    BEGIN RAISERROR(N'This engagement has been invoiced, so it cannot be cancelled. Mark it complete instead (usp_Engagement_Complete).', 16, 1); RETURN; END
    UPDATE dbo.Engagement SET Status = 'Cancelled', Notes = ISNULL(Notes + NCHAR(10), N'') + N'Cancelled: ' + ISNULL(@Reason, N'no reason given') WHERE EngagementId = @Id;
    PRINT N'Engagement cancelled. Any time logged against it will not be invoiced.';
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Engagement_Show
    @Engagement nvarchar(200)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Id int = dbo.fn_EngagementId(@Engagement);
    IF @Id IS NULL BEGIN RAISERROR(N'Engagement "%s" not found.', 16, 1, @Engagement); RETURN; END

    SELECT e.EngagementRef, c.ClientName, e.EngagementType, e.Name, e.BillingMode,
           Rate = CASE e.BillingMode WHEN 'DayRate' THEN NCHAR(163) + FORMAT(e.DayRate, 'N2') + N'/day'
                                     WHEN 'Hourly'  THEN NCHAR(163) + FORMAT(e.HourlyRate, 'N2') + N'/hour'
                                     WHEN 'FixedPrice' THEN NCHAR(163) + FORMAT(e.FixedPrice, 'N2') + N' fixed'
                                     WHEN 'PerInstance' THEN NCHAR(163) + FORMAT(e.UnitTotal, 'N2') + N' for '
                                          + CONVERT(nvarchar(10), ISNULL(e.UnitCount, 1)) + N' instance(s)'
                                     ELSE N'per the agreement' END,
           PerInstance = CASE WHEN e.BillingMode = 'PerInstance'
                              THEN NCHAR(163) + FORMAT(e.FirstUnitPrice, 'N2') + N' first, then '
                                   + CASE WHEN ISNULL(e.ExtraUnitPrice, 0) = 0 THEN N'no charge'
                                          ELSE NCHAR(163) + FORMAT(e.ExtraUnitPrice, 'N2') END + N' each'
                                   + ISNULL(N', capped at ' + NCHAR(163) + FORMAT(e.PriceCap, 'N2'), N'') END,
           OutOfHours = CASE WHEN e.OutOfHoursRate IS NULL THEN N'at the day rate' ELSE NCHAR(163) + FORMAT(e.OutOfHoursRate, 'N2') + N'/hour' END,
           e.Status, e.StartDate, e.EndDate, e.CompletedOn, e.PurchaseOrder,
           DayRounding = ISNULL(e.DayRounding, dbo.fn_Setting('DayRateRounding')),
           BillingPeriod = CASE WHEN e.BillingMode = 'AgreementCycle' THEN N'with the monthly Molehill Watch cycle'
                                WHEN e.BillingMode IN ('FixedPrice', 'PerInstance') THEN N'on completion'
                                ELSE N'every ' + CONVERT(nvarchar(10), dbo.fn_EngagementBillingDays(e.EngagementId)) + N' days from '
                                     + CONVERT(nvarchar(11), e.StartDate, 106) END,
           NextInvoiceOn = CASE WHEN e.BillingMode NOT IN ('FixedPrice', 'PerInstance', 'AgreementCycle') AND e.Status IN ('Active', 'OnHold')
                                THEN DATEADD(day, -1, dbo.fn_ConsultancyPeriodStart(e.StartDate,
                                     dbo.fn_ConsultancyPeriod(e.StartDate, CAST(dbo.fn_UkNow() AS date), dbo.fn_EngagementBillingDays(e.EngagementId)) + 1,
                                     dbo.fn_EngagementBillingDays(e.EngagementId))) END,
           e.Notes
    FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId WHERE e.EngagementId = @Id;

    SELECT Worked = FORMAT(ISNULL(SUM(w.Days), 0), 'N2') + N' days',
           Unbilled = FORMAT(ISNULL(SUM(CASE WHEN u.WorkDate IS NOT NULL THEN u.Days END), 0), 'N2') + N' days',
           UnbilledValue = NCHAR(163) + FORMAT(ISNULL(SUM(CASE WHEN u.WorkDate IS NOT NULL THEN u.Quantity * u.UnitPrice END), 0), 'N2'),
           Invoiced = NCHAR(163) + FORMAT(ISNULL((SELECT SUM(Total) FROM dbo.Invoice WHERE EngagementId = @Id AND Status <> 'Void'), 0), 'N2'),
           LastWorked = MAX(w.WorkDate)
    FROM dbo.fn_ConsultancyWork(@Id, 0) w
    LEFT JOIN dbo.fn_ConsultancyWork(@Id, 1) u ON u.WorkDate = w.WorkDate AND u.RateType = w.RateType;

    SELECT w.WorkDate, w.RateType, w.Days, w.Hours, Charge = NCHAR(163) + FORMAT(w.Quantity * w.UnitPrice, 'N2'),
           Billed = CASE WHEN EXISTS (SELECT 1 FROM dbo.TimeEntry te WHERE te.EngagementId = @Id AND CAST(te.WorkStart AS date) = w.WorkDate AND te.RateType = w.RateType AND te.InvoiceId IS NULL AND te.IsBillable = 1)
                         THEN N'not yet' ELSE N'invoiced' END,
           w.WorkDone
    FROM dbo.fn_ConsultancyWork(@Id, 0) w ORDER BY w.WorkDate DESC, w.RateType;

    SELECT i.InvoiceNo, i.InvoiceDate, i.DueDate, i.Total, i.Status
    FROM dbo.Invoice i WHERE i.EngagementId = @Id ORDER BY i.InvoiceNo;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Engagement_List
    @Client        nvarchar(200) = NULL,     -- NULL = every client
    @IncludeClosed bit           = 0
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ClientId int = CASE WHEN @Client IS NOT NULL THEN dbo.fn_ClientId(@Client) END;
    IF @Client IS NOT NULL AND @ClientId IS NULL BEGIN RAISERROR(N'Client "%s" not found.', 16, 1, @Client); RETURN; END

    SELECT e.EngagementRef, c.ClientName, e.EngagementType, e.Name, e.Status,
           Rate = CASE e.BillingMode WHEN 'DayRate' THEN NCHAR(163) + FORMAT(e.DayRate, 'N0') + N'/day'
                                     WHEN 'Hourly'  THEN NCHAR(163) + FORMAT(e.HourlyRate, 'N0') + N'/hour'
                                     WHEN 'FixedPrice' THEN NCHAR(163) + FORMAT(e.FixedPrice, 'N0') + N' fixed'
                                     WHEN 'PerInstance' THEN NCHAR(163) + FORMAT(e.UnitTotal, 'N0') + N'/'
                                          + CONVERT(nvarchar(10), ISNULL(e.UnitCount, 1)) + N' inst'
                                     ELSE N'agreement' END,
           Invoiced_Every = CASE WHEN e.EngagementType = 'Monitoring' THEN N'monthly cycle'
                                 WHEN e.BillingMode IN ('FixedPrice', 'PerInstance') THEN N'on completion'
                                 ELSE CONVERT(nvarchar(10), dbo.fn_EngagementBillingDays(e.EngagementId)) + N' days' END,
           UnbilledDays  = ISNULL(u.Days, 0),
           UnbilledValue = ISNULL(u.Value, 0),
           LastWorked    = u.LastWorked,
           Invoiced      = ISNULL((SELECT SUM(Total) FROM dbo.Invoice i WHERE i.EngagementId = e.EngagementId AND i.Status <> 'Void'), 0),
           e.PurchaseOrder
    FROM dbo.Engagement e
    JOIN dbo.Client c ON c.ClientId = e.ClientId
    OUTER APPLY (SELECT Days = SUM(w.Days), Value = SUM(w.Quantity * w.UnitPrice), LastWorked = MAX(w.WorkDate)
                 FROM dbo.fn_ConsultancyWork(e.EngagementId, 1) w) u
    WHERE (@ClientId IS NULL OR e.ClientId = @ClientId)
      AND (@IncludeClosed = 1 OR e.Status IN ('Active', 'OnHold'))
    ORDER BY c.ClientName, CASE e.EngagementType WHEN 'Monitoring' THEN 0 ELSE 1 END, e.EngagementRef;
END
GO

/*=============================================================================
  5. TERM, NOTICE AND PRICE CHANGES
=============================================================================*/
CREATE OR ALTER PROCEDURE dbo.usp_Agreement_RecordReview
    @Client     nvarchar(200),
    @ReviewDate date = NULL,
    @Notes      nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.Agreement SET InitialReviewDoneDate = ISNULL(@ReviewDate, CAST(dbo.fn_UkNow() AS date)), InitialReviewNotes = @Notes
    WHERE AgreementId = dbo.fn_AgreementId(@Client);
    PRINT N'Initial term review recorded.';
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Notice_Give
    @Client     nvarchar(200),
    @NoticeDate date = NULL,
    @GivenBy    varchar(20) = 'Client',   -- Client | Molehill
    @WhatIf     bit = 0                   -- 1 = just show the end date
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Client); RETURN; END
    SET @NoticeDate = ISNULL(@NoticeDate, CAST(dbo.fn_UkNow() AS date));
    DECLARE @EndDate date = dbo.fn_EndDateForNotice(@AgreementId, @NoticeDate);

    IF @WhatIf = 0
        UPDATE dbo.Agreement SET NoticeGivenDate = @NoticeDate, NoticeGivenBy = @GivenBy, EndDate = @EndDate WHERE AgreementId = @AgreementId;
        UPDATE e SET e.EndDate = @EndDate FROM dbo.Engagement e JOIN dbo.Agreement a ON a.EngagementId = e.EngagementId WHERE a.AgreementId = @AgreementId;

    SELECT a.AgreementRef, c.ClientName, NoticeGiven = @NoticeDate, GivenBy = @GivenBy,
           InitialTermEnds = dbo.fn_InitialTermEnd(a.AgreementId), AgreementEnds = @EndDate,
           Explanation = N'One full calendar month''s notice runs to ' + CONVERT(nvarchar(11), EOMONTH(@NoticeDate, 1), 106)
                       + N'; the agreement ends at the close of the billing cycle current at that point'
                       + CASE WHEN @EndDate = dbo.fn_InitialTermEnd(a.AgreementId) THEN N' (held to the end of the initial term).' ELSE N'.' END,
           Recorded = CASE WHEN @WhatIf = 1 THEN 'No (WhatIf)' ELSE 'Yes' END
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE a.AgreementId = @AgreementId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_PriceChange_Schedule
    @NewPriceListName nvarchar(100),
    @NotifiedDate     date,
    @EffectiveDate    date,
    @Client           nvarchar(200) = NULL   -- NULL = every active agreement
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @PriceListId int = (SELECT PriceListId FROM dbo.PriceList WHERE Name = @NewPriceListName);
    IF @PriceListId IS NULL BEGIN RAISERROR(N'Price list "%s" not found. Insert it into dbo.PriceList first.', 16, 1, @NewPriceListName); RETURN; END

    DECLARE @MinEffective date = DATEADD(day, 1, EOMONTH(@NotifiedDate, 1));
    IF @EffectiveDate < @MinEffective
    BEGIN
        DECLARE @m nvarchar(30) = CONVERT(nvarchar(11), @MinEffective, 106);
        RAISERROR(N'At least one full calendar month''s notice is required: the earliest effective date for notice on that date is %s.', 16, 1, @m);
        RETURN;
    END

    SELECT a.AgreementId, a.AgreementRef, c.ClientName,
           LastChange = COALESCE((SELECT MAX(EffectiveDate) FROM dbo.PriceChange pc WHERE pc.AgreementId = a.AgreementId), a.StartDate)
    INTO #targets
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE (a.EndDate IS NULL OR a.EndDate >= @EffectiveDate)
      AND (@Client IS NULL OR a.AgreementId = dbo.fn_AgreementId(@Client));

    IF EXISTS (SELECT 1 FROM #targets WHERE DATEADD(year, 1, LastChange) > @EffectiveDate)
    BEGIN
        SELECT AgreementRef, ClientName, LastPriceChangeOrStart = LastChange, EarliestNextChange = DATEADD(year, 1, LastChange)
        FROM #targets WHERE DATEADD(year, 1, LastChange) > @EffectiveDate;
        RAISERROR(N'Prices can be reviewed no more than once per year. The agreements listed are not eligible on that date; nothing was changed.', 16, 1);
        RETURN;
    END

    INSERT dbo.PriceChange (AgreementId, NewPriceListId, NotifiedDate, EffectiveDate)
    SELECT AgreementId, @PriceListId, @NotifiedDate, @EffectiveDate FROM #targets;
    SELECT AgreementRef, ClientName, NewPriceList = @NewPriceListName, NotifiedDate = @NotifiedDate, EffectiveDate = @EffectiveDate,
           Note = N'Applies to billing cycles starting on or after the effective date.' FROM #targets;
END
GO

/*=============================================================================
  6. TICKETS AND TIME
=============================================================================*/
CREATE OR ALTER PROCEDURE dbo.usp_Ticket_Open
    @Client       nvarchar(200),            -- agreement ref or client name
    @Title        nvarchar(200),
    @Severity     varchar(10)   = 'Standard',
    @InstanceName nvarchar(128) = NULL,
    @ContactName  nvarchar(200) = NULL,
    @Description  nvarchar(max) = NULL,
    @RaisedAt     datetime2(0)  = NULL,     -- UK time; default now
    @Channel      nvarchar(50)  = N'E-mail',
    @WorkType     varchar(20)   = 'Support', -- Support | PlannedOutOfHours | Project
    @RateType     varchar(20)   = NULL,      -- BusinessHours | OutOfHours | ByTimeOfWork; default: out of hours for planned
                                             -- out-of-hours work, otherwise business hours
    @Engagement   nvarchar(200) = NULL       -- 2.8.0: the work that bills this ticket. Blank = the
                                             -- client's Molehill Watch agreement, which is what a
                                             -- support ticket has always meant.
AS
BEGIN
    SET NOCOUNT ON;
    SET @RaisedAt = ISNULL(@RaisedAt, dbo.fn_UkNow());

    -- A ticket belongs to the client and names the piece of work that bills it. Given an
    -- engagement, that is the answer; otherwise it is the support agreement @Client resolves to,
    -- and every agreement has exactly one engagement (UQ_Agreement_Engagement).
    DECLARE @TicketEngagementId int, @AgreementId int, @ClientId int;
    IF @Engagement IS NOT NULL
    BEGIN
        SET @TicketEngagementId = dbo.fn_EngagementId(@Engagement);
        IF @TicketEngagementId IS NULL BEGIN RAISERROR(N'Engagement "%s" not found.', 16, 1, @Engagement); RETURN; END
        SELECT @ClientId = ClientId FROM dbo.Engagement WHERE EngagementId = @TicketEngagementId;
        SET @AgreementId = (SELECT AgreementId FROM dbo.Agreement WHERE EngagementId = @TicketEngagementId);
    END
    ELSE
    BEGIN
        SET @AgreementId = dbo.fn_AgreementId(@Client);
        IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Client); RETURN; END
        SELECT @ClientId = ClientId, @TicketEngagementId = EngagementId FROM dbo.Agreement WHERE AgreementId = @AgreementId;
    END

    -- the server is the client's; whether this agreement covered it when the ticket was raised is
    -- a separate question, and the commercial rule in the warning is about the cover, not the server
    DECLARE @InstanceId int = NULL;
    IF @InstanceName IS NOT NULL
    BEGIN
        SET @InstanceId = (SELECT TOP (1) InstanceId FROM dbo.Instance
                           WHERE ClientId = @ClientId AND InstanceName = @InstanceName);
        IF @InstanceId IS NULL
            PRINT N'WARNING: this client has no server called ' + @InstanceName + N'.';
        ELSE IF @AgreementId IS NOT NULL
             AND NOT EXISTS (SELECT 1 FROM dbo.AgreementInstance ai
                             WHERE ai.AgreementId = @AgreementId AND ai.InstanceId = @InstanceId
                               AND ai.CoveredFrom <= CAST(@RaisedAt AS date)
                               AND (ai.CoveredTo IS NULL OR ai.CoveredTo >= CAST(@RaisedAt AS date)))
            PRINT N'WARNING: ' + @InstanceName + N' is not a covered instance on this agreement. Support for non-covered servers is quoted separately.';
    END
    DECLARE @ContactId int = (SELECT TOP (1) ContactId FROM dbo.Contact
                              WHERE ClientId = @ClientId AND (FullName = @ContactName OR (@ContactName IS NULL AND IsNamedContact = 1 AND IsActive = 1))
                              ORDER BY IsActive DESC, IsNamedContact DESC);
    IF @ContactName IS NOT NULL AND @ContactId IS NULL
        PRINT N'Note: ' + @ContactName + N' is not a contact for this client, so the ticket is logged without one.';
    ELSE IF (SELECT IsActive FROM dbo.Contact WHERE ContactId = @ContactId) = 0
    BEGIN
        DECLARE @RemovedOn nvarchar(11) = (SELECT CONVERT(nvarchar(11), MAX(EndDate), 106) FROM dbo.ContactPeriod WHERE ContactId = @ContactId);
        PRINT N'WARNING: ' + @ContactName + N' is no longer a contact for this client (removed ' + ISNULL(@RemovedOn, N'?')
            + N'). Check the request is authorised by a current named contact.';
    END

    IF @AgreementId IS NOT NULL
    BEGIN
        DECLARE @a_End date, @a_Paused date, @a_Start date;
        SELECT @a_End = EndDate, @a_Paused = SupportPausedFrom, @a_Start = StartDate FROM dbo.Agreement WHERE AgreementId = @AgreementId;
        IF @a_End < CAST(@RaisedAt AS date) PRINT N'WARNING: this agreement ended on ' + CONVERT(nvarchar(11), @a_End, 106) + N'.';
        IF @a_Start > CAST(@RaisedAt AS date) PRINT N'WARNING: this agreement does not start until ' + CONVERT(nvarchar(11), @a_Start, 106) + N'.';
        IF @a_Paused IS NOT NULL PRINT N'WARNING: support is paused for late payment (since ' + CONVERT(nvarchar(11), @a_Paused, 106) + N').';
    END
    ELSE
    BEGIN
        DECLARE @EngRef varchar(30) = (SELECT EngagementRef FROM dbo.Engagement WHERE EngagementId = @TicketEngagementId);
        PRINT N'This ticket is billed by ' + @EngRef + N', not by a support agreement: no included hours, and time on it is invoiced with that work.';
    END

    SET @RateType = ISNULL(@RateType, CASE WHEN @WorkType = 'PlannedOutOfHours' THEN 'OutOfHours' ELSE 'BusinessHours' END);
    -- any band dbo.RateBand knows, so adding one does not mean finding six validations
    IF @RateType <> 'ByTimeOfWork' AND NOT EXISTS (SELECT 1 FROM dbo.RateBand WHERE Band = @RateType)
    BEGIN RAISERROR(N'@RateType must be ByTimeOfWork or one of the bands in dbo.RateBand.', 16, 1); RETURN; END

    -- 2.10.0: TicketRef used to be computed from the literal 'MW-'. It is a real column now and
    -- its prefix belongs to the service this ticket's work is sold under, so a ticket on a health
    -- check reads CON-00007 rather than claiming to be Molehill Watch. The reference needs the
    -- TicketId, which does not exist until the row does, so the row goes in with a placeholder
    -- and is named immediately afterwards - the same two-step usp_Agreement_Create has always used.
    DECLARE @TicketPrefix varchar(10) =
        ISNULL(NULLIF((SELECT ISNULL(NULLIF(sv.TicketPrefix, ''), sv.RefPrefix)
                       FROM dbo.Engagement e
                       JOIN dbo.Service sv ON sv.ServiceId = e.ServiceId
                       WHERE e.EngagementId = @TicketEngagementId), ''), 'MW');

    INSERT dbo.Ticket (TicketRef, ClientId, EngagementId, InstanceId, ContactId, Severity, WorkType, Title, Description, Channel, RaisedAt, ResponseDueAt, Status, RateType)
    VALUES ('TMP-' + LEFT(CONVERT(varchar(36), NEWID()), 20),
            @ClientId, @TicketEngagementId, @InstanceId, @ContactId, @Severity, @WorkType, @Title, @Description, @Channel, @RaisedAt,
            dbo.fn_ResponseDue(@RaisedAt, @Severity), 'Open', @RateType);
    IF dbo.fn_IsOutOfHoursRate(@RateType) = 1 PRINT N'Time on this ticket is charged at the out-of-hours rate.';
    ELSE IF @RateType = 'ByTimeOfWork' PRINT N'Time on this ticket is charged by when the work is done (out of hours outside Mon-Fri 09:00-17:30).';
    DECLARE @TicketId int = SCOPE_IDENTITY();
    UPDATE dbo.Ticket
    SET TicketRef = @TicketPrefix + '-' + RIGHT('00000' + CONVERT(varchar(10), @TicketId), 5)
    WHERE TicketId = @TicketId;

    IF dbo.fn_IsBusinessHours(@RaisedAt) = 0 AND @Severity = 'Critical'
        PRINT N'Raised outside business hours: treated as top priority at the start of the next business day (no guaranteed out-of-hours response).';
    IF @WorkType = 'Project'
        PRINT N'Project work: scope and quote with usp_Quote_Add before starting.';

    SELECT t.TicketRef, c.ClientName, t.Severity, t.Title, Instance = @InstanceName, t.RaisedAt, t.ResponseDueAt,
           DueIn = CASE WHEN DATEDIFF(minute, dbo.fn_UkNow(), t.ResponseDueAt) < 0 THEN 'OVERDUE'
                        ELSE CONVERT(varchar(10), DATEDIFF(minute, dbo.fn_UkNow(), t.ResponseDueAt) / 60) + 'h ' + CONVERT(varchar(10), DATEDIFF(minute, dbo.fn_UkNow(), t.ResponseDueAt) % 60) + 'm' END
    FROM dbo.Ticket t JOIN dbo.Client c ON c.ClientId = t.ClientId
    WHERE t.TicketId = @TicketId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Ticket_Respond
    @TicketRef   varchar(20),
    @RespondedAt datetime2(0) = NULL,
    @Status      varchar(30)  = 'InProgress'
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.Ticket
    SET FirstResponseAt = ISNULL(FirstResponseAt, ISNULL(@RespondedAt, dbo.fn_UkNow())), Status = @Status
    WHERE TicketRef = @TicketRef;
    IF @@ROWCOUNT = 0 BEGIN RAISERROR(N'Ticket %s not found.', 16, 1, @TicketRef); RETURN; END
    SELECT TicketRef, Severity, RaisedAt, ResponseDueAt, FirstResponseAt,
           Sla = CASE WHEN FirstResponseAt <= ResponseDueAt THEN 'Met' ELSE 'Missed' END, Status
    FROM dbo.Ticket WHERE TicketRef = @TicketRef;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Ticket_Estimate
    @TicketRef     varchar(20),
    @EstimateHours decimal(6,2) = NULL,  -- sets the estimate and marks it sent
    @Approved      bit = 0               -- 1 = client approved the estimate
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.Ticket
    SET EstimateHours = ISNULL(@EstimateHours, EstimateHours),
        EstimateSentAt = CASE WHEN @EstimateHours IS NOT NULL THEN dbo.fn_UkNow() ELSE EstimateSentAt END,
        EstimateApprovedAt = CASE WHEN @Approved = 1 THEN dbo.fn_UkNow() ELSE EstimateApprovedAt END,
        Status = CASE WHEN @Approved = 1 THEN 'InProgress' WHEN @EstimateHours IS NOT NULL THEN 'AwaitingEstimateApproval' ELSE Status END
    WHERE TicketRef = @TicketRef;
    IF @@ROWCOUNT = 0 BEGIN RAISERROR(N'Ticket %s not found.', 16, 1, @TicketRef); RETURN; END
    SELECT TicketRef, Title, EstimateHours, EstimateSentAt, EstimateApprovedAt, Status FROM dbo.Ticket WHERE TicketRef = @TicketRef;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Time_Log
    @TicketRef   varchar(20),
    @Minutes     int,
    @Description nvarchar(1000),
    @WorkStart   datetime2(0) = NULL,   -- UK time; default = now minus @Minutes
    @RateType    varchar(20)  = NULL,   -- BusinessHours | OutOfHours; default decided from @WorkStart
    @IsBillable  bit          = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @TicketId int, @TicketEngagementId int, @WorkType varchar(20), @EstApproved datetime2(0), @EstHours decimal(6,2), @TicketRate varchar(20);
    SELECT @TicketId = TicketId, @TicketEngagementId = EngagementId, @WorkType = WorkType, @EstApproved = EstimateApprovedAt, @EstHours = EstimateHours, @TicketRate = RateType
    FROM dbo.Ticket WHERE TicketRef = @TicketRef;
    IF @TicketId IS NULL BEGIN RAISERROR(N'Ticket %s not found.', 16, 1, @TicketRef); RETURN; END
    -- 2.8.0: the engagement comes from the TICKET now. The agreement is derived from it, and is
    -- NULL for a ticket on consultancy work - which has no price list and no included hours.
    DECLARE @AgreementId int = (SELECT AgreementId FROM dbo.Agreement WHERE EngagementId = @TicketEngagementId);

    SET @WorkStart = ISNULL(@WorkStart, DATEADD(minute, -@Minutes, dbo.fn_UkNow()));
    -- the entry's own rate if given, else the ticket's; "by time of work" decides from when the work was done
    -- "by time of work" now picks the actual band, so an evening and a Sunday are told apart
    SET @RateType = ISNULL(@RateType, CASE WHEN @TicketRate <> 'ByTimeOfWork' THEN @TicketRate
                                           WHEN @WorkType = 'PlannedOutOfHours' AND dbo.fn_RateBand(@WorkStart) = 'BusinessHours' THEN 'OutOfHours'
                                           ELSE dbo.fn_RateBand(@WorkStart) END);
    IF NOT EXISTS (SELECT 1 FROM dbo.RateBand WHERE Band = @RateType)
    BEGIN RAISERROR(N'@RateType must be one of the bands in dbo.RateBand.', 16, 1); RETURN; END

    INSERT dbo.TimeEntry (EngagementId, TicketId, WorkStart, Minutes, RateType, Description, IsBillable)
    VALUES (@TicketEngagementId, @TicketId, @WorkStart, @Minutes, @RateType, @Description, @IsBillable);
    -- what this is charged at is decided now, not at invoicing
    DECLARE @NewEntryId int = CONVERT(int, SCOPE_IDENTITY());
    EXEC dbo.usp_Time_Restamp @TimeEntryId = @NewEntryId;

    UPDATE dbo.Ticket SET Status = 'InProgress', FirstResponseAt = ISNULL(FirstResponseAt, @WorkStart)
    WHERE TicketId = @TicketId AND Status = 'Open';

    DECLARE @Total int = (SELECT SUM(Minutes) FROM dbo.TimeEntry WHERE TicketId = @TicketId AND IsBillable = 1);
    DECLARE @Threshold int = ISNULL(TRY_CONVERT(int, dbo.fn_Setting('EstimateThresholdMinutes')), 60);
    IF @Total > @Threshold AND @EstApproved IS NULL
        PRINT N'ESTIMATE NEEDED: ' + @TicketRef + N' now has ' + CONVERT(nvarchar(10), @Total) + N' minutes logged. The agreement says work over 1 hour must be flagged to the client with an estimate before continuing (usp_Ticket_Estimate).';
    ELSE IF @EstHours IS NOT NULL AND @Total > @EstHours * 60
        PRINT N'NOTE: logged time (' + CONVERT(nvarchar(10), @Total) + N' min) has passed the approved estimate of ' + CONVERT(nvarchar(10), @EstHours) + N' hours.';
    IF dbo.fn_IsOutOfHoursRate(@RateType) = 1 AND @WorkType <> 'PlannedOutOfHours'
    BEGIN
        DECLARE @OohRate nvarchar(20) = (SELECT CONVERT(nvarchar(20), OutOfHoursRate) FROM dbo.PriceList WHERE PriceListId = dbo.fn_PriceListIdOn(@AgreementId, CAST(@WorkStart AS date)));
        PRINT N'Logged as OUT OF HOURS (GBP ' + ISNULL(@OohRate, N'?') + N'/h). Pass @RateType = ''BusinessHours'' if that is wrong, or change the ticket''s rate (usp_Ticket_SetRate).';
    END

    IF dbo.fn_IsBillableWhen(@TicketEngagementId, @WorkStart) = 0
    BEGIN
        -- the window comes from the same place the test does, so the two cannot disagree
        DECLARE @WStart date, @WEnd date;
        SELECT @WStart = WindowStart, @WEnd = WindowEnd FROM dbo.fn_BillableWindow(@TicketEngagementId);
        PRINT N'WARNING: this time is dated ' + CONVERT(nvarchar(11), @WorkStart, 106) + N', outside the billing period ('
            + ISNULL(CONVERT(nvarchar(11), @WStart, 106), N'not started') + ISNULL(N' to ' + CONVERT(nvarchar(11), @WEnd, 106), N' onwards')
            + N'). It will NEVER be invoiced and will not use included or pre-paid hours. Correct the date with usp_Time_Update.';
    END
    ELSE IF CAST(@WorkStart AS date) > CAST(dbo.fn_UkNow() AS date)
        PRINT N'Note: this time is dated in the future, so it is billed in a later cycle.';

    -- included hours are a support agreement's idea; consultancy work has none to report on
    IF @AgreementId IS NOT NULL
        EXEC dbo.usp_Agreement_Usage @Client = NULL, @AgreementId = @AgreementId, @AsOfDate = @WorkStart;
END
GO

-- Correct a time entry that has not been invoiced. NULL = leave as it is.
CREATE OR ALTER PROCEDURE dbo.usp_Time_Update
    @TimeEntryId int,
    @WorkStart   datetime2(0)  = NULL,
    @Minutes     int           = NULL,
    @Description nvarchar(1000) = NULL,
    @RateType    varchar(20)   = NULL,       -- BusinessHours | OutOfHours
    @IsBillable  bit           = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @TicketId int, @InvoiceId int, @EntryEngagementId int, @Ref varchar(30), @Found bit = 0;
    SELECT @TicketId = e.TicketId, @InvoiceId = e.InvoiceId,
           @EntryEngagementId = e.EngagementId,
           @Ref = ISNULL(t.TicketRef, g.EngagementRef), @Found = 1
    FROM dbo.TimeEntry e
    LEFT JOIN dbo.Ticket t ON t.TicketId = e.TicketId
    LEFT JOIN dbo.Engagement g ON g.EngagementId = e.EngagementId
    WHERE e.TimeEntryId = @TimeEntryId;
    IF @Found = 0 BEGIN RAISERROR(N'Time entry %d not found.', 16, 1, @TimeEntryId); RETURN; END
    IF @InvoiceId IS NOT NULL
    BEGIN
        DECLARE @No varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
        RAISERROR(N'This time is already on invoice %s. Void that invoice first (usp_Invoice_SetStatus @Status = ''Void''), then change it.', 16, 1, @No);
        RETURN;
    END
    IF @Minutes IS NOT NULL AND @Minutes <= 0 BEGIN RAISERROR(N'@Minutes must be more than 0 (use usp_Time_Delete to remove the entry).', 16, 1); RETURN; END
    IF @RateType IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dbo.RateBand WHERE Band = @RateType)
    BEGIN RAISERROR(N'@RateType must be one of the bands in dbo.RateBand.', 16, 1); RETURN; END

    UPDATE dbo.TimeEntry
    SET WorkStart = ISNULL(@WorkStart, WorkStart), Minutes = ISNULL(@Minutes, Minutes),
        Description = ISNULL(NULLIF(LTRIM(RTRIM(@Description)), N''), Description),
        RateType = ISNULL(@RateType, RateType), IsBillable = ISNULL(@IsBillable, IsBillable)
    WHERE TimeEntryId = @TimeEntryId;

    DECLARE @NewStart datetime2(0) = (SELECT WorkStart FROM dbo.TimeEntry WHERE TimeEntryId = @TimeEntryId);
    PRINT N'Updated the time on ' + @Ref + N'.';
    IF dbo.fn_IsBillableWhen(@EntryEngagementId, @NewStart) = 0
        PRINT N'WARNING: it is still dated outside the billing period, so it will never be invoiced.';
    SELECT e.TimeEntryId, Ref = ISNULL(t.TicketRef, g.EngagementRef), e.WorkStart, e.Minutes, e.RateType, e.IsBillable, e.Description
    FROM dbo.TimeEntry e LEFT JOIN dbo.Ticket t ON t.TicketId = e.TicketId LEFT JOIN dbo.Engagement g ON g.EngagementId = e.EngagementId
    WHERE e.TimeEntryId = @TimeEntryId;
END
GO

-- Remove a time entry that has not been invoiced (logged against the wrong ticket, duplicate, and so on).
CREATE OR ALTER PROCEDURE dbo.usp_Time_Delete
    @TimeEntryId int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @InvoiceId int, @Ref varchar(30), @Minutes int;
    SELECT @InvoiceId = e.InvoiceId, @Ref = ISNULL(t.TicketRef, g.EngagementRef), @Minutes = e.Minutes
    FROM dbo.TimeEntry e LEFT JOIN dbo.Ticket t ON t.TicketId = e.TicketId LEFT JOIN dbo.Engagement g ON g.EngagementId = e.EngagementId
    WHERE e.TimeEntryId = @TimeEntryId;
    IF @Ref IS NULL BEGIN RAISERROR(N'Time entry %d not found.', 16, 1, @TimeEntryId); RETURN; END
    IF @InvoiceId IS NOT NULL
    BEGIN
        DECLARE @No varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
        RAISERROR(N'This time is already on invoice %s. Void that invoice first, then remove it.', 16, 1, @No);
        RETURN;
    END
    DELETE dbo.TimeEntry WHERE TimeEntryId = @TimeEntryId;
    PRINT N'Removed ' + CONVERT(nvarchar(10), @Minutes) + N' minutes from ' + @Ref + N'.';
END
GO

-- Change a ticket's rate; by default its time not yet invoiced is re-rated too.
CREATE OR ALTER PROCEDURE dbo.usp_Ticket_SetRate
    @TicketRef       varchar(20),
    @RateType        varchar(20),               -- BusinessHours | OutOfHours | ByTimeOfWork
    @ApplyToUnbilled bit = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @TicketId int, @WorkType varchar(20);
    SELECT @TicketId = TicketId, @WorkType = WorkType FROM dbo.Ticket WHERE TicketRef = @TicketRef;
    IF @TicketId IS NULL BEGIN RAISERROR(N'Ticket %s not found.', 16, 1, @TicketRef); RETURN; END
    -- any band dbo.RateBand knows, so adding one does not mean finding six validations
    IF @RateType <> 'ByTimeOfWork' AND NOT EXISTS (SELECT 1 FROM dbo.RateBand WHERE Band = @RateType)
    BEGIN RAISERROR(N'@RateType must be ByTimeOfWork or one of the bands in dbo.RateBand.', 16, 1); RETURN; END

    UPDATE dbo.Ticket SET RateType = @RateType WHERE TicketId = @TicketId;
    DECLARE @Changed int = 0, @Invoiced int;
    IF @ApplyToUnbilled = 1
    BEGIN
        UPDATE dbo.TimeEntry
        SET RateType = CASE WHEN @RateType <> 'ByTimeOfWork' THEN @RateType
                            WHEN @WorkType = 'PlannedOutOfHours' OR dbo.fn_IsBusinessHours(WorkStart) = 0 THEN 'OutOfHours' ELSE 'BusinessHours' END
        WHERE TicketId = @TicketId AND InvoiceId IS NULL;
        SET @Changed = @@ROWCOUNT;
    END
    SET @Invoiced = (SELECT COUNT(*) FROM dbo.TimeEntry WHERE TicketId = @TicketId AND InvoiceId IS NOT NULL);
    PRINT @TicketRef + N' is now charged ' + CASE @RateType WHEN 'BusinessHours' THEN N'at the business-hours rate'
                                                             WHEN 'OutOfHours' THEN N'at the out-of-hours rate'
                                                             ELSE N'by when the work is done' END + N'.'
        + CASE WHEN @ApplyToUnbilled = 1 THEN N' ' + CONVERT(nvarchar(10), @Changed) + N' time entr' + CASE WHEN @Changed = 1 THEN N'y' ELSE N'ies' END + N' not yet invoiced re-rated.' ELSE N'' END
        + CASE WHEN @Invoiced > 0 THEN N' ' + CONVERT(nvarchar(10), @Invoiced) + N' already invoiced unchanged (void the invoice to re-bill them).' ELSE N'' END;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Ticket_Close
    @TicketRef  varchar(20),
    @Resolution nvarchar(max),
    @Status     varchar(30) = 'Resolved'   -- Resolved | Closed
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.Ticket SET Status = @Status, Resolution = @Resolution, ResolvedAt = ISNULL(ResolvedAt, dbo.fn_UkNow()),
           FirstResponseAt = ISNULL(FirstResponseAt, dbo.fn_UkNow())
    WHERE TicketRef = @TicketRef;
    IF @@ROWCOUNT = 0 BEGIN RAISERROR(N'Ticket %s not found.', 16, 1, @TicketRef); RETURN; END
    SELECT t.TicketRef, t.Title, t.Status, t.RaisedAt, t.ResolvedAt,
           MinutesLogged = (SELECT SUM(Minutes) FROM dbo.TimeEntry e WHERE e.TicketId = t.TicketId)
    FROM dbo.Ticket t WHERE t.TicketRef = @TicketRef;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Quote_Add
    @Client         nvarchar(200),
    @Title          nvarchar(200),
    @Scope          nvarchar(max) = NULL,
    @EstimatedHours decimal(7,2)  = NULL,
    @Price          decimal(10,2) = NULL,
    @TicketRef      varchar(20)   = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ClientId int = (SELECT ClientId FROM dbo.Agreement WHERE AgreementId = dbo.fn_AgreementId(@Client));
    SET @ClientId = ISNULL(@ClientId, (SELECT ClientId FROM dbo.Client WHERE ClientName = @Client));
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client "%s" not found.', 16, 1, @Client); RETURN; END
    -- A quote names the service being quoted for, so that accepting it can create the work without
    -- asking again. There is no parameter for it yet and every quote so far has been project work,
    -- which is what the form is called, so that is the default until the quote path takes one.
    INSERT dbo.Quote (ClientId, TicketId, Title, Scope, EstimatedHours, Price, ServiceId)
    VALUES (@ClientId, (SELECT TicketId FROM dbo.Ticket WHERE TicketRef = @TicketRef), @Title, @Scope, @EstimatedHours, @Price,
            (SELECT ServiceId FROM dbo.Service WHERE ServiceCode = 'PROJECT'));
    SELECT * FROM dbo.Quote WHERE QuoteId = SCOPE_IDENTITY();
END
GO

/*=============================================================================
  QUOTES

  A quote used to be a row nothing read: Status, SentDate and DecisionDate existed and
  nothing ever wrote them, no query returned a quote, and there was no document to send.
  So the only way to give a client a price was to write it by hand and keep the figure
  somewhere else.
=============================================================================*/

-- One line of a quote. usp_Quote_Add still takes a single title and price for the simple case;
-- lines are for a quote that itemises, and the total then comes from them.
CREATE OR ALTER PROCEDURE dbo.usp_Quote_AddLine
    @Quote       varchar(20),
    @Description nvarchar(400),
    @Quantity    decimal(9,2)  = NULL,
    @UnitPrice   decimal(10,2) = NULL,
    @Amount      decimal(10,2) = NULL,      -- blank = Quantity * UnitPrice
    @SortOrder   int           = NULL       -- blank = after what is already there
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @QuoteId int = (SELECT QuoteId FROM dbo.Quote WHERE QuoteRef = @Quote);
    IF @QuoteId IS NULL BEGIN RAISERROR(N'Quote %s not found.', 16, 1, @Quote); RETURN; END
    DECLARE @Status varchar(10) = (SELECT Status FROM dbo.Quote WHERE QuoteId = @QuoteId);
    IF @Status <> 'Draft'
    BEGIN RAISERROR(N'%s has already been sent, so its lines cannot be changed. Raise a new quote.', 16, 1, @Quote); RETURN; END

    SET @Amount = ISNULL(@Amount, @Quantity * @UnitPrice);
    INSERT dbo.QuoteLine (QuoteId, SortOrder, Description, Quantity, UnitPrice, Amount)
    VALUES (@QuoteId, ISNULL(@SortOrder, ISNULL((SELECT MAX(SortOrder) FROM dbo.QuoteLine WHERE QuoteId = @QuoteId), 0) + 10),
            @Description, @Quantity, @UnitPrice, @Amount);

    -- the quote's price is the lines added up once there are any
    UPDATE dbo.Quote SET Price = (SELECT SUM(Amount) FROM dbo.QuoteLine WHERE QuoteId = @QuoteId)
    WHERE QuoteId = @QuoteId AND EXISTS (SELECT 1 FROM dbo.QuoteLine WHERE QuoteId = @QuoteId AND Amount IS NOT NULL);
    SELECT QuoteRef, Title, Price, Status FROM dbo.Quote WHERE QuoteId = @QuoteId;
END
GO

-- Record that a quote went out.
CREATE OR ALTER PROCEDURE dbo.usp_Quote_Send
    @Quote     varchar(20),
    @SentDate  date = NULL,                 -- blank = today
    @ExpiresOn date = NULL                  -- blank = 90 days, which is what the price sheet says
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @QuoteId int, @Status varchar(10);
    SELECT @QuoteId = QuoteId, @Status = Status FROM dbo.Quote WHERE QuoteRef = @Quote;
    IF @QuoteId IS NULL BEGIN RAISERROR(N'Quote %s not found.', 16, 1, @Quote); RETURN; END
    IF @Status <> 'Draft' BEGIN RAISERROR(N'%s is already %s.', 16, 1, @Quote, @Status); RETURN; END
    IF NOT EXISTS (SELECT 1 FROM dbo.Quote WHERE QuoteId = @QuoteId AND Price IS NOT NULL)
    BEGIN RAISERROR(N'%s has no price. Give one, or add lines with usp_Quote_AddLine.', 16, 1, @Quote); RETURN; END

    SET @SentDate = ISNULL(@SentDate, CAST(dbo.fn_UkNow() AS date));
    UPDATE dbo.Quote SET Status = 'Sent', SentDate = @SentDate, ExpiresOn = ISNULL(@ExpiresOn, DATEADD(day, 90, @SentDate))
    WHERE QuoteId = @QuoteId;
    SELECT QuoteRef, Title, Price, Status, SentDate, ExpiresOn FROM dbo.Quote WHERE QuoteId = @QuoteId;
    PRINT N'Marked as sent. Record the answer with usp_Quote_Decide when it comes.';
END
GO

-- What the client said. Accepting one starts the work, so the engagement it becomes is created
-- here and the quote keeps a link to it - which is the thing that lets a health check that was
-- quoted be found again from the work that came out of it.
CREATE OR ALTER PROCEDURE dbo.usp_Quote_Decide
    @Quote        varchar(20),
    @Accepted     bit,
    @DecisionDate date          = NULL,     -- blank = today
    @Reason       nvarchar(400) = NULL,     -- why, when it was declined
    @BillingMode  varchar(20)   = 'FixedPrice',
    @StartDate    date          = NULL,
    @EngagementRef varchar(30)  = NULL,     -- blank = the next number in the service's series
    /* What the work is priced at, for every billing mode except a fixed price. A quote's total is
       the only figure it carries, and that figure IS the price only when the work is sold at a
       fixed price: it is not a day rate, and for work sold by the instance it is the whole estate
       rather than the first one. So those are given here, and refused below if they are missing -
       which is what made this procedure accept a fixed-price quote and nothing else at all. */
    @DayRate        decimal(9,2)  = NULL,
    @HourlyRate     decimal(9,2)  = NULL,
    @FirstUnitPrice decimal(10,2) = NULL,
    @ExtraUnitPrice decimal(10,2) = NULL,
    @UnitCount      int           = NULL,
    @PriceCap       decimal(10,2) = NULL
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @QuoteId int, @Status varchar(10), @ClientId int, @Title nvarchar(200), @Price decimal(10,2);
    SELECT @QuoteId = QuoteId, @Status = Status, @ClientId = ClientId, @Title = Title, @Price = Price
    FROM dbo.Quote WHERE QuoteRef = @Quote;
    IF @QuoteId IS NULL BEGIN RAISERROR(N'Quote %s not found.', 16, 1, @Quote); RETURN; END
    IF @Status NOT IN ('Draft', 'Sent')
    BEGIN RAISERROR(N'%s is already %s.', 16, 1, @Quote, @Status); RETURN; END

    SET @DecisionDate = ISNULL(@DecisionDate, CAST(dbo.fn_UkNow() AS date));
    IF @Accepted = 0
    BEGIN
        UPDATE dbo.Quote SET Status = 'Declined', DecisionDate = @DecisionDate, DeclineReason = @Reason
        WHERE QuoteId = @QuoteId;
        SELECT QuoteRef, Status, DecisionDate, DeclineReason FROM dbo.Quote WHERE QuoteId = @QuoteId;
        RETURN;
    END

    /* Accepting at anything but a fixed price needs the figure the work is priced on, and the
       message says why rather than leaving usp_Engagement_Add to say a parameter is missing - the
       person here is answering a quote, not adding an engagement, and the reason the quote's own
       total will not do is the thing worth saying. */
    DECLARE @Total nvarchar(30) = NCHAR(163) + FORMAT(ISNULL(@Price, 0), 'N2');
    IF @BillingMode = 'DayRate' AND ISNULL(@DayRate, 0) <= 0
    BEGIN RAISERROR(N'Accepting %s at a day rate needs @DayRate. The quote says %s, which is what the work comes to, not what a day costs.', 16, 1, @Quote, @Total); RETURN; END
    IF @BillingMode = 'Hourly' AND ISNULL(@HourlyRate, 0) <= 0
    BEGIN RAISERROR(N'Accepting %s by the hour needs @HourlyRate. The quote says %s, which is what the work comes to, not what an hour costs.', 16, 1, @Quote, @Total); RETURN; END
    IF @BillingMode = 'PerInstance' AND ISNULL(@FirstUnitPrice, 0) <= 0
    BEGIN RAISERROR(N'Accepting %s by the instance needs @FirstUnitPrice, and @ExtraUnitPrice for the ones after it. The quote says %s, which is the whole estate rather than the first server.', 16, 1, @Quote, @Total); RETURN; END

    DECLARE @ClientName nvarchar(200) = (SELECT ClientName FROM dbo.Client WHERE ClientId = @ClientId);
    -- The service was chosen when the quote was written, so accepting it asks nothing more. Passed
    -- through rather than re-derived: the whole point of quoting for a named service is that the
    -- work it becomes is that service, whatever billing mode the acceptance happens to use.
    DECLARE @QuoteService varchar(30) = (SELECT s.ServiceCode FROM dbo.Quote q
                                         JOIN dbo.Service s ON s.ServiceId = q.ServiceId
                                         WHERE q.QuoteId = @QuoteId);
    -- usp_Engagement_Add returns its reference in a result set, which a procedure calling it
    -- cannot read, so the new row has to be found afterwards.
    DECLARE @HighWater int = ISNULL((SELECT MAX(EngagementId) FROM dbo.Engagement), 0);
    -- only a fixed-price quote's total IS the price; the rest are given above. Worked out into a
    -- variable because EXEC takes a variable or a constant for a parameter, never an expression.
    DECLARE @FixedForWork decimal(10,2) = CASE WHEN @BillingMode = 'FixedPrice' THEN @Price END;
    EXEC dbo.usp_Engagement_Add @Client = @ClientName, @Name = @Title, @BillingMode = @BillingMode,
         @FixedPrice = @FixedForWork,
         @DayRate = @DayRate, @HourlyRate = @HourlyRate,
         @FirstUnitPrice = @FirstUnitPrice, @ExtraUnitPrice = @ExtraUnitPrice,
         @UnitCount = @UnitCount, @PriceCap = @PriceCap,
         @StartDate = @StartDate, @EngagementRef = @EngagementRef,
         @Notes = @Quote, @Service = @QuoteService;
    -- found by the notes it was given and not merely by being the newest row above the high water
    -- mark: a second INSERT added to usp_Engagement_Add later would make "newest" the wrong row,
    -- and this quote would be linked to something else entirely.
    DECLARE @EngId int = (SELECT MAX(EngagementId) FROM dbo.Engagement
                          WHERE EngagementId > @HighWater AND ClientId = @ClientId AND Notes = @Quote);
    IF @EngId IS NULL
    BEGIN RAISERROR(N'The work was not created, so %s has been left as it was.', 16, 1, @Quote); RETURN; END
    UPDATE dbo.Quote SET Status = 'Accepted', DecisionDate = @DecisionDate, EngagementId = @EngId
    WHERE QuoteId = @QuoteId;
    SELECT q.QuoteRef, q.Status, q.DecisionDate, Became = e.EngagementRef
    FROM dbo.Quote q JOIN dbo.Engagement e ON e.EngagementId = q.EngagementId
    WHERE q.QuoteId = @QuoteId;
END
GO

-- Quotes, and where each one got to. There was no way to see a quote at all before this.
CREATE OR ALTER PROCEDURE dbo.usp_Quote_List
    @Client     nvarchar(200) = NULL,       -- blank = every client
    @OpenOnly   bit           = 0           -- 1 = only the ones still waiting on an answer
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ClientId int = CASE WHEN @Client IS NULL THEN NULL ELSE dbo.fn_ClientId(@Client) END;
    IF @Client IS NOT NULL AND @ClientId IS NULL
    BEGIN RAISERROR(N'Client "%s" not found.', 16, 1, @Client); RETURN; END
    DECLARE @Today date = CAST(dbo.fn_UkNow() AS date);

    SELECT q.QuoteRef, c.ClientName, q.Title, q.Price, q.EstimatedHours,
           Status = CASE WHEN q.Status = 'Sent' AND q.ExpiresOn < @Today THEN 'EXPIRED' ELSE q.Status END,
           q.SentDate, q.ExpiresOn, q.DecisionDate,
           Became = e.EngagementRef, Ticket = t.TicketRef, q.CreatedAt
    FROM dbo.Quote q
    JOIN dbo.Client c ON c.ClientId = q.ClientId
    LEFT JOIN dbo.Engagement e ON e.EngagementId = q.EngagementId
    LEFT JOIN dbo.Ticket t ON t.TicketId = q.TicketId
    WHERE (@ClientId IS NULL OR q.ClientId = @ClientId)
      AND (@OpenOnly = 0 OR q.Status IN ('Draft', 'Sent'))
    ORDER BY q.CreatedAt DESC;
END
GO

/*=============================================================================
  THE HEALTH-CHECK CREDIT

  Page 1 of the price sheet promises: take out an agreement within 60 days of a health
  check, covering the same instances, on a six-month minimum term, and the whole fee is
  credited against the Molehill Watch invoices. Cover only some of them and the credit is
  reduced in proportion. Only instances the health check covered earn credit. End the
  agreement inside the six months and the credit, with the remaining months of the term,
  falls due on the final invoice.

  None of that could be worked out before 2.8.0, and not for want of a procedure: a health
  check recorded how MANY instances it priced and never which ones, so "covering the same
  instances" compared an integer with a set of rows and could not be answered. Now that a
  piece of work records the instances it looked at, the whole rule falls out.
=============================================================================*/

-- Which instances a piece of work examined. For a health check this is what earns the credit.
CREATE OR ALTER PROCEDURE dbo.usp_Engagement_CoverInstance
    @Engagement   nvarchar(200),
    @InstanceName nvarchar(128) = NULL,     -- one server
    @All          bit           = 0         -- or every server the client currently has
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @EngId int = dbo.fn_EngagementId(@Engagement);
    IF @EngId IS NULL BEGIN RAISERROR(N'Engagement "%s" not found.', 16, 1, @Engagement); RETURN; END
    DECLARE @ClientId int = (SELECT ClientId FROM dbo.Engagement WHERE EngagementId = @EngId);

    IF @All = 0 AND @InstanceName IS NULL
    BEGIN RAISERROR(N'Give @InstanceName, or @All = 1 for every server this client has.', 16, 1); RETURN; END

    -- Covering another server REPRICES a per-instance engagement, because the count it is sold by
    -- is counted from the coverage rows further down. Engagement.UnitTotal is a persisted column,
    -- so doing that after the work has been invoiced leaves the engagement holding a figure the
    -- sent invoice does not show - and the health-check credit reads the engagement, not the
    -- invoice, so the client would be credited against a price they were never charged.
    --
    -- usp_Engagement_Update has had this check since the price arguments were added; this one had
    -- the same effect by a different door and no check at all. Refusing matches the rule set in
    -- "Find a server by its client, and make repricing a new coverage": a price that has been
    -- invoiced is not overwritten in place. It has to come BEFORE the INSERT below, because
    -- nothing here opens a transaction and XACT_ABORT does not undo a statement that already
    -- succeeded, so refusing afterwards would leave the coverage behind and only the price right.
    IF (SELECT BillingMode FROM dbo.Engagement WHERE EngagementId = @EngId) = 'PerInstance'
    BEGIN
        DECLARE @Billed nvarchar(60) = (SELECT TOP (1) ISNULL(i.InvoiceNo, N'a draft invoice')
                                        FROM dbo.Invoice i
                                        JOIN dbo.InvoiceLine l ON l.InvoiceId = i.InvoiceId
                                        WHERE i.EngagementId = @EngId AND l.LineType = 'FixedFee' AND i.Status <> 'Void'
                                        ORDER BY i.InvoiceId);
        IF @Billed IS NOT NULL
        BEGIN
            RAISERROR(N'This work has already been invoiced (%s) and is priced on the servers it covers, so covering another one would change the price it was invoiced at. Void that invoice first if the coverage was wrong.', 16, 1, @Billed);
            RETURN;
        END
    END

    INSERT dbo.EngagementInstance (EngagementId, InstanceId)
    SELECT @EngId, i.InstanceId
    FROM dbo.Instance i
    WHERE i.ClientId = @ClientId
      AND (@All = 1 OR i.InstanceName = @InstanceName)
      AND NOT EXISTS (SELECT 1 FROM dbo.EngagementInstance ei
                      WHERE ei.EngagementId = @EngId AND ei.InstanceId = i.InstanceId);
    IF @@ROWCOUNT = 0 AND @All = 0
    BEGIN RAISERROR(N'This client has no server called "%s" (or it is already on this work).', 16, 1, @InstanceName); RETURN; END

    -- a health check is sold by the server, so the count it is priced on comes from this
    DECLARE @n int = (SELECT COUNT(*) FROM dbo.EngagementInstance WHERE EngagementId = @EngId);
    IF (SELECT BillingMode FROM dbo.Engagement WHERE EngagementId = @EngId) = 'PerInstance'
    BEGIN
        UPDATE dbo.Engagement SET UnitCount = @n WHERE EngagementId = @EngId;
        PRINT N'Priced on ' + CONVERT(nvarchar(10), @n) + N' instance(s), taken from the ones recorded here rather than typed in.';
    END

    SELECT e.EngagementRef, i.InstanceName
    FROM dbo.EngagementInstance ei
    JOIN dbo.Engagement e ON e.EngagementId = ei.EngagementId
    JOIN dbo.Instance i ON i.InstanceId = ei.InstanceId
    WHERE ei.EngagementId = @EngId ORDER BY i.InstanceName;
END
GO

-- What a health check earns against an agreement, and why.
--
-- A health check here means per-instance consultancy work that recorded which instances it
-- looked at - which is how the price sheet sells one, and the only shape the credit can be
-- computed for. The proportion is by instance, not by money: only the servers the check
-- covered AND the agreement covers earn anything.
CREATE OR ALTER FUNCTION dbo.fn_HealthCheckCredit (@AgreementId int)
RETURNS TABLE
AS
RETURN
    WITH ag AS (
        SELECT a.AgreementId, a.ClientId, a.StartDate, a.EndDate, a.InitialTermMonths
        FROM dbo.Agreement a WHERE a.AgreementId = @AgreementId),
    checks AS (
        SELECT e.EngagementId, e.EngagementRef, e.Name, e.UnitTotal,
               DoneOn = ISNULL(e.CompletedOn, ISNULL(e.EndDate, e.StartDate)),
               ag.AgreementId, ag.StartDate AS AgreementStart, ag.InitialTermMonths
        FROM ag
        JOIN dbo.Engagement e ON e.ClientId = ag.ClientId
        -- What earns credit is a property of the SERVICE, written down when the work was created.
        -- It used to be inferred from the engagement's type and billing mode, which meant anything
        -- else ever sold by the server would have earned health-check credit by accident. That is
        -- the defect this whole version exists to remove.
        --
        -- The per-instance and recorded-servers conditions stay, and are not product guesses: the
        -- credit is a PROPORTION of the fee by server - only the ones the check covered and the
        -- agreement covers earn anything - so work with no servers recorded against it has nothing
        -- to take a proportion of. A credit-earning service sold any other way earns nothing here
        -- and says so through the dashboard, rather than being credited on a guess.
        JOIN dbo.Service sv ON sv.ServiceId = e.ServiceId
        WHERE sv.EarnsAgreementCredit = 1 AND e.BillingMode = 'PerInstance'
          AND e.Status <> 'Cancelled' AND e.UnitTotal > 0
          AND EXISTS (SELECT 1 FROM dbo.EngagementInstance ei WHERE ei.EngagementId = e.EngagementId)),
    counted AS (
        SELECT c.*,
               Checked = (SELECT COUNT(*) FROM dbo.EngagementInstance ei WHERE ei.EngagementId = c.EngagementId),
               -- the agreement has to cover it AT ITS START: cover added later was not what was quoted
               Covered = (SELECT COUNT(*) FROM dbo.EngagementInstance ei
                          JOIN dbo.AgreementInstance ai ON ai.InstanceId = ei.InstanceId
                          WHERE ei.EngagementId = c.EngagementId AND ai.AgreementId = c.AgreementId
                            AND ai.CoveredFrom <= c.AgreementStart
                            AND (ai.CoveredTo IS NULL OR ai.CoveredTo >= c.AgreementStart)),
               WithinDays = DATEDIFF(day, ISNULL(c.DoneOn, c.AgreementStart), c.AgreementStart)
        FROM checks c)
    SELECT EngagementId, EngagementRef, Name, DoneOn, Fee = UnitTotal, Checked, Covered, WithinDays,
           TermMonths = InitialTermMonths,
           Credit = CAST(CASE WHEN Checked = 0 OR Covered = 0 THEN 0
                              ELSE ROUND(UnitTotal * (Covered * 1.0 / Checked), 2) END AS decimal(10,2)),
           Qualifies = CASE WHEN Covered = 0 THEN 0
                            WHEN WithinDays < 0 THEN 0                                    -- the check came after the agreement started
                            WHEN WithinDays > dbo.fn_HealthCheckCreditDays() THEN 0       -- too long ago
                            WHEN InitialTermMonths < dbo.fn_HealthCheckCreditTerm() THEN 0 -- the term the credit is conditional on
                            ELSE 1 END,
           Why = CASE WHEN Covered = 0 THEN N'The agreement covers none of the instances the check looked at.'
                      WHEN WithinDays < 0 THEN N'The check was done after the agreement started.'
                      WHEN WithinDays > dbo.fn_HealthCheckCreditDays()
                           THEN N'The check was ' + CONVERT(nvarchar(10), WithinDays) + N' days before the agreement started, past the '
                                + CONVERT(nvarchar(10), dbo.fn_HealthCheckCreditDays()) + N'-day window.'
                      WHEN InitialTermMonths < dbo.fn_HealthCheckCreditTerm()
                           THEN N'The credit needs a ' + CONVERT(nvarchar(10), dbo.fn_HealthCheckCreditTerm())
                                + N'-month minimum term; this agreement is on ' + CONVERT(nvarchar(10), InitialTermMonths) + N'.'
                      WHEN Covered < Checked
                           THEN N'Covers ' + CONVERT(nvarchar(10), Covered) + N' of the ' + CONVERT(nvarchar(10), Checked)
                                + N' instances checked, so the credit is reduced in proportion.'
                      ELSE N'Covers every instance the check looked at, so the whole fee is credited.' END
    FROM counted;
GO

-- What is still owed back if the agreement ends inside the term the credit was conditional on:
-- the credit already given, plus the months of the minimum term that were not served.
CREATE OR ALTER FUNCTION dbo.fn_HealthCheckClawback (@AgreementId int, @EndDate date)
RETURNS TABLE
AS
RETURN
    WITH given AS (
        -- credit already allowed, found by the lines that allowed it
        SELECT CreditGiven = ISNULL(-SUM(l.Amount), 0)
        FROM dbo.InvoiceLine l
        JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
        WHERE l.LineType = 'Adjustment' AND l.Amount < 0
          AND l.EngagementId IN (SELECT EngagementId FROM dbo.fn_HealthCheckCredit(@AgreementId))),
    term AS (
        SELECT a.StartDate, a.InitialTermMonths,
               TermEnds = DATEADD(month, a.InitialTermMonths, a.StartDate),
               MonthlyFee = ISNULL((SELECT SUM(f.MonthlyFee) FROM dbo.fn_AgreementFees(a.AgreementId, @EndDate) f), 0)
        FROM dbo.Agreement a WHERE a.AgreementId = @AgreementId)
    SELECT g.CreditGiven,
           t.TermEnds,
           MonthsUnserved = CASE WHEN @EndDate >= t.TermEnds THEN 0
                                 ELSE DATEDIFF(month, @EndDate, t.TermEnds) END,
           RemainingTerm = CAST(CASE WHEN @EndDate >= t.TermEnds THEN 0
                                     ELSE DATEDIFF(month, @EndDate, t.TermEnds) * t.MonthlyFee END AS decimal(10,2)),
           Clawback = CAST(CASE WHEN @EndDate >= t.TermEnds THEN 0
                                ELSE g.CreditGiven + DATEDIFF(month, @EndDate, t.TermEnds) * t.MonthlyFee END AS decimal(10,2))
    FROM given g CROSS JOIN term t;
GO

-- Show what a health check earns against an agreement, and whether it has been allowed yet.
CREATE OR ALTER PROCEDURE dbo.usp_Agreement_HealthCheckCredit
    @Client nvarchar(200)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Client); RETURN; END

    SELECT c.EngagementRef, c.Name, HealthCheckDone = c.DoneOn, c.Fee,
           InstancesChecked = c.Checked, AlsoCovered = c.Covered, c.Credit,
           Qualifies = CASE WHEN c.Qualifies = 1 THEN 'Yes' ELSE 'No' END,
           AlreadyAllowed = ISNULL((SELECT -SUM(l.Amount) FROM dbo.InvoiceLine l
                                    JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
                                    WHERE l.EngagementId = c.EngagementId AND l.LineType = 'Adjustment' AND l.Amount < 0), 0),
           c.Why
    FROM dbo.fn_HealthCheckCredit(@AgreementId) c
    ORDER BY c.DoneOn DESC;
END
GO

-- Allow the credit against a draft invoice. One line per health check, never more than the credit
-- earned and never more than the invoice is for, so it can be spread across invoices the way the
-- price sheet describes.
CREATE OR ALTER PROCEDURE dbo.usp_Agreement_ApplyHealthCheckCredit
    @Client    nvarchar(200),
    @InvoiceNo varchar(30)
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Client); RETURN; END
    DECLARE @InvoiceId int, @Status varchar(10);
    SELECT @InvoiceId = InvoiceId, @Status = Status FROM dbo.Invoice WHERE InvoiceNo = @InvoiceNo;
    IF @InvoiceId IS NULL BEGIN RAISERROR(N'Invoice %s not found.', 16, 1, @InvoiceNo); RETURN; END
    IF @Status <> 'Draft'
    BEGIN RAISERROR(N'%s is %s, not a draft. A credit can only be put on a draft invoice.', 16, 1, @InvoiceNo, @Status); RETURN; END

    DECLARE @Left decimal(10,2) = (SELECT ISNULL(SUM(Amount), 0) FROM dbo.InvoiceLine WHERE InvoiceId = @InvoiceId);
    IF @Left <= 0 BEGIN PRINT N'Nothing on this invoice to credit against.'; RETURN; END

    DECLARE @EngId int, @Ref varchar(30), @Earned decimal(10,2), @Allowed decimal(10,2), @Give decimal(10,2);
    DECLARE hc CURSOR LOCAL FAST_FORWARD FOR
        SELECT c.EngagementId, c.EngagementRef, c.Credit,
               ISNULL((SELECT -SUM(l.Amount) FROM dbo.InvoiceLine l
                       JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
                       WHERE l.EngagementId = c.EngagementId AND l.LineType = 'Adjustment' AND l.Amount < 0), 0)
        FROM dbo.fn_HealthCheckCredit(@AgreementId) c
        WHERE c.Qualifies = 1 AND c.Credit > 0
        ORDER BY c.DoneOn;
    OPEN hc;
    FETCH NEXT FROM hc INTO @EngId, @Ref, @Earned, @Allowed;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Give = CASE WHEN @Earned - @Allowed < @Left THEN @Earned - @Allowed ELSE @Left END;
        IF @Give > 0
        BEGIN
            INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
            VALUES (@InvoiceId, 'Adjustment', @EngId,
                    N'Health check credit (' + @Ref + N')'
                    + CASE WHEN @Earned - @Allowed > @Left THEN N', part - ' + CONVERT(nvarchar(20), CONVERT(money, @Earned - @Allowed - @Give))
                                                                 + N' carried to the next invoice' ELSE N'' END,
                    1, -@Give, -@Give);
            SET @Left = @Left - @Give;
        END
        FETCH NEXT FROM hc INTO @EngId, @Ref, @Earned, @Allowed;
    END
    CLOSE hc; DEALLOCATE hc;

    EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
    SELECT l.Description, l.Amount FROM dbo.InvoiceLine l
    WHERE l.InvoiceId = @InvoiceId AND l.LineType = 'Adjustment' AND l.Amount < 0;
    PRINT N'Credit applied. End the agreement inside the minimum term and it falls due again: see usp_Agreement_HealthCheckCredit and fn_HealthCheckClawback.';
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_WeeklyReport_Log
    @Client        nvarchar(200),
    @InstanceName  nvarchar(128),
    @OverallStatus varchar(10)  = NULL,   -- Red | Amber | Green
    @CriticalCount int          = NULL,
    @WarningCount  int          = NULL,
    @WeekEnding    date         = NULL,   -- default: the most recent Sunday
    @Notes         nvarchar(max) = NULL,
    @FollowUpTicketRef varchar(20) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    DECLARE @InstanceId int = (SELECT TOP (1) i.InstanceId FROM dbo.Instance i
                               JOIN dbo.Agreement a ON a.ClientId = i.ClientId AND a.AgreementId = @AgreementId
                               WHERE i.InstanceName = @InstanceName ORDER BY CASE WHEN i.CoveredTo IS NULL THEN 0 ELSE 1 END, i.InstanceId);
    IF @InstanceId IS NULL BEGIN RAISERROR(N'Instance "%s" not found on that agreement.', 16, 1, @InstanceName); RETURN; END
    DECLARE @Today date = CAST(dbo.fn_UkNow() AS date);
    -- 1900-01-07 was a Sunday
    SET @WeekEnding = ISNULL(@WeekEnding, DATEADD(day, -(DATEDIFF(day, '19000107', @Today) % 7), @Today));

    MERGE dbo.WeeklyReportLog AS t
    USING (SELECT @InstanceId AS InstanceId, @WeekEnding AS WeekEnding) AS s
    ON t.InstanceId = s.InstanceId AND t.WeekEnding = s.WeekEnding
    WHEN MATCHED THEN UPDATE SET SentAt = dbo.fn_UkNow(), OverallStatus = ISNULL(@OverallStatus, t.OverallStatus), CriticalCount = ISNULL(@CriticalCount, t.CriticalCount),
                                 WarningCount = ISNULL(@WarningCount, t.WarningCount), Notes = ISNULL(@Notes, t.Notes),
                                 FollowUpTicketId = ISNULL((SELECT TicketId FROM dbo.Ticket WHERE TicketRef = @FollowUpTicketRef), t.FollowUpTicketId)
    WHEN NOT MATCHED THEN INSERT (InstanceId, WeekEnding, SentAt, OverallStatus, CriticalCount, WarningCount, Notes, FollowUpTicketId)
                          VALUES (@InstanceId, @WeekEnding, dbo.fn_UkNow(), @OverallStatus, @CriticalCount, @WarningCount, @Notes,
                                  (SELECT TicketId FROM dbo.Ticket WHERE TicketRef = @FollowUpTicketRef));

    UPDATE dbo.OnboardingItem SET CompletedDate = @Today WHERE AgreementId = @AgreementId AND ItemCode = 'FIRST_REPORT' AND CompletedDate IS NULL;
    PRINT N'Weekly report logged for ' + @InstanceName + N', week ending ' + CONVERT(nvarchar(11), @WeekEnding, 106) + N'.';
END
GO

/*-----------------------------------------------------------------------------
  Consultancy work: logged against the engagement, not a ticket. Give @Days
  (1, 0.5, ...), @Hours or @Minutes - whichever suits.
-----------------------------------------------------------------------------*/
CREATE OR ALTER PROCEDURE dbo.usp_Work_Log
    @Engagement  nvarchar(200),
    @Description nvarchar(1000),
    @Days        decimal(6,2) = NULL,
    @Hours       decimal(6,2) = NULL,
    @Minutes     int          = NULL,
    @WorkDate    date         = NULL,           -- default today
    @RateType    varchar(20)  = 'BusinessHours',-- OutOfHours only matters if the engagement has an out-of-hours rate
    @IsBillable  bit          = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Id int = dbo.fn_EngagementId(@Engagement);
    IF @Id IS NULL BEGIN RAISERROR(N'Engagement "%s" not found. Create it with usp_Engagement_Add.', 16, 1, @Engagement); RETURN; END

    DECLARE @Type varchar(20), @Status varchar(15), @Start date, @End date, @Ref varchar(30), @Mode varchar(20);
    SELECT @Type = EngagementType, @Status = Status, @Start = StartDate, @End = EndDate, @Ref = EngagementRef, @Mode = BillingMode
    FROM dbo.Engagement WHERE EngagementId = @Id;
    IF @Type = 'Monitoring'
    BEGIN RAISERROR(N'That is a Molehill Watch agreement: support time belongs to a ticket (usp_Ticket_Open, then usp_Time_Log).', 16, 1); RETURN; END
    IF @Status = 'Cancelled' BEGIN RAISERROR(N'Engagement %s is cancelled.', 16, 1, @Ref); RETURN; END
    IF NOT EXISTS (SELECT 1 FROM dbo.RateBand WHERE Band = @RateType)
    BEGIN RAISERROR(N'@RateType must be one of the bands in dbo.RateBand.', 16, 1); RETURN; END

    DECLARE @Mins int = COALESCE(@Minutes, CONVERT(int, ROUND(@Hours * 60, 0)), CONVERT(int, ROUND(@Days * dbo.fn_DayHours() * 60, 0)));
    IF ISNULL(@Mins, 0) <= 0 BEGIN RAISERROR(N'Give @Days, @Hours or @Minutes.', 16, 1); RETURN; END
    SET @WorkDate = ISNULL(@WorkDate, CAST(dbo.fn_UkNow() AS date));

    INSERT dbo.TimeEntry (EngagementId, TicketId, WorkStart, Minutes, RateType, Description, IsBillable)
    VALUES (@Id, NULL, DATEADD(hour, 9, CAST(@WorkDate AS datetime2(0))), @Mins, @RateType, @Description, @IsBillable);
    DECLARE @LoggedEntryId int = CONVERT(int, SCOPE_IDENTITY());
    EXEC dbo.usp_Time_Restamp @TimeEntryId = @LoggedEntryId;

    IF @Status = 'Completed' PRINT N'Note: this engagement is marked complete. The next billing run will invoice this time too.';
    IF @Status <> 'Completed' AND @Mode IN ('DayRate', 'Hourly')
    BEGIN
        DECLARE @LogDays int = dbo.fn_EngagementBillingDays(@Id);
        DECLARE @PerEnd date = DATEADD(day, -1, dbo.fn_ConsultancyPeriodStart(@Start, dbo.fn_ConsultancyPeriod(@Start, @WorkDate, @LogDays) + 1, @LogDays));
        PRINT N'Invoiced after ' + CONVERT(nvarchar(11), @PerEnd, 106) + N' (every '
            + CONVERT(nvarchar(10), @LogDays) + N' days from ' + CONVERT(nvarchar(11), @Start, 106) + N').';
    END
    IF @WorkDate < @Start PRINT N'Note: that date is before the engagement started (' + CONVERT(nvarchar(11), @Start, 106) + N').';
    IF @End IS NOT NULL AND @WorkDate > @End PRINT N'Note: that date is after the engagement''s end date (' + CONVERT(nvarchar(11), @End, 106) + N').';
    IF @IsBillable = 0 PRINT N'Logged as non-billable, so it will not appear on an invoice.';

    DECLARE @Rounded nvarchar(20) = (SELECT FORMAT(SUM(w.Days), 'N2') FROM dbo.fn_ConsultancyWork(@Id, 0) w WHERE w.WorkDate = @WorkDate);
    IF @IsBillable = 1 AND @Mode <> 'FixedPrice'
        PRINT N'Logged. ' + CONVERT(nvarchar(11), @WorkDate, 106) + N' now bills as ' + ISNULL(@Rounded, N'0') + N' day(s).';

    SELECT w.WorkDate, w.RateType, w.Hours, BillsAs = FORMAT(w.Quantity, 'N2') + N' ' + w.Unit + N'(s)',
           Charge = NCHAR(163) + FORMAT(w.Quantity * w.UnitPrice, 'N2'), w.WorkDone
    FROM dbo.fn_ConsultancyWork(@Id, 0) w WHERE w.WorkDate = @WorkDate;

    SELECT UnbilledDays = ISNULL(SUM(w.Days), 0), UnbilledValue = ISNULL(SUM(w.Quantity * w.UnitPrice), 0)
    FROM dbo.fn_ConsultancyWork(@Id, 1) w;
END
GO

/*=============================================================================
  7. BILLING
=============================================================================*/
-- Packages on an agreement with what is left, as of a date. State: Active | Used up | Expired | Not started | Cancelled
CREATE OR ALTER FUNCTION dbo.fn_PrepaidPackages (@AgreementId int, @AsOf date)
RETURNS TABLE
AS
RETURN
    SELECT p.PackageId, p.PackageRef, p.AgreementId, p.PurchasedOn, p.Hours, p.HourlyRate, p.Price, p.StartsOn, p.ExpiresOn,
           p.InvoiceId, p.Status, p.Notes, p.BillingMethod,
           Used      = CAST(ISNULL(u.Used, 0) AS decimal(9,2)),
           Remaining = CAST(p.Hours - ISNULL(u.Used, 0) AS decimal(9,2)),
           LastUsed  = u.LastUsed,
           State     = CASE WHEN p.Status = 'Cancelled' THEN 'Cancelled'
                            WHEN p.Hours - ISNULL(u.Used, 0) <= 0 THEN 'Used up'
                            WHEN p.ExpiresOn < @AsOf THEN 'Expired'
                            WHEN p.StartsOn > @AsOf THEN 'Not started'
                            ELSE 'Active' END
    FROM dbo.PrepaidPackage p
    OUTER APPLY (SELECT Used = SUM(x.HoursUsed), LastUsed = MAX(x.CreatedAt) FROM dbo.PrepaidUsage x WHERE x.PackageId = p.PackageId) u
    WHERE p.AgreementId = @AgreementId;
GO

CREATE OR ALTER PROCEDURE dbo.usp_Agreement_Usage
    @Client      nvarchar(200) = NULL,
    @AgreementId int           = NULL,
    @AsOfDate    date          = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET @AgreementId = ISNULL(@AgreementId, dbo.fn_AgreementId(@Client));
    SET @AsOfDate = ISNULL(@AsOfDate, CAST(dbo.fn_UkNow() AS date));
    DECLARE @Start date = (SELECT StartDate FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    DECLARE @n int = dbo.fn_CycleNumberForDate(@Start, @AsOfDate);
    IF @n = 0 BEGIN PRINT N'The agreement has not started yet.'; RETURN; END
    DECLARE @CycleStart date = dbo.fn_CycleStart(@Start, @n), @CycleEnd date = DATEADD(day, -1, dbo.fn_CycleStart(@Start, @n + 1));
    DECLARE @Included decimal(5,2) = (SELECT IncludedHoursPerCycle FROM dbo.PriceList WHERE PriceListId = dbo.fn_PriceListIdOn(@AgreementId, @CycleStart));

    SELECT CycleNumber = @n, CycleStart = @CycleStart, CycleEnd = @CycleEnd,
           IncludedHours = @Included,
           BusinessHoursLogged = CAST(ISNULL(SUM(CASE WHEN dbo.fn_IsOutOfHoursRate(e.RateType) = 0 THEN e.Minutes END), 0) / 60.0 AS decimal(6,2)),
           IncludedHoursRemaining = CAST(CASE WHEN @Included - ISNULL(SUM(CASE WHEN dbo.fn_IsOutOfHoursRate(e.RateType) = 0 THEN e.Minutes END), 0) / 60.0 < 0 THEN 0
                                              ELSE @Included - ISNULL(SUM(CASE WHEN dbo.fn_IsOutOfHoursRate(e.RateType) = 0 THEN e.Minutes END), 0) / 60.0 END AS decimal(6,2)),
           OutOfHoursLogged = CAST(ISNULL(SUM(CASE WHEN dbo.fn_IsOutOfHoursRate(e.RateType) = 1 THEN e.Minutes END), 0) / 60.0 AS decimal(6,2)),
           PrepaidHoursLeft = (SELECT CAST(SUM(Remaining) AS decimal(9,2)) FROM dbo.fn_PrepaidPackages(@AgreementId, @AsOfDate) WHERE State IN ('Active', 'Not started')),
           -- billable time not yet on an invoice: included and pre-paid hours are only used when billing runs
           -- reached through THIS agreement's engagement, which is what keeps a ticket raised on a
           -- consultancy engagement from eating the support agreement's included hours
           UnbilledHours = (SELECT CAST(ISNULL(SUM(x.Minutes), 0) / 60.0 AS decimal(9,2)) FROM dbo.TimeEntry x
                            JOIN dbo.Ticket y ON y.TicketId = x.TicketId
                            JOIN dbo.Agreement ya ON ya.EngagementId = y.EngagementId AND ya.AgreementId = @AgreementId
                            WHERE y.WorkType <> 'Project' AND x.IsBillable = 1 AND x.InvoiceId IS NULL
                              AND dbo.fn_IsBillableWhen(y.EngagementId, x.WorkStart) = 1),
           Note = N'Approximate - minimum charges are applied at invoicing. Unused included hours do not roll over.'
    FROM dbo.Ticket t
    JOIN dbo.Agreement ta ON ta.EngagementId = t.EngagementId AND ta.AgreementId = @AgreementId
    LEFT JOIN dbo.TimeEntry e ON e.TicketId = t.TicketId AND e.IsBillable = 1 AND CAST(e.WorkStart AS date) BETWEEN @CycleStart AND @CycleEnd
    WHERE t.WorkType <> 'Project';
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_New
    @InvoiceDate  date,
    @InvoiceId    int OUTPUT,
    @EngagementId int = NULL,          -- NULL = a free-text invoice for the client
    @ClientId     int = NULL           -- taken from the engagement when not given
AS
BEGIN
    SET NOCOUNT ON;
    SET @ClientId = ISNULL(@ClientId, (SELECT ClientId FROM dbo.Engagement WHERE EngagementId = @EngagementId));
    IF @ClientId IS NULL BEGIN RAISERROR(N'An invoice needs a client or an engagement.', 16, 1); RETURN; END
    DECLARE @Prefix varchar(10) = ISNULL(NULLIF(dbo.fn_Setting('InvoicePrefix'), N''), 'INV');
    DECLARE @Year char(4) = CONVERT(char(4), YEAR(@InvoiceDate));
    DECLARE @Y int = YEAR(@InvoiceDate);

    /* The next number is one past whichever is higher: the highest invoice on file for the
       year, or the highest ever handed out. Deleting an invoice therefore leaves a gap
       rather than freeing its number for someone else. */
    DECLARE @OnFile int = ISNULL((SELECT MAX(TRY_CONVERT(int, RIGHT(InvoiceNo, 4))) FROM dbo.Invoice
                                  WHERE InvoiceNo LIKE @Prefix + '-' + @Year + '-%'), 0);
    DECLARE @Issued int = ISNULL((SELECT LastNumber FROM dbo.InvoiceNumber WITH (UPDLOCK, HOLDLOCK) WHERE SeriesYear = @Y), 0);
    DECLARE @Seq int = CASE WHEN @OnFile > @Issued THEN @OnFile ELSE @Issued END + 1;
    UPDATE dbo.InvoiceNumber SET LastNumber = @Seq WHERE SeriesYear = @Y;
    IF @@ROWCOUNT = 0 INSERT dbo.InvoiceNumber (SeriesYear, LastNumber) VALUES (@Y, @Seq);

    INSERT dbo.Invoice (InvoiceNo, ClientId, EngagementId, InvoiceDate, DueDate)
    VALUES (@Prefix + '-' + @Year + '-' + RIGHT('0000' + CONVERT(varchar(10), @Seq), 4), @ClientId, @EngagementId, @InvoiceDate,
            DATEADD(day, ISNULL(TRY_CONVERT(int, dbo.fn_Setting('PaymentTermsDays')), 14), @InvoiceDate));
    SET @InvoiceId = SCOPE_IDENTITY();
END
GO

/*-----------------------------------------------------------------------------
  Pre-paid hours: an add-on package of support hours bought in advance at a
  negotiated rate. Chargeable support (after the month's included hours, with the
  minimum charge applied) is taken from it before anything is billed at the
  standard rates. Soonest-expiring package first.
-----------------------------------------------------------------------------*/
-- how a package reads on an invoice
CREATE OR ALTER FUNCTION dbo.fn_PrepaidLine (@PackageId int)
RETURNS nvarchar(500)
AS
BEGIN
    RETURN (SELECT N'Pre-paid support hours (' + PackageRef + N'): ' + FORMAT(Hours, 'N2') + N' h at ' + NCHAR(163) + FORMAT(HourlyRate, 'N2') + N'/h, usable '
                 + CASE WHEN ExpiresOn IS NULL THEN N'from ' + CONVERT(nvarchar(11), StartsOn, 106) + N' (no expiry)'
                        ELSE CONVERT(nvarchar(11), StartsOn, 106) + N' - ' + CONVERT(nvarchar(11), ExpiresOn, 106) END
                 + N', for business-hours support'
            FROM dbo.PrepaidPackage WHERE PackageId = @PackageId);
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Prepaid_Add
    @Client          nvarchar(200),              -- agreement ref or client name
    @Hours           decimal(7,2),
    @HourlyRate      decimal(9,2),               -- negotiated
    @PurchasedOn     date          = NULL,       -- default today; also the invoice date
    @StartsOn        date          = NULL,       -- default the purchase date
    @ExpiresOn       date          = NULL,       -- last day the hours can be used (or use @ValidMonths); NULL = no expiry
    @ValidMonths     int           = NULL,
    @Notes           nvarchar(1000) = NULL,
    @BillWith        varchar(20)   = NULL,       -- NextCycle (default) | OwnInvoice | NotBilled
    @Invoice         bit           = NULL        -- older scripts: 1 = OwnInvoice, 0 = NotBilled
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Client); RETURN; END
    IF ISNULL(@Hours, 0) <= 0 BEGIN RAISERROR(N'Give the number of hours (more than 0).', 16, 1); RETURN; END
    IF @HourlyRate IS NULL OR @HourlyRate < 0 BEGIN RAISERROR(N'Give the agreed hourly rate.', 16, 1); RETURN; END
    IF @ExpiresOn IS NOT NULL AND @ValidMonths IS NOT NULL BEGIN RAISERROR(N'Give @ExpiresOn or @ValidMonths, not both.', 16, 1); RETURN; END
    SET @PurchasedOn = ISNULL(@PurchasedOn, CAST(dbo.fn_UkNow() AS date));
    SET @StartsOn = ISNULL(@StartsOn, @PurchasedOn);
    IF @ValidMonths IS NOT NULL SET @ExpiresOn = DATEADD(day, -1, DATEADD(month, @ValidMonths, @StartsOn));
    IF @ExpiresOn < @StartsOn BEGIN RAISERROR(N'The expiry date is before the hours can be used.', 16, 1); RETURN; END
    DECLARE @End date = (SELECT EndDate FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    IF @End < @StartsOn BEGIN RAISERROR(N'The agreement ends before these hours could be used.', 16, 1); RETURN; END

    SET @BillWith = ISNULL(@BillWith, CASE @Invoice WHEN 1 THEN 'OwnInvoice' WHEN 0 THEN 'NotBilled' ELSE 'NextCycle' END);
    IF @BillWith NOT IN ('NextCycle', 'OwnInvoice', 'NotBilled')
    BEGIN RAISERROR(N'@BillWith must be NextCycle (on the next Molehill Watch invoice), OwnInvoice (its own draft now) or NotBilled (already paid for).', 16, 1); RETURN; END

    DECLARE @PackageId int, @InvoiceId int;
    BEGIN TRAN;
    INSERT dbo.PrepaidPackage (AgreementId, PurchasedOn, Hours, HourlyRate, StartsOn, ExpiresOn, Notes, BillingMethod)
    VALUES (@AgreementId, @PurchasedOn, @Hours, @HourlyRate, @StartsOn, @ExpiresOn, NULLIF(LTRIM(RTRIM(@Notes)), N''), @BillWith);
    SET @PackageId = SCOPE_IDENTITY();
    IF @BillWith = 'OwnInvoice'
    BEGIN
        DECLARE @PkgEngagementId int = (SELECT EngagementId FROM dbo.Agreement WHERE AgreementId = @AgreementId);
        EXEC dbo.usp_Invoice_New @EngagementId = @PkgEngagementId, @InvoiceDate = @PurchasedOn, @InvoiceId = @InvoiceId OUTPUT;
        INSERT dbo.InvoiceLine (InvoiceId, LineType, Description, Quantity, UnitPrice, Amount)
        SELECT @InvoiceId, 'PrepaidPurchase', dbo.fn_PrepaidLine(@PackageId), Hours, HourlyRate, Price
        FROM dbo.PrepaidPackage WHERE PackageId = @PackageId;
        EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
        UPDATE dbo.PrepaidPackage SET InvoiceId = @InvoiceId WHERE PackageId = @PackageId;
    END
    COMMIT;

    DECLARE @Std decimal(9,2) = (SELECT BusinessHoursRate FROM dbo.PriceList WHERE PriceListId = dbo.fn_PriceListIdOn(@AgreementId, @StartsOn));
    DECLARE @Ref varchar(10) = (SELECT PackageRef FROM dbo.PrepaidPackage WHERE PackageId = @PackageId);
    PRINT N'Pre-paid hours ' + @Ref + N': ' + FORMAT(@Hours, 'N2') + N' h at GBP ' + FORMAT(@HourlyRate, 'N2') + N'/h = GBP ' + FORMAT(@Hours * @HourlyRate, 'N2')
        + CASE WHEN @Std > @HourlyRate THEN N' (GBP ' + FORMAT(@Std - @HourlyRate, 'N2') + N'/h below the standard business-hours rate).'
               WHEN @Std IS NOT NULL THEN N'. Note: not below the standard business-hours rate of GBP ' + FORMAT(@Std, 'N2') + N'/h.' ELSE N'.' END;
    IF @InvoiceId IS NOT NULL EXEC dbo.usp_Invoice_Renumber @Year = NULL, @Quiet = 1;   -- keep the numbering in date order
    DECLARE @InvNo varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
    IF @BillWith = 'OwnInvoice' PRINT N'Draft invoice ' + @InvNo + N' created for the package.';
    ELSE IF @BillWith = 'NotBilled' PRINT N'Not being invoiced (already paid for). Change that with usp_Prepaid_Update @BillWith = ''NextCycle''.';
    ELSE
    BEGIN
        DECLARE @NextCycle date = dbo.fn_CycleStart((SELECT StartDate FROM dbo.Agreement WHERE AgreementId = @AgreementId),
                                  dbo.fn_CycleNumberForDate((SELECT StartDate FROM dbo.Agreement WHERE AgreementId = @AgreementId), @PurchasedOn) + 1);
        PRINT N'It goes on the next Molehill Watch invoice for this agreement (the cycle starting '
            + CONVERT(nvarchar(11), @NextCycle, 106) + N'), as a ' + FORMAT(@Hours * @HourlyRate, 'C', 'en-GB') + N' line. Run billing to raise it.';
    END

    SELECT p.PackageRef, p.Hours, p.HourlyRate, p.Price, p.StartsOn, p.ExpiresOn,
           Billing = CASE p.BillingMethod WHEN 'NextCycle' THEN N'on the next Molehill Watch invoice'
                                          WHEN 'OwnInvoice' THEN N'on its own invoice'
                                          ELSE N'not invoiced (already paid for)' END,
           InvoiceNo = i.InvoiceNo
    FROM dbo.PrepaidPackage p LEFT JOIN dbo.Invoice i ON i.InvoiceId = p.InvoiceId WHERE p.PackageId = @PackageId;
END
GO

-- Change the expiry or notes after purchase. NULL = unchanged.
CREATE OR ALTER PROCEDURE dbo.usp_Prepaid_Update
    @PackageRef        varchar(10),
    @ExpiresOn         date         = NULL,
    @NoExpiry          bit          = 0,       -- 1 = remove the expiry date
    @Notes             nvarchar(1000) = NULL,
    @BillWith          varchar(20)  = NULL     -- NextCycle | OwnInvoice | NotBilled (only while it has no invoice)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @PackageId int, @StartsOn date, @Status varchar(10), @InvoiceId int, @Method varchar(20);
    SELECT @PackageId = PackageId, @StartsOn = StartsOn, @Status = Status, @InvoiceId = InvoiceId, @Method = BillingMethod
    FROM dbo.PrepaidPackage WHERE PackageRef = @PackageRef;
    IF @PackageId IS NULL BEGIN RAISERROR(N'Pre-paid package %s not found.', 16, 1, @PackageRef); RETURN; END
    IF @Status = 'Cancelled' BEGIN RAISERROR(N'%s is cancelled.', 16, 1, @PackageRef); RETURN; END
    IF @ExpiresOn < @StartsOn BEGIN RAISERROR(N'The expiry date is before the hours can be used.', 16, 1); RETURN; END
    IF @BillWith IS NOT NULL AND @BillWith NOT IN ('NextCycle', 'OwnInvoice', 'NotBilled')
    BEGIN RAISERROR(N'@BillWith must be NextCycle, OwnInvoice or NotBilled.', 16, 1); RETURN; END
    -- only an actual change is a problem once it has been invoiced
    IF @BillWith = @Method SET @BillWith = NULL;
    IF @BillWith IS NOT NULL AND @InvoiceId IS NOT NULL
    BEGIN
        DECLARE @OnNo varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
        RAISERROR(N'%s is already on invoice %s. Void that invoice first if it should be billed differently.', 16, 1, @PackageRef, @OnNo);
        RETURN;
    END

    UPDATE dbo.PrepaidPackage
    SET ExpiresOn = CASE WHEN @NoExpiry = 1 THEN NULL ELSE ISNULL(@ExpiresOn, ExpiresOn) END,
        Notes = ISNULL(NULLIF(LTRIM(RTRIM(@Notes)), N''), Notes),
        BillingMethod = ISNULL(@BillWith, BillingMethod)
    WHERE PackageId = @PackageId;
    PRINT N'Updated ' + @PackageRef + N'. Changes apply to support billed from now on; hours already taken are unchanged.';
    IF @BillWith = 'NextCycle' PRINT N'It will go on the next Molehill Watch invoice for this agreement. Run billing to raise it.';
    IF @BillWith = 'OwnInvoice' PRINT N'Raise its invoice now with usp_Prepaid_Invoice @Package = ''' + @PackageRef + N'''.';
    SELECT PackageRef, Hours, Used, Remaining, StartsOn, ExpiresOn, State
    FROM dbo.fn_PrepaidPackages((SELECT AgreementId FROM dbo.PrepaidPackage WHERE PackageId = @PackageId), CAST(dbo.fn_UkNow() AS date))
    WHERE PackageId = @PackageId;
END
GO

-- Cancel a package that hasn't been used. Its invoice is voided if not yet paid.
/*-----------------------------------------------------------------------------
  Invoice a package that has not been billed yet, on an invoice of its own -
  for when it should not wait for the next Molehill Watch cycle.
-----------------------------------------------------------------------------*/
CREATE OR ALTER PROCEDURE dbo.usp_Prepaid_Invoice
    @Package     varchar(10),
    @InvoiceDate date = NULL       -- default: the day it was bought
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @PackageId int, @AgreementId int, @Status varchar(10), @InvoiceId int, @PurchasedOn date;
    SELECT @PackageId = PackageId, @AgreementId = AgreementId, @Status = Status, @InvoiceId = InvoiceId, @PurchasedOn = PurchasedOn
    FROM dbo.PrepaidPackage WHERE PackageRef = @Package;
    IF @PackageId IS NULL BEGIN RAISERROR(N'Pre-paid package %s not found.', 16, 1, @Package); RETURN; END
    IF @Status = 'Cancelled' BEGIN RAISERROR(N'%s is cancelled.', 16, 1, @Package); RETURN; END
    IF @InvoiceId IS NOT NULL
    BEGIN
        DECLARE @Already varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
        RAISERROR(N'%s is already on invoice %s.', 16, 1, @Package, @Already);
        RETURN;
    END

    SET @InvoiceDate = ISNULL(@InvoiceDate, @PurchasedOn);
    DECLARE @EngagementId int = (SELECT EngagementId FROM dbo.Agreement WHERE AgreementId = @AgreementId);
    BEGIN TRAN;
    EXEC dbo.usp_Invoice_New @EngagementId = @EngagementId, @InvoiceDate = @InvoiceDate, @InvoiceId = @InvoiceId OUTPUT;
    INSERT dbo.InvoiceLine (InvoiceId, LineType, Description, Quantity, UnitPrice, Amount)
    SELECT @InvoiceId, 'PrepaidPurchase', dbo.fn_PrepaidLine(@PackageId), Hours, HourlyRate, Price
    FROM dbo.PrepaidPackage WHERE PackageId = @PackageId;
    EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
    UPDATE dbo.PrepaidPackage SET InvoiceId = @InvoiceId, BillingMethod = 'OwnInvoice' WHERE PackageId = @PackageId;
    COMMIT;

    EXEC dbo.usp_Invoice_Renumber @Year = NULL, @Quiet = 1;
    DECLARE @No varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
    PRINT N'Draft invoice ' + @No + N' raised for ' + @Package + N'.';
    SELECT InvoiceNo, InvoiceDate, DueDate, Total, Status FROM dbo.Invoice WHERE InvoiceId = @InvoiceId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Prepaid_Cancel
    @PackageRef varchar(10),
    @Reason     nvarchar(400) = NULL
AS
BEGIN
    SET NOCOUNT, XACT_ABORT ON;
    DECLARE @PackageId int, @Status varchar(10), @InvoiceId int;
    SELECT @PackageId = PackageId, @Status = Status, @InvoiceId = InvoiceId FROM dbo.PrepaidPackage WHERE PackageRef = @PackageRef;
    IF @PackageId IS NULL BEGIN RAISERROR(N'Pre-paid package %s not found.', 16, 1, @PackageRef); RETURN; END
    IF @Status = 'Cancelled' BEGIN RAISERROR(N'%s is already cancelled.', 16, 1, @PackageRef); RETURN; END
    IF EXISTS (SELECT 1 FROM dbo.PrepaidUsage WHERE PackageId = @PackageId)
    BEGIN RAISERROR(N'Hours from %s have already been used, so it cannot be cancelled. Change its expiry instead, or credit the client with usp_Invoice_Adjust.', 16, 1, @PackageRef); RETURN; END

    DECLARE @InvStatus varchar(10) = (SELECT Status FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
    UPDATE dbo.PrepaidPackage SET Status = 'Cancelled', Notes = ISNULL(Notes + N' ', N'') + N'Cancelled' + ISNULL(N': ' + @Reason, N'') WHERE PackageId = @PackageId;
    IF @InvStatus IN ('Draft', 'Sent')
    BEGIN
        DECLARE @No varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
        EXEC dbo.usp_Invoice_SetStatus @InvoiceNo = @No, @Status = 'Void';
    END
    PRINT N'Cancelled ' + @PackageRef + N'.' + CASE WHEN @InvStatus = 'Paid' THEN N' Its invoice was already paid: refund or credit the client.' ELSE N'' END;
END
GO

-- A client's packages, and where their hours went.
CREATE OR ALTER PROCEDURE dbo.usp_Prepaid_Show
    @Client nvarchar(200)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @AgreementId int = dbo.fn_AgreementId(@Client);
    IF @AgreementId IS NULL BEGIN RAISERROR(N'Agreement or client "%s" not found.', 16, 1, @Client); RETURN; END
    DECLARE @Today date = CAST(dbo.fn_UkNow() AS date);
    SELECT p.PackageRef, p.PurchasedOn, p.Hours, p.HourlyRate, p.Price, p.Used, p.Remaining, p.StartsOn, p.ExpiresOn,
           p.State,
           Billing = CASE WHEN i.InvoiceNo IS NOT NULL THEN N'invoiced'
                          WHEN p.BillingMethod = 'NextCycle' THEN N'waiting for the next Molehill Watch invoice'
                          WHEN p.BillingMethod = 'OwnInvoice' THEN N'to be invoiced on its own'
                          ELSE N'not invoiced (already paid for)' END,
           Invoice = i.InvoiceNo, InvoiceStatus = i.Status, p.Notes
    FROM dbo.fn_PrepaidPackages(@AgreementId, @Today) p LEFT JOIN dbo.Invoice i ON i.InvoiceId = p.InvoiceId
    ORDER BY p.PurchasedOn, p.PackageId;

    SELECT p.PackageRef, Ticket = t.TicketRef, Invoice = i.InvoiceNo, u.RateType, u.WorkedHours, u.HoursUsed, Recorded = u.CreatedAt
    FROM dbo.PrepaidUsage u JOIN dbo.PrepaidPackage p ON p.PackageId = u.PackageId
    JOIN dbo.Invoice i ON i.InvoiceId = u.InvoiceId LEFT JOIN dbo.Ticket t ON t.TicketId = u.TicketId
    WHERE p.AgreementId = @AgreementId ORDER BY u.UsageId;
END
GO

-- Takes chargeable business-hours support from the agreement's packages, hour for hour (used by the arrears invoice).
-- Out-of-hours work never comes from a package.
CREATE OR ALTER PROCEDURE dbo.usp_Prepaid_Draw
    @AgreementId    int,
    @OnDate         date,
    @Hours          decimal(9,4),               -- chargeable business-hours support to cover
    @InvoiceId      int,
    @BillingCycleId int = NULL,
    @TicketId       int = NULL,
    @Covered        decimal(9,4) OUTPUT,        -- hours covered
    @Refs           nvarchar(400) OUTPUT        -- e.g. 'PH-0001 2.00 h'
AS
BEGIN
    SET NOCOUNT ON;
    SELECT @Covered = 0, @Refs = NULL;
    DECLARE @PackageId int, @Ref varchar(10), @Left decimal(9,4), @Take decimal(9,4);
    DECLARE p CURSOR LOCAL FAST_FORWARD FOR
        SELECT PackageId, PackageRef, Remaining
        FROM dbo.fn_PrepaidPackages(@AgreementId, @OnDate)
        WHERE State = 'Active'
        ORDER BY CASE WHEN ExpiresOn IS NULL THEN 1 ELSE 0 END, ExpiresOn, StartsOn, PackageId;
    OPEN p;
    FETCH NEXT FROM p INTO @PackageId, @Ref, @Left;
    WHILE @@FETCH_STATUS = 0 AND ROUND(@Hours - @Covered, 2) > 0
    BEGIN
        SET @Take = ROUND(CASE WHEN @Hours - @Covered < @Left THEN @Hours - @Covered ELSE @Left END, 2);
        IF @Take > 0
        BEGIN
            INSERT dbo.PrepaidUsage (PackageId, InvoiceId, BillingCycleId, TicketId, RateType, WorkedHours, HoursUsed)
            VALUES (@PackageId, @InvoiceId, @BillingCycleId, @TicketId, 'BusinessHours', @Take, @Take);
            SET @Covered = @Covered + @Take;
            SET @Refs = ISNULL(@Refs + N', ', N'') + @Ref + N' ' + FORMAT(@Take, 'N2') + N' h';
        END
        FETCH NEXT FROM p INTO @PackageId, @Ref, @Left;
    END
    CLOSE p; DEALLOCATE p;
    IF @Covered > @Hours SET @Covered = @Hours;
END
GO

-- Additional support for one billing cycle, billed in arrears
CREATE OR ALTER PROCEDURE dbo.usp_Invoice_AddArrears
    @InvoiceId      int,
    @BillingCycleId int
AS
BEGIN
    SET NOCOUNT ON;
    -- The minimum charge still comes from the cycle's price list: it is a term of the agreement
    -- for that cycle, not a property of the work. The RATES do not - they come from each time
    -- entry, stamped when the work was logged, so a price change cannot move an invoice that has
    -- already gone out and re-running this produces the same figures.
    DECLARE @AgreementId int, @Start date, @End date, @Included decimal(6,2), @Used decimal(6,2), @Min decimal(5,2);
    SELECT @AgreementId = bc.AgreementId, @Start = bc.StartDate, @End = bc.EndDate, @Included = bc.IncludedHours, @Used = bc.IncludedHoursUsed,
           @Min = p.MinimumChargeHours
    FROM dbo.BillingCycle bc JOIN dbo.PriceList p ON p.PriceListId = bc.PriceListId
    WHERE bc.BillingCycleId = @BillingCycleId;
    DECLARE @Strict bit = CASE WHEN dbo.fn_Setting('MinimumChargeMode') = N'Strict' THEN 1 ELSE 0 END;
    DECLARE @Period nvarchar(40) = CONVERT(nvarchar(11), @Start, 106) + N' - ' + CONVERT(nvarchar(11), @End, 106);

    SELECT e.TimeEntryId, e.TicketId, e.Minutes, e.RateType, e.WorkStart, e.ChargeRate,
           -- entries logged before 2.8.0 have no band recorded, so the rate type stands in for one
           RateBand = ISNULL(e.RateBand, e.RateType),
           IsOoh = dbo.fn_IsOutOfHoursRate(e.RateType)
    INTO #entries
    FROM dbo.TimeEntry e
    JOIN dbo.Ticket t ON t.TicketId = e.TicketId
    -- through THIS agreement's own engagement: a ticket on consultancy work is billed by the
    -- consultancy run, and must not be swept into a support cycle's arrears
    JOIN dbo.Agreement ta ON ta.EngagementId = t.EngagementId AND ta.AgreementId = @AgreementId
    WHERE t.WorkType <> 'Project' AND e.IsBillable = 1 AND e.InvoiceId IS NULL
      AND CAST(e.WorkStart AS date) BETWEEN @Start AND @End;

    SELECT t.TicketId, t.TicketRef, t.Title, Instance = i.InstanceName,
           BhHours  = CAST(ISNULL(SUM(CASE WHEN x.IsOoh = 0 THEN x.Minutes END), 0) / 60.0 AS decimal(9,4)),
           OohHours = CAST(ISNULL(SUM(CASE WHEN x.IsOoh = 1 THEN x.Minutes END), 0) / 60.0 AS decimal(9,4)),
           -- the rate each side of the ticket was charged at. Re-stamping keeps every un-invoiced
           -- entry of a band on one rate, so MAX is the rate rather than one of several; the write
           -- suite asserts that rather than leaving it as an assumption.
           BhRate   = MAX(CASE WHEN x.IsOoh = 0 THEN x.ChargeRate END),
           OohRate  = MAX(CASE WHEN x.IsOoh = 1 THEN x.ChargeRate END),
           FirstWork = MIN(x.WorkStart)
    INTO #tickets
    FROM #entries x JOIN dbo.Ticket t ON t.TicketId = x.TicketId LEFT JOIN dbo.Instance i ON i.InstanceId = t.InstanceId
    GROUP BY t.TicketId, t.TicketRef, t.Title, i.InstanceName;

    -- The out-of-hours side, one row per ticket and band. It needs none of the cursor's state -
    -- no included hours, no pre-paid - so it is done set-based below rather than inside the loop,
    -- which is also what makes a per-band split readable at all.
    SELECT t.TicketId,
           Label = t.TicketRef + N' ' + LEFT(t.Title, 120) + ISNULL(N' (' + t.Instance + N')', N''),
           x.RateBand, x.ChargeRate, b.Description AS BandName, b.Multiplier,
           Hours = CAST(SUM(x.Minutes) / 60.0 AS decimal(9,4)),
           TicketHours = CAST(SUM(SUM(x.Minutes)) OVER (PARTITION BY t.TicketId) / 60.0 AS decimal(9,4)),
           TopBand = ROW_NUMBER() OVER (PARTITION BY t.TicketId ORDER BY b.Multiplier DESC, x.ChargeRate DESC, x.RateBand),
           FirstWork = MIN(x.WorkStart)
    INTO #ooh
    FROM #entries x
    JOIN #tickets t ON t.TicketId = x.TicketId
    LEFT JOIN dbo.RateBand b ON b.Band = x.RateBand
    WHERE x.IsOoh = 1
    GROUP BY t.TicketId, t.TicketRef, t.Title, t.Instance, x.RateBand, x.ChargeRate, b.Description, b.Multiplier;

    DECLARE @Remaining decimal(9,4) = CASE WHEN @Included - @Used > 0 THEN @Included - @Used ELSE 0 END;
    DECLARE @UsedNow decimal(9,4) = 0;
    DECLARE @TicketId int, @Ref varchar(20), @Title nvarchar(200), @Inst nvarchar(128), @Bh decimal(9,4), @Ooh decimal(9,4);
    DECLARE @BhRate decimal(9,2), @OohRate decimal(9,2);
    DECLARE @TicketHours decimal(9,4), @Covered decimal(9,4), @Charged decimal(9,4), @Label nvarchar(400);
    DECLARE @FirstWork datetime2(0), @FromPack decimal(9,4), @PackRefs nvarchar(400), @Billed decimal(9,4);

    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT TicketId, TicketRef, Title, Instance, BhHours, BhRate, FirstWork
        FROM #tickets ORDER BY FirstWork, TicketId;
    OPEN c;
    FETCH NEXT FROM c INTO @TicketId, @Ref, @Title, @Inst, @Bh, @BhRate, @FirstWork;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @Label = @Ref + N' ' + LEFT(@Title, 120) + ISNULL(N' (' + @Inst + N')', N'');
        IF @Bh > 0
        BEGIN
            IF @Strict = 1
            BEGIN
                SET @TicketHours = CASE WHEN @Bh < @Min THEN @Min ELSE @Bh END;
                SET @Covered = CASE WHEN @TicketHours < @Remaining THEN @TicketHours ELSE @Remaining END;
                SET @Charged = @TicketHours - @Covered;
            END
            ELSE
            BEGIN
                SET @Covered = CASE WHEN @Bh < @Remaining THEN @Bh ELSE @Remaining END;
                SET @Charged = CASE WHEN @Bh - @Covered <= 0 THEN 0
                                    WHEN @Bh - @Covered > @Min - @Covered THEN @Bh - @Covered
                                    ELSE @Min - @Covered END;
            END
            SET @Remaining = @Remaining - @Covered;
            SET @UsedNow = @UsedNow + @Covered;
            -- chargeable time comes out of pre-paid hours first
            SELECT @FromPack = 0, @PackRefs = NULL;
            IF ROUND(@Charged, 2) > 0
                EXEC dbo.usp_Prepaid_Draw @AgreementId = @AgreementId, @OnDate = @FirstWork, @Hours = @Charged,
                     @InvoiceId = @InvoiceId, @BillingCycleId = @BillingCycleId, @TicketId = @TicketId, @Covered = @FromPack OUTPUT, @Refs = @PackRefs OUTPUT;
            SET @Billed = @Charged - @FromPack;
            IF ROUND(@FromPack, 2) > 0
                INSERT dbo.InvoiceLine (InvoiceId, LineType, BillingCycleId, TicketId, Description, Quantity, UnitPrice, Amount)
                VALUES (@InvoiceId, 'PrepaidDrawn', @BillingCycleId, @TicketId,
                        N'Business-hours support from pre-paid hours: ' + @Label + N' (' + @PackRefs + N')'
                        + CASE WHEN ROUND(@Billed, 2) <= 0 AND ROUND(@Charged, 2) > ROUND(@Bh - @Covered, 2) THEN N', 1 h minimum charge applied' ELSE N'' END,
                        ROUND(@FromPack, 2), 0, 0);
            IF ROUND(@Billed, 2) > 0
                INSERT dbo.InvoiceLine (InvoiceId, LineType, BillingCycleId, TicketId, Description, Quantity, UnitPrice, Amount)
                VALUES (@InvoiceId, 'BusinessHours', @BillingCycleId, @TicketId,
                        N'Additional business-hours support: ' + @Label + N' - ' + FORMAT(@Bh, 'N2') + N' h worked'
                        + CASE WHEN @Covered > 0 THEN N', ' + FORMAT(@Covered, 'N2') + N' h from included hours' ELSE N'' END
                        + CASE WHEN @FromPack > 0 THEN N', ' + FORMAT(@FromPack, 'N2') + N' h from pre-paid hours' ELSE N'' END
                        + CASE WHEN ROUND(@Charged, 2) > ROUND(@Bh - @Covered, 2) THEN N', 1 h minimum charge applied' ELSE N'' END,
                        ROUND(@Billed, 2), @BhRate, ROUND(ROUND(@Billed, 2) * @BhRate, 2));
        END
        FETCH NEXT FROM c INTO @TicketId, @Ref, @Title, @Inst, @Bh, @BhRate, @FirstWork;
    END
    CLOSE c; DEALLOCATE c;

    /* Out-of-hours support: never from included or pre-paid hours, and one line per band so an
       evening hour is not billed at the Sunday rate.

       The minimum charge is one per ticket, not one per band - ten minutes on a Saturday and ten
       on a Sunday is one chargeable hour, not two. Where a ticket is under the minimum it becomes
       a single line at the highest band it touched, which is the band the top-up is owed at. */
    INSERT dbo.InvoiceLine (InvoiceId, LineType, BillingCycleId, TicketId, RateType, Description, Quantity, UnitPrice, Amount)
    SELECT @InvoiceId, 'OutOfHours', @BillingCycleId, o.TicketId, o.RateBand,
           N'Out-of-hours support (' + ISNULL(o.BandName, N'out of hours') + N'): ' + o.Label
           + N' - ' + FORMAT(o.TicketHours, 'N2') + N' h worked'
           + CASE WHEN o.TicketHours < @Min THEN N', ' + FORMAT(@Min, 'N2') + N' h minimum charge applied' ELSE N'' END,
           ROUND(@Min, 2), o.ChargeRate, ROUND(ROUND(@Min, 2) * o.ChargeRate, 2)
    FROM #ooh o
    WHERE o.TicketHours < @Min AND o.TopBand = 1;

    INSERT dbo.InvoiceLine (InvoiceId, LineType, BillingCycleId, TicketId, RateType, Description, Quantity, UnitPrice, Amount)
    SELECT @InvoiceId, 'OutOfHours', @BillingCycleId, o.TicketId, o.RateBand,
           N'Out-of-hours support (' + ISNULL(o.BandName, N'out of hours') + N'): ' + o.Label
           + N' - ' + FORMAT(o.Hours, 'N2') + N' h',
           ROUND(o.Hours, 2), o.ChargeRate, ROUND(ROUND(o.Hours, 2) * o.ChargeRate, 2)
    FROM #ooh o
    WHERE o.TicketHours >= @Min
    ORDER BY o.FirstWork, o.TicketId, o.Multiplier, o.RateBand;

    IF EXISTS (SELECT 1 FROM #tickets)
        INSERT dbo.InvoiceLine (InvoiceId, LineType, BillingCycleId, Description, Quantity, UnitPrice, Amount)
        VALUES (@InvoiceId, 'Info', @BillingCycleId,
                N'Included support hours used for ' + @Period + N': ' + FORMAT(@Used + @UsedNow, 'N2') + N' of ' + FORMAT(@Included, 'N2') + N' (unused hours do not roll over)',
                0, 0, 0);

    -- pre-paid hours left, when this invoice took some
    IF EXISTS (SELECT 1 FROM dbo.PrepaidUsage WHERE InvoiceId = @InvoiceId AND BillingCycleId = @BillingCycleId)
        INSERT dbo.InvoiceLine (InvoiceId, LineType, BillingCycleId, Description, Quantity, UnitPrice, Amount)
        SELECT @InvoiceId, 'Info', @BillingCycleId,
               N'Pre-paid hours left: ' + STRING_AGG(PackageRef + N' ' + FORMAT(Remaining, 'N2') + N' h'
                                                    + ISNULL(N' (use by ' + CONVERT(nvarchar(11), ExpiresOn, 106) + N')', N''), N'; ')
                                          WITHIN GROUP (ORDER BY PackageId),
               0, 0, 0
        FROM dbo.fn_PrepaidPackages(@AgreementId, @End)
        WHERE PackageId IN (SELECT PackageId FROM dbo.PrepaidUsage WHERE InvoiceId = @InvoiceId);

    UPDATE dbo.TimeEntry SET InvoiceId = @InvoiceId WHERE TimeEntryId IN (SELECT TimeEntryId FROM #entries);
    UPDATE dbo.BillingCycle SET IncludedHoursUsed = IncludedHoursUsed + ROUND(@UsedNow, 2), ArrearsProcessedAt = SYSDATETIME() WHERE BillingCycleId = @BillingCycleId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_Recalculate
    @InvoiceId int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @VatRate decimal(5,2) = CASE WHEN dbo.fn_Setting('VatRegistered') = N'1' THEN ISNULL(TRY_CONVERT(decimal(5,2), dbo.fn_Setting('VatRatePct')), 20) ELSE 0 END;
    UPDATE i SET SubTotal = x.SubTotal, VatRatePct = @VatRate, VatAmount = ROUND(x.SubTotal * @VatRate / 100, 2),
                 Total = x.SubTotal + ROUND(x.SubTotal * @VatRate / 100, 2)
    FROM dbo.Invoice i
    CROSS APPLY (SELECT SubTotal = ISNULL(SUM(Amount), 0) FROM dbo.InvoiceLine l WHERE l.InvoiceId = i.InvoiceId) x
    WHERE i.InvoiceId = @InvoiceId AND i.Status = 'Draft';
END
GO

/* Creates billing cycles and DRAFT invoices due up to @AsOfDate. Run daily (the scheduled task does this).
   Each cycle's invoice = monthly fees for that cycle (in advance) + additional support from earlier cycles (in arrears).
   After an agreement ends, its final additional support is invoiced on its own. */
CREATE OR ALTER PROCEDURE dbo.usp_Billing_Run
    @AsOfDate date = NULL,
    @Client   nvarchar(200) = NULL   -- client name (everything they have), or one agreement / engagement ref. NULL = everybody
AS
BEGIN
    SET NOCOUNT ON;
    SET @AsOfDate = ISNULL(@AsOfDate, CAST(dbo.fn_UkNow() AS date));
    DECLARE @OnlyClient int = NULL, @OnlyEng int = NULL;
    IF @Client IS NOT NULL
    BEGIN
        SET @OnlyClient = dbo.fn_ClientId(@Client);
        IF NOT EXISTS (SELECT 1 FROM dbo.Client WHERE ClientName = @Client) SET @OnlyEng = dbo.fn_EngagementId(@Client);
        IF @OnlyClient IS NULL AND @OnlyEng IS NULL
        BEGIN RAISERROR(N'Client, agreement or engagement "%s" not found.', 16, 1, @Client); RETURN; END
    END
    DECLARE @Ags TABLE (AgreementId int PRIMARY KEY);
    INSERT @Ags SELECT a.AgreementId FROM dbo.Agreement a
    WHERE (@OnlyEng IS NULL OR a.EngagementId = @OnlyEng) AND (@OnlyClient IS NULL OR a.ClientId = @OnlyClient);
    -- Step 4 bills the work that is not on a recurring agreement. What keeps the money right here
    -- is not "step 4 is for consultancy" - it is that @Ags and @Engs are DISJOINT. An engagement
    -- in both would have its cycle fees invoiced by step 2 and the same time invoiced all over
    -- again by step 4. Asking whether an Agreement row exists makes them disjoint by construction;
    -- asking the engagement's type made it true only by a coincidence of the data, with nothing
    -- enforcing it. It also stops the type deciding money, which is the point of this group: a
    -- fourth kind of work sold tomorrow is billed by how it is billed, not by what it is called.
    --
    -- Note what this does NOT fix. An engagement billed by 'AgreementCycle' with no Agreement row
    -- is invoiced by nobody either way: step 2 never sees it, and step 4's branches only cover
    -- DayRate, Hourly, FixedPrice and PerInstance, so it falls through in silence. The membership
    -- test does not make that loud. usp_Dashboard does, and nothing else does: no form offers
    -- 'AgreementCycle' as a billing mode, so the shape can only be made by hand, and the procedure
    -- does not refuse it yet.
    DECLARE @Engs TABLE (EngagementId int PRIMARY KEY);
    INSERT @Engs SELECT e.EngagementId FROM dbo.Engagement e
    WHERE NOT EXISTS (SELECT 1 FROM dbo.Agreement a WHERE a.EngagementId = e.EngagementId)
      AND e.Status <> 'Cancelled'
      AND (@OnlyEng IS NULL OR e.EngagementId = @OnlyEng) AND (@OnlyClient IS NULL OR e.ClientId = @OnlyClient);
    DECLARE @Created TABLE (InvoiceId int);
    DECLARE @AgreementId int, @Start date, @End date, @n int, @cs date, @ce date, @pl int, @EngId int;

    -- 1. billing cycles
    DECLARE a CURSOR LOCAL FAST_FORWARD FOR SELECT AgreementId, StartDate, EndDate FROM dbo.Agreement
        WHERE StartDate <= @AsOfDate AND AgreementId IN (SELECT AgreementId FROM @Ags);
    OPEN a;
    FETCH NEXT FROM a INTO @AgreementId, @Start, @End;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @n = 1;
        WHILE dbo.fn_CycleStart(@Start, @n) <= @AsOfDate AND (@End IS NULL OR dbo.fn_CycleStart(@Start, @n) <= @End)
        BEGIN
            SET @cs = dbo.fn_CycleStart(@Start, @n);
            SET @ce = DATEADD(day, -1, dbo.fn_CycleStart(@Start, @n + 1));
            IF @End < @ce SET @ce = @End;
            IF NOT EXISTS (SELECT 1 FROM dbo.BillingCycle WHERE AgreementId = @AgreementId AND CycleNumber = @n)
            BEGIN
                SET @pl = dbo.fn_PriceListIdOn(@AgreementId, @cs);
                INSERT dbo.BillingCycle (AgreementId, CycleNumber, StartDate, EndDate, PriceListId, IncludedHours)
                SELECT @AgreementId, @n, @cs, @ce, @pl, IncludedHoursPerCycle FROM dbo.PriceList WHERE PriceListId = @pl;
            END
            ELSE
                UPDATE dbo.BillingCycle SET EndDate = @ce WHERE AgreementId = @AgreementId AND CycleNumber = @n AND EndDate <> @ce;  -- notice shortened it
            SET @n = @n + 1;
        END
        FETCH NEXT FROM a INTO @AgreementId, @Start, @End;
    END
    CLOSE a; DEALLOCATE a;

    -- 2. one invoice per cycle start: fees in advance + outstanding arrears from earlier cycles
    DECLARE @CycleId int, @InvoiceId int, @PrevId int, @CycleNo int;
    DECLARE cyc CURSOR LOCAL FAST_FORWARD FOR
        SELECT BillingCycleId, AgreementId, CycleNumber, StartDate, EndDate FROM dbo.BillingCycle
        WHERE FeeInvoiceId IS NULL AND StartDate <= @AsOfDate AND AgreementId IN (SELECT AgreementId FROM @Ags) ORDER BY AgreementId, CycleNumber;
    OPEN cyc;
    FETCH NEXT FROM cyc INTO @CycleId, @AgreementId, @CycleNo, @cs, @ce;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRAN;
        SET @EngId = (SELECT EngagementId FROM dbo.Agreement WHERE AgreementId = @AgreementId);
        EXEC dbo.usp_Invoice_New @EngagementId = @EngId, @InvoiceDate = @cs, @InvoiceId = @InvoiceId OUTPUT;

        INSERT dbo.InvoiceLine (InvoiceId, LineType, BillingCycleId, InstanceId, Description, Quantity, UnitPrice, Amount)
        SELECT @InvoiceId, 'MonthlyFee', @CycleId, f.InstanceId,
               -- 2.10.0: was the literal 'Molehill Watch SQL Server support'. Taken from the
               -- engagement's own service now, which for a monitoring agreement is that exact
               -- string, so every invoice this has ever produced is reproduced byte for byte.
               ISNULL((SELECT sv.Name FROM dbo.Engagement e JOIN dbo.Service sv ON sv.ServiceId = e.ServiceId
                       WHERE e.EngagementId = @EngId), N'Molehill Watch SQL Server support')
               + N', ' + CONVERT(nvarchar(11), @cs, 106) + N' - ' + CONVERT(nvarchar(11), @ce, 106) + N': '
               + f.InstanceName + N' (' + f.PricingBasis + CASE WHEN f.Environment = 'NonProduction' THEN ', non-production' ELSE '' END + N')',
               1, f.MonthlyFee, f.MonthlyFee
        FROM dbo.fn_AgreementFees(@AgreementId, @cs) f
        ORDER BY f.MonthlyFee DESC, f.InstanceName;

        -- pre-paid hours bought since the last invoice go on this one
        INSERT dbo.InvoiceLine (InvoiceId, LineType, Description, Quantity, UnitPrice, Amount)
        SELECT @InvoiceId, 'PrepaidPurchase', dbo.fn_PrepaidLine(p.PackageId), p.Hours, p.HourlyRate, p.Price
        FROM dbo.PrepaidPackage p
        WHERE p.AgreementId = @AgreementId AND p.InvoiceId IS NULL AND p.Status = 'Active'
          AND p.BillingMethod = 'NextCycle' AND p.PurchasedOn <= @cs
        ORDER BY p.PackageId;

        UPDATE dbo.PrepaidPackage SET InvoiceId = @InvoiceId
        WHERE AgreementId = @AgreementId AND InvoiceId IS NULL AND Status = 'Active'
          AND BillingMethod = 'NextCycle' AND PurchasedOn <= @cs;

        DECLARE prev CURSOR LOCAL FAST_FORWARD FOR
            SELECT BillingCycleId FROM dbo.BillingCycle bc
            WHERE bc.AgreementId = @AgreementId AND bc.CycleNumber < @CycleNo
              AND (bc.ArrearsProcessedAt IS NULL
                   OR EXISTS (SELECT 1 FROM dbo.TimeEntry e JOIN dbo.Ticket t ON t.TicketId = e.TicketId
                              JOIN dbo.Agreement ta ON ta.EngagementId = t.EngagementId AND ta.AgreementId = bc.AgreementId
                              WHERE t.WorkType <> 'Project' AND e.IsBillable = 1 AND e.InvoiceId IS NULL
                                AND CAST(e.WorkStart AS date) BETWEEN bc.StartDate AND bc.EndDate))
            ORDER BY bc.CycleNumber;
        OPEN prev;
        FETCH NEXT FROM prev INTO @PrevId;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC dbo.usp_Invoice_AddArrears @InvoiceId = @InvoiceId, @BillingCycleId = @PrevId;
            FETCH NEXT FROM prev INTO @PrevId;
        END
        CLOSE prev; DEALLOCATE prev;

        IF NOT EXISTS (SELECT 1 FROM dbo.InvoiceLine WHERE InvoiceId = @InvoiceId)
        BEGIN
            -- nothing covered at the cycle start and nothing owed: no invoice (the cycle is looked at again next run)
            DELETE dbo.Invoice WHERE InvoiceId = @InvoiceId;
            COMMIT;
            DECLARE @NoFeeMsg nvarchar(400) = N'No invoice for ' + (SELECT AgreementRef FROM dbo.Agreement WHERE AgreementId = @AgreementId)
                + N' cycle ' + CONVERT(nvarchar(10), @CycleNo) + N' (' + CONVERT(nvarchar(11), @cs, 106)
                + N'): no instances were covered at the cycle start. Check the instances'' Covered from dates.';
            IF @cs >= DATEADD(day, -35, @AsOfDate) PRINT @NoFeeMsg;   -- only nag about recent cycles
            FETCH NEXT FROM cyc INTO @CycleId, @AgreementId, @CycleNo, @cs, @ce;
            CONTINUE;
        END
        UPDATE dbo.BillingCycle SET FeeInvoiceId = @InvoiceId WHERE BillingCycleId = @CycleId;
        EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
        COMMIT;
        INSERT @Created VALUES (@InvoiceId);
        FETCH NEXT FROM cyc INTO @CycleId, @AgreementId, @CycleNo, @cs, @ce;
    END
    CLOSE cyc; DEALLOCATE cyc;

    -- 3. finished cycles still holding unbilled support (final cycle of an ended agreement, or late time entries)
    DECLARE fin CURSOR LOCAL FAST_FORWARD FOR
        SELECT bc.BillingCycleId, bc.AgreementId, bc.EndDate FROM dbo.BillingCycle bc
        WHERE bc.EndDate < @AsOfDate AND bc.AgreementId IN (SELECT AgreementId FROM @Ags)
          AND (bc.ArrearsProcessedAt IS NULL
               OR EXISTS (SELECT 1 FROM dbo.TimeEntry e JOIN dbo.Ticket t ON t.TicketId = e.TicketId
                          JOIN dbo.Agreement ta ON ta.EngagementId = t.EngagementId AND ta.AgreementId = bc.AgreementId
                          WHERE t.WorkType <> 'Project' AND e.IsBillable = 1 AND e.InvoiceId IS NULL
                            AND CAST(e.WorkStart AS date) BETWEEN bc.StartDate AND bc.EndDate))
        ORDER BY bc.AgreementId, bc.CycleNumber;
    OPEN fin;
    FETCH NEXT FROM fin INTO @CycleId, @AgreementId, @ce;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF EXISTS (SELECT 1 FROM dbo.TimeEntry e JOIN dbo.Ticket t ON t.TicketId = e.TicketId
                   JOIN dbo.Agreement ta ON ta.EngagementId = t.EngagementId AND ta.AgreementId = @AgreementId
                   JOIN dbo.BillingCycle bc ON bc.BillingCycleId = @CycleId
                   WHERE t.WorkType <> 'Project' AND e.IsBillable = 1 AND e.InvoiceId IS NULL
                     AND CAST(e.WorkStart AS date) BETWEEN bc.StartDate AND bc.EndDate)
        BEGIN
            BEGIN TRAN;
            SET @cs = DATEADD(day, 1, @ce);
            SET @EngId = (SELECT EngagementId FROM dbo.Agreement WHERE AgreementId = @AgreementId);
        EXEC dbo.usp_Invoice_New @EngagementId = @EngId, @InvoiceDate = @cs, @InvoiceId = @InvoiceId OUTPUT;
            EXEC dbo.usp_Invoice_AddArrears @InvoiceId = @InvoiceId, @BillingCycleId = @CycleId;
            EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
            COMMIT;
            INSERT @Created VALUES (@InvoiceId);
        END
        ELSE
            UPDATE dbo.BillingCycle SET ArrearsProcessedAt = SYSDATETIME() WHERE BillingCycleId = @CycleId;
        FETCH NEXT FROM fin INTO @CycleId, @AgreementId, @ce;
    END
    CLOSE fin; DEALLOCATE fin;

    /*-------------------------------------------------------------------------
      4. consultancy engagements: time invoiced in arrears at the end of each
         billing period - a fortnight from the engagement's start date unless
         ConsultancyBillingDays says otherwise - or as soon as the work is
         marked complete; fixed and per-instance prices are invoiced on completion.
    -------------------------------------------------------------------------*/
    DECLARE @Eid int, @Mode varchar(20), @Fixed decimal(10,2), @EStatus varchar(15), @EComp date,
            @ERef varchar(30), @EName nvarchar(200), @EStart date, @Period int,
            @PEnd date, @PStart date, @IDate date, @FpDays nvarchar(20),
            @Units int, @FirstU decimal(10,2), @ExtraU decimal(10,2), @Cap decimal(10,2), @UnitTot decimal(10,2);
    DECLARE con CURSOR LOCAL FAST_FORWARD FOR
        SELECT e.EngagementId, e.BillingMode, e.FixedPrice, e.Status, e.CompletedOn, e.EngagementRef, e.Name,
               ISNULL(e.StartDate, (SELECT MIN(CAST(te.WorkStart AS date)) FROM dbo.TimeEntry te WHERE te.EngagementId = e.EngagementId)),
               e.UnitCount, e.FirstUnitPrice, e.ExtraUnitPrice, e.PriceCap, e.UnitTotal
        FROM dbo.Engagement e WHERE e.EngagementId IN (SELECT EngagementId FROM @Engs) ORDER BY e.EngagementRef;
    OPEN con;
    FETCH NEXT FROM con INTO @Eid, @Mode, @Fixed, @EStatus, @EComp, @ERef, @EName, @EStart,
                             @Units, @FirstU, @ExtraU, @Cap, @UnitTot;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @Mode IN ('DayRate', 'Hourly') AND @EStart IS NOT NULL
        BEGIN
            DECLARE @EDays int = dbo.fn_EngagementBillingDays(@Eid);
            DECLARE per CURSOR LOCAL FAST_FORWARD FOR
                SELECT DISTINCT dbo.fn_ConsultancyPeriod(@EStart, CAST(te.WorkStart AS date), @EDays) FROM dbo.TimeEntry te
                WHERE te.EngagementId = @Eid AND te.IsBillable = 1 AND te.InvoiceId IS NULL ORDER BY 1;
            OPEN per;
            FETCH NEXT FROM per INTO @Period;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                SET @PStart = dbo.fn_ConsultancyPeriodStart(@EStart, @Period, @EDays);
                SET @PEnd = DATEADD(day, -1, dbo.fn_ConsultancyPeriodStart(@EStart, @Period + 1, @EDays));
                IF @PEnd <= @AsOfDate OR @EStatus = 'Completed'
                BEGIN
                    SET @IDate = CASE WHEN @PEnd <= @AsOfDate THEN @PEnd ELSE ISNULL(@EComp, @AsOfDate) END;
                    BEGIN TRAN;
                    EXEC dbo.usp_Invoice_New @EngagementId = @Eid, @InvoiceDate = @IDate, @InvoiceId = @InvoiceId OUTPUT;

                    INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, WorkDate, RateType, Description, Quantity, UnitPrice, Amount)
                    SELECT @InvoiceId, 'Consultancy', @Eid, w.WorkDate, w.RateType,
                           CONVERT(nvarchar(11), w.WorkDate, 106) + N' - ' + w.WorkDone
                           + CASE WHEN dbo.fn_IsOutOfHoursRate(w.RateType) = 1 THEN N' (out of hours)' ELSE N'' END,
                           w.Quantity, w.UnitPrice, CAST(w.Quantity * w.UnitPrice AS decimal(10,2))
                    FROM dbo.fn_ConsultancyWork(@Eid, 1) w
                    WHERE dbo.fn_ConsultancyPeriod(@EStart, w.WorkDate, @EDays) = @Period
                    ORDER BY w.WorkDate, w.RateType;

                    INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
                    VALUES (@InvoiceId, 'Info', @Eid, N'Work done ' + CONVERT(nvarchar(11), @PStart, 106) + N' - '
                            + CONVERT(nvarchar(11), @PEnd, 106) + N' (' + @EName + N')', 0, 0, 0);

                    UPDATE dbo.TimeEntry SET InvoiceId = @InvoiceId
                    WHERE EngagementId = @Eid AND IsBillable = 1 AND InvoiceId IS NULL
                      AND dbo.fn_ConsultancyPeriod(@EStart, CAST(WorkStart AS date), @EDays) = @Period;

                    EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
                    COMMIT;
                    INSERT @Created VALUES (@InvoiceId);
                END
                FETCH NEXT FROM per INTO @Period;
            END
            CLOSE per; DEALLOCATE per;
        END
        ELSE IF @Mode IN ('FixedPrice', 'PerInstance') AND @EStatus = 'Completed'
             AND NOT EXISTS (SELECT 1 FROM dbo.Invoice i JOIN dbo.InvoiceLine l ON l.InvoiceId = i.InvoiceId
                             WHERE i.EngagementId = @Eid AND l.LineType = 'FixedFee' AND i.Status <> 'Void')
        BEGIN
            SET @IDate = ISNULL(@EComp, @AsOfDate);
            BEGIN TRAN;
            EXEC dbo.usp_Invoice_New @EngagementId = @Eid, @InvoiceDate = @IDate, @InvoiceId = @InvoiceId OUTPUT;
            IF @Mode = 'FixedPrice'
                INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
                VALUES (@InvoiceId, 'FixedFee', @Eid, @EName + N' - agreed fixed price, completed ' + CONVERT(nvarchar(11), @IDate, 106), 1, @Fixed, @Fixed);
            ELSE
            BEGIN
                /* Priced per instance, so the invoice shows how the figure was reached rather than
                   one total: the client can see what the estate cost them and what the cap saved. */
                DECLARE @Extras int = ISNULL(@Units, 1) - 1;
                DECLARE @Listed decimal(10,2) = @FirstU + ISNULL(@ExtraU, 0) * @Extras;
                INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
                VALUES (@InvoiceId, 'FixedFee', @Eid,
                        @EName + N' - first SQL Server instance, completed ' + CONVERT(nvarchar(11), @IDate, 106),
                        1, @FirstU, @FirstU);
                IF @Extras > 0 AND ISNULL(@ExtraU, 0) > 0
                    INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
                    VALUES (@InvoiceId, 'FixedFee', @Eid,
                            N'Each further instance reviewed (' + CONVERT(nvarchar(10), @Extras) + N' after the first)',
                            @Extras, @ExtraU, CAST(@Extras * @ExtraU AS decimal(10,2)));
                IF @Extras > 0 AND ISNULL(@ExtraU, 0) = 0
                    INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
                    VALUES (@InvoiceId, 'Info', @Eid,
                            CONVERT(nvarchar(10), @Extras) + N' further instance(s) reviewed, included in the price', 0, 0, 0);
                -- 'CapDiscount', never 'Adjustment': the credit reads negative adjustments on an
                -- engagement as credit it has already given, so a capped health check used to
                -- have its cap counted against the credit it had earned. See the 2.9.0 note above.
                IF @UnitTot < @Listed
                    INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
                    VALUES (@InvoiceId, 'CapDiscount', @Eid,
                            N'Estate price capped at ' + NCHAR(163) + FORMAT(@Cap, 'N2'),
                            1, @UnitTot - @Listed, @UnitTot - @Listed);
            END
            SET @FpDays = (SELECT FORMAT(ISNULL(SUM(w.Days), 0), 'N2') FROM dbo.fn_ConsultancyWork(@Eid, 1) w);
            IF @FpDays <> N'0.00'
                INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
                VALUES (@InvoiceId, 'Info', @Eid, N'Work done: ' + @FpDays + N' days, covered by the agreed price', 0, 0, 0);

            UPDATE dbo.TimeEntry SET InvoiceId = @InvoiceId WHERE EngagementId = @Eid AND IsBillable = 1 AND InvoiceId IS NULL;
            EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
            COMMIT;
            INSERT @Created VALUES (@InvoiceId);
        END
        FETCH NEXT FROM con INTO @Eid, @Mode, @Fixed, @EStatus, @EComp, @ERef, @EName, @EStart,
                                 @Units, @FirstU, @ExtraU, @Cap, @UnitTot;
    END
    CLOSE con; DEALLOCATE con;

    -- numbers follow the invoice date, whatever order the run raised them in
    IF EXISTS (SELECT 1 FROM @Created) EXEC dbo.usp_Invoice_Renumber @Quiet = 1;

    SELECT i.InvoiceNo, i.ClientName, Engagement = ISNULL(i.EngagementRef, N'(free-text)'), i.InvoiceDate, i.DueDate,
           i.SubTotal, i.VatAmount, i.Total, i.Status
    FROM @Created x JOIN dbo.vw_Invoice i ON i.InvoiceId = x.InvoiceId
    ORDER BY i.InvoiceDate, i.InvoiceNo;
END
GO

/*-----------------------------------------------------------------------------
  Invoice numbers run in invoice-date order. A billing run can raise invoices
  in any order (support cycles, then each engagement's periods), so once it has
  finished the drafts swap numbers between themselves until they read in date
  order.

  Only drafts move, and only into numbers other drafts already hold: nothing
  sent, paid or voided is touched, no number is invented, and a gap left by a
  deleted or voided invoice stays a gap for good.
-----------------------------------------------------------------------------*/
CREATE OR ALTER PROCEDURE dbo.usp_Invoice_Renumber
    @Year  int = NULL,     -- NULL = every year that has a draft invoice
    @Quiet bit = 0         -- 1 = say nothing (the billing run uses this)
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @Prefix varchar(10) = ISNULL(NULLIF(dbo.fn_Setting('InvoicePrefix'), N''), 'INV');
    DECLARE @Changed TABLE (InvoiceId int PRIMARY KEY, OldNo varchar(30), NewNo varchar(30), InvoiceDate date);

    DECLARE @y int;
    DECLARE yr CURSOR LOCAL FAST_FORWARD FOR
        SELECT DISTINCT YEAR(InvoiceDate) FROM dbo.Invoice
        WHERE Status = 'Draft' AND (@Year IS NULL OR YEAR(InvoiceDate) = @Year);
    OPEN yr;
    FETCH NEXT FROM yr INTO @y;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        DECLARE @Year4 char(4) = CONVERT(char(4), @y);

        IF OBJECT_ID(N'tempdb..#Map') IS NOT NULL DROP TABLE #Map;
        -- the numbers the drafts already hold, dealt back out in date order
        ;WITH d AS (SELECT InvoiceId, InvoiceNo, InvoiceDate,
                           Seq = TRY_CONVERT(int, RIGHT(InvoiceNo, 4)),
                           ByDate = ROW_NUMBER() OVER (ORDER BY InvoiceDate, InvoiceId)
                    FROM dbo.Invoice
                    WHERE Status = 'Draft' AND YEAR(InvoiceDate) = @y
                      AND InvoiceNo LIKE @Prefix + '-' + @Year4 + '-%'
                      AND TRY_CONVERT(int, RIGHT(InvoiceNo, 4)) IS NOT NULL),
              pool AS (SELECT Seq, ByNumber = ROW_NUMBER() OVER (ORDER BY Seq) FROM d)
        SELECT d.InvoiceId, OldNo = d.InvoiceNo, d.InvoiceDate,
               NewNo = @Prefix + '-' + @Year4 + '-' + RIGHT('0000' + CONVERT(varchar(10), p.Seq), 4)
        INTO #Map
        FROM d JOIN pool p ON p.ByNumber = d.ByDate;

        DELETE #Map WHERE OldNo = NewNo;
        IF EXISTS (SELECT 1 FROM #Map)
        BEGIN
            -- park them out of the way first, so swapping two numbers cannot clash
            UPDATE i SET InvoiceNo = 'RENUM-' + CONVERT(varchar(20), i.InvoiceId)
            FROM dbo.Invoice i JOIN #Map m ON m.InvoiceId = i.InvoiceId;
            UPDATE i SET InvoiceNo = m.NewNo
            FROM dbo.Invoice i JOIN #Map m ON m.InvoiceId = i.InvoiceId;
            INSERT @Changed SELECT InvoiceId, OldNo, NewNo, InvoiceDate FROM #Map;
        END
        DROP TABLE #Map;
        FETCH NEXT FROM yr INTO @y;
    END
    CLOSE yr; DEALLOCATE yr;

    IF @Quiet = 1 RETURN;
    IF NOT EXISTS (SELECT 1 FROM @Changed) PRINT N'Invoice numbers are already in date order.';
    SELECT Renumbered = OldNo, NowCalled = NewNo, InvoiceDate FROM @Changed ORDER BY InvoiceDate, NewNo;
END
GO

/*-----------------------------------------------------------------------------
  Invoices you type yourself: anything that is not a monitoring cycle or
  consultancy time - licences bought for a client, a one-off piece of work,
  expenses being re-charged.
-----------------------------------------------------------------------------*/
CREATE OR ALTER PROCEDURE dbo.usp_Invoice_Create
    @Client      nvarchar(200),
    @InvoiceDate date           = NULL,
    @Engagement  nvarchar(200)  = NULL,    -- optional: put it against a piece of work
    @Notes       nvarchar(1000) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ClientId int = dbo.fn_ClientId(@Client);
    IF @ClientId IS NULL BEGIN RAISERROR(N'Client "%s" not found.', 16, 1, @Client); RETURN; END
    DECLARE @Eid int = CASE WHEN @Engagement IS NOT NULL THEN dbo.fn_EngagementId(@Engagement) END;
    IF @Engagement IS NOT NULL AND @Eid IS NULL BEGIN RAISERROR(N'Engagement "%s" not found.', 16, 1, @Engagement); RETURN; END
    IF @Eid IS NOT NULL AND (SELECT ClientId FROM dbo.Engagement WHERE EngagementId = @Eid) <> @ClientId
    BEGIN RAISERROR(N'That engagement belongs to a different client.', 16, 1); RETURN; END

    SET @InvoiceDate = ISNULL(@InvoiceDate, CAST(dbo.fn_UkNow() AS date));
    DECLARE @InvoiceId int;
    EXEC dbo.usp_Invoice_New @EngagementId = @Eid, @ClientId = @ClientId, @InvoiceDate = @InvoiceDate, @InvoiceId = @InvoiceId OUTPUT;
    IF @Notes IS NOT NULL UPDATE dbo.Invoice SET Notes = @Notes WHERE InvoiceId = @InvoiceId;

    EXEC dbo.usp_Invoice_Renumber @Year = NULL, @Quiet = 1;   -- keep the numbering in date order
    DECLARE @No varchar(30) = (SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @InvoiceId);
    PRINT N'Draft invoice ' + @No + N' created. Add lines with usp_Invoice_AddLine, then send it with usp_Invoice_SetStatus.';
    SELECT InvoiceNo, InvoiceDate, DueDate, Total, Status FROM dbo.Invoice WHERE InvoiceId = @InvoiceId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_AddLine
    @InvoiceNo   varchar(30),
    @Description nvarchar(500),
    @Amount      decimal(10,2) = NULL,    -- a single amount, or give @Quantity and @UnitPrice
    @Quantity    decimal(9,2)  = NULL,
    @UnitPrice   decimal(9,2)  = NULL,
    @LineType    varchar(20)   = 'Other'  -- Other | Consultancy | Project | Adjustment | Info
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @InvoiceId int = (SELECT InvoiceId FROM dbo.Invoice WHERE InvoiceNo = @InvoiceNo AND Status = 'Draft');
    IF @InvoiceId IS NULL BEGIN RAISERROR(N'Draft invoice %s not found (only drafts can be changed - and draft numbers shift to stay in invoice-date order, so check the current one).', 16, 1, @InvoiceNo); RETURN; END
    IF @LineType NOT IN ('Other', 'Consultancy', 'Project', 'Adjustment', 'Info', 'FixedFee')
    BEGIN RAISERROR(N'@LineType must be Other, Consultancy, Project, FixedFee, Adjustment or Info.', 16, 1); RETURN; END
    IF @Amount IS NULL AND (@Quantity IS NULL OR @UnitPrice IS NULL)
    BEGIN RAISERROR(N'Give @Amount, or both @Quantity and @UnitPrice.', 16, 1); RETURN; END

    SET @Quantity  = ISNULL(@Quantity, 1);
    SET @UnitPrice = ISNULL(@UnitPrice, @Amount / NULLIF(@Quantity, 0));
    DECLARE @LineAmount decimal(10,2) = CASE WHEN @LineType = 'Info' THEN 0 ELSE CAST(@Quantity * @UnitPrice AS decimal(10,2)) END;

    INSERT dbo.InvoiceLine (InvoiceId, LineType, EngagementId, Description, Quantity, UnitPrice, Amount)
    SELECT @InvoiceId, @LineType, i.EngagementId, @Description, @Quantity, @UnitPrice, @LineAmount
    FROM dbo.Invoice i WHERE i.InvoiceId = @InvoiceId;

    EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
    SELECT l.InvoiceLineId, l.LineType, l.Description, l.Quantity, l.UnitPrice, l.Amount
    FROM dbo.InvoiceLine l WHERE l.InvoiceId = @InvoiceId ORDER BY l.InvoiceLineId;
    SELECT InvoiceNo, SubTotal, VatAmount, Total FROM dbo.Invoice WHERE InvoiceId = @InvoiceId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_RemoveLine
    @InvoiceLineId int
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @InvoiceId int = (SELECT l.InvoiceId FROM dbo.InvoiceLine l JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId
                              WHERE l.InvoiceLineId = @InvoiceLineId AND i.Status = 'Draft');
    IF @InvoiceId IS NULL BEGIN RAISERROR(N'Line %d not found on a draft invoice.', 16, 1, @InvoiceLineId); RETURN; END
    -- CapDiscount belongs in this list for the same reason as the rest: the billing run wrote it,
    -- it is part of how the estate was priced, and deleting it by hand would quietly charge the
    -- client the uncapped total. It only became removable at all when it stopped being an
    -- 'Adjustment', which the list has never covered.
    IF EXISTS (SELECT 1 FROM dbo.InvoiceLine WHERE InvoiceLineId = @InvoiceLineId
               AND LineType IN ('MonthlyFee', 'BusinessHours', 'OutOfHours', 'PrepaidDrawn', 'PrepaidPurchase', 'Consultancy', 'FixedFee', 'CapDiscount'))
    BEGIN RAISERROR(N'That line was produced by the billing run. Void the invoice instead, correct the time or fees, and run billing again.', 16, 1); RETURN; END
    DELETE dbo.InvoiceLine WHERE InvoiceLineId = @InvoiceLineId;
    EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
    SELECT InvoiceNo, SubTotal, VatAmount, Total FROM dbo.Invoice WHERE InvoiceId = @InvoiceId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_Show
    @InvoiceNo varchar(30)
AS
BEGIN
    SET NOCOUNT ON;
    IF NOT EXISTS (SELECT 1 FROM dbo.Invoice WHERE InvoiceNo = @InvoiceNo)
    BEGIN RAISERROR(N'Invoice %s not found.', 16, 1, @InvoiceNo); RETURN; END
    SELECT i.InvoiceNo, i.ClientName, Engagement = ISNULL(i.EngagementRef, N'(free-text)'), i.EngagementName,
           i.PurchaseOrder, i.InvoiceDate, i.DueDate, i.SubTotal, i.VatAmount, i.Total, i.Status, i.SentAt, i.PaidAt, i.Notes
    FROM dbo.vw_Invoice i WHERE i.InvoiceNo = @InvoiceNo;
    SELECT l.InvoiceLineId, l.LineType, l.WorkDate, l.Description, l.Quantity, l.UnitPrice, l.Amount
    FROM dbo.InvoiceLine l JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId
    WHERE i.InvoiceNo = @InvoiceNo ORDER BY l.InvoiceLineId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_Adjust
    @InvoiceNo   varchar(30),
    @Description nvarchar(500),
    @Amount      decimal(10,2)     -- negative for a credit
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @InvoiceId int = (SELECT InvoiceId FROM dbo.Invoice WHERE InvoiceNo = @InvoiceNo AND Status = 'Draft');
    IF @InvoiceId IS NULL BEGIN RAISERROR(N'Draft invoice %s not found (only drafts can be changed - and draft numbers shift to stay in invoice-date order, so check the current one).', 16, 1, @InvoiceNo); RETURN; END
    INSERT dbo.InvoiceLine (InvoiceId, LineType, Description, Quantity, UnitPrice, Amount) VALUES (@InvoiceId, 'Adjustment', @Description, 1, @Amount, @Amount);
    EXEC dbo.usp_Invoice_Recalculate @InvoiceId = @InvoiceId;
    SELECT InvoiceNo, SubTotal, VatAmount, Total FROM dbo.Invoice WHERE InvoiceId = @InvoiceId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_SetStatus
    @InvoiceNo  varchar(30),
    @Status     varchar(10),          -- Sent | Paid | Void
    @StatusDate date = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET @StatusDate = ISNULL(@StatusDate, CAST(dbo.fn_UkNow() AS date));
    DECLARE @InvoiceId int = (SELECT InvoiceId FROM dbo.Invoice WHERE InvoiceNo = @InvoiceNo);
    IF @InvoiceId IS NULL BEGIN RAISERROR(N'Invoice %s not found.', 16, 1, @InvoiceNo); RETURN; END

    IF @Status = 'Sent'
        UPDATE dbo.Invoice SET Status = 'Sent', SentAt = @StatusDate, InvoiceDate = @StatusDate,
               DueDate = DATEADD(day, ISNULL(TRY_CONVERT(int, dbo.fn_Setting('PaymentTermsDays')), 14), @StatusDate)
        WHERE InvoiceId = @InvoiceId AND Status = 'Draft';
    ELSE IF @Status = 'Paid'
    BEGIN
        UPDATE dbo.Invoice SET Status = 'Paid', PaidAt = @StatusDate WHERE InvoiceId = @InvoiceId AND Status IN ('Draft', 'Sent');
        -- lift a late-payment pause once nothing is overdue
        UPDATE a SET SupportPausedFrom = NULL
        FROM dbo.Agreement a
        WHERE a.ClientId = (SELECT ClientId FROM dbo.Invoice WHERE InvoiceId = @InvoiceId) AND a.SupportPausedFrom IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM dbo.Invoice i WHERE i.ClientId = a.ClientId AND i.Status = 'Sent' AND i.DueDate < @StatusDate);
    END
    ELSE IF @Status = 'Void'
    BEGIN
        -- a pre-paid package's own invoice: the package goes with it, unless its hours are already in use
        IF EXISTS (SELECT 1 FROM dbo.PrepaidPackage p JOIN dbo.PrepaidUsage u ON u.PackageId = p.PackageId WHERE p.InvoiceId = @InvoiceId)
        BEGIN
            DECLARE @UsedRef varchar(10) = (SELECT TOP (1) PackageRef FROM dbo.PrepaidPackage WHERE InvoiceId = @InvoiceId);
            RAISERROR(N'Hours from pre-paid package %s have been used, so its invoice cannot be voided. Credit the client with usp_Invoice_Adjust instead.', 16, 1, @UsedRef);
            RETURN;
        END
        UPDATE dbo.PrepaidPackage SET Status = 'Cancelled' WHERE InvoiceId = @InvoiceId AND Status = 'Active';
        IF @@ROWCOUNT > 0 PRINT N'The pre-paid hours package on this invoice is cancelled.';
        -- pre-paid hours this invoice took are given back
        DELETE dbo.PrepaidUsage WHERE InvoiceId = @InvoiceId;
        -- release time and cycles so a corrected invoice is produced on the next billing run
        UPDATE dbo.TimeEntry SET InvoiceId = NULL WHERE InvoiceId = @InvoiceId;
        UPDATE bc SET IncludedHoursUsed = 0, ArrearsProcessedAt = NULL
        FROM dbo.BillingCycle bc WHERE bc.BillingCycleId IN (SELECT BillingCycleId FROM dbo.InvoiceLine WHERE InvoiceId = @InvoiceId AND LineType IN ('BusinessHours', 'OutOfHours', 'Info', 'PrepaidDrawn'));
        UPDATE dbo.BillingCycle SET FeeInvoiceId = NULL WHERE FeeInvoiceId = @InvoiceId;
        UPDATE dbo.Invoice SET Status = 'Void', Notes = ISNULL(Notes + N' ', N'') + N'Voided ' + CONVERT(nvarchar(11), @StatusDate, 106) WHERE InvoiceId = @InvoiceId;
        PRINT N'Invoice voided. Run usp_Billing_Run to produce a replacement.';
    END
    ELSE BEGIN RAISERROR(N'@Status must be Sent, Paid or Void.', 16, 1); RETURN; END

    SELECT InvoiceNo, InvoiceDate, DueDate, Total, Status, SentAt, PaidAt FROM dbo.Invoice WHERE InvoiceId = @InvoiceId;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Agreement_PauseSupport
    @Client    nvarchar(200),
    @Pause     bit = 1,
    @PauseDate date = NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE dbo.Agreement SET SupportPausedFrom = CASE WHEN @Pause = 1 THEN ISNULL(@PauseDate, CAST(dbo.fn_UkNow() AS date)) END
    WHERE AgreementId = dbo.fn_AgreementId(@Client);
    PRINT CASE WHEN @Pause = 1 THEN N'Support paused for late payment.' ELSE N'Support resumed.' END;
END
GO

/*=============================================================================
  8. INVOICE DOCUMENT
=============================================================================*/
CREATE OR ALTER FUNCTION dbo.fn_Html (@s nvarchar(max))
RETURNS nvarchar(max)
AS
BEGIN
    RETURN REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(@s, N''), N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'), N'"', N'&quot;');
END
GO

-- The document you actually send. Same letterhead as an invoice, through fn_DocumentCss, because
-- a quote and an invoice go out on the same paper.
CREATE OR ALTER PROCEDURE dbo.usp_Quote_Html
    @Quote  varchar(20),
    @Html   nvarchar(max) = NULL OUTPUT,
    @Select bit = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @QuoteId int;
    SELECT @QuoteId = QuoteId FROM dbo.Quote WHERE QuoteRef = @Quote;
    IF @QuoteId IS NULL BEGIN RAISERROR(N'Quote %s not found.', 16, 1, @Quote); RETURN; END

    DECLARE @Name nvarchar(200) = dbo.fn_Html(dbo.fn_Setting('BusinessName'));
    DECLARE @Logo nvarchar(max) = NULLIF(dbo.fn_Setting('LogoDataUri'), N'');

    /*---------------------------------------------------------------- the lines */
    -- A quote with lines shows them; one with only a title and a price shows that as the single
    -- line, so the simple case still produces a document worth sending.
    DECLARE @Rows nvarchar(max) = (
        SELECT STRING_AGG(CONVERT(nvarchar(max),
                   N'<tr><td>' + dbo.fn_Html(l.Description) + N'</td>'
                 + N'<td class="num">' + ISNULL(FORMAT(l.Quantity, 'N2'), N'') + N'</td>'
                 + N'<td class="num">' + ISNULL(N'&#163;' + FORMAT(l.UnitPrice, 'N2'), N'') + N'</td>'
                 + N'<td class="num">' + ISNULL(N'&#163;' + FORMAT(l.Amount, 'N2'), N'') + N'</td></tr>'), N'')
               WITHIN GROUP (ORDER BY l.SortOrder, l.QuoteLineId)
        FROM dbo.QuoteLine l WHERE l.QuoteId = @QuoteId);

    IF @Rows IS NULL
        SELECT @Rows = N'<tr><td>' + dbo.fn_Html(q.Title) + N'</td><td class="num"></td><td class="num"></td>'
                     + N'<td class="num">' + ISNULL(N'&#163;' + FORMAT(q.Price, 'N2'), N'') + N'</td></tr>'
        FROM dbo.Quote q WHERE q.QuoteId = @QuoteId;

    -- the same statutory footer an invoice carries. A quote shows no VAT number, because it
    -- quotes a price excluding VAT rather than charging any.
    DECLARE @LegalHtml nvarchar(max) = dbo.fn_DocumentLegal(0);

    SELECT @Html = N'<!doctype html><html lang="en-GB"><head><meta charset="utf-8" /><title>Quote ' + q.QuoteRef
        + N'</title><style>' + dbo.fn_DocumentCss() + N'</style></head><body><div class="sheet">

<div class="top">
  <div>' + ISNULL(N'<img class="logo" alt="' + @Name + N'" src="' + @Logo + N'" />',
                  N'<div class="brandfont logo-text">' + @Name + N'<span style="color:var(--ink)">.</span></div>') + N'</div>
  <div class="biz">
    <div class="nm">' + @Name + N'</div>'
    + ISNULL(N'<div class="trading">' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessTradingName')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessContact')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessEmail')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessPhone')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessWebsite')), N'') + N'</div>', N'') + N'
  </div>
</div>
<div class="rule"></div>

<div class="head">
  <h1' + CASE WHEN q.Status = 'Declined' THEN N' class="void">NOT PROCEEDING' ELSE N'>Quote' END + N'</h1>
  <div class="meta">
    <div class="k">Quote no</div><div class="v">' + q.QuoteRef + N'</div>
    <div class="k">Date</div><div class="v">' + CONVERT(nvarchar(11), ISNULL(q.SentDate, CAST(q.CreatedAt AS date)), 106) + N'</div>'
    + ISNULL(N'<div class="k">Valid until</div><div class="due">' + CONVERT(nvarchar(11), q.ExpiresOn, 106) + N'</div>', N'') + N'
  </div>
</div>

<div class="parties">
  <div class="party">
    <div class="label">For</div>
    <div class="nm">' + dbo.fn_Html(c.ClientName) + N'</div>'
    + ISNULL(N'<div class="sub">For the attention of ' + (SELECT STRING_AGG(dbo.fn_Html(ct.FullName), N', ') WITHIN GROUP (ORDER BY ct.FullName)
                                                          FROM dbo.Contact ct WHERE ct.ClientId = c.ClientId AND ct.IsNamedContact = 1 AND ct.IsActive = 1) + N'</div>', N'')
    + ISNULL(N'<div class="sub">' + REPLACE(NULLIF(dbo.fn_Html(c.Address), N''), CHAR(10), N'<br />') + N'</div>', N'') + N'
  </div>
  <div class="party">
    <div class="label">From</div>
    <div class="nm">' + @Name + N'</div>'
    + ISNULL(N'<div class="sub">' + REPLACE(NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessAddress')), N''), CHAR(10), N'<br />') + N'</div>', N'') + N'
  </div>
  <div class="party forwhat">
    <div class="label">What for</div>
    <div class="v">' + dbo.fn_Html(q.Title) + N'</div>'
    + ISNULL(N'<div class="k">Estimated</div><div class="v">' + FORMAT(q.EstimatedHours, 'N2') + N' hours</div>', N'') + N'
  </div>
</div>'
    + ISNULL(N'
<h2>Scope<span class="dot">.</span></h2>
<p>' + REPLACE(dbo.fn_Html(NULLIF(q.Scope, N'')), CHAR(10), N'</p><p>') + N'</p>', N'') + N'

<table class="lines">
  <tr><th>Description</th><th class="num">Qty</th><th class="num">Rate</th><th class="num">Amount</th></tr>
  ' + ISNULL(@Rows, N'') + N'
</table>

<table class="totals">
  <tr class="grand"><td class="lbl">Total</td><td class="amt">' + ISNULL(N'&#163;' + FORMAT(q.Price, 'N2'), N'on application') + N'</td></tr>
  <tr class="vatnote"><td colspan="2">' + CASE WHEN dbo.fn_Setting('VatRegistered') = N'1'
        THEN N'Excludes VAT at ' + ISNULL(dbo.fn_Setting('VatRatePct'), N'20') + N'%'
        ELSE N'Not VAT registered, so no VAT is charged' END + N'</td></tr>
</table>

<div class="terms">
  <p><b>Fixed before the work starts.</b> This is what the work costs, not an estimate to be revised
  afterwards. If what you need turns out to be different, we will say so and re-quote rather than
  carry on and invoice you for more.</p>'
  + ISNULL(N'<p>Valid until <b>' + CONVERT(nvarchar(11), q.ExpiresOn, 106) + N'</b>.</p>', N'')
  + N'<p>Payment terms ' + ISNULL(dbo.fn_Setting('PaymentTermsDays'), N'14') + N' days from invoice.</p>
</div>

<div class="thanks">To accept, reply to this e-mail and we will agree a start date.</div>

<div class="foot">
  <div>' + @Name + N' &#183; Quote ' + q.QuoteRef + N'</div>
  <div>' + CONVERT(nvarchar(11), ISNULL(q.SentDate, CAST(q.CreatedAt AS date)), 106) + N'</div>
</div>'
+ @LegalHtml
+ N'
</div></body></html>'
    FROM dbo.Quote q JOIN dbo.Client c ON c.ClientId = q.ClientId
    WHERE q.QuoteId = @QuoteId;

    IF @Select = 1 SELECT QuoteRef = @Quote, Html = @Html;
END
GO

-- What a limited company has to say on the documents it sends: registered name, where it is
-- registered, its number, and the registered office. Each part prints only when it is set, and
-- the registered office is never guessed from the postal address, so a home address cannot end up
-- on an invoice or a quote by accident.
CREATE OR ALTER FUNCTION dbo.fn_DocumentLegal (@ShowVat bit)
RETURNS nvarchar(max)
AS
BEGIN
    DECLARE @CoNo nvarchar(60) = NULLIF(LTRIM(RTRIM(dbo.fn_Setting('BusinessCompanyNumber'))), N'');
    DECLARE @RegOffice nvarchar(500) = NULLIF(LTRIM(RTRIM(dbo.fn_Setting('BusinessRegisteredOffice'))), N'');
    DECLARE @VatNo nvarchar(60) = NULLIF(LTRIM(RTRIM(dbo.fn_Setting('BusinessVatNumber'))), N'');
    DECLARE @RegIn nvarchar(100) = ISNULL(NULLIF(dbo.fn_Setting('BusinessRegisteredIn'), N''), N'England and Wales');
    DECLARE @RegName nvarchar(200) = dbo.fn_Html(ISNULL(NULLIF(LTRIM(RTRIM(dbo.fn_Setting('BusinessRegisteredName'))), N''),
                                                        dbo.fn_Setting('BusinessName')));
    -- fn_Html returns '' rather than NULL, so each part is guarded on the setting itself
    DECLARE @Legal nvarchar(max) =
          CASE WHEN @CoNo IS NULL THEN N''
               ELSE @RegName + N' is a company registered in ' + dbo.fn_Html(@RegIn) + N', number ' + dbo.fn_Html(@CoNo) + N'.' END
        + CASE WHEN @RegOffice IS NULL THEN N''
               ELSE N' Registered office: ' + dbo.fn_Html(REPLACE(@RegOffice, CHAR(10), N', ')) + N'.' END
        + CASE WHEN @ShowVat = 1 AND @VatNo IS NOT NULL THEN N' VAT registration number ' + dbo.fn_Html(@VatNo) + N'.' ELSE N'' END;
    RETURN CASE WHEN @Legal = N'' THEN N'' ELSE N'<div class="legal">' + LTRIM(@Legal) + N'</div>' END;
END
GO

-- The letterhead both documents share. An invoice and a quote go out on the same paper, so the
-- brand lives in one place rather than being copied and then changed in only one of them.
CREATE OR ALTER FUNCTION dbo.fn_DocumentCss ()
RETURNS nvarchar(max)
AS
BEGIN
    RETURN N'
/* Molehill. dataServices - brand colours: #231F20, #44C8F5, white; titles in Krungthep where it is installed */
:root{--ink:#231F20;--cyan:#44C8F5;--muted:#6F6A69;--line:#E2DEDD;--tint:#F2FBFE}
*{box-sizing:border-box}
body{margin:0;background:#F4F2F1;color:var(--ink);font-family:"Segoe UI",Arial,Helvetica,sans-serif;font-size:13.5px;line-height:1.5}
.sheet{max-width:820px;margin:24px auto;background:#fff;padding:34px 40px 40px}
h1,h2,.brandfont{font-family:Krungthep,Bahnschrift,"Trebuchet MS","Segoe UI",Arial,sans-serif;font-weight:700;letter-spacing:.01em}
.top{display:flex;justify-content:space-between;align-items:flex-start;gap:24px}
.logo{max-width:230px;height:auto}
.logo-text{font-size:26px;color:var(--cyan)}
.biz{text-align:right;font-size:12.5px;color:var(--muted)}
.biz .nm{font-size:15px;color:var(--ink);font-weight:700}
.biz .trading{font-style:italic}
.rule{height:3px;background:var(--cyan);margin:18px 0 22px}
.head{display:flex;justify-content:space-between;align-items:flex-start;gap:24px;margin-bottom:26px}
h1{font-size:40px;line-height:1;margin:0;text-transform:uppercase}
h1.void{color:#B3302E}
.meta{display:grid;grid-template-columns:auto auto;gap:2px 14px;font-size:12.5px;text-align:right;justify-content:end}
.meta .k{color:var(--muted)}
.meta .v{font-weight:600}
.meta .due{color:var(--ink);font-weight:700}
.parties{display:flex;gap:40px;margin-bottom:22px}
.parties>div{flex:1}
.label{font-size:10.5px;letter-spacing:.14em;text-transform:uppercase;color:var(--muted);font-weight:700;margin-bottom:5px}
.party .nm{font-weight:700;font-size:15px}
.party .sub{color:var(--muted)}
.forwhat .k{font-size:10.5px;letter-spacing:.14em;text-transform:uppercase;color:var(--muted);margin-top:6px}
.forwhat .v{font-weight:600}
table.lines{width:100%;border-collapse:collapse;margin-top:6px}
table.lines th{background:var(--ink);color:#fff;text-align:left;padding:9px 11px;font-size:12px;letter-spacing:.06em;text-transform:uppercase}
table.lines td{padding:9px 11px;border-bottom:1px solid var(--line);vertical-align:top}
td.num,th.num{text-align:right;white-space:nowrap}
tr.note td{color:var(--muted);font-style:italic;background:var(--tint)}
.totals{margin-left:auto;margin-top:16px;width:330px;border-collapse:collapse}
.totals td{padding:6px 11px}
.totals .lbl{text-align:right;color:var(--muted)}
.totals .amt{text-align:right;font-weight:700;white-space:nowrap}
.totals .vatnote td{text-align:right;color:var(--muted);font-style:italic;font-size:12px;padding-top:0}
.grand td{background:var(--ink);color:#fff;font-size:17px;padding:12px 11px}
.grand .lbl{color:#fff;text-align:right}
h2{font-size:17px;color:var(--ink);margin:30px 0 10px}
h2 .dot{color:var(--cyan)}
.pay{background:var(--tint);border-left:4px solid var(--cyan);padding:14px 18px}
.pay p{margin:0 0 8px}
.pay table{border-collapse:collapse}
.pay td{padding:3px 0;vertical-align:top}
.pay .pk{color:var(--muted);padding-right:22px;white-space:nowrap}
.pay .pv{font-weight:700}
.pay .pfull{font-weight:600}
.terms{margin-top:18px;font-size:12.5px;color:var(--muted)}
.terms b{color:var(--ink)}
.thanks{margin-top:16px;font-weight:700;color:var(--ink)}
.thanks:after{content:"";display:block;width:54px;height:3px;background:var(--cyan);margin-top:6px}
.foot{margin-top:26px;padding-top:12px;border-top:1px solid var(--line);color:var(--muted);font-size:11.5px;display:flex;justify-content:space-between;gap:16px}
.legal{color:var(--muted);font-size:10.5px;margin-top:8px;line-height:1.45;max-width:78ch}
@page{size:A4;margin:14mm}
@media print{body{background:#fff}.sheet{margin:0;padding:0;max-width:none}.pay{break-inside:avoid}table.lines{break-inside:auto}tr{break-inside:avoid}}
';
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Invoice_Html
    @InvoiceNo varchar(30),
    @Html      nvarchar(max) = NULL OUTPUT,
    @Select    bit = 1
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @InvoiceId int, @EngagementId int, @EngType varchar(20);
    SELECT @InvoiceId = i.InvoiceId, @EngagementId = i.EngagementId, @EngType = e.EngagementType
    FROM dbo.Invoice i LEFT JOIN dbo.Engagement e ON e.EngagementId = i.EngagementId WHERE i.InvoiceNo = @InvoiceNo;
    IF @InvoiceId IS NULL BEGIN RAISERROR(N'Invoice %s not found.', 16, 1, @InvoiceNo); RETURN; END

    DECLARE @Vat bit = CASE WHEN (SELECT VatRatePct FROM dbo.Invoice WHERE InvoiceId = @InvoiceId) > 0 THEN 1 ELSE 0 END;
    DECLARE @Terms nvarchar(10) = ISNULL(dbo.fn_Setting('PaymentTermsDays'), N'14');

    /*---------------------------------------------------------------- the work */
    DECLARE @Rows nvarchar(max) = (
        SELECT STRING_AGG(CONVERT(nvarchar(max),
                   N'<tr' + CASE WHEN LineType IN ('Info', 'PrepaidDrawn') THEN N' class="note"' ELSE N'' END + N'><td>' + dbo.fn_Html(Description) + N'</td>'
                 + N'<td class="num">' + CASE WHEN LineType = 'Info' THEN N''
                        WHEN LineType IN ('BusinessHours', 'OutOfHours', 'PrepaidPurchase', 'PrepaidDrawn') THEN FORMAT(Quantity, 'N2')
                        WHEN LineType = 'Consultancy' THEN FORMAT(Quantity, 'N2')
                        ELSE FORMAT(Quantity, 'N2') END + N'</td>'
                 + N'<td class="num">' + CASE WHEN LineType = 'Info' THEN N''
                        WHEN LineType = 'PrepaidDrawn' THEN N'pre-paid'
                        ELSE N'&#163;' + FORMAT(UnitPrice, 'N2') END + N'</td>'
                 + N'<td class="num">' + CASE WHEN LineType = 'Info' THEN N'' ELSE N'&#163;' + FORMAT(Amount, 'N2') END + N'</td></tr>'), N'')
               WITHIN GROUP (ORDER BY CASE LineType WHEN 'MonthlyFee' THEN 1 WHEN 'Consultancy' THEN 2 WHEN 'FixedFee' THEN 3 WHEN 'PrepaidPurchase' THEN 4
                                                    WHEN 'BusinessHours' THEN 5 WHEN 'OutOfHours' THEN 6 WHEN 'PrepaidDrawn' THEN 7
                                                    WHEN 'Info' THEN 9 ELSE 8 END, InvoiceLineId)
        FROM dbo.InvoiceLine WHERE InvoiceId = @InvoiceId);

    /*------------------------------------------------- what the invoice is for */
    DECLARE @RefRows nvarchar(max) = ISNULL((
        SELECT N'<div class="k">' + CASE WHEN e.EngagementType = 'Monitoring' THEN N'Agreement' ELSE N'Engagement' END + N'</div>'
             + N'<div class="v">' + dbo.fn_Html(e.EngagementRef)
             + CASE WHEN e.EngagementType = 'Consultancy' THEN N' &#183; ' + dbo.fn_Html(e.Name) ELSE N'' END + N'</div>'
             + CASE WHEN NULLIF(LTRIM(RTRIM(e.PurchaseOrder)), N'') IS NULL THEN N''
                    ELSE N'<div class="k">Your reference</div><div class="v">' + dbo.fn_Html(e.PurchaseOrder) + N'</div>' END
        FROM dbo.Engagement e WHERE e.EngagementId = @EngagementId), N'');

    /*--------------------------------------------------------- payment details */
    DECLARE @Pay nvarchar(max) = REPLACE(ISNULL(NULLIF(dbo.fn_Setting('PaymentDetails'), N''), N''), CHAR(13), N'');
    DECLARE @PayRows nvarchar(max) = NULL;
    IF @Pay <> N''
    BEGIN
        ;WITH split AS (
            SELECT n = 1, rest = CONVERT(nvarchar(max), @Pay + CHAR(10)), line = CONVERT(nvarchar(max), NULL)
            UNION ALL
            SELECT n + 1, SUBSTRING(rest, CHARINDEX(CHAR(10), rest) + 1, 4000), LEFT(rest, CHARINDEX(CHAR(10), rest) - 1)
            FROM split WHERE CHARINDEX(CHAR(10), rest) > 0 AND n < 25)
        SELECT @PayRows = STRING_AGG(CONVERT(nvarchar(max),
                   CASE WHEN CHARINDEX(N':', line) > 0
                        THEN N'<tr><td class="pk">' + dbo.fn_Html(LTRIM(RTRIM(LEFT(line, CHARINDEX(N':', line) - 1)))) + N'</td>'
                           + N'<td class="pv">' + dbo.fn_Html(LTRIM(RTRIM(SUBSTRING(line, CHARINDEX(N':', line) + 1, 400)))) + N'</td></tr>'
                        ELSE N'<tr><td colspan="2" class="pfull">' + dbo.fn_Html(LTRIM(RTRIM(line))) + N'</td></tr>' END), N'')
               WITHIN GROUP (ORDER BY n)
        FROM split WHERE line IS NOT NULL AND LTRIM(RTRIM(line)) <> N''
        OPTION (MAXRECURSION 30);
    END
    SET @PayRows = ISNULL(@PayRows, N'') + N'<tr><td class="pk">Payment reference</td><td class="pv">' + dbo.fn_Html(@InvoiceNo) + N'</td></tr>';

    /*------------------------------------------------------------------ people */
    DECLARE @Logo nvarchar(max) = NULLIF(dbo.fn_Setting('LogoDataUri'), N'');
    DECLARE @Name nvarchar(200) = dbo.fn_Html(dbo.fn_Setting('BusinessName'));

    DECLARE @LegalHtml nvarchar(max) = dbo.fn_DocumentLegal(@Vat);

    SELECT @Html = N'<!doctype html><html lang="en-GB"><head><meta charset="utf-8" /><title>Invoice ' + i.InvoiceNo + N'</title><style>' + dbo.fn_DocumentCss() + N'
</style></head><body><div class="sheet">

<div class="top">
  <div>' + ISNULL(N'<img class="logo" alt="' + @Name + N'" src="' + @Logo + N'" />',
                  N'<div class="brandfont logo-text">' + @Name + N'<span style="color:var(--ink)">.</span></div>') + N'</div>
  <div class="biz">
    <div class="nm">' + @Name + N'</div>'
    + ISNULL(N'<div class="trading">' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessTradingName')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessContact')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessEmail')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessPhone')), N'') + N'</div>', N'')
    + ISNULL(N'<div>' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessWebsite')), N'') + N'</div>', N'') + N'
  </div>
</div>
<div class="rule"></div>

<div class="head">
  <h1' + CASE WHEN i.Status = 'Void' THEN N' class="void">VOID' ELSE N'>Invoice' END + N'</h1>
  <div class="meta">
    <div class="k">Invoice no</div><div class="v">' + i.InvoiceNo + N'</div>
    <div class="k">Date issued</div><div class="v">' + CONVERT(nvarchar(11), i.InvoiceDate, 106) + N'</div>
    <div class="k">Due date</div><div class="due">' + CONVERT(nvarchar(11), i.DueDate, 106) + N'</div>
  </div>
</div>

<div class="parties">
  <div class="party">
    <div class="label">Bill to</div>
    <div class="nm">' + dbo.fn_Html(c.ClientName) + N'</div>'
    + ISNULL(N'<div class="sub">For the attention of ' + (SELECT STRING_AGG(dbo.fn_Html(ct.FullName), N', ') WITHIN GROUP (ORDER BY ct.FullName)
                                                          FROM dbo.Contact ct WHERE ct.ClientId = c.ClientId AND ct.IsBillingContact = 1 AND ct.IsActive = 1) + N'</div>', N'')
    + ISNULL(N'<div class="sub">' + REPLACE(NULLIF(dbo.fn_Html(c.Address), N''), CHAR(10), N'<br />') + N'</div>', N'') + N'
  </div>
  <div class="party">
    <div class="label">From</div>
    <div class="nm">' + @Name + N'</div>'
    + ISNULL(N'<div class="sub">' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessTradingName')), N'') + N'</div>', N'')
    + ISNULL(N'<div class="sub">' + REPLACE(NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessAddress')), N''), CHAR(10), N'<br />') + N'</div>', N'') + N'
  </div>
  <div class="party forwhat">
    <div class="label">For</div>' + CASE WHEN @RefRows = N'' THEN N'<div class="v">Services provided</div>' ELSE @RefRows END + N'
  </div>
</div>

<table class="lines">
  <tr><th>Description</th><th class="num">Qty</th><th class="num">Rate</th><th class="num">Amount</th></tr>
  ' + ISNULL(@Rows, N'') + N'
</table>

<table class="totals">
  <tr><td class="lbl">Subtotal</td><td class="amt">&#163;' + FORMAT(i.SubTotal, 'N2') + N'</td></tr>'
  + CASE WHEN @Vat = 1 THEN N'<tr><td class="lbl">VAT at ' + FORMAT(i.VatRatePct, 'N0') + N'%</td><td class="amt">&#163;' + FORMAT(i.VatAmount, 'N2') + N'</td></tr>'
         ELSE N'<tr class="vatnote"><td colspan="2">Not VAT registered</td></tr>' END + N'
  <tr class="grand"><td class="lbl">Total due</td><td class="amt">&#163;' + FORMAT(i.Total, 'N2') + N'</td></tr>
</table>

<h2>Payment details<span class="dot">.</span></h2>
<div class="pay">
  <p>Please pay by bank transfer to:</p>
  <table>' + @PayRows + N'</table>
</div>

<div class="terms"><b>Terms:</b> Payment is due within ' + @Terms + N' days of the invoice date by bank transfer, quoting the invoice number as the reference.'
  + CASE WHEN @EngType = 'Monitoring' THEN N' Molehill Watch fees are invoiced in advance and additional support in arrears. Late payment may result in support being paused until payment is received.' ELSE N'' END
  + CASE WHEN @Vat = 0 THEN N' ' + @Name + N' is not currently VAT registered, so no VAT is charged.' ELSE N'' END + N'</div>
<div class="thanks">Thank you for your business.</div>

<div class="foot"><div>' + @Name
  + ISNULL(N' &#183; ' + NULLIF(dbo.fn_Html(REPLACE(dbo.fn_Setting('BusinessAddress'), CHAR(10), N', ')), N''), N'') + N'</div>'
  + N'<div>' + ISNULL(NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessEmail')), N''), N'')
  + ISNULL(N' &#183; ' + NULLIF(dbo.fn_Html(dbo.fn_Setting('BusinessWebsite')), N''), N'') + N'</div></div>'
  + @LegalHtml + N'

</div></body></html>'
    FROM dbo.Invoice i JOIN dbo.Client c ON c.ClientId = i.ClientId
    WHERE i.InvoiceId = @InvoiceId;

    IF @Select = 1 SELECT InvoiceNo = @InvoiceNo, Html = @Html;
END
GO

/*=============================================================================
  9. DASHBOARD
=============================================================================*/
CREATE OR ALTER PROCEDURE dbo.usp_Dashboard
    @AsOf       datetime2(0) = NULL,
    @AlertsOnly bit = 0
AS
BEGIN
    SET NOCOUNT ON;
    SET @AsOf = ISNULL(@AsOf, dbo.fn_UkNow());
    DECLARE @Today date = CAST(@AsOf AS date);
    DECLARE @Grace int = ISNULL(TRY_CONVERT(int, dbo.fn_Setting('ReportGraceDays')), 2);
    DECLARE @ReviewDays int = ISNULL(TRY_CONVERT(int, dbo.fn_Setting('ReviewReminderDays')), 21);
    DECLARE @Threshold int = ISNULL(TRY_CONVERT(int, dbo.fn_Setting('EstimateThresholdMinutes')), 60);
    DECLARE @LastSunday date = DATEADD(day, -(DATEDIFF(day, '19000107', @Today) % 7), @Today);
    IF @LastSunday = @Today SET @LastSunday = DATEADD(day, -7, @Today);

    CREATE TABLE #A (Priority tinyint, Area varchar(20), Client nvarchar(200), Item nvarchar(300), Detail nvarchar(1000), DueBy datetime2(0) NULL);

    -- Tickets awaiting first response
    INSERT #A
    SELECT CASE WHEN t.ResponseDueAt < @AsOf THEN 1 WHEN t.Severity = 'Critical' THEN 1 ELSE 2 END, 'Ticket', c.ClientName,
           t.TicketRef + N' ' + t.Severity + N': ' + t.Title,
           CASE WHEN t.ResponseDueAt < @AsOf THEN N'Response OVERDUE (was due ' ELSE N'Response due ' END + FORMAT(t.ResponseDueAt, 'ddd dd MMM HH:mm') + CASE WHEN t.ResponseDueAt < @AsOf THEN N')' ELSE N'' END,
           t.ResponseDueAt
    FROM dbo.Ticket t JOIN dbo.Client c ON c.ClientId = t.ClientId
    WHERE t.FirstResponseAt IS NULL AND t.Status NOT IN ('Resolved', 'Closed');

    -- Estimates needed
    INSERT #A
    SELECT 2, 'Ticket', c.ClientName, t.TicketRef + N' needs an estimate', FORMAT(x.Mins / 60.0, 'N2') + N' h logged without an approved estimate (agreement: flag work over 1 hour before continuing).', NULL
    FROM dbo.Ticket t JOIN dbo.Client c ON c.ClientId = t.ClientId
    CROSS APPLY (SELECT Mins = SUM(Minutes) FROM dbo.TimeEntry e WHERE e.TicketId = t.TicketId AND e.IsBillable = 1) x
    WHERE x.Mins > @Threshold AND t.EstimateApprovedAt IS NULL AND t.Status NOT IN ('Resolved', 'Closed') AND t.WorkType = 'Support';

    -- Time that can never be invoiced: dated outside the agreement's billing period
    INSERT #A
    -- the window named here comes from the same place the test does, so a ticket on consultancy
    -- work is described by its engagement's dates rather than by an agreement it does not have
    SELECT 2, 'Billing', c.ClientName, N'Time logged outside the billing period: ' + t.TicketRef,
           FORMAT(SUM(e.Minutes) / 60.0, 'N2') + N' h dated ' + CONVERT(nvarchar(11), MIN(e.WorkStart), 106)
           + N', outside ' + g.EngagementRef + N' (' + ISNULL(CONVERT(nvarchar(11), w.WindowStart, 106), N'not started')
           + ISNULL(N' to ' + CONVERT(nvarchar(11), w.WindowEnd, 106), N' onwards')
           + N'). It will never be invoiced and does not use included or pre-paid hours: correct the date (usp_Time_Update) or remove it.', NULL
    FROM dbo.TimeEntry e JOIN dbo.Ticket t ON t.TicketId = e.TicketId
    JOIN dbo.Client c ON c.ClientId = t.ClientId
    JOIN dbo.Engagement g ON g.EngagementId = t.EngagementId
    CROSS APPLY dbo.fn_BillableWindow(t.EngagementId) w
    WHERE e.IsBillable = 1 AND e.InvoiceId IS NULL AND t.WorkType <> 'Project' AND dbo.fn_IsBillableWhen(t.EngagementId, e.WorkStart) = 0
    GROUP BY c.ClientName, t.TicketRef, g.EngagementRef, w.WindowStart, w.WindowEnd;

    -- Weekly reports
    IF DATEDIFF(day, @LastSunday, @Today) > @Grace
    INSERT #A
    SELECT 2, 'Report', c.ClientName, N'Weekly report outstanding: ' + i.InstanceName, N'No report logged for the week ending ' + CONVERT(nvarchar(11), @LastSunday, 106) + N'.', NULL
    FROM dbo.AgreementInstance ai JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
         JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE i.CoveredTo IS NULL AND i.CoveredFrom <= DATEADD(day, -6, @LastSunday) AND i.MonitoringInstalledDate <= @LastSunday
      AND a.StartDate <= DATEADD(day, -6, @LastSunday) AND (a.EndDate IS NULL OR a.EndDate >= @LastSunday)
      AND NOT EXISTS (SELECT 1 FROM dbo.WeeklyReportLog w WHERE w.InstanceId = i.InstanceId AND w.WeekEnding > DATEADD(day, -7, @LastSunday));

    -- Invoices
    INSERT #A
    SELECT 2, 'Billing', c.ClientName, N'Draft invoice ready to send: ' + i.InvoiceNo, NCHAR(163) + FORMAT(i.Total, 'N2') + N', dated ' + CONVERT(nvarchar(11), i.InvoiceDate, 106)
           + N'. Send to: ' + ISNULL((SELECT STRING_AGG(ISNULL(ct.Email, ct.FullName + N' (no e-mail)'), N'; ') FROM dbo.Contact ct
                                      WHERE ct.ClientId = c.ClientId AND ct.IsActive = 1 AND ct.IsBillingContact = 1), N'NO ONE - add a contact that receives invoices')
           + N'. Then usp_Invoice_SetStatus @Status = ''Sent''.', NULL
    FROM dbo.vw_Invoice i JOIN dbo.Client c ON c.ClientId = i.ClientId
    WHERE i.Status = 'Draft';

    INSERT #A
    SELECT 1, 'Billing', c.ClientName, N'Payment overdue: ' + i.InvoiceNo,
           NCHAR(163) + FORMAT(i.Total, 'N2') + N' was due ' + CONVERT(nvarchar(11), i.DueDate, 106) + N' (' + CONVERT(nvarchar(10), DATEDIFF(day, i.DueDate, @Today)) + N' days). Support may be paused until paid'
           + CASE WHEN i.SupportPausedFrom IS NOT NULL THEN N' - currently PAUSED.' ELSE N'.' END, NULL
    FROM dbo.vw_Invoice i JOIN dbo.Client c ON c.ClientId = i.ClientId
    WHERE i.Status = 'Sent' AND i.DueDate < @Today;

    -- Work that nothing will ever invoice. usp_Billing_Run covers everything between two loops:
    -- step 2 invoices an agreement's billing cycles, and step 4 invoices every engagement with no
    -- agreement. An engagement billed by 'AgreementCycle' that has no Agreement row sits in the
    -- gap - step 2 drives off the Agreement table so it never sees it, and step 4's branches only
    -- cover DayRate, Hourly, FixedPrice and PerInstance, so it falls straight through. No invoice,
    -- no error, no sign of it anywhere. No form offers 'AgreementCycle' as a billing mode, so this
    -- can only arrive by hand in SSMS - which the Admin Guide tells you to use - or by an agreement
    -- being deleted out from under its engagement. usp_Engagement_Add does not refuse it yet, so
    -- for now this alert is the only thing between that shape and a client never being invoiced.
    INSERT #A
    SELECT 1, 'Billing', c.ClientName, N'Nothing will invoice ' + e.EngagementRef,
           N'It is billed by the agreement''s monthly cycle, but it has no agreement, so no cycle '
           + N'will ever be created for it and no invoice will ever be raised. Sign the agreement, '
           + N'or change how the work is billed.', NULL
    FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId
    WHERE e.BillingMode = 'AgreementCycle'
      AND e.Status NOT IN ('Cancelled', 'Completed')
      AND NOT EXISTS (SELECT 1 FROM dbo.Agreement a WHERE a.EngagementId = e.EngagementId);

    -- Pre-paid hours sold but still not on an invoice after a cycle has gone by
    INSERT #A
    SELECT 2, 'Billing', c.ClientName, N'Pre-paid hours not invoiced: ' + p.PackageRef,
           NCHAR(163) + FORMAT(p.Price, 'N2') + N' bought ' + CONVERT(nvarchar(11), p.PurchasedOn, 106)
           + N' and still not on an invoice. The next billing run puts it on the cycle invoice; if it should not be billed at all, '
           + N'set it with usp_Prepaid_Update @BillWith = ''NotBilled''.', NULL
    FROM dbo.PrepaidPackage p
    JOIN dbo.Agreement a ON a.AgreementId = p.AgreementId
    JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE p.InvoiceId IS NULL AND p.Status = 'Active' AND p.BillingMethod <> 'NotBilled'
      AND p.PurchasedOn < DATEADD(day, -35, @Today);

    -- Consultancy: work waiting to be invoiced, and jobs that look finished
    INSERT #A
    SELECT 3, 'Consultancy', c.ClientName, N'Unbilled work: ' + e.EngagementRef + N' ' + e.Name,
           FORMAT(u.Days, 'N2') + N' days (' + NCHAR(163) + FORMAT(u.Value, 'N2') + N') logged up to ' + CONVERT(nvarchar(11), u.LastWorked, 106)
           + N'. The billing run invoices it after ' + CONVERT(nvarchar(11), DATEADD(day, -1,
               dbo.fn_ConsultancyPeriodStart(e.StartDate, dbo.fn_ConsultancyPeriod(e.StartDate, @Today, dbo.fn_EngagementBillingDays(e.EngagementId)) + 1,
               dbo.fn_EngagementBillingDays(e.EngagementId))), 106) + N'.', NULL
    FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId
    CROSS APPLY (SELECT Days = SUM(w.Days), Value = SUM(w.Quantity * w.UnitPrice), LastWorked = MAX(w.WorkDate)
                 FROM dbo.fn_ConsultancyWork(e.EngagementId, 1) w) u
    WHERE e.EngagementType = 'Consultancy' AND e.Status IN ('Active', 'OnHold')
      AND e.BillingMode NOT IN ('FixedPrice', 'PerInstance') AND u.Days > 0;

    INSERT #A
    SELECT 2, 'Consultancy', c.ClientName, N'Engagement past its end date: ' + e.EngagementRef + N' ' + e.Name,
           N'It ended ' + CONVERT(nvarchar(11), e.EndDate, 106) + N' but is still open. Mark it complete (usp_Engagement_Complete) so the final invoice goes out.', NULL
    FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId
    WHERE e.EngagementType = 'Consultancy' AND e.Status IN ('Active', 'OnHold') AND e.EndDate < @Today;

    INSERT #A
    SELECT 2, 'Consultancy', c.ClientName,
           CASE e.BillingMode WHEN 'PerInstance' THEN N'Per-instance price to invoice: ' ELSE N'Fixed price to invoice: ' END
           + e.EngagementRef + N' ' + e.Name,
           NCHAR(163) + FORMAT(COALESCE(e.FixedPrice, e.UnitTotal), 'N2')
           + CASE WHEN e.BillingMode = 'PerInstance'
                  THEN N' for ' + CONVERT(nvarchar(10), ISNULL(e.UnitCount, 1)) + N' instance(s)' ELSE N' agreed' END
           + N', completed ' + CONVERT(nvarchar(11), e.CompletedOn, 106) + N'. The next billing run raises it.', NULL
    FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId
    WHERE e.EngagementType = 'Consultancy' AND e.BillingMode IN ('FixedPrice', 'PerInstance') AND e.Status = 'Completed'
      AND NOT EXISTS (SELECT 1 FROM dbo.Invoice i JOIN dbo.InvoiceLine l ON l.InvoiceId = i.InvoiceId
                      WHERE i.EngagementId = e.EngagementId AND l.LineType = 'FixedFee' AND i.Status <> 'Void');

    -- Contacts: onboarding done, but every named contact has since been removed
    INSERT #A
    SELECT 2, 'Contacts', c.ClientName, N'No current named contact (' + a.AgreementRef + N')',
           N'Every named point of contact has been removed. The agreement needs one for ticket queries: add or re-add one.', NULL
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE (a.EndDate IS NULL OR a.EndDate >= @Today)
      AND EXISTS (SELECT 1 FROM dbo.OnboardingItem o WHERE o.AgreementId = a.AgreementId AND o.ItemCode = 'NAMED_CONTACT' AND o.CompletedDate IS NOT NULL)
      AND NOT EXISTS (SELECT 1 FROM dbo.Contact ct WHERE ct.ClientId = a.ClientId AND ct.IsActive = 1 AND ct.IsNamedContact = 1);

    -- Pre-paid hours: running low, just used up, or about to expire
    INSERT #A
    SELECT 2, 'Billing', c.ClientName, N'Pre-paid hours running low: ' + p.PackageRef,
           FORMAT(p.Remaining, 'N2') + N' of ' + FORMAT(p.Hours, 'N2') + N' h left' + ISNULL(N', use by ' + CONVERT(nvarchar(11), p.ExpiresOn, 106), N'') + N'. A good time to offer a top-up.', NULL
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    CROSS APPLY dbo.fn_PrepaidPackages(a.AgreementId, @Today) p
    WHERE p.State = 'Active' AND p.Remaining <= p.Hours * 0.2 AND (a.EndDate IS NULL OR a.EndDate >= @Today);

    INSERT #A
    SELECT 2, 'Billing', c.ClientName, N'Pre-paid hours used up: ' + p.PackageRef,
           N'All ' + FORMAT(p.Hours, 'N2') + N' h used (last on ' + CONVERT(nvarchar(11), p.LastUsed, 106) + N'). Further support is billed at the standard rates unless they top up.', NULL
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    CROSS APPLY dbo.fn_PrepaidPackages(a.AgreementId, @Today) p
    WHERE p.State = 'Used up' AND p.LastUsed >= DATEADD(day, -30, @Today) AND (a.EndDate IS NULL OR a.EndDate >= @Today)
      AND NOT EXISTS (SELECT 1 FROM dbo.fn_PrepaidPackages(a.AgreementId, @Today) o WHERE o.State IN ('Active', 'Not started'));

    INSERT #A
    SELECT 2, 'Billing', c.ClientName, N'Pre-paid hours expiring: ' + p.PackageRef,
           FORMAT(p.Remaining, 'N2') + N' h unused will expire on ' + CONVERT(nvarchar(11), p.ExpiresOn, 106) + N'. Let the client know (or agree an extension with usp_Prepaid_Update).', p.ExpiresOn
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    CROSS APPLY dbo.fn_PrepaidPackages(a.AgreementId, @Today) p
    WHERE p.State = 'Active' AND p.ExpiresOn <= DATEADD(day, 30, @Today) AND p.Remaining > p.Hours * 0.2;

    -- Contacts: nobody receives invoices
    INSERT #A
    SELECT 2, 'Contacts', c.ClientName, N'No one receives invoices (' + a.AgreementRef + N')',
           N'No current contact has "receives invoices" set. Add one - a shared accounts address can be a contact that only receives invoices.', NULL
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE (a.EndDate IS NULL OR a.EndDate >= @Today)
      AND NOT EXISTS (SELECT 1 FROM dbo.Contact ct WHERE ct.ClientId = a.ClientId AND ct.IsActive = 1 AND ct.IsBillingContact = 1);

    -- Onboarding
    INSERT #A
    SELECT 2, 'Onboarding', c.ClientName, N'Onboarding incomplete (' + a.AgreementRef + N')',
           STRING_AGG(CONVERT(nvarchar(max), o.Description), N'; ') WITHIN GROUP (ORDER BY o.SortOrder), NULL
    FROM dbo.OnboardingItem o JOIN dbo.Agreement a ON a.AgreementId = o.AgreementId JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE o.IsRequired = 1 AND o.CompletedDate IS NULL AND (a.EndDate IS NULL OR a.EndDate >= @Today)
    GROUP BY c.ClientName, a.AgreementRef;

    -- Initial term review and endings
    INSERT #A
    SELECT 2, 'Agreement', c.ClientName, N'Initial term review due (' + a.AgreementRef + N')',
           N'Initial 3-month term ends ' + CONVERT(nvarchar(11), dbo.fn_InitialTermEnd(a.AgreementId), 106) + N'. Review whether the level of support is right, then usp_Agreement_RecordReview.',
           CAST(dbo.fn_InitialTermEnd(a.AgreementId) AS datetime2(0))
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE a.InitialReviewDoneDate IS NULL AND a.EndDate IS NULL AND DATEADD(day, -@ReviewDays, dbo.fn_InitialTermEnd(a.AgreementId)) <= @Today;

    INSERT #A
    SELECT 2, 'Agreement', c.ClientName, N'Agreement ending ' + CONVERT(nvarchar(11), a.EndDate, 106) + N' (' + a.AgreementRef + N')',
           N'Notice given by ' + a.NoticeGivenBy + N' on ' + CONVERT(nvarchar(11), a.NoticeGivenDate, 106) + N'. Arrange access removal and uninstall of Molehill Watch if requested.',
           CAST(a.EndDate AS datetime2(0))
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE a.EndDate BETWEEN @Today AND DATEADD(day, 45, @Today);

    INSERT #A
    SELECT 3, 'Agreement', c.ClientName, N'Price change takes effect ' + CONVERT(nvarchar(11), pc.EffectiveDate, 106), N'New price list: ' + p.Name + N' (notified ' + CONVERT(nvarchar(11), pc.NotifiedDate, 106) + N').', CAST(pc.EffectiveDate AS datetime2(0))
    FROM dbo.PriceChange pc JOIN dbo.PriceList p ON p.PriceListId = pc.NewPriceListId JOIN dbo.Agreement a ON a.AgreementId = pc.AgreementId JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE pc.EffectiveDate BETWEEN @Today AND DATEADD(day, 45, @Today);

    -- Versions
    INSERT #A
    SELECT CASE WHEN i.UnsupportedRiskAcceptedDate IS NULL THEN 1 ELSE 3 END, 'Version', c.ClientName,
           i.InstanceName + N' runs unsupported SQL Server ' + i.SqlVersion,
           CASE WHEN i.UnsupportedRiskAcceptedDate IS NULL THEN N'No risk acceptance recorded - obtain it (usp_Instance_RecordRiskAcceptance) and recommend an upgrade.'
                ELSE N'Risk accepted by ' + i.UnsupportedRiskAcceptedBy + N'. Upgrade project opportunity.' END, NULL
    FROM dbo.AgreementInstance ai JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
    JOIN dbo.ProductLifecycle l ON l.VersionKey = i.SqlVersion
    JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE ai.CoveredTo IS NULL AND l.ExtendedEnd < @Today AND (a.EndDate IS NULL OR a.EndDate >= @Today);

    INSERT #A
    SELECT 3, 'Version', c.ClientName, i.InstanceName + N': SQL Server ' + i.SqlVersion + N' support ends ' + CONVERT(nvarchar(11), l.ExtendedEnd, 106),
           N'Recommend an upgrade (quote as project work).', CAST(l.ExtendedEnd AS datetime2(0))
    FROM dbo.AgreementInstance ai JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
    JOIN dbo.ProductLifecycle l ON l.VersionKey = i.SqlVersion
    JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE ai.CoveredTo IS NULL AND l.ExtendedEnd BETWEEN @Today AND DATEADD(month, 12, @Today) AND (a.EndDate IS NULL OR a.EndDate >= @Today);

    -- Included hours
    INSERT #A
    SELECT 3, 'Usage', c.ClientName, N'Included hours ' + FORMAT(u.Used, 'N2') + N' of ' + FORMAT(p.IncludedHoursPerCycle, 'N2') + N' used',
           N'Billing cycle ' + CONVERT(nvarchar(11), u.CycleStart, 106) + N' - ' + CONVERT(nvarchar(11), u.CycleEnd, 106) + N'. Further business-hours work is chargeable.', NULL
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    CROSS APPLY (SELECT CycleStart = dbo.fn_CycleStart(a.StartDate, dbo.fn_CycleNumberForDate(a.StartDate, @Today)),
                        CycleEnd = DATEADD(day, -1, dbo.fn_CycleStart(a.StartDate, dbo.fn_CycleNumberForDate(a.StartDate, @Today) + 1))) cy
    CROSS APPLY (SELECT Used = ISNULL(SUM(e.Minutes), 0) / 60.0, cy.CycleStart, cy.CycleEnd
                 FROM dbo.TimeEntry e JOIN dbo.Ticket t ON t.TicketId = e.TicketId
                 WHERE t.EngagementId = a.EngagementId AND e.IsBillable = 1 AND dbo.fn_IsOutOfHoursRate(e.RateType) = 0 AND t.WorkType <> 'Project'
                   AND CAST(e.WorkStart AS date) BETWEEN cy.CycleStart AND cy.CycleEnd) u
    JOIN dbo.PriceList p ON p.PriceListId = dbo.fn_PriceListIdOn(a.AgreementId, cy.CycleStart)
    WHERE a.StartDate <= @Today AND (a.EndDate IS NULL OR a.EndDate >= @Today) AND u.Used >= 0.8 * p.IncludedHoursPerCycle;

    -- Housekeeping
    IF (SELECT MAX(HolidayDate) FROM dbo.BankHoliday) < DATEADD(month, 6, @Today)
        INSERT #A VALUES (2, 'Admin', N'', N'Add next year''s bank holidays', N'dbo.BankHoliday runs out soon; SLA due times depend on it (gov.uk/bank-holidays).', NULL);

    SELECT Priority = CASE Priority WHEN 1 THEN 'High' WHEN 2 THEN 'Normal' ELSE 'Low' END, Area, Client, Item, Detail, DueBy
    FROM #A ORDER BY #A.Priority, DueBy, Area, Client;

    IF @AlertsOnly = 1 RETURN;

    -- Open tickets
    SELECT t.TicketRef, c.ClientName, t.Severity, t.Status, t.Title, Instance = i.InstanceName, t.RaisedAt, t.ResponseDueAt, t.FirstResponseAt,
           HoursLogged = CAST(ISNULL((SELECT SUM(Minutes) FROM dbo.TimeEntry e WHERE e.TicketId = t.TicketId), 0) / 60.0 AS decimal(6,2)),
           t.EstimateHours, EstimateApproved = CASE WHEN t.EstimateApprovedAt IS NOT NULL THEN 'Yes' END
    FROM dbo.Ticket t JOIN dbo.Client c ON c.ClientId = t.ClientId
    LEFT JOIN dbo.Instance i ON i.InstanceId = t.InstanceId
    WHERE t.Status NOT IN ('Resolved', 'Closed')
    ORDER BY CASE t.Severity WHEN 'Critical' THEN 0 ELSE 1 END, t.ResponseDueAt;

    -- Agreements
    SELECT a.AgreementRef, c.ClientName, a.StartDate, InitialTermEnds = dbo.fn_InitialTermEnd(a.AgreementId),
           Status = CASE WHEN a.EndDate < @Today THEN 'Ended' WHEN a.StartDate > @Today THEN 'Not started'
                         WHEN a.NoticeGivenDate IS NOT NULL THEN 'Notice given' WHEN a.SupportPausedFrom IS NOT NULL THEN 'Paused'
                         WHEN @Today <= dbo.fn_InitialTermEnd(a.AgreementId) THEN 'Initial term' ELSE 'Rolling monthly' END,
           a.EndDate,
           CoveredInstances = (SELECT COUNT(*) FROM dbo.fn_AgreementFees(a.AgreementId, CASE WHEN a.StartDate > @Today THEN a.StartDate ELSE @Today END)),
           MonthlyFee = (SELECT SUM(MonthlyFee) FROM dbo.fn_AgreementFees(a.AgreementId, CASE WHEN a.StartDate > @Today THEN a.StartDate ELSE @Today END)),
           NextCycleStarts = dbo.fn_CycleStart(a.StartDate, dbo.fn_CycleNumberForDate(a.StartDate, @Today) + 1)
    FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId
    WHERE a.EndDate IS NULL OR a.EndDate >= DATEADD(day, -60, @Today)
    ORDER BY c.ClientName;

    -- Consultancy engagements
    SELECT e.EngagementRef, c.ClientName, e.Name, e.Status,
           Rate = CASE e.BillingMode WHEN 'DayRate' THEN NCHAR(163) + FORMAT(e.DayRate, 'N0') + N'/day'
                                     WHEN 'Hourly'  THEN NCHAR(163) + FORMAT(e.HourlyRate, 'N0') + N'/hour'
                                     WHEN 'PerInstance' THEN NCHAR(163) + FORMAT(e.UnitTotal, 'N0') + N'/'
                                          + CONVERT(nvarchar(10), ISNULL(e.UnitCount, 1)) + N' inst'
                                     ELSE NCHAR(163) + FORMAT(e.FixedPrice, 'N0') + N' fixed' END,
           UnbilledDays = ISNULL(u.Days, 0), UnbilledValue = ISNULL(u.Value, 0), LastWorked = u.LastWorked,
           Invoiced = ISNULL((SELECT SUM(i.Total) FROM dbo.Invoice i WHERE i.EngagementId = e.EngagementId AND i.Status <> 'Void'), 0)
    FROM dbo.Engagement e JOIN dbo.Client c ON c.ClientId = e.ClientId
    OUTER APPLY (SELECT Days = SUM(w.Days), Value = SUM(w.Quantity * w.UnitPrice), LastWorked = MAX(w.WorkDate)
                 FROM dbo.fn_ConsultancyWork(e.EngagementId, 1) w) u
    WHERE e.EngagementType = 'Consultancy'
      AND (e.Status IN ('Active', 'OnHold') OR e.CompletedOn >= DATEADD(day, -60, @Today))
    ORDER BY c.ClientName, e.EngagementRef;

    -- Money
    SELECT MonthlyRecurringRevenue = ISNULL((SELECT SUM(f.MonthlyFee) FROM dbo.Agreement a CROSS APPLY dbo.fn_AgreementFees(a.AgreementId, @Today) f
                                             WHERE a.StartDate <= @Today AND (a.EndDate IS NULL OR a.EndDate >= @Today)), 0),
           DraftInvoicesTotal = ISNULL((SELECT SUM(Total) FROM dbo.Invoice WHERE Status = 'Draft'), 0),
           UnpaidSentTotal    = ISNULL((SELECT SUM(Total) FROM dbo.Invoice WHERE Status = 'Sent'), 0),
           OverdueTotal       = ISNULL((SELECT SUM(Total) FROM dbo.Invoice WHERE Status = 'Sent' AND DueDate < @Today), 0),
           PaidThisYear       = ISNULL((SELECT SUM(Total) FROM dbo.Invoice WHERE Status = 'Paid' AND YEAR(PaidAt) = YEAR(@Today)), 0),
           UnbilledConsultancy = ISNULL((SELECT SUM(w.Quantity * w.UnitPrice) FROM dbo.Engagement e
                                         CROSS APPLY dbo.fn_ConsultancyWork(e.EngagementId, 1) w
                                         WHERE e.EngagementType = 'Consultancy' AND e.Status <> 'Cancelled'), 0);
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_DashboardHtml
    @Html nvarchar(max) = NULL OUTPUT,
    @Select bit = 1
AS
BEGIN
    SET NOCOUNT ON;
    CREATE TABLE #alerts (Priority varchar(10), Area varchar(20), Client nvarchar(200), Item nvarchar(300), Detail nvarchar(1000), DueBy datetime2(0));
    INSERT #alerts EXEC dbo.usp_Dashboard @AlertsOnly = 1;

    DECLARE @Now datetime2(0) = dbo.fn_UkNow();
    DECLARE @Rows nvarchar(max) = (
        SELECT STRING_AGG(CONVERT(nvarchar(max),
                   N'<tr><td class="' + LOWER(Priority) + N'">' + Priority + N'</td><td>' + Area + N'</td><td>' + dbo.fn_Html(Client) + N'</td><td><strong>'
                 + dbo.fn_Html(Item) + N'</strong><br />' + dbo.fn_Html(Detail) + N'</td></tr>'), N'')
               WITHIN GROUP (ORDER BY CASE Priority WHEN 'High' THEN 1 WHEN 'Normal' THEN 2 ELSE 3 END, DueBy)
        FROM #alerts);

    DECLARE @Tickets nvarchar(max) = (
        SELECT STRING_AGG(CONVERT(nvarchar(max),
                   N'<tr><td>' + t.TicketRef + N'</td><td>' + dbo.fn_Html(c.ClientName) + N'</td><td class="' + CASE WHEN t.Severity = 'Critical' THEN N'high' ELSE N'' END + N'">' + t.Severity
                 + N'</td><td>' + dbo.fn_Html(t.Title) + N'</td><td>' + t.Status + N'</td><td>' + FORMAT(t.ResponseDueAt, 'ddd dd MMM HH:mm')
                 + CASE WHEN t.FirstResponseAt IS NULL AND t.ResponseDueAt < @Now THEN N' <strong>OVERDUE</strong>' WHEN t.FirstResponseAt IS NOT NULL THEN N' (responded)' ELSE N'' END + N'</td></tr>'), N'')
               WITHIN GROUP (ORDER BY t.ResponseDueAt)
        FROM dbo.Ticket t JOIN dbo.Client c ON c.ClientId = t.ClientId
        WHERE t.Status NOT IN ('Resolved', 'Closed'));

    SET @Html = N'<html><head><meta charset="utf-8" /><title>Molehill Watch - Daily dashboard</title><style>
body{margin:0;background:#F4F2F1;font-family:"Segoe UI",Arial,sans-serif;color:#231F20;font-size:14px;line-height:1.5}
.wrap{max-width:1000px;margin:0 auto;padding:24px}.hero{background:#231F20;color:#fff;padding:24px 30px}
.brand{font-size:26px;font-weight:700;font-family:Krungthep,Bahnschrift,"Segoe UI",Arial,sans-serif}.tag{color:#44C8F5}.meta{color:#BFBBBA;font-size:13px;margin-top:10px}
.logobar{background:#fff;padding:14px 30px}.logobar img{max-width:210px;height:auto;display:block}
h2{font-size:18px;border-bottom:3px solid #44C8F5;padding-bottom:6px;margin:30px 0 12px}
table{width:100%;border-collapse:collapse;background:#fff;font-size:13px}th{background:#231F20;color:#fff;text-align:left;padding:8px 10px}
td{padding:7px 10px;border-bottom:1px solid #E2DEDD;vertical-align:top}td.high{background:#D64545;color:#fff;font-weight:600}
td.normal{background:#F9D58C;font-weight:600}td.low{background:#DDF3FC}.ok{background:#D5EEDD}
</style></head><body><div class="wrap">'
        + ISNULL(N'<div class="logobar"><img src="' + NULLIF(dbo.fn_Setting('LogoDataUri'), N'') + N'" alt="" /></div>', N'') + N'<div class="hero"><div class="brand">Molehill Watch</div><div class="tag">Daily dashboard</div>
<div class="meta">' + dbo.fn_Html(dbo.fn_Setting('BusinessName')) + N' &#183; ' + FORMAT(@Now, 'dddd dd MMMM yyyy HH:mm') + N' (UK)</div></div>
<h2>To do</h2><table><tr><th>Priority</th><th>Area</th><th>Client</th><th>Item</th></tr>' + ISNULL(@Rows, N'<tr><td class="ok" colspan="4">Nothing needs attention today.</td></tr>') + N'</table>
<h2>Open tickets</h2><table><tr><th>Ticket</th><th>Client</th><th>Severity</th><th>Title</th><th>Status</th><th>Response due</th></tr>'
        + ISNULL(@Tickets, N'<tr><td colspan="6">No open tickets.</td></tr>') + N'</table></div></body></html>';

    IF @Select = 1 SELECT Html = @Html;
END
GO

CREATE OR ALTER PROCEDURE dbo.usp_Daily
AS
BEGIN
    SET NOCOUNT ON;
    EXEC dbo.usp_Billing_Run;

    DECLARE @Profile sysname = NULLIF(dbo.fn_Setting('AlertEmailProfile'), N''), @To nvarchar(1000) = NULLIF(dbo.fn_Setting('AlertEmailRecipients'), N'');
    IF @Profile IS NOT NULL AND @To IS NOT NULL AND CONVERT(int, SERVERPROPERTY('EngineEdition')) <> 4
    BEGIN
        DECLARE @Html nvarchar(max);
        EXEC dbo.usp_DashboardHtml @Html = @Html OUTPUT, @Select = 0;
        DECLARE @Subject nvarchar(200) = N'Molehill Watch dashboard - ' + FORMAT(dbo.fn_UkNow(), 'ddd dd MMM yyyy');
        EXEC msdb.dbo.sp_send_dbmail @profile_name = @Profile, @recipients = @To, @subject = @Subject, @body = @Html, @body_format = 'HTML';
    END
END
GO

/*=============================================================================
  10. BRAND ASSETS
  The Molehill. dataServices logo for invoices, held as a data: URI so an
  invoice is one self-contained file. Replace it in Molehill Manager
  (File > Business and invoice details > Logo file), or clear the setting to
  fall back to the business name in text.
=============================================================================*/
DECLARE @Logo nvarchar(max) = CONVERT(nvarchar(max), N'data:image/png;base64,')   -- max, or the literals concatenate to 4000 and the logo is cut off
    + N'iVBORw0KGgoAAAANSUhEUgAAAggAAAB4CAMAAACgn/q5AAAAwFBMVEX///////7//fr+///+//79///+/v/+/v79/v/9/v79/f38/v/8/Pz2/f/7+/v6+vru+f3b8fne3t646/uY4/qB2PRr1fdb0fZMzPVF1v9E1P9D0v9D0P5CzfpBy/dB'
    + N'yvdDyfNByfRByfNByPRByPNByPJAyfVAyPRAyPM+yvahqq5Bx/RBx/NBx/JBxPA4w/CDhYVhYmNJSkowMDATExMHBwcEBAQDBAQDAwMCAgIBAQIBAQEAAgIEAAAAAAEAAACUSbTAAAAemUlEQVR42u1dCXurutGm5XNwMDEY72tI7BPnUidm'
    + N'swul/fj//6ozAoEAgbGTkzinnue5S4wEI/EyGs0mQRS0wXhSpvGwJ7SFMlW2H/SEe6EhKYIgaZqK/yt15YadRKE3HF/yRFEQ+6PJeYQ3F0nve85jxconFSZnmLRtCQ+DHAujviDckR551saDB+60lwjZynfUKtlqRr3xbPlYptV82Qf+i3Qn'
    + N'9Cfc9sv5pN+QE0kSdNv1PNexTR3+lhUpf7VikvuT+YrlcNbsiaL4MJotHs+jJd48eVOL3GPTKwJvcvKTCZM4wElsCb1RftYW82FHBBIG80X+uSONM+0lagmDZYGtca9Jx0rSxjNjt95t8rTb7H49zcpIaIvaZGHA1XJ7Y7nsCZ0mOBBkK4wS'
    + N'8l0LsZBCQVaYP3JPFnqLFfNk+sR2A4EwnBpFhuuJ3ryFj509/io/ljfQttjLTQ7+39O0L7TvxIfxlJll+O/OmA6EdlsYTDdvTI81/D5+EO9Ojakj9KfrTZ6t+UQT7y8HwmD2a8unX4txS5SKrwMmtaK9MRs2kWqSrDpRcAzCMPCPR8DCwTEl'
    + N'fPuy3O0CDHDFkHjf9WhuXPJEeJXzKpbryJjizcXOaGFwr/CeVJ6c5+X44Q5fW/HCbrXSYLDG465w4Q2g0zkt5MbL51LHQaMPsYLGy03VVPxjVVwNReFhslxXNN+tJg+nRbXUlZzomEqE0EcsuKaaXNYdz7X1MhJE3pztHienF8YOfHWXAIEM'
    + N'pw2PXe+aDhTezmvpNgsUH6P5c/m7ATWhX/4Mm6AbxeOu/KTxR1SEyWMlEJDVTlFDWe1qZq6BvtIVrOgYsRT6AYGCrpuW7eEvnibJUklTfNoWOd287LQGkzacXQSER0OD4XMGTK6IPE1xUm78NEcgjMvvDdcGHkY3i3FHuDulIfRnJWTtlk0+'
    + N'xEuAsAFs5hedzl2/elIbAUERTEYeUAp8gIIXKw1hcIxMRSlvGV6+BwjLzwDCiAOEGQChzwHCEoAgngJCb84DgvabgADrWx6bOKmbjwBBkjUvDKIyBfijf/RDggVTEFTpfwEIgx8BBHi1ea2cqAgfWhoUwS4sDJHvJ1DI9IbIAU1ByykKNyB8'
    + N'JxCMaf+uk9dRKlXFRkBQBN33w+gkuZald6WbRLgWIKCS0MqpCHUKeCMgOJGf1xQjywrz0AgiT+aZFb8aCLg3uAEh4Smvh7ZgTp8/AATUFP3iSxcEN8ppDcfIFiRV/m4goLWg1b4BgdA6Z7qrVxEaAEGW3JJA8HTVywMBfrP1L5EIm2p7I9gP'
    + N'Jz3pBoRsr8soCWBFWL5tLwcCCoTijiGMXDfKLQ3H0Dbdg6VKv1tH2Px6WVbSYkocGTcgJAbSnJWrXkU4DQS5pCFQMLCbiCgCcWA6vx0Iu+1sNxlX0Sh25t2AwLt3m2cpbQ4E2DLwTAhBkLMyRo5nKd3fryyCrX/Qe6gk8sgbEBh7Z+bbxIHW'
    + N'qAgNgMAXCCwoQlAUbUdQfrtlcfcIXvZaF0VbuAEhbxDv1Hk6mgNBFvRDWG9D8KMD2BTNiOt0+lwgbOA1dFpiJTGWkxsQUEmYj9KZPuXGOwGEsrepSMfI1YWupMGeQf7NQEAHTauB8/4GBM7LPaEinACCJGleFNTAANUDwEF1nNpnAuF5PmwU'
    + N'zsMHwstjT2xxggR665fNHwoEcHL3kzHzAd8YCN2SMam0dbBIMCM/QumTgQDWIrFzKRDQ9M4JAenwfMN/DBAyJaEj9uZv24uBAHvHsAYIYeiZgizXRa5+6tIAQRzixUDYoVu2U4jZ6QidMaftHyMRYMzk22l3hGHtylAPBFAVjzWaIgQhmEXP'
    + N'829VFtfNAiz5QNi+Qehpue1wxvlQ/hQgEMeTQNTo/uIf24uBcEJVBHOioJ6IZf9UIDwvRvAJV9H9CSAAEkZ9LR8E3B/NeC3/GCBsd3MIzoeBDlaPu8uBIKlunaoYHGGncN9pi18FhO3bbKjVAq8WCNu3xTxvlpzMF9yF888BwnY3exoNR5PZ'
    + N'9nV7IRDu7rscN0POCen2eu14qW1/DRDgo54MB30+9SgSKoGw3T0/LlhaPfPb/UFAgPlezOarTQMHPpeRWD23w2OdJcmZvo+HYPMl7cWvAML27XFWRctREr9dDQQYb54qWv1JQEB37dNuexEQxBa6bnqDET9UMaF/R/bsbQEvYDIkS295ifgd'
    + N'buidYTzzXNDPm91s0qv2NZxFfxQQGof0FBkhwgBQ8Djdh/+O6oBg/bXfvxrGcjabEDVMbH9rYIoxH3cw3+gGhE8BAliiOn1AweJ9Wu9v8iMT4GLs93vDeJzPMHdUEMXvjFDazEm+3w0InwAEeJMPkBQ63xpv+3cv+letWdG1TF3rDcZELqzI'
    + N'Ip1bIL4aCIkh7QaEjwOhJUj98XS5Mbb7/cis0xAS8hwLsTBBsbCbL1AqtL8RCP0bED4DCPA1Yya4ATB4H/ZUOzwViXAM4jh2XeuPCRRmq4GWGf9uQPiZQIC3A/n7v3aw7A813fKiBskMkA+LrRxTBShsnza76RjWafEGhB8MhJagjSB/f/20'
    + N'H/V0+xA1wUEiGEJMiH3ov++NrbFcDARJvOkIPxYILSzDYuyetvtBF6RBdAyi5oQJsY6ujQEJu8102ImR8NVA+DW7SYQPAwFmDyqHbJ+27z3diaJjGJ1HAIV/W50hIGFjTEedO/HrgfALJ/X+BoQPAeEOIlgWv7brvwAH3vkwiHPjI/vviASS'
    + N'b4Qm598ChN1zBRlrLGxzsyx+CAhi+2GMtWqe9j3zcCJKsVpxPEYORQIpR/UbgLDbrOYVNI1rYNUDYZ1zNWxuQCgAoR2PztgPQB740aUEGZCtyet6u1ktMO3uN3gfoSrbqILSCnrVQAD7SK4M29bY3IDAAgGn7mm9Xe/Hf3MulQeJTDD7KBKw'
    + N'lIx49/nxCMtJX6vrdSIeYTnbGixtZ8u3GxAYIEAxOywQZez75kdwgHqCq473a4yR6qOa8MkJLqsJ8WfwqSOejFCCupsaS73+eL65ASEFAszc6gnvuNdqIxCabB4ifYAiAXIrMFTuk0PVYnRdHLM4KksTbTR/uwGBAiEpKbjeT2gaQ3jmtiFt'
    + N'fwyteG14iUuXfCYQ1stJTVzcKSCsyUjv2jnqYHW9zQ0IKRBIua31fqQfiD0xbG5WLGRHHyOrh0AAkdD/bCCUC8adl9cwqMhruAEhAwJJhwJdUfNiEBwO5yAhjI60PZUIid3/sxNchMsTXNarnijyMp0eb0sDBQJkecRjftOc8J/Rv4KDrnvN'
    + N'kRCG2D72WUO0yuAqgVCR+9j+k3Mfz9813I8WyCLZNfjRPyNTsD2/oX0RtMv/9+ykJGcQeOoIdw3VQIBJ67UvBcLdZwPhk5JgMT9XvAgIoEuJrStaGkgCIPgd/+6SuliWp4OFsakZydQ9C2ox+qgimL39U1YKmAcEo0Ed6sok2PZ1AgHTTU8N'
    + N'iguEeJ99PUBIxgYiQf9n4Kq6rwu6ZzdYHrCI1gEaBybU3II6vM7fxjEQdiQ9jQcEKHcBlzrtFo/aolibFi+2rxQIJLOyxRtUu9UWa4CwHGs1He++GAhJNY319l2Dkhf4gWvwj35ycQhDqLxreZpggZqAtRLUWEMglYDRYMkBAk5aT6i3D9YU'
    + N'yrgXrxEImFmp1Z7dUgEESL8anZoNNvlMUSQkOS5t+slAuMPddIyE/Vh3dc8RBAf+ASCEp4AQ6HFb29NdqJnRj+VB7HYS+UAAU+9q2K/KV3qI62FdVDrnrtX6LiBgEtagX5eEVQEEQMKkejbu8zzL+aOVuEDYbQxjU1NQcWNsjF2FspgdUvE2'
    + N'txwnUuEEBk3QazMfaQElKJiieo6pHB3HAXnwlNzW0O4qgbB9285mCz4tIdRNvKsqpvW4jBOravMfvwcI4BCbzisG9YhJWFVAANZm1R37rOlEFiTTdpEcS0NUcICwWc2m09ljVTGEt5fZdDZdvO34voY2bCA3MRD2XmSbWC7PbIADoiSYAqwK'
    + N'JhTuhp3j0zoVCBXex5hbqI5ZQUuUJTXl9R7HNTRAp+c3AQGSsJ4rxrTBs7Y6VUCo6bhbzJgjsKBMgZPFj5sgE8pAgHwvkC/DSUVZjB0RP4PR7OmV64YGtC7JfLwu3w8egM5RMUypmXchclQbdEbv8P7Xjs7XCI3B1UCoW6zijWdFPMJ6s10u'
    + N'qgkrbra+Cwh10ZRgLmhXAqEu6mq1TE/kkSWMGToGSHiGjsmRCLtEVemN5ly/W6KQiP1lIU2eRii1wdRKVo7XF8sJbcdyPAxfPZ4syx5gGLNruXboWK+btBw0sRldBATIVxpVA4EkdVZTcobX1QEhPvrlAiCwVjSsfXpgHL2eXgICKYzRgmIR'
    + N'qPU9VWwNgOAYvDkfCPEWEq+9T/f/eXdcFwLa3Sg+mCMIKxTFI9lWHECC2MP/WNO3NHYwrgZ9GRBiY+dlRbnJ4UrXCASsdHcREKBeUCvmG2qf5mKGfLD3FICA52XF5inQ+hY1/hYRR/fEj2KGIKXZE7zK17/ebch63E/Bdw9YOCTmw+PR9/0g'
    + N'Jt/HP5OlCo6BfDAjZ2a//xUvO8ZikhT8vBAI+MouBQKp0/8nAYGcyCMm9WtyMQJQwaoIhKzuHDlSblNtxiyVXcyAcAeHTy3IKXkvq6ntziC5FeM44PAux+UbGeFoN8hx0vrD94VrT5cvBAdvv6ZjWunoe4Cg/aFAUGLjLUtFIMAXT+vO8Q5w'
    + N'2mHcWEU1OTbTCUTqeLqGy29/vb+vdsYTYGEywqAecpab47iUHNuC/FdIeuxjBuweNMz31VuiFWF1m5ZwA8KnA4FTHp0DBKpQ4Js2ONx30iPn5pVAgEYa5LyBMeL1ZYWf99p4eoX3/AZlz8G2kYvxAghAZR64uN8aT+vXVSwONlvMeEvvdwPC'
    + N'9wEB5v7xH+tKv0Y9EFDDgyzYxfPzK91lrp8MyH2KaWckZ1sbr/EPr2vDiJ+F7Xe/YJM/0JgaCTcgfCcQOkUlgUSNtRsBgdQ8gZJzUB6BnQNAgwF4gNcdE8oKoPU6t/1/nC0xK751oj7CzwdC/ycAgWOl3y1GND2ZB4TC/IBP574/gqoXu3LM'
    + N'/5pSaWdvvIItZ1Cok4FA2FwChMlHgIAo+vKTYJsBoT+7CAgdumsoRBbDrmG02FQdA1w+27pQtT//sazLRya3SAml8Ryx8LxuULNr8zKfruIiSuVTqR93lwxdvPBs6Hg8cDb0y64c+co/e5dXgzf2oXOw+KvibOhG9o2LMvGeZ6NEyBZPWUM7'
    + N'wiDHIvkK7rLYKyNfVc+YZ4d9ke3lr+KxaCUfHkzYQ384Xk7nS3BWPVeUodvtno1nqOI3e8QsI15ZtbY4vMAcS4DbWxqX5C+S8dyLo9I7fEsSI8vhImXIGbjN4p4WjyZTPArl7XwgwLcKDh3jwpoPZG2QXcbqDyZdXXgYTY1Nkvv5ZDznxojZ'
    + N'a6DhpVdxakTman/6YmSJowswRfEqJCI4HqBW1ng5A5/ayxqq2qVPhG7413a1gGu78bBPzNcdToCxeIcp1s9nkTFHliDlZmqc2TMdDx5otjTKd+UBQRI1cNDk2z7CW2sLdx1mlmmaLVzAKVyfxdoTJIgP7xFai9V5Y8LM8oc7MfU5ga8hseqB'
    + N'TdcieRnTGU3+nC0G4v3/sRHag0V6cT6bDR/YTxWGAR96mjg67lWEToptIigeYJ84Ghur+XTKPBEdnYvHCVTb7PdaVeU2Ey1hPJ2fRTFLYqsznM/m51IyHjClT6a8C7wYhhKL8Vlxwr3EzjJNsyV3HyzPGxS+BFHksHWy43TERPrKGBlA6WDB'
    + N'YgFZq/1hKfmTmf1BlhrK7OtLV4f9ujPrwTkd89ABy1F/MBjSRw6HA0BAL4nIaXdadeEBUPj6HEKW8KmSwI7ijM5JiQ5twLsrP5bwIZtMdkKxpnnFhTNZG/bpsWPauR1zwdGyoIKd1wNykxNzim9eqPm7KPrbtX1Lcf+dTnVSiQgnLJ2Iqrsg'
    + N'VDvG1d1lQd5i1WPFM1hsn7jQPputZDT3Fw8oi1BS0aKXRCiROtj3SdpWq8wWlExP6J5zVUyvip1Gsy22RXRtwr/jXiAq8K9mbwqe0T6DGJbarfaZxHTOP7Z+oHD1ns2Da2dqczt3QSxPYRO6b6cys31mxyLfUlfO/fdG/7tEgldv03CjG93o'
    + N'Rje60Y2+SxeREzpfIaE95cv1oOTR0o8a940+l2TmkHFFub2PbyadknpuTyXt2r3kwQrzcLWQ3vUFpNFnazcMkLfhHA8Qowz/MoWz3ie6RI4xefr5bxFWA912kzscXNv8WiRAiDAdty0oNxwgECJa+uR8IFB/yPlAABxY+VhpR/9KJOBZpz71'
    + N'8t+AQIAQQg50CP+6AAhhAD2D8HwgSBirDQXh8ckkaQJSujxdkm8S4Tslgh+XR7tEIsQl2c4HgoKHD4dMdbYAGHC+FghUFN2A8H1AUJISTAQHjmXZHkGC+XWvRBZMOyFTuPlzvgsIMi5IcbkFyPbG3YOD58Lcvs3v8WghdaVKIEgZlS0+kqxI'
    + N'DBAkpWSXkXJUxFBSpzGAp6rdrgqgCrCusyBVs1C2COWvME8qXuL9IqsJKfwbV1q5qsfFaXPlYoAdOx8I8GYLi2r5m2clQu0jin8r9DRyOHc8tiRB6Db8EeQlS+EetS55SfkkYSJ3qwfBZUqqbXPNcQSoknVTW5DOBQKJjMna6FmEDGuOyYBQ'
    + N'sMvgl6D0su49Bcs+MJpaUhQezh2XyG27knnwDgAoJXeP7kkWEmsUw69UuFRlPlK5BiUla6tJMROFXW/9vCTzqzDPv9blDtiEujxeSkdaVJkBgiKopuOxBGc9MrMCmz/47UDLKIQH+ItZ4IuPiEPusq+dBQL9VS0YNzn3sFiBEbNACFYX5Ddp'
    + N'rKJ4oZeseEywR6j+hWEcrVyWmzFdtHKVmXKson4Ef+lZm/y8XRcOejb/MJYMCLnoWSaKNh0RsQIUKJvPXOmf7LqazlgKBCjIpPGdPtx7wFuUJUbLTQjCvDN+YyBkl7qlzWK3cvuIVi6vxsrFZyq/65AFzS7Mm3SNfi3yjv3YkhObd4MSEIgu'
    + N'dyTVMZB8bAu1NSM79QwBENAck6GItctA6R94RLE7qAM9aidIgQAiwRLUTL8qsOlTNjMWhIyF1BJmJfH/xLgVAyG71E1rTsS/2JxfFKpnSHkrFxQHcRkrF9knxUwFlCmsbWQx0p8wHhxpmyMWGrKvcH8qyRrNngmrJELSxmfLZ8U1mNMR1UqE'
    + N'uPRPUDzbAQxG3eTTYJK5+JbtEps+ZSGddHbf2/VoRlBIJcIxOUMg+/6TX2zOL0rRypU8L4BxpGsXMNXjMRUwTEEb1U0xnlQo/VL7SHOzgZ2NxSH2lKTubgYEMh+k1m5MbnY2Ax1RYo6hzoIja5chxiKYQ8+h3ZP+h3TC4LM5Jj/Cd8NBQpFN'
    + N'Whs49NONBQuE7DyijwAhs3LBbVzbdnz4rx/pGU6KTAX0lORUbCj0tsiJQwZPCpdfm5qAQj8I03KJ/O2jpLphEEQ21aZVK4r7wEY/t6lU012DVvBe+AGurgmZXiwTYEK0xE4gSS49kDzAYmHKCTY1K5l0ECvpa3Oo18hy02PuPwKENA0d7mbh'
    + N'ekWEfGgz6A0S40fMlJ0yRdtIaA9J2thkAkwYSHB9IiEdfhTgVq0LppxuEQgwYPhMQ6iy241Joo46kHOp7iRDT2b7CH/RhVboebDwgm0o6Q4fmh9E1HrULSgJ+CJLSCixKdByQiHCRsoBAdZgtE6FhKiOcAEQEH1hqrgg9whHGIlcYIrwUGAq'
    + N'QXiXrnm4HSLzi52OgS10r25lCI/U+aryTczEQRtGpqSmgUSyy3FVV5iYUcBC61QHBAGTPiK0M33UYZDganl3U8rmMWFTkTUvM0UqOcbhvHJyVHV+13A+ELqZlctTieRTiYueDk6hLGdM6YmsCylT3YxxUybBNjI5Ncu5NnVRzuSpGZvQykCI'
    + N'dwT0w0uGV5jYGiDAfB4PBzQ6p79IVpSiT2YULz/VUx01t8OSSmxmjIcpmykQiMA5JPQBIKS/JO8NGIehHNPBZZ8DZcpN2aRShZlNNfkFZtNVBOlqgSB0q5xOqYEufZNnAEGKDXNdbgxI9mWQ3kF2oKzAmmpZICQzLFUyTgzVZmbskzOt7lIg'
    + N'2BTFWmblklIgBFym8kCA2uUaeZBUms0fBISyZnEGEGqDgRx2CYEVOENCtpTwgVDNOEpelb/nuBgIHN2OB4QSm+lMIThBkbhaP0MzIJBAbzCvJNoeKIJnAaHcnQcEXEPCtPJz7s45IEB3VqctM45LuqDKTGj95wFBymL1c0DgMKUI+WKpPtla'
    + N'gJyTPhLv//0SQcp9E2dLhHx3kweEeOuQICHM6aE5iZB3kvIYt4Uvlgg6hym680g1H/gv7iCVHywRYo8ZFF9NKZmCxkCAvzQz65/Gx+a152yXiHv3Q2azl7Kv3S6wwGVc6n4lEEIuU0qpoDrYDzw4bkOSfzAQYAG3PZ5jqhkQFLAAcboXgSBl'
    + N'SyqR8OldpHKFwewep5Wb3wwEPlNK5meh7hvkD9cH5ccCAWwB8B59QnnHVCMgKMQZGJS6F4GAXp7MnAC7NqUMBOq6il1BTLD1dwKBx1RqT0PnY7riHYkDU/mhQABPQpCMJfDPlwhxMbDY0pI7Nq4EBPiAVJdBQmrkrpYIwTVKBNaGjCELXpSy'
    + N'H/jxGTw/EQgg3g7pzgzNNYEfngEExnNY6F4GQuJupkeU0MsMEEJ6ZkRAq8x9EAjWJwCBx5TCBCjpaPRm1ofrQ0IzIKTm39RSk7ZpAIScA84i3bnbx3QZSb14eB+poCxaepG0gq/hy4EA338VU5mmbTNC4YIEoGsAArzg1EnkaGdvH2GRTM4P'
    + N'JzaVmu0j3TpQhx3cKFlOedvHM+Lwa4AQMDv+jxiUTuZxsWfm5Y0kPwYIrJdNI5YaVT4DCGmEMvEcgvcGupclghS7NYkzO3Nu0reU8zUwtiIFo8/lDwABQ+Oon7AJEOSMzRwQqpiKPY4KyfiHk/DCbM1TfiIQ7LyX7VynkxWmgalKtYmZ1SkS'
    + N'zyJfIiifKBEyNeQzTMynkv7NMAnEiFz5+nUEieN9TDWC2Mt2ltOJnU+5ywcCdDWBeuTjlIRuaqmpBYIU92K8ws2BkDhAs/s1cTqlD5SqgZBrg6sgEnW/W1TTKWXuXA0QYIqkvCuVC4RMatQC4ajLJyRCPngdjctAcYCXJKiVQMhZDRWJ9CrG'
    + N'IzSTCOQXiHyg+UtcIIQFNiUS6ZwgT2KcznVMwTh08hBF0WkMxdW5obtZYIoDyz+iFsJywqKOQNu4mLMDg9Y82ian9SiMhVWVGA8Cjdvp4c9wC7cgERQSs+BjL0i6k/VjtmuQC/EzMZuE4AvzD/7hPIkgkUdIJKoOjjdNjTtlIKTKTYhafhcP'
    + N'aBdceGCmVVQzRY2iXYzlOAQYi4CXqJIcXl1gSvqWSAwRUdWcNPAulQhU2/OTNumuPg+E9HWRsEM23jCGDQnXQqLKILs0BBgBme5JkvlyZamCTUJxDFwaCd1MIijZI9hw4zIQMN4wZVxOdjuYkCmUmTLZvD9kKm1j4WG6VCXg7bqFK8l91byA'
    + N'7g0tXYH8oKiY1yBh8Codsa3Lqp5ad4pAMDODganJpQhkjGBVFd2OiiZmXA0gvBCtFHD7LAaU3p1hE04p0OOcVA02ZGHW5gyJED+ChOMrUiUQyoxbh5B5IAlMTURGUMmUjimc0L0Ll5K5Df2DLlxbZEr28lASu4wtlA1nZ8K6j/k2OWjLzMxh'
    + N'FlLqdzmkYINDQ49RUDIxx0Ynctmjge1HUKkkicsmIY+8gTSErgkQAKCkJ74bsPXaTCk9XhSzpCcWkJizA32JTKh6Wu2HYQqis3uUcamLyyA8jVzKAK4IV5nYEKQZGOHRK+U1xK8paxMdD2mbPBCIMTne+R3YPBEzCn2me+SGBSDAJ489Az/L'
    + N'BDlGbEkuOc9m/HaCoCLBpQoImZcDn2SxSYj8BJc84z74xtnkFeIi4zGV7SJI6o6fKEl+4ndy1CusHQh5eDa6QuKj6I+QyWMH5GB6VHG6bIEjbpv8YhfnSJIjpA++zc5GQO3x4KIDYRF3Pwap0hRX4orPnCaPifJB7VB+gWUhzp0L2DxFAEKJ'
    + N'8QwI8GuQ9cU34ppsPjYCIW5zCHKMHzPGffJAKXuJsMjY5NUXmGI/ePyI4Bb+kR7BE6F5VrrKEhlo/cyiv3WnkDAa+03ybexymzTj0yuXIlJy3Q+mmeaUssGrNltV7WDnvbUFNpO4dZO1YDoVTHES8g6uqebFM7+GEqzxTph/YD66WijHWbhm'
    + N'wQef59uzZEG60mIpED1kx+c+Y1K3TQ+ANnPAVtM28IosXhuaA27F7ayc40mg3TEh3qTdLVb4Q0/aBvko7LAAjCmbCR+myrSR65iyXJftiHcvtFG4TOUYhwdqpQou9UzFT5dMizaxwdT0iTj4L3vzPVVjHJpJAAAAAElFTkSuQmCC'
;

UPDATE dbo.Setting SET Value = @Logo WHERE Name = 'LogoDataUri' AND ISNULL(Value, N'') = N'';
GO

-- Moved here from the upgrade region on purpose: it calls fn_ChargeRate, which is not created
-- until the object region further up. In the upgrade region it worked on an empty database - the
-- guard meant the body never ran, so the missing function was never resolved - and failed the
-- moment it met a database with time entries in it. A data backfill that needs the new functions
-- belongs after they exist.
-- Every time entry gets the rate it was charged at, including the ones already invoiced: voiding
-- an invoice puts its time back in play, and an entry with no rate would then bill at nothing.
-- Guarded on ChargeRate IS NULL, so re-running never re-prices anything.
IF COL_LENGTH(N'dbo.TimeEntry', N'ChargeRate') IS NOT NULL
   AND EXISTS (SELECT 1 FROM dbo.TimeEntry WHERE ChargeRate IS NULL)
BEGIN
    UPDATE te
    SET te.RateBand       = ISNULL(te.RateBand, te.RateType),
        te.BaseRate       = r.BaseRate,
        te.RateMultiplier = 1,
        te.ChargeRate     = r.BaseRate,
        te.RateSource     = 'Backfill'
    FROM dbo.TimeEntry te
    JOIN dbo.Engagement e ON e.EngagementId = te.EngagementId
    CROSS APPLY dbo.fn_ChargeRate(te.EngagementId, te.RateType,
                                  CASE WHEN EXISTS (SELECT 1 FROM dbo.Agreement a WHERE a.EngagementId = te.EngagementId)
                                            OR e.BillingMode = 'Hourly'
                                            OR (dbo.fn_IsOutOfHoursRate(te.RateType) = 1 AND e.OutOfHoursRate IS NOT NULL)
                                       THEN 'hour' ELSE 'day' END,
                                  CAST(te.WorkStart AS date)) r
    WHERE te.ChargeRate IS NULL;
    PRINT N'Logged time now records what it was charged at (' + CONVERT(nvarchar(10), @@ROWCOUNT) + N' entries).';
END
GO

-- The version this script installs. Molehill Manager finds it by matching this exact INSERT
-- (Installer.ScriptVersion), so bump the literal with every schema change and leave the line's
-- shape alone. The message below reads the number back rather than repeating it: a second copy
-- drifts, and this one still said 2.8.0 on the day 2.9.0 went to live.
INSERT dbo.InstallHistory (Version) VALUES ('2.10.0');
DECLARE @Installed varchar(20);
SELECT @Installed = Version FROM dbo.InstallHistory WHERE InstallId = SCOPE_IDENTITY();
PRINT N'Molehill Admin ' + @Installed + N' installed.';
GO

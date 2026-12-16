/* =============================================================================================
   Database design review - acknowledgement list
   ---------------------------------------------------------------------------------------------
   OPTIONAL. The review runs perfectly well without this.

   WHAT IT IS FOR
     The review reports what it finds, every time, which is correct and quickly becomes tiring.
     Some findings you have read, agreed with, and decided not to act on yet. This table lets you
     say so, with a date, so the review stops raising them until that date passes:

       "Yes, that default constraint has a generated name. We know. There are bigger fish to
        fry. Don't tell me again until 15 February 2027."

     On that date it comes back by itself. Nothing is forgotten, only postponed.

   WHAT IT IS NOT FOR
     Hiding things you do not want to read. An acknowledged finding never disappears: it leaves
     the main findings list and appears in its own section, with the date and the reason you
     gave, and it is still counted in the headline score. The score shown is always the score of
     the database, not the score of the database minus the parts you have agreed to ignore.
     If you want something genuinely left out of the review altogether - a third party's schema,
     a staging table nobody owns - use @ExcludeSchemas or @ExcludePatterns in the review itself.
     That is a different decision and it is reported differently.

   WHAT THIS SCRIPT DOES
     Creates one table, dbo.DatabaseReviewAcknowledgement, in the database you run it against.
     That is all. It is safe to run more than once: it creates nothing that is already there.

     The review script itself still writes nothing, ever. It reads this table if it exists and
     says so in the report either way. It skips this table when reviewing the database, so the
     furniture does not end up in the report.

   WHAT IT NEEDS
     CREATE TABLE in this database, once. After that, whoever runs the review needs SELECT on
     dbo.DatabaseReviewAcknowledgement, and whoever parks a finding needs INSERT and UPDATE.
     The review degrades quietly if it cannot read the table - it reports everything, and says
     in the not-checked list that it could not read the acknowledgements. It never fails shut.

   HOW TO USE IT
     See the worked examples at the bottom of this file.
   ============================================================================================= */

SET NOCOUNT ON;

IF OBJECT_ID(N'dbo.DatabaseReviewAcknowledgement', N'U') IS NOT NULL
BEGIN
    PRINT N'dbo.DatabaseReviewAcknowledgement already exists. Nothing was changed.';
END
ELSE
BEGIN
    -- Every constraint here is named explicitly rather than left to SQL Server, because the
    -- review complains about generated constraint names (NAM-007) and a tool that trips its own
    -- check is not a good look.
    CREATE TABLE dbo.DatabaseReviewAcknowledgement
    (
        AcknowledgementId int IDENTITY(1,1) NOT NULL,

        -- which check, as it appears in the report: 'NAM-007', 'TYP-003', and so on
        CheckCode         varchar(12)       NOT NULL,

        -- which object, as a LIKE pattern over schema.object (and .column or .index where the
        -- finding names one), WITHOUT the square brackets the report puts round the parts.
        -- '%' on its own parks the whole check. See the examples at the bottom.
        ObjectPattern     nvarchar(520)     NOT NULL
            CONSTRAINT DF_DatabaseReviewAcknowledgement_ObjectPattern DEFAULT (N'%'),

        -- the day it comes back. NULL parks it indefinitely, which should be rare and is
        -- reported differently from a date, so that nobody loses track of it.
        ParkedUntil       date              NULL,

        -- why. Required on purpose: an acknowledgement with no reason is indistinguishable in
        -- six months' time from somebody having quietly turned a check off.
        Reason            nvarchar(400)     NOT NULL,

        AgreedBy          nvarchar(128)     NOT NULL
            CONSTRAINT DF_DatabaseReviewAcknowledgement_AgreedBy DEFAULT (SUSER_SNAME()),
        AgreedOn          datetime2(0)      NOT NULL
            CONSTRAINT DF_DatabaseReviewAcknowledgement_AgreedOn DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT PK_DatabaseReviewAcknowledgement
            PRIMARY KEY CLUSTERED (AcknowledgementId),
        CONSTRAINT UQ_DatabaseReviewAcknowledgement_CheckObject
            UNIQUE (CheckCode, ObjectPattern),
        CONSTRAINT CK_DatabaseReviewAcknowledgement_Reason
            CHECK (LEN(LTRIM(RTRIM(Reason))) > 0),
        CONSTRAINT CK_DatabaseReviewAcknowledgement_ObjectPattern
            CHECK (LEN(LTRIM(RTRIM(ObjectPattern))) > 0),
        -- Binary collation on purpose. A LIKE character range follows the collation's SORT
        -- ORDER, not code points, so under a CI_AS collation '[A-Z]' quietly accepts lowercase
        -- and accented letters too. Strict here is deliberate: a check code typed in lower case
        -- would never match anything in the report, and failing at INSERT is far better than an
        -- acknowledgement that sits in the table for a year silently doing nothing.
        CONSTRAINT CK_DatabaseReviewAcknowledgement_CheckCode
            CHECK (CheckCode COLLATE Latin1_General_BIN2 LIKE '[A-Z][A-Z][A-Z]-[0-9][0-9][0-9]')
    );

    PRINT N'Created dbo.DatabaseReviewAcknowledgement.';
    PRINT N'The review will pick it up on its next run. Nothing is parked yet.';
END
GO

/* =============================================================================================
   WORKED EXAMPLES - none of these run. Copy the one you want.
   ---------------------------------------------------------------------------------------------

   The pattern is matched against the object name as the report shows it, but with the square
   brackets removed, so [dbo].[Order].[Unit Price] is matched as dbo.Order.Unit Price.

   Underscore is a single-character wildcard in LIKE, and SQL Server names are full of
   underscores, so escape them with a backslash where you mean a literal one. The review uses
   ESCAPE '\' throughout, here and in @ExcludePatterns, so it is the same dialect in both places.

   ---------------------------------------------------------------------------------------------
   1  One specific finding, until a date.

      Careful with generated names. [DF__Order__Quantity__0A9D95DB] ends in a hash of object ids,
      so it is different in every database the schema is deployed to and changes again the next
      time the constraint is dropped and recreated. Pattern the stable part and let the hash go,
      or the acknowledgement will silently stop matching after the next release.

        INSERT dbo.DatabaseReviewAcknowledgement (CheckCode, ObjectPattern, ParkedUntil, Reason)
        VALUES ('NAM-007', N'dbo.Order.DF\_\_Order\_\_Quantity\_\_%', '2027-02-15',
                N'Known. Generated constraint name. Bigger fish to fry this quarter.');

   ---------------------------------------------------------------------------------------------
   2  Every finding on one table, until a date.

        INSERT dbo.DatabaseReviewAcknowledgement (CheckCode, ObjectPattern, ParkedUntil, Reason)
        VALUES ('OLD-001', N'dbo.Customers\_bak\_%', '2027-04-01',
                N'Migration leftovers. Being dropped after the April release.');

   ---------------------------------------------------------------------------------------------
   3  A whole check, everywhere, indefinitely. Use sparingly - this is close to turning a check
      off, and the report will say that it is parked with no date.

        INSERT dbo.DatabaseReviewAcknowledgement (CheckCode, ObjectPattern, ParkedUntil, Reason)
        VALUES ('TYP-003', N'%', NULL,
                N'money is a deliberate house standard here. Settled, not revisiting.');

   ---------------------------------------------------------------------------------------------
   4  What is parked, and what is about to come back.

        SELECT CheckCode, ObjectPattern, ParkedUntil, Reason, AgreedBy, AgreedOn,
               Status = CASE WHEN ParkedUntil IS NULL                        THEN 'indefinitely'
                             WHEN ParkedUntil <  CAST(SYSUTCDATETIME() AS date) THEN 'expired, being reported again'
                             WHEN ParkedUntil <= DATEADD(day, 30, CAST(SYSUTCDATETIME() AS date)) THEN 'back within the month'
                             ELSE 'parked' END
        FROM dbo.DatabaseReviewAcknowledgement
        ORDER BY CASE WHEN ParkedUntil IS NULL THEN 1 ELSE 0 END, ParkedUntil, CheckCode;

   ---------------------------------------------------------------------------------------------
   5  Change your mind. Deleting the row brings the finding back on the next run.

        DELETE dbo.DatabaseReviewAcknowledgement
        WHERE  CheckCode = 'NAM-007' AND ObjectPattern = N'dbo.Order.DF\_\_Order\_\_Quantity\_\_%';

   ---------------------------------------------------------------------------------------------
   6  Push a date back. Worth doing deliberately rather than by habit: a finding that has been
      postponed three times is telling you something about the finding, or about the backlog.

        UPDATE dbo.DatabaseReviewAcknowledgement
        SET    ParkedUntil = '2027-09-01',
               Reason      = N'Still known. Deferred again at the June review.',
               AgreedBy    = SUSER_SNAME(),
               AgreedOn    = SYSUTCDATETIME()
        WHERE  CheckCode = 'NAM-007' AND ObjectPattern = N'dbo.Order.DF\_\_Order\_\_Quantity\_\_%';

   ============================================================================================= */

# What the database review needs, for whoever approves it

A Molehill Data Services **database review** looks at how one Azure SQL database is **built**:
its indexing, its keys, its data types, the names, what has been left behind, the code in it and
its settings. It is **read-only**: it installs nothing, writes nothing, changes no setting, and in
its default mode cannot read a single row of your data.

It is one T-SQL script. Nobody signs in to anything, nothing is installed, and the whole run takes
seconds. You can read the script before it is run, and we would rather you did.

This is a different review from the **estate health check**, which looks at an instance:
configuration, backups, maintenance, recoverability, versions. On Azure SQL Database there is no
instance in that sense, which is exactly why this one exists.

## The short version

One database user, in no privileged role, with **three grants**. No `db_owner`, no
`db_datareader`, no fixed role of any kind, and no ability to read your application data.

```sql
CREATE USER [mds_review] WITH PASSWORD = '...';   -- or FROM EXTERNAL PROVIDER for Entra ID

GRANT VIEW DATABASE STATE TO [mds_review];
GRANT VIEW DEFINITION     TO [mds_review];
GRANT SELECT ON sys.sql_expression_dependencies TO [mds_review];

-- No role membership. No SELECT on any table of yours. Stop here.
```

That is less than the account used for Molehill Watch monitoring, and less than the estate health
check asks for.

The third grant is on **one system catalog view**, not on any of your data. It is needed because
`sys.sql_expression_dependencies` requires `SELECT` in its own right, on top of `VIEW DEFINITION`,
and without it the two checks that find code referring to objects that no longer exist cannot run.
If you would rather not grant it, the review still works and says in grid 4 that those two checks
were skipped.

### Entra ID, which is what most of you will want

The account above can be a SQL login, but on Azure SQL Database it is more usually an Entra ID
(formerly Azure AD) account, and if your tenant requires MFA then it has to be:

```sql
CREATE USER [review@yourtenant.com] FROM EXTERNAL PROVIDER;
```

then the same three grants. Either a named guest account for us, or a group you put us in, works.
A group is easier to take away afterwards, and it shows in your own access reviews.

We connect with `-Authentication EntraInteractive`, which opens a browser and signs in through
your tenant's normal sign-in, **multi-factor authentication included**. Nothing is stored, nothing
is cached beyond the token's own lifetime, and the sign-in is yours to see in your sign-in logs
like any other. There is no need to hand us a password, and we would rather you did not.

The other modes exist for the cases where interactive sign-in is not what you want:

| Mode | What it is for |
|---|---|
| `EntraInteractive` | A browser prompt, MFA and all. The normal one |
| `EntraIntegrated` | The Entra identity the machine already holds, where the machine is joined to your tenant. No prompt |
| `EntraManagedIdentity` | The managed identity of a VM or container, if the review is run from inside your own Azure estate |
| `EntraDefault` | Whatever the Azure identity chain finds, for an environment that is already set up |
| `EntraPassword` | An Entra account and password, which cannot satisfy MFA and so is a last resort |
| `Sql` / `Token` | A SQL login, or a token you issue us yourself |

### What each grant actually buys

Not taken from documentation. Measured, by building a login with nothing at all and granting one
permission at a time (`Tools\Test-HealthCheckPermissions.ps1`):

| Granted, cumulatively | Checks that run | What that grant adds |
|---|---:|---|
| nothing at all | 5 | the database settings, and empty schemas |
| `VIEW DEFINITION` | 18 | every code check, `sp_` naming, generated constraint names, sequences |
| `VIEW DATABASE STATE` | 63 | all of structure, indexing, keys and data types |
| `SELECT` on `sys.sql_expression_dependencies` | 65 | modules referring to objects that are not there |
| plus a server-level performance grant | 66 | the missing-index suggestions |

At no level does the review fail. A permission that is not granted costs that check and says so in
grid 4; it never costs the run.

**The last row is a platform difference and is listed for honesty.** That measurement was taken on
SQL Server, where the missing-index DMVs need `VIEW SERVER PERFORMANCE STATE`. Azure SQL Database
has no server to have state, and documents those same DMVs as needing only `VIEW DATABASE STATE`,
so the three grants above should cover everything. That last point is the one thing in this
document taken from Microsoft's documentation rather than from our own testing, and we will
confirm it on the first database we are pointed at.

## What it looks at

| Area | Examples of what it reports |
|------|-----------------------------|
| **Structure** | Heaps, missing primary keys, constraints that are disabled or that the optimiser no longer trusts, foreign keys with nothing indexing the child side, identity columns running out of room |
| **Indexing** | Duplicate indexes, indexes made redundant by a wider one, indexes written to but never read, what SQL Server says is missing, fill factors giving away space, indexes splitting pages |
| **Keys** | GUID keys, what they cost here in bytes and in page splits, and the fill factor question that follows |
| **Data types** | Deprecated types, money held in float, unbounded columns, fixed-width padding, collations that disagree with each other, and widths nobody chose |
| **Naming** | Reserved words, names that cannot be written without brackets, `sp_` procedures, constraints SQL Server had to name itself, invisible characters, and names that disagree by a letter with the spelling used everywhere else |
| **Leftovers** | Tables whose names say backup or copy, two tables with identical columns, empty tables, tables written to but never read, empty schemas |
| **Code** | `SELECT *`, scalar functions that cannot be inlined, multi-statement table functions, cursors, `NOLOCK`, dynamic SQL built by concatenation, views stacked on views, modules referring to objects that no longer exist |
| **Settings** | Compatibility level, scoped configurations changed from default, automatic statistics, Query Store, stale statistics, large uncompressed tables |

## Leaving things out

A real database is full of objects that are nobody's to change: a maintenance solution, a
diagnostic kit, a migrations table, whatever change data capture put there. Reporting on them is
worse than useless, because forty findings about somebody else's schema bury the four about yours.

Three ways to say so, in increasing order of bluntness.

- **A schema.** `@ExcludeSchemas` takes a comma-separated list. `cdc`, `tSQLt` and `HangFire` are
  excluded out of the box; add your own, `dba` being the usual one.
- **A pattern.** `@ExcludePatterns` takes `LIKE` patterns matched against `schema.object`, so
  `dba.%` skips a schema's worth, `%\_CT` a naming family, and `__EFMigrationsHistory` one table.
- **Recognising the tool.** `@ExcludeKnownTools` is on by default and knows the usual suspects:
  Ola Hallengren's maintenance solution, the First Responder Kit, `sp_WhoIsActive`, Entity
  Framework migrations, DbUp, FluentMigrator, Quartz, replication, change tracking, SSMS diagrams
  and more.

That last one only acts when the tool's **signature object** is actually present. A table called
`Queue` is Ola Hallengren's only if `CommandLog` is there too; otherwise it is yours and is
reviewed like anything else. Without that check, excluding by name alone would quietly hide an
application's own table for sharing a name with somebody's utility.

Those are settings in the `SETTINGS` block at the top of the script, so in SSMS you edit them and
press F5. Running it through `Save-HealthCheckReport.ps1` instead, they are passed as `-Set`:

```powershell
.\Save-HealthCheckReport.ps1 -Server contoso.database.windows.net -Database Orders `
    -Authentication EntraInteractive `
    -Set @{ ExcludeSchemas = 'cdc,tSQLt,HangFire,dba'; ExcludePatterns = '%\_CT,__EFMigrationsHistory' }
```

`-Set` reaches every setting there is, whatever its type, and quotes strings for T-SQL on the way
in so a pattern with an apostrophe in it stays a pattern. A name that is not a setting, or a value
of the wrong kind, is refused before anything connects. `-ListSettings` prints the lot, with types,
defaults and what each one does, read out of the script itself so it cannot go stale.

**Everything left out is counted and named**, in the same grid as the checks that could not run,
with examples. An exclusion that hides itself is indistinguishable from a database with nothing
wrong, which is the one thing this report must never be. If you disagree with something being
excluded, you can see that it was.

## Findings you have already decided about

A review that tells you the same thing every month, after you have read it and decided not to act
yet, trains you to stop reading it. That is a worse failure than missing something.

So findings can be **parked**: acknowledged, with a reason and a date, after which they come back
by themselves.

> Yes, that default constraint has a generated name. We know. There are bigger fish to fry.
> Don't tell me again until 15 February 2027.

`Client\Install-ReviewAcknowledgements.sql` creates one small table,
`dbo.DatabaseReviewAcknowledgement`, in your database. That is the only object this product ever
creates, it is optional, and the review itself still writes nothing: it reads the table and
nothing more. Creating it needs `CREATE TABLE` once; after that, running the review needs `SELECT`
on it and parking a finding needs `INSERT`.

Each row is a check code, a pattern for the object, a date and a reason:

```sql
INSERT dbo.DatabaseReviewAcknowledgement (CheckCode, ObjectPattern, ParkedUntil, Reason)
VALUES ('NAM-007', N'dbo.Order.DF\_\_Order\_\_Quantity\_\_%', '2027-02-15',
        N'Known. Generated constraint name. Bigger fish to fry this quarter.');
```

**The object is matched as a pattern, and that is not a convenience.** The names most worth parking
are exactly the ones `NAM-007` exists to complain about - `DF__Order__Quantity__0A9D95DB` - and the
generated part of those is a hash of object ids. It is different in every database the schema is
deployed to, and it changes again the next time the constraint is dropped and recreated. An
acknowledgement pinned to the literal name would stop matching after your next release and nobody
would notice. Pattern the stable part and let the hash go.

Patterns are matched against `schema.object` (and `.column` or `.index` where the finding names
one) **without** the square brackets the report puts round the parts, using the same `LIKE` dialect
and the same `ESCAPE '\'` as `@ExcludePatterns`. `%` on its own parks a whole check.

Four things are true of a parked finding, and all four are deliberate:

- **It does not disappear.** It leaves the findings list so that list stays about what is
  outstanding, and it appears in grid 6 and in its own section of the written report, with the date
  and the reason you gave. A review that quietly dropped things would be worth less than one that
  repeats itself
- **It still counts in the score.** The headline number is the score of the database, not the score
  of the database minus the parts you have agreed to ignore. If parking raised the score, the score
  would measure how much had been acknowledged rather than how the database is built. The report
  also shows what the score would be without them, clearly labelled, because that is a fair
  question to ask
- **It comes back on its date**, with no action from anybody. A row with no date is parked
  indefinitely and is reported as having no date, so it cannot be mistaken for a dated one
- **A reason is required.** In six months an acknowledgement with no reason is indistinguishable
  from somebody having quietly turned a check off

`@AsAtDate` answers "what will the February review look like" without waiting for February.

If the table is missing, unreadable, or not there at all, **every finding is reported** and the
report says in the not-checked grid which of those happened. It never fails the other way. An
acknowledgement naming a check code that does not exist is called out by name rather than sitting
in the table for a year doing nothing.

This is a different decision from `@ExcludeSchemas` and `@ExcludePatterns` above, and it is
reported differently. Excluding says *do not look at this object*. Parking says *you looked, you
were right, and we will deal with it in April*.

## Spelling, and what the check will not do

Two of the naming checks look at how words in object names are spelt, and both are written to be
quiet rather than thorough.

The first **measures the database against itself**. It splits every table and column name into
words, counts how often each one appears, and reports a rare word that is one swapped pair of
letters away from a word the database uses everywhere else: `CsutomerComment` among eighteen other
`Customer` columns. There is no dictionary and no assumption about English. A name is only odd if
the schema as a whole disagrees with it, and the report says how many times each spelling appears
so you can judge it.

The second is **a short list of misspellings that genuinely turn up in column names** - `adress`,
`recieve`, `seperate`, `quanity` - for the case where a word is spelt the same wrong way
throughout and the first check therefore has nothing to compare it against.

**What neither will do is guess at abbreviations.** Any word shorter than five characters is
ignored outright, so `tbl_cnt`, `qty`, `amt` and `desc` are never considered, and a deliberate
shortening has nothing in the schema to disagree with it in any case.

Both are reported as what they are: a consistency problem in the schema. A column whose name
differs by one letter from the one used everywhere else costs everybody autocomplete, and makes a
query written from memory fail in a way that reads like a data problem. That is true regardless of
how the name came to be that way, and the report does not speculate about it.

## What you get back

Seven grids, in this order.

1. **Run header** - what was reviewed, in which mode, how long it took, and a score out of 100
2. **Category summary** - where the problems are concentrated
3. **Findings** - the report, ordered by measured impact. This is the one to read
4. **Not checked** - every check that could not run, and why
5. **Fix scripts** - generated statements, to read before running
6. **Parked** - findings you have already acknowledged, with the date each one comes back. Empty
   unless you are using the acknowledgement list described below
7. **The written report** - the same findings as a document rather than a grid: one self-contained
   HTML file with no stylesheet, no script and no image, so it survives being e-mailed and opens
   anywhere. This is the thing that gets sent on. It can be turned off with `@HtmlReport = 0`

A 200 KB report does not come out of SSMS by hand, because SSMS cuts a grid cell at 65,535
characters by default and the file then looks complete until somebody scrolls to the bottom.
`Tools\Save-HealthCheckReport.ps1` runs the same script and writes the file, and refuses to save
one whose length does not match the length the script says it should be.

Each finding carries four things that are deliberately kept apart:

- **Impact**, a number out of 100: **how serious the finding is**, and nothing else. A column
  typed `text` scores 90 whether the table holds eight rows or eight million, because Microsoft
  removing the type does not care how full it is
- **Rows**, the size of what the finding was found on, shown separately rather than folded into
  the impact. Findings are ranked by impact and then, among equally serious ones, the larger table
  is listed first. A finding with no table behind it - a database setting - sorts to the top of its
  band, because it has no row count for applying to everything rather than for being small
- **Class** - **Action** means it is costing something now, **Warning** means it probably wants
  fixing but a person has to judge it, **Info** implies no action at all
- **Confidence** - how far that check can be trusted on its own evidence. Some of them are
  inherently approximate and say so rather than being dressed up

Impact used to be multiplied by the size of the table, which put a `text` column on a small table
at 27 and an awkward column name at 60. The size argument is a real one, but multiplying the two
together produced a number that measured neither, so they are now kept apart: seriousness ranks,
size orders.

Grid 4 matters more than it looks. A short report is not the same as a clean database, and that
grid is how the difference is visible.

### The house style

The written report comes in two dresses, chosen with `@Brand`:

| `@Brand` | What it looks like |
|---|---|
| `molehill` (default) | The Molehill Data Services look, matching every other document you get from us |
| `landc` | The L&C house style, for a review that is going to live in your own documentation |

What changes is the palette, the type and the heading. What does not change is anything that
carries meaning: the same findings, in the same order, with the same wording, the same caveats and
the same scores. The test suite asserts exactly that, by running both and comparing the document
between the heading and the footer byte for byte. A brand that could quietly alter a finding would
be a liability rather than a feature.

The `molehill` version says on its face that Molehill Data Services prepared it and carries the
company registration in the footer. The `landc` version carries no attribution at all: no supplier
name, no contact address and no company registration. You paid for the review, so it is yours to
re-run and to file, and it reads as a corporate document about one database rather than as a
supplier's letter. It sets the mark in type from L&C's own published colours rather than embedding
a logo, and fetches nothing from anybody's servers: the file stays self-contained.

## The optional data sampling mode

Metadata can tell you a column is declared `nvarchar(4000)`. Only the data can tell you it has
never held more than eleven characters.

There is therefore a switch, `@SampleData`, which is **off by default**. With it on, the script
additionally reads your data to measure the longest value actually stored in each column, which
columns are `NULL` in every row, and which Unicode columns hold nothing but ASCII.

- It needs `SELECT`, which the permissions above deliberately do not grant
- It reads with ordinary `SELECT` statements and writes nothing
- No value is ever reported: only lengths, counts and whether a non-ASCII character exists
- Grid 1 states in as many words that application data was read, which is what belongs in your
  change record
- Each table is read once. Nothing is estimated from a sample, because "never longer than eleven"
  is a claim about every row

If you would rather it never touched your data, leave it off. The report then says which findings
were not available instead of guessing at them.

## What this account cannot do

| Cannot | Detail |
|--------|--------|
| Read your data | `VIEW DEFINITION` and `VIEW DATABASE STATE` do not grant `SELECT`. It is refused, unless you separately grant it for the sampling mode above |
| Change anything | No `ALTER`, no `CONTROL`, no `db_owner`, no `db_ddladmin`. Every statement in the script is a `SELECT` |
| Create anything | The only objects it makes are temporary tables in `tempdb`, which disappear when the connection closes |
| Reach another database | Azure SQL Database has no cross-database access, and nothing here attempts it |
| Reach the operating system | There is none to reach |
| Run the fixes it suggests | The fix scripts are **text in a grid**. Nothing executes them, and no version of this script ever will |

## What it costs to run

Measured on a 400 MB database of 60 tables: **under a tenth of a second** in the default mode, and
**about a fifth of a second** with data sampling on.

Two things scale with your database rather than with the number of checks, and both are bounded:

- **Index measurement.** The one genuinely expensive call reads the structure of each index. It is
  run in its cheapest mode, only for the largest `@MaxIndexesForPhysical` indexes, and never for
  small tables. Anything left out is listed in grid 4 rather than quietly dropped
- **Data sampling**, when enabled, reads each table once. Tables over `@MaxRowsToSample` are
  skipped and said to be skipped

It takes `SET LOCK_TIMEOUT 5000`, so it cannot sit blocking a release, and every check is wrapped
so that one refused permission costs that check rather than the run. It is safe to run on a
production database during working hours, and we normally do.

**Being straight about the limits of our testing:** the largest database this has been timed on is
400 MB. On a database of hundreds of gigabytes the two items above will dominate, and we would
agree the bounds with you before the first run rather than discovering them on your system.

## Things the report will tell you about itself

A review that overstates its evidence is worth less than one that does not, so three limits are
stated in the findings themselves rather than buried here.

**Index usage counters are reset when the database comes online**, and on Azure SQL Database that
includes a failover and a change of service tier, neither of which anybody necessarily noticed. So
"this index is never read" really means "not read in the N days since the counters were reset", and
the report says what N is. Below a week it declines to make the claim at all, because telling you
to drop the index your month-end report depends on is the most expensive mistake this script could
make.

**Missing index suggestions are suggestions.** SQL Server records what would have helped one query
shape. It does not know what indexes already exist, never counts the cost of maintaining what it
asks for, and makes no attempt to combine its own suggestions. They are reported as information at
low confidence, and acting on them unread is how a table ends up with nineteen indexes.

**Running it twice in sampling mode is not the same as running it once.** With `@SampleData` on,
the script reads every table, and SQL Server records that read like any other. So on a second run
those tables are no longer "never read". Within a single run it is safe, because the usage figures
are captured before the sampling starts, but the first run against a database is the one whose
never-read findings are untouched by the act of looking. In the default mode nothing is read and
the question does not arise.

**The code checks read text.** A `SELECT *` inside a comment reads the same as a real one, and a
comment saying "no `SET NOCOUNT ON` here" contains the words and silences that check. Those checks
are marked accordingly. Where a finding could be read from the catalog instead of from text, it is.

## On GUID keys specifically

This is contested ground, so the report does not take a side. It reports what was measured on
**your** database: the width of the key, how many indexes inherit it, the fill factor, the actual
fragmentation, and the actual number of pages allocated. Then it separates three things that are
usually run together.

**The width** is arithmetic and nobody disputes it. A `uniqueidentifier` is 16 bytes against 4 for
an `int`, and the clustering key is stored in every row of every nonclustered index on the table.

**The splitting** is a measurement, not an assumption. Random values arrive in no order, so an
insert lands in the middle of the index, and if that page is full the page splits. Whether that is
happening on a given table is in the numbers, and a quiet table somebody has worried about for
years looks quite different from one that is genuinely churning.

**What to do** is where the usual advice goes wrong. The lever is the fill factor, not the data
type: free space in a page absorbs an insert into the middle without a split, and a fill factor
matched to the insert rate between maintenance windows can run a long time with very few splits.
Two things follow. `REORGANIZE` strips out exactly the free space that was preventing the splits,
so on an index like this it makes matters worse rather than better. And the familiar 5% and 30%
fragmentation thresholds are the wrong trigger here, because such an index sits at low
fragmentation and then goes over a cliff.

This follows Jeff Moden's work on the subject rather than the conventional advice. It is worth
knowing that the sources disagree with each other, and we would rather you saw that than took our
word for it:

- Moden's argument, including his objection that most published GUID tests populate their test
  tables in a way that never reproduces the problem:
  <https://www.sqlservercentral.com/forums/topic/guids-as-clustered-index/page/4>
- His "Black Arts" index maintenance talk, which is where the fill factor case is made:
  <https://glass.sqlugs.com/2021/04/05/april-8-2021-jeff-moden/>
- The conventional position, for contrast:
  <https://www.mssqltips.com/sqlservertip/6595/sql-server-guid-column-and-index-fragmentation/>

For what it is worth, our own fixture reproduces the effect only when rows are inserted in small
batches into a table that already has data. A single bulk insert of thirty thousand random GUIDs
gets sorted on the way in, fills pages in order, and barely splits at all, which is precisely the
flaw Moden objects to.

## If something is refused

| Refused | What the report loses |
|---------|----------------------|
| `VIEW DEFINITION` | Most of it. Indexes, columns, constraints and code all become invisible. At that point the review is not worth buying, and we would say so rather than deliver a thin report |
| `VIEW DATABASE STATE` | Everything that depends on measurement: index usage, page splits, fragmentation, statistics freshness, Query Store. The design findings survive |
| `SELECT` (sampling mode) | Only the three findings that prove a column is the wrong size. Everything else is unaffected, and this is the default position anyway |

## What the review is run from

A laptop or jump box with PowerShell and the `SqlServer` module:

```
Install-Module SqlServer -Scope CurrentUser
```

That module is what supplies `Microsoft.Data.SqlClient`, and every Entra mode needs it. The
client in the box, `System.Data.SqlClient`, cannot do Entra at all: on .NET it has no interactive
mode, and on .NET Framework the integrated and password modes go through ADAL, which Microsoft
retired. So there is nothing to fall back on, and the scripts say so plainly rather than failing
later with something unreadable. Modules are per PowerShell edition, so it has to be installed in
the one the script is actually run in.

Nothing is installed on your side, in Azure or otherwise.

## Summary for a change record

> A read-only review of one Azure SQL database, run as a single T-SQL script from a machine we
> control, over the normal SQL Server port. One contained database user granted exactly
> `VIEW DATABASE STATE` and `VIEW DEFINITION`, in no role. The account cannot read application
> data, cannot change any object or setting, and creates nothing outside temporary tables in
> `tempdb`. The script takes a lock timeout so it cannot block, bounds its one expensive call, and
> completes in seconds. Nothing it recommends is executed: the suggested fixes are returned as text
> for your own staff to review. An optional mode reads column lengths and null counts from the data
> to prove where a column is over-provisioned; it requires `SELECT`, is off unless explicitly
> requested, and reports no data values.

---

*Molehill Data Services Ltd. Registered in England and Wales, company no. 17219913.*

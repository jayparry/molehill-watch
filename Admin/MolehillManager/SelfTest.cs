using System.Data;
using Terminal.Gui;

namespace MolehillManager;

/// <summary>Headless checks: every screen and form against a real MolehillAdmin, with a fake console.</summary>
public static partial class SelfTest
{
    private static int _pass, _fail;

    static SelfTest()
    {
        // the output encoding is ConsoleHost's job now. Setting it here threw when the app became
        // windowed and there was no console yet - and in a static constructor that arrives as a
        // TypeInitializationException, at whatever moment something first touched SelfTest.

        // errors come back as FAIL lines, not as a dialog nothing can dismiss. Named in full
        // because SelfTest.Ui(AdminDb) is the read-only suite, and would win the lookup here.
        MolehillManager.Ui.Headless = true;
    }

    private static void Check(string name, bool ok, string detail = "")
    {
        if (ok) _pass++; else _fail++;
        Console.WriteLine($"{(ok ? "PASS" : "FAIL")}  {name}{(detail == "" ? "" : "  -  " + detail)}");
    }

    private static T? Step<T>(string name, Func<T> action, Func<T, string?>? verify = null)
    {
        try
        {
            var result = action();
            var problem = verify?.Invoke(result);
            Check(name, problem == null, problem ?? "");
            return result;
        }
        catch (Exception ex)
        {
            Check(name, false, AdminDb.Explain(ex).Replace("\n", " | "));
            if (Environment.GetEnvironmentVariable("MM_TRACE") == "1") Console.WriteLine(ex);
            return default;
        }
    }

    private static void ExpectError(string name, Action action, string mustContain)
    {
        try
        {
            action();
            Check(name, false, "no error raised");
        }
        catch (Exception ex)
        {
            var msg = ex is FormatException ? ex.Message : AdminDb.Describe(ex);
            Check(name, msg.Contains(mustContain, StringComparison.OrdinalIgnoreCase), msg.Replace("\n", " | "));
        }
    }

    private static int Finish()
    {
        Console.WriteLine();
        Console.WriteLine($"{_pass} passed, {_fail} failed.");
        return _fail == 0 ? 0 : 2;
    }

    /// <summary>The config file: missing values, plain-text migration, DPAPI encryption, dialogs. No database needed.</summary>
    public static int Config()
    {
        var folder = Path.Combine(Path.GetTempPath(), "MolehillManager-configtest-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(folder);
        var path = Path.Combine(folder, ConfigStore.FileName);
        const string pw = "S3cret-Pa55word!";
        try
        {
            Step("explicit --config path is used", () => ConfigStore.Resolve(path), r => r == path ? null : r);

            // --install installs into the CONFIGURED database and cannot be pointed elsewhere, so a
            // -c naming a test copy would have installed over live. See Program.InstallRefusal: the
            // refusal has to name the database it would really have used, because the whole danger
            // is that the command reads as though it targets the copy.
            Check("--install on its own is not refused", Program.InstallRefusal(null, "MolehillAdmin") == null);
            Step("--install refuses a -c, naming the database it would really have used",
                 () => Program.InstallRefusal("Server=localhost;Database=MolehillAdmin_pitest;Integrated Security=true", "MolehillAdmin") ?? "",
                 r => r == "" ? "not refused"
                      : !r.Contains("[MolehillAdmin]") ? "does not name the configured database: " + r
                      : r.Contains("pitest") ? "quotes the connection string back, which is the misreading it exists to stop: " + r
                      : r.Contains("-c") ? null : "does not mention -c: " + r);

            var fresh = ConfigStore.Load(path, out var existed);
            Check("no file: first run, server missing", !existed && fresh.Missing().Contains("server"), string.Join(", ", fresh.Missing()));
            Check("no file: output folder defaulted", fresh.OutputFolder == AppConfig.DefaultOutputFolder, fresh.OutputFolder);

            // hand-edited file: comments, trailing comma, plain-text password
            File.WriteAllText(path, """
                {
                  // edited by hand
                  "Connection": { "Server": "SQL01", "Database": "MolehillAdmin", "Authentication": "SqlLogin", "User": "mm", "Password": "S3cret-Pa55word!", },
                  "OutputFolder": "D:/Invoices",
                }
                """);
            var c1 = ConfigStore.Load(path, out _);
            Check("comments and trailing commas accepted", c1.Connection.Server == "SQL01");
            Check("plain-text password picked up", c1.Secret == pw && c1.PlainTextSecretFound);
            Check("complete config has nothing missing", c1.Missing().Count == 0 && !c1.NeedsSecretPrompt, string.Join(", ", c1.Missing()));
            ConfigStore.Save(path, c1);
            var text = File.ReadAllText(path);
            Check("saved file has no plain-text password", !text.Contains(pw) && !text.Contains("\"Password\""));
            Check("saved file has the encrypted password", text.Contains("\"PasswordEncrypted\":"));
            var c2 = ConfigStore.Load(path, out _);
            Check("encrypted password reads back", c2.Secret == pw && !c2.PlainTextSecretFound && !c2.SecretUnreadable);
            Check("connection string carries it", c2.BuildConnectionString().Contains(pw));

            // Windows names typed with single backslashes
            File.WriteAllText(path, """{ "Connection": { "Server": "SQL01\INST", "Authentication": "Windows" }, "OutputFolder": "D:\reports\new" }""");
            var cb = ConfigStore.Load(path, out _);
            Check("single backslashes taken literally", cb.Connection.Server == @"SQL01\INST" && cb.OutputFolder == @"D:\reports\new", cb.Connection.Server + " " + cb.OutputFolder);
            ConfigStore.Save(path, cb);
            var cb2 = ConfigStore.Load(path, out _);
            Check("and survive a save and reload", cb2.Connection.Server == @"SQL01\INST" && cb2.OutputFolder == @"D:\reports\new", cb2.Connection.Server + " " + cb2.OutputFolder);
            File.WriteAllText(path, text);

            // someone else's (or a corrupted) encrypted password
            File.WriteAllText(path, text.Replace(c2.Connection.PasswordEncrypted!, Convert.ToBase64String(new byte[64])));
            var c3 = ConfigStore.Load(path, out _);
            Check("unreadable encrypted password: asked for again", c3.SecretUnreadable && c3.NeedsSecretPrompt);

            // not remembered
            c2.Connection.SavePassword = false;
            ConfigStore.Save(path, c2);
            var c4 = ConfigStore.Load(path, out _);
            Check("'remember' off: nothing stored, asked each time", !File.ReadAllText(path).Contains("\"PasswordEncrypted\":") && c4.NeedsSecretPrompt);

            // Windows sign-in never stores a secret
            c2.Connection.Authentication = "Windows"; c2.Connection.SavePassword = true; c2.Secret = "ignored";
            ConfigStore.Save(path, c2);
            Check("Windows sign-in stores no secret", !File.ReadAllText(path).Contains("\"PasswordEncrypted\":"));

            // what gets asked for
            var c5 = new AppConfig { OutputFolder = "x", Connection = { Server = "SQL01", Authentication = "SqlLogin" } };
            Check("SQL login without user: user name asked for", c5.Missing().Contains("user name"));
            c5.Connection.Authentication = "EntraServicePrincipal";
            Check("service principal without id: client id asked for", c5.Missing().Contains("client id"));
            c5.Connection.Authentication = "Bogus";
            Check("unknown sign-in method: asked for", c5.Missing().Contains("sign-in method"));
            c5.Connection.Authentication = "EntraServicePrincipal"; c5.Connection.User = "app-id";
            Check("secret needed but not saved: password prompt", c5.Missing().Count == 0 && c5.NeedsSecretPrompt);

            foreach (var method in AppConfig.AuthMethods)
                Step($"connection string builds: {method}", () =>
                {
                    var c = new AppConfig { Secret = "x", Connection = { Server = "SQL01", Authentication = method, User = "u" } };
                    return c.BuildConnectionString();
                });

            Check("--tui asks for the terminal, whatever the default is",
                Startup.ChooseFrontEnd(tuiAsked: true) == FrontEnd.Terminal);
            Check("saying nothing gets the default",
                Startup.ChooseFrontEnd(tuiAsked: false) == Startup.Default);
            // the default moved to the window at the end of Phase 3, once the window could do
            // everything the terminal could. This check is still the tripwire: move the line again
            // and it fails, with --help, README.md and Admin/MolehillManager/README.md to follow
            Check("the default is the window, as everything written down says",
                Startup.Default == FrontEnd.Window, Startup.Default.ToString());
            Check("and --gui asks for it too, so a script that says so keeps working",
                Startup.ChooseFrontEnd(tuiAsked: false, guiAsked: true) == FrontEnd.Window);
            Check("while --tui still gets the terminal, which is what works with no desktop",
                Startup.ChooseFrontEnd(tuiAsked: true, guiAsked: true) == FrontEnd.Terminal);

            // column names are written for SQL; the window has room to say them properly
            Check("a run-together column name is given its spaces back",
                Output.Heading("OpenTickets") == "Open tickets" && Output.Heading("DueBy") == "Due by",
                Output.Heading("OpenTickets") + " / " + Output.Heading("DueBy"));
            Check("a one-word name is left alone", Output.Heading("Ref") == "Ref" && Output.Heading("Client") == "Client");
            Check("and initials are not taken apart",
                Output.Heading("PO") == "PO" && Output.Heading("SLADue") == "SLADue", Output.Heading("SLADue"));
            Check("nothing at all comes back as nothing", Output.Heading("") == "");

            Check("--gui asks for the window, whatever the default is",
                Startup.ChooseFrontEnd(tuiAsked: false, guiAsked: true) == FrontEnd.Window);
            // the terminal is the one that can do everything, so it wins the argument
            Check("asking for both gets the terminal",
                Startup.ChooseFrontEnd(tuiAsked: true, guiAsked: true) == FrontEnd.Terminal);

            // what a part-built window offers: everything on show, the parts not built yet greyed
            // and saying where to go meanwhile. Hiding them would be the very thing being fixed.
            var part = ActionRules.Prepaid("PP-14", "Open", invoice: "MDS-INV-2026-0009", used: 4m)
                .Only(new[] { "prepaid-sell" }, "Not in the window yet.");
            Check("an action the window can do is still offered",
                part.ById("prepaid-sell")?.Enabled == true);
            Check("one it cannot is greyed, not dropped",
                part.ById("prepaid-usage") != null && part.ById("prepaid-usage")?.Enabled == false,
                part.ById("prepaid-usage")?.DisabledReason ?? "(enabled)");
            Check("and says so",
                part.ById("prepaid-usage")?.DisabledReason == "Not in the window yet.",
                part.ById("prepaid-usage")?.DisabledReason ?? "(enabled)");
            Check("an action that did not apply anyway keeps its own reason, which says more",
                part.ById("prepaid-invoice")?.DisabledReason?.Contains("MDS-INV-2026-0009") == true,
                part.ById("prepaid-invoice")?.DisabledReason ?? "(enabled)");
            Check("and nothing is lost on the way",
                part.Actions.Count == ActionRules.Prepaid("PP-14", "Open", "MDS-INV-2026-0009", 4m).Actions.Count);

            // which row a screen comes back to after a refresh. The terminal UI remembers the row
            // number, so anything inserted above moves you to a different row without saying so;
            // the window remembers the row.
            static DataTable Rows(string column, params string[] values)
            {
                var t = new DataTable();
                t.Columns.Add(column, typeof(string));
                foreach (var v in values) t.Rows.Add(v);
                return t;
            }
            var refs = Rows("Ref", "MW-0001", "MW-0002", "MW-0003");
            Check("a Ref column identifies a row", RowKey.KeyColumn(refs) == "Ref", RowKey.KeyColumn(refs) ?? "(none)");
            Check("and a row is remembered by it", RowKey.Of(refs, 1) == "MW-0002", RowKey.Of(refs, 1) ?? "(none)");
            Check("a row inserted above does not move the selection",
                RowKey.Reselect(Rows("Ref", "MW-0000", "MW-0001", "MW-0002", "MW-0003"), "MW-0002", 1) == 2,
                RowKey.Reselect(Rows("Ref", "MW-0000", "MW-0001", "MW-0002", "MW-0003"), "MW-0002", 1).ToString());
            Check("the row that was selected having gone, the number is used",
                RowKey.Reselect(Rows("Ref", "MW-0001", "MW-0003"), "MW-0002", 1) == 1);
            Check("an empty table selects nothing", RowKey.Reselect(Rows("Ref"), "MW-0002", 1) == -1);
            Check("a column that repeats does not identify a row", RowKey.KeyColumn(Rows("Ref", "A", "A", "B")) == null);
            Check("nor does one with a blank in it", RowKey.KeyColumn(Rows("Ref", "A", "", "B")) == null);
            Check("a table with nothing identifying falls back to the row number",
                RowKey.Reselect(Rows("Client", "x", "y", "z"), "x", 2) == 2);
            Check("and a row number past the end is brought back in range",
                RowKey.Reselect(Rows("Ref", "A", "B"), null, 9) == 1);
            var both = Rows("Ticket", "MW-00001", "MW-00002");
            both.Columns.Add("Ref", typeof(string));
            both.Rows[0]["Ref"] = "A-1"; both.Rows[1]["Ref"] = "A-2";
            Check("Ref is preferred to Ticket when a table has both", RowKey.KeyColumn(both) == "Ref", RowKey.KeyColumn(both) ?? "(none)");

            // In a Section for the same reason the GUI suite's parts are: a throw in here used
            // to take the whole run down without printing a summary, so a mutation pass could
            // not tell a failing check from a broken harness.
            Section("the shared rules, the tree and the Today page", () =>
            {
                // The app's error policy, which both front ends share through AdminDb.Explain. Worth
                // being exact about what the special case is for, because a mutation pass showed it
                // changes nothing today: Describe of a FormatException with nothing inside it returns
                // precisely the message, and every FormatException the app throws is bare. So the rule
                // only bites when one carries an inner exception - which is what the third check below
                // is, and without it, replacing Explain with Describe breaks no test at all.
                var bare = new FormatException("Minutes: 'half an hour' is not a whole number.");
                Check("what someone typed is shown as the app wrote it",
                    AdminDb.Explain(bare) == bare.Message, AdminDb.Explain(bare));
                Check("and for a bare one that is the same as the full description",
                    AdminDb.Describe(bare) == bare.Message, AdminDb.Describe(bare));
                var wrapped = new FormatException("Covered from: 'soon' is not a date (use yyyy-mm-dd).",
                    new InvalidOperationException("Sequence contains no elements"));
                Check("a sentence about what was typed is not padded out with the detail underneath it",
                    AdminDb.Explain(wrapped) == wrapped.Message, AdminDb.Explain(wrapped));
                Check("while the full description keeps that detail, for the places that want it",
                    AdminDb.Describe(wrapped).Contains("Sequence contains no elements"), AdminDb.Describe(wrapped));
                var failed = new InvalidOperationException("The database is not there.", new IOException("the disk went away"));
                Check("anything not about typing is described in full, inner exceptions and all",
                    AdminDb.Explain(failed) == AdminDb.Describe(failed) && AdminDb.Explain(failed).Contains("the disk went away"),
                    AdminDb.Explain(failed));

                // ---- the left-hand tree, with no window. What the app offers, and where you are in it.
                static DataTable Work(params (string Client, string Ref, string Type, string What, string Raw)[] rows)
                {
                    var t = new DataTable();
                    foreach (var c in new[] { "Ref", "Client", "Type", "What", "_EngagementType" }) t.Columns.Add(c, typeof(string));
                    foreach (var r in rows) t.Rows.Add(r.Ref, r.Client, r.Type, r.What, r.Raw);
                    return t;
                }
                var tree = Nav.Build(Work(
                    ("Zeta Ltd", "MW-A-0007", "Molehill Watch", "2 instance(s) monitored", "Monitoring"),
                    ("Acme Ltd", "MW-A-0003", "Molehill Watch", "4 instance(s) monitored", "Monitoring"),
                    ("Acme Ltd", "C-0012", "Consultancy", "Upgrade to SQL Server 2022", "Consultancy")));
                Check("the tree offers the same five places every time",
                    tree.Select(n => n.Kind).SequenceEqual(new[]
                        { NavKind.Today, NavKind.Clients, NavKind.Tickets, NavKind.Billing, NavKind.Settings }),
                    string.Join(", ", tree.Select(n => n.Label)));
                var clients = tree[1].Children;
                Check("a client is one line however much work they have", clients.Count == 2,
                    string.Join(", ", clients.Select(c => $"{c.Label} ({c.Children.Count})")));
                Check("and they are in the order someone would look a name up in",
                    clients.Select(c => c.Label).SequenceEqual(new[] { "Acme Ltd", "Zeta Ltd" }),
                    string.Join(", ", clients.Select(c => c.Label)));
                var acme = clients.First(c => c.Label == "Acme Ltd").Children;
                Check("a support agreement is called what it is, not how many instances it has",
                    acme.Any(n => n.Label == "Molehill Watch"), string.Join(", ", acme.Select(n => n.Label)));
                Check("and a consultancy engagement is called by its project name",
                    acme.Any(n => n.Label == "Upgrade to SQL Server 2022"), string.Join(", ", acme.Select(n => n.Label)));
                Check("each one carries the raw type, so the page is picked from data and not from a label",
                    acme.FirstOrDefault(n => n.Key == "C-0012")?.EngagementType == "Consultancy",
                    acme.FirstOrDefault(n => n.Key == "C-0012")?.EngagementType ?? "(none)");
                Check("the breadcrumb says where you are",
                    Nav.Breadcrumb(tree, NavKind.Engagement, "C-0012") == "Clients › Acme Ltd › Upgrade to SQL Server 2022",
                    Nav.Breadcrumb(tree, NavKind.Engagement, "C-0012"));
                Check("for one of the fixed places it is just that place",
                    Nav.Breadcrumb(tree, NavKind.Today) == "Today", Nav.Breadcrumb(tree, NavKind.Today));
                Check("and something no longer in the tree has no breadcrumb rather than a made-up one",
                    Nav.Breadcrumb(tree, NavKind.Engagement, "C-9999") == "",
                    Nav.Breadcrumb(tree, NavKind.Engagement, "C-9999"));
                Check("an engagement is found by its reference", Nav.Find(tree, NavKind.Engagement, "MW-A-0003") != null);
                Check("the tree is there and navigable before any data is",
                    Nav.Build(null).Count == 5 && Nav.Build(null)[1].Children.Count == 0);
                Check("and a table without the columns it needs is treated as no data, not as a crash",
                    Nav.Build(new DataTable()).Count == 5);
                var wrongTable = new DataTable();
                wrongTable.Columns.Add("Something", typeof(string));
                wrongTable.Rows.Add("else");
                Check("a table with rows but not the columns gives no clients, rather than one with no name",
                    Nav.Build(wrongTable)[1].Children.Count == 0,
                    string.Join(", ", Nav.Build(wrongTable)[1].Children.Select(c => $"'{c.Label}'")));

                // ---- the Today page's figures
                static DashboardView Dash(int openTickets, params (string Column, decimal Value)[] money)
                {
                    var tickets = new DataTable();
                    tickets.Columns.Add("Ticket", typeof(string));
                    for (var i = 1; i <= openTickets; i++) tickets.Rows.Add($"MW-{i:00000}");
                    var m = new DataTable();
                    foreach (var (column, _) in money) m.Columns.Add(column, typeof(decimal));
                    if (money.Length > 0) m.Rows.Add(money.Select(x => (object)x.Value).ToArray());
                    return new DashboardView(new DataTable(), tickets, new DataTable(), new DataTable(),
                        m.Rows.Count > 0 ? m.Rows[0] : null);
                }
                var tiles = Today.Tiles(Dash(3,
                    ("MonthlyRecurringRevenue", 4250m), ("DraftInvoicesTotal", 0m), ("UnpaidSentTotal", 1200.5m),
                    ("OverdueTotal", 0m), ("PaidThisYear", 18400m), ("UnbilledConsultancy", 640m)));
                Check("every figure the database reports is shown", tiles.Count == 7,
                    string.Join(", ", tiles.Select(t => t.Label)));
                Check("money shows the pence", tiles[0].Value == "£4,250.00", tiles[0].Value);
                Check("and halves are not lost", tiles[2].Value == "£1,200.50", tiles[2].Value);
                Check("the open tickets are counted, after the money",
                    tiles[^1].Label == "Open tickets" && tiles[^1].Value == "3", tiles[^1].Value);
                var some = Today.Tiles(Dash(0, ("MonthlyRecurringRevenue", 1m)));
                Check("a figure the database does not report is left out, not shown as a bare pound sign",
                    some.Count == 2 && some.All(t => t.Value != "£"), string.Join(", ", some.Select(t => $"{t.Label}={t.Value}")));
                var quiet = Today.Tiles(Dash(2));
                Check("with no money reported at all, the ticket count is still shown",
                    quiet.Count == 1 && quiet[0].Value == "2", string.Join(", ", quiet.Select(t => t.Label)));

                // the colours an alert gets, as palette keys. That these are the same colours the
                // dashboard e-mail uses is checked against the install script itself, in --selftest-gui.
                Check("a high alert is coloured as the dashboard the clients receive colours it",
                    Today.AlertColour("High") == ("StatusRed", "StatusRedInk", true));
                Check("and normal and low the same way",
                    Today.AlertColour("Normal") == ("StatusAmber", "Ink", true)
                    && Today.AlertColour("Low") == ("StatusInfo", "Ink", false));
                Check("a priority nobody has heard of is left uncoloured rather than guessed at",
                    Today.AlertColour("Critical") == null && Today.AlertColour(null) == null);
            });

            Application.Init(new FakeDriver(), null);
            try
            {
                foreach (var method in AppConfig.AuthMethods)
                    Step($"settings dialog builds: {method}", () =>
                    {
                        var c = new AppConfig { OutputFolder = "x", Connection = { Server = "SQL01", Authentication = method } };
                        using var d = SetupDialog.Create(c, path, "Self test", out _);
                        return 0;
                    });
            }
            finally { Application.Shutdown(); }
        }
        finally
        {
            try { Directory.Delete(folder, true); } catch { }
        }
        return Finish();
    }

    /// <summary>
    /// The real start-up path on a fake console: a config file without a server, so the settings screen opens,
    /// explains what is missing, is filled in and saved, and the app connects with what was written.
    /// </summary>
    public static int Setup(string server)
    {
        var folder = Path.Combine(Path.GetTempPath(), "MolehillManager-setuptest-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(folder);
        var path = Path.Combine(folder, ConfigStore.FileName);
        File.WriteAllText(path, "{ \"Connection\": { \"Database\": \"MolehillAdmin\", \"Authentication\": \"Windows\" } }");
        var outFolder = Path.Combine(folder, "out");
        try
        {
            var config = ConfigStore.Load(path, out var existed);
            Check("config without a server is incomplete", config.Missing().SequenceEqual(new[] { "server", "output folder" }), string.Join(", ", config.Missing()));

            // no Application, no driver: start-up asks through IStartupPrompts and nothing else
            var prompts = new ScriptedPrompts
            {
                // the server and folder are what is missing; the refresh is typed over to prove that
                // a setting the file already had a value for is written back as changed
                Fill = draft => { draft.Server = server; draft.OutputFolder = outFolder; draft.AutoRefresh = "7"; return draft; }
            };

            var cs = Step("start-up asks, saves and connects (with no console of any kind)",
                () => Startup.Connect(prompts, config, path, existed, forceSetup: false, loadFailed: false),
                r => r != null ? null : "gave up: " + (prompts.InstallRefused ?? prompts.Refused ?? prompts.Trail));

            // This suite points at the REAL configured database, so it is the one place a self test
            // could install over production. It never will now - ScriptedPrompts refuses unless a
            // test opts in - but if the script is ever ahead of that database, start-up offers an
            // upgrade and everything below this line fails for reasons that look unrelated. Said
            // plainly here so the next person reads one sentence instead of debugging six failures.
            Check("the configured database is current, so no install was offered",
                prompts.InstallRefused == null, prompts.InstallRefused ?? "");
            Check("settings screen said what was missing", prompts.Why?.Contains("server") == true, prompts.Why ?? "(never asked)");
            Check("settings screen was handed what the file already said",
                prompts.Offered?.Database == "MolehillAdmin" && prompts.Offered?.Server == "" && prompts.Offered?.Authentication == "Windows",
                $"{prompts.Offered?.Server}/{prompts.Offered?.Database}/{prompts.Offered?.Authentication}");
            Check("asked once, and nothing else", prompts.Seen.SequenceEqual(new[] { "settings" }), prompts.Trail);
            var saved = ConfigStore.Load(path, out _);
            Check("server written to the config file", saved.Connection.Server == server, saved.Connection.Server);
            Check("output folder written and created", saved.OutputFolder == outFolder && Directory.Exists(saved.OutputFolder), saved.OutputFolder);
            Check("auto refresh written as typed", saved.AutoRefreshMinutes == 7, saved.AutoRefreshMinutes.ToString());
            Check("saved config is complete", saved.Missing().Count == 0 && !saved.NeedsSecretPrompt, string.Join(", ", saved.Missing()));
            Check("the file connects", ConfigStore.Check(saved.BuildConnectionString()) == null);

            // the rules the screen no longer owns, now that a test can reach them
            SettingsDraft Good() => new()
            {
                Server = server, Database = "MolehillAdmin", Authentication = "Windows",
                Encrypt = "Mandatory", Timeout = "15", OutputFolder = outFolder, AutoRefresh = "0"
            };
            // named in full: SelfTest.Setup(string) is this suite, and would win the lookup here
            SaveCheck Examine(SettingsDraft draft) => MolehillManager.Setup.Examine(draft, saved);
            var good = Examine(Good());
            Check("a good draft is accepted and reaches the server", good.Verdict == SaveVerdict.Ready, good.Database?.Message ?? good.Problem ?? "");

            SaveCheck Bad(Action<SettingsDraft> spoil) { var d = Good(); spoil(d); return Examine(d); }
            void Rejected(string what, Action<SettingsDraft> spoil, string reasonHas)
            {
                var r = Bad(spoil);
                Check($"rejected: {what}", r.Verdict == SaveVerdict.Invalid && r.Problem!.Contains(reasonHas), $"{r.Verdict} {r.Problem}");
            }
            Rejected("no server", d => d.Server = "   ", "server");
            Rejected("no database", d => d.Database = "", "database");
            Rejected("no output folder", d => d.OutputFolder = " ", "output folder");
            Rejected("a sign-in method that does not exist", d => d.Authentication = "Telepathy", "sign-in method");
            Rejected("an encryption setting that does not exist", d => d.Encrypt = "Sometimes", "encryption");
            Rejected("a timeout that is not a number", d => d.Timeout = "soon", "1 - 600");
            Rejected("a timeout of nothing", d => d.Timeout = "0", "1 - 600");
            Rejected("a timeout of a lifetime", d => d.Timeout = "601", "1 - 600");
            Rejected("auto refresh that is not a number", d => d.AutoRefresh = "often", "0 - 1440");
            Rejected("auto refresh beyond a day", d => d.AutoRefresh = "1441", "0 - 1440");
            Rejected("auto refresh going backwards", d => d.AutoRefresh = "-1", "0 - 1440");
            Rejected("a SQL login with no user name", d => { d.Authentication = "SqlLogin"; d.Secret = "x"; }, "user name");
            Rejected("a SQL login with no password", d => { d.Authentication = "SqlLogin"; d.User = "sa"; }, "password");
            Rejected("a service principal with no client id", d => { d.Authentication = "EntraServicePrincipal"; d.Secret = "x"; }, "client id");
            Rejected("a service principal with no secret", d => { d.Authentication = "EntraServicePrincipal"; d.User = "app"; }, "client secret");

            var trimmed = Bad(d => { d.Server = $"  {server}  "; d.Database = " MolehillAdmin "; d.OutputFolder = $" {outFolder} "; });
            Check("spaces either side of a server, database or folder are ignored",
                trimmed.Candidate?.Connection.Server == server && trimmed.Candidate?.Connection.Database == "MolehillAdmin"
                && trimmed.Candidate?.OutputFolder == outFolder,
                $"'{trimmed.Candidate?.Connection.Server}' '{trimmed.Candidate?.Connection.Database}' '{trimmed.Candidate?.OutputFolder}'");

            var unreachable = Bad(d => { d.Server = "no-such-server-molehill-test"; d.Timeout = "3"; });
            Check("a server that is not there can be saved, but only on purpose",
                unreachable.Verdict == SaveVerdict.Unreachable, unreachable.Verdict.ToString());

            var windows = Bad(d => { d.Authentication = "Windows"; d.User = "ignored"; d.Secret = "ignored"; });
            Check("Windows sign-in keeps no user name and no password",
                windows.Candidate!.Connection.User == "" && windows.Candidate.Secret == null,
                $"'{windows.Candidate.Connection.User}' / {windows.Candidate.Secret ?? "(none)"}");

            var untouched = saved.Connection.Server;
            Bad(d => { d.Server = "somewhere-else"; d.Database = ""; });     // invalid, so nothing is dialled
            Check("examining a draft changes nothing", saved.Connection.Server == untouched, saved.Connection.Server);

            // the hints are prose, so there is nothing to assert about their wording - but a hint
            // that promises a password where none is asked for, or stays silent where one is, is wrong
            foreach (var method in AppConfig.AuthMethods)
            {
                var hint = MolehillManager.Setup.AuthHint(method);
                var promises = hint.Contains("password", StringComparison.OrdinalIgnoreCase) || hint.Contains("secret", StringComparison.OrdinalIgnoreCase);
                Check($"sign-in hint: {method}", hint.Length > 20 && promises == AppConfig.NeedsSecret(method), hint);
            }
            Check("every sign-in method has its own hint",
                AppConfig.AuthMethods.Select(MolehillManager.Setup.AuthHint).Distinct().Count() == AppConfig.AuthMethods.Length);

            // the three ways out of start-up that no test has ever taken, now that a script can take them.
            // A database name nothing could have created, so "Create MolehillAdmin" is what comes up.
            AppConfig Fresh(string db) => new()
            {
                OutputFolder = outFolder,
                Connection = { Server = server, Database = db, Authentication = "Windows", ConnectTimeoutSeconds = 15 }
            };
            var absent = Fresh("MolehillAdmin_selftest_never_created");
            var missing = AdminInstaller.Inspect(absent);
            Check("that database really is not there", missing.State == DbState.DatabaseMissing, missing.Message);
            var installable = Bad(d => d.Database = absent.Connection.Database);
            Check("settings for a database that could be created are not treated as a failure to connect",
                installable.Verdict == SaveVerdict.CanInstall, $"{installable.Verdict} {installable.Database?.Message}");

            // The guard that stops a self test installing over a real database, proved rather than
            // assumed. The database named here does not exist and must stay that way: if the
            // refusal ever stops working, this is what notices, instead of a client's books.
            var wouldInstall = new ScriptedPrompts();
            var neverTouch = new AppConfig { Connection = { Server = server, Database = "MolehillAdmin_never_touched", Authentication = "Windows" } };
            var refusal = wouldInstall.RunInstall(neverTouch, out var noMessages);
            Check("a self test cannot install unless it says so", refusal != null, refusal ?? "(it went ahead and installed)");
            Check("the refusal names the database it stopped at",
                refusal?.Contains("MolehillAdmin_never_touched") == true, refusal ?? "");
            Check("and nothing came back from it", noMessages.Count == 0, string.Join("; ", noMessages));
            Check("the refusal is readable afterwards", wouldInstall.InstallRefused == refusal, wouldInstall.InstallRefused ?? "(not recorded)");
            Check("the database it refused still does not exist",
                AdminInstaller.Inspect(neverTouch).State == DbState.DatabaseMissing, AdminInstaller.Inspect(neverTouch).Message);

            var quit = new ScriptedPrompts { Answer = (_, _) => 2 };          // "Quit"
            Check("Quit at the install offer creates nothing",
                Startup.Connect(quit, absent, path, existed: true, forceSetup: false, loadFailed: false) == null
                && quit.Seen.SequenceEqual(new[] { "Create MolehillAdmin" })
                && AdminInstaller.Inspect(absent).State == DbState.DatabaseMissing, quit.Trail);

            var settings = new ScriptedPrompts { Answer = (_, _) => 1 };      // "Settings..." - and then closed
            Check("Settings at the install offer opens the settings screen, not the installer",
                Startup.Connect(settings, absent, path, existed: true, forceSetup: false, loadFailed: false) == null
                && settings.Seen.SequenceEqual(new[] { "Create MolehillAdmin", "settings" })
                && AdminInstaller.Inspect(absent).State == DbState.DatabaseMissing, settings.Trail);

            // a config that needs a password it has not got: the two ways that can end
            var needsPassword = Fresh("MolehillAdmin");
            needsPassword.Connection.Authentication = "SqlLogin";
            needsPassword.Connection.User = "selftest-no-such-login";
            Check("a SQL login with nothing saved asks for the password", needsPassword.NeedsSecretPrompt);

            var gaveUp = new ScriptedPrompts { Secret = _ => null };
            Check("giving up at the password prompt stops there",
                Startup.Connect(gaveUp, needsPassword, path, existed: true, forceSetup: false, loadFailed: false) == null
                && gaveUp.Seen.SequenceEqual(new[] { "password" }), gaveUp.Trail);

            var wantsSettings = new ScriptedPrompts { Secret = _ => "" };     // the "Settings..." button
            Check("Settings at the password prompt opens the full settings screen",
                Startup.Connect(wantsSettings, needsPassword, path, existed: true, forceSetup: false, loadFailed: false) == null
                && wantsSettings.Seen.SequenceEqual(new[] { "password", "settings" }), wantsSettings.Trail);
            Check("and asks for settings, rather than complaining about a password nobody gave",
                wantsSettings.Why?.Contains("Change the settings") == true, wantsSettings.Why ?? "(never asked)");

            var refused = new ScriptedPrompts { Secret = _ => "not the password" };
            Check("a password the server refuses is not saved and not kept",
                Startup.Connect(refused, needsPassword, path, existed: true, forceSetup: false, loadFailed: false) == null
                && needsPassword.Secret == null && refused.Refused != null, refused.Refused ?? refused.Trail);

            // "Save anyway" on a server that never answers: the file is written, and start-up comes
            // straight back for more rather than pretending it connected. Typed once, then closed.
            var typed = 0;
            var anyway = new ScriptedPrompts { SaveUnreachable = true };
            anyway.Fill = d =>
            {
                if (typed++ > 0) return null;
                d.Server = "no-such-server-molehill-test";
                d.Timeout = "3";
                d.OutputFolder = outFolder;
                return d;
            };
            var anywayPath = Path.Combine(folder, "anyway.json");
            var anywayConfig = new AppConfig { OutputFolder = "" };            // incomplete, so the screen opens
            var anywayResult = Startup.Connect(anyway, anywayConfig, anywayPath, existed: false, forceSetup: false, loadFailed: false);
            Check("settings for a server that is not there are written, and asked about again",
                anywayResult == null && anyway.Seen.SequenceEqual(new[] { "settings", "settings" })
                && File.Exists(anywayPath)
                && ConfigStore.Load(anywayPath, out _).Connection.Server == "no-such-server-molehill-test",
                anyway.Trail + " / " + (File.Exists(anywayPath) ? "written" : "not written"));
            Check("and the second time it says it could not connect", anyway.Why?.Contains("Could not connect") == true, anyway.Why ?? "(never asked twice)");

            // a password saved by another Windows user: once new settings are saved, the app must stop
            // asking. Nothing cleared the flag before this was shared, and nothing would have noticed.
            var strangePath = Path.Combine(folder, "strange.json");
            var strange = new AppConfig
            {
                OutputFolder = outFolder,
                Connection = { Server = server, Database = "MolehillAdmin", Authentication = "SqlLogin", User = "someone" }
            };
            ConfigStore.Save(strangePath, strange);
            File.WriteAllText(strangePath, File.ReadAllText(strangePath)
                .Replace("\"User\": \"someone\"", "\"User\": \"someone\",\n    \"PasswordEncrypted\": \"" + Convert.ToBase64String(new byte[64]) + "\""));
            var unreadable = ConfigStore.Load(strangePath, out _);
            Check("a password encrypted by someone else is noticed", unreadable.SecretUnreadable && unreadable.NeedsSecretPrompt);
            var over = new ScriptedPrompts
            {
                Fill = d => { d.Authentication = "Windows"; d.Server = server; d.OutputFolder = outFolder; return d; }
            };
            Check("saving new settings over it stops the app asking for that password",
                Startup.Connect(over, unreadable, strangePath, existed: true, forceSetup: true, loadFailed: false) != null
                && !unreadable.SecretUnreadable && !unreadable.NeedsSecretPrompt
                && !ConfigStore.Load(strangePath, out _).NeedsSecretPrompt,
                over.Refused ?? over.Trail);

            // exactly what Program does next, after the start-up questions: build the main screen and draw it
            Application.Init(new FakeDriver(), null);
            try
            {
                Step("main window builds and draws after start-up (as the app does)", () =>
                {
                    var top = new MainWindow(new AdminDb(cs!), path, () => null, () => 0).CreateTop();
                    Check("main screen has the menu, tabs and status bar", top.Subviews.Count >= 3, top.Subviews.Count.ToString());
                    top.Frame = new Rect(0, 0, 120, 40);
                    Application.Driver.Clip = new Rect(0, 0, 120, 40);
                    Render(top);                                   // draws it, with no main loop to get back out of
                    return 0;
                });
            }
            finally { Application.Shutdown(); }

            Console.WriteLine();
            Console.WriteLine(File.ReadAllText(path));
        }
        finally
        {
            try { Directory.Delete(folder, true); } catch { }
        }
        return Finish();
    }

    /// <summary>
    /// Create / install / upgrade on a real server, driven through start-up by a script. Uses (and then
    /// drops) databases called MolehillAdmin_selftest_*; nothing else on the server is touched.
    /// </summary>
    public static int Install(string server)
    {
        var stamp = Guid.NewGuid().ToString("N")[..6];
        string Db(string what) => $"MolehillAdmin_selftest_{stamp}_{what}";
        var created = new List<string>();
        var folder = Path.Combine(Path.GetTempPath(), "MolehillManager-installtest-" + stamp);
        Directory.CreateDirectory(folder);
        var path = Path.Combine(folder, ConfigStore.FileName);

        AppConfig Config(string db) => new() { OutputFolder = folder, Connection = { Server = server, Database = db, Authentication = "Windows" } };
        var master = new AdminDb(new AppConfig { Connection = { Server = server, Database = "master" } }.BuildConnectionString());

        // a person who says yes to installing and fills the business name in. No console, no driver:
        // Fill is left null, so the settings screen opening at all would end the run and fail the step.
        //
        // MayInstall is the opt-in that lets this suite actually install. It is the ONLY suite that
        // should have it: every database it touches is a MolehillAdmin_selftest_* of its own making,
        // named a few lines above and dropped at the end. Everywhere else the refusal stands, so a
        // test run can never install over a database somebody is using.
        var prompts = new ScriptedPrompts
        {
            MayInstall = true,
            FillForm = spec =>
            {
                var v = spec.NewValues();
                v["BusinessName"] = "Selftest Services Ltd";
                return v;
            }
        };
        var seen = prompts.Seen;

        try
        {
            // 1. no database at all
            var a = Config(Db("new"));
            created.Add(a.Connection.Database);
            Check("missing database detected", AdminInstaller.Inspect(a).State == DbState.DatabaseMissing, AdminInstaller.Inspect(a).Message);
            ConfigStore.Save(path, a);
            var cs = Step("start-up creates and installs it", () => Startup.Connect(prompts, a, path, existed: true, forceSetup: false, loadFailed: false),
                r => r != null ? null : "gave up; saw: " + string.Join(" | ", seen));
            Check("asked first, then showed the result and business details",
                seen.Take(3).SequenceEqual(new[] { "Create MolehillAdmin", "MolehillAdmin installed", "Business and invoice details" }), string.Join(" | ", seen));
            Check("database is ready", AdminInstaller.Inspect(a).State == DbState.Ready);
            var adb = new AdminDb(a.BuildConnectionString());
            Check("business details saved", (adb.Scalar("SELECT Value FROM dbo.Setting WHERE Name = 'BusinessName'") as string) == "Selftest Services Ltd");
            Check("install recorded", Convert.ToInt32(adb.Scalar("SELECT COUNT(*) FROM dbo.InstallHistory")) >= 1);
            Check("standard price list seeded", Convert.ToInt32(adb.Scalar("SELECT COUNT(*) FROM dbo.PriceList")) >= 1);
            // the only part of this suite that needs a console at all, now that start-up does not
            Application.Init(new FakeDriver(), null);
            try { Step("the app's screens work on it (after the install, as the app does)", () => { new MainWindow(adb, path, () => null, () => 0).CreateTop(); return 0; }); }
            finally { Application.Shutdown(); }

            // 2. an older MolehillAdmin (before the Azure SQL columns): upgrade keeps the data
            adb.Proc("dbo.usp_Client_Add", ("@ClientName", "Kept Ltd"));
            adb.Execute("""
                ALTER TABLE dbo.Instance DROP CONSTRAINT CK_Instance_AzureDbCount;
                ALTER TABLE dbo.Instance DROP CONSTRAINT CK_Instance_Platform;
                ALTER TABLE dbo.Instance DROP CONSTRAINT DF_Instance_Platform;
                ALTER TABLE dbo.Instance DROP COLUMN Platform;
                """);
            Check("older version detected", AdminInstaller.Inspect(a).State == DbState.NeedsUpgrade, AdminInstaller.Inspect(a).Message);
            seen.Clear();
            Step("start-up upgrades it", () => Startup.Connect(prompts, a, path, existed: true, forceSetup: false, loadFailed: false),
                r => r != null ? null : "gave up; saw: " + string.Join(" | ", seen));
            Check("upgrade asked for, no business details form", seen.FirstOrDefault() == "Upgrade MolehillAdmin" && !seen.Contains("Business and invoice details"), string.Join(" | ", seen));
            Check("upgraded and ready", AdminInstaller.Inspect(a).State == DbState.Ready);
            Check("data kept", Convert.ToInt32(adb.Scalar("SELECT COUNT(*) FROM dbo.Client WHERE ClientName = N'Kept Ltd'")) == 1);

            // 2b. schema current but an older recorded version (e.g. a later change that isn't a new column): upgrade offered
            adb.Execute("INSERT dbo.InstallHistory (Version) VALUES ('1.0.0');");
            var older = AdminInstaller.Inspect(a);
            Check("older recorded version offered the upgrade", older.State == DbState.NeedsUpgrade && older.Message.Contains("1.0.0"), older.Message);
            Step("upgrading it", () => AdminInstaller.Install(a));
            Check("version recorded, ready again", AdminInstaller.Inspect(a).State == DbState.Ready && AdminInstaller.ScriptVersion >= new Version(1, 2));

            // 3. an install that stopped part way is finished, not refused as a clash
            adb.Execute("DROP PROCEDURE dbo.usp_Dashboard;");
            var partial = AdminInstaller.Inspect(a);
            Check("partial install offered to finish", partial.State == DbState.NotInstalled && partial.Message.Contains("partly"), partial.Message);
            Step("finishing it", () => AdminInstaller.Install(a));
            Check("finished and ready", AdminInstaller.Inspect(a).State == DbState.Ready);

            /* 3b. Re-installing over a database that has been USED must not change its data. The app
               re-runs this script on every upgrade and tells the user it is safe, so a migration
               step left unguarded is not a migration at all - it is a rule re-imposed every time.

               The 2.8.0 step that links a monitoring engagement to the servers its agreement covers
               had no guard, and nothing else maintains those rows once the migration is done. So
               coverage added through the app months later was linked by the installer the next time
               it ran, silently adding rows the application itself would never create. The other
               three steps in that group are all guarded with COL_LENGTH on the old column; this one
               was not. */
            adb.Proc("dbo.usp_Client_Add", ("@ClientName", "Covered Ltd"));
            adb.Proc("dbo.usp_Agreement_Create", ("@ClientName", "Covered Ltd"), ("@StartDate", DateTime.Today.AddMonths(-2)));
            adb.Proc("dbo.usp_Instance_Add", ("@Client", "Covered Ltd"), ("@InstanceName", "COV-SQL01"), ("@SqlVersion", "2022"));
            int Linked() => Convert.ToInt32(adb.Scalar("SELECT COUNT(*) FROM dbo.EngagementInstance"));
            int Covered() => Convert.ToInt32(adb.Scalar("SELECT COUNT(*) FROM dbo.AgreementInstance"));
            var (linkedBefore, coveredBefore) = (Linked(), Covered());
            Check("a covered server is on the agreement and not on the engagement",
                coveredBefore == 1 && linkedBefore == 0, $"{coveredBefore} covered, {linkedBefore} linked");

            // A service corrected by hand must survive the next install. The backfill fills in only
            // what has nothing recorded yet; if it re-classified instead, it would overwrite the
            // correction with the very guess that was corrected - and the guess for an agreement's
            // engagement is Molehill Watch, so this is the case that would show it.
            adb.Execute("""
                UPDATE e SET e.ServiceId = s.ServiceId
                FROM dbo.Engagement e
                JOIN dbo.Client c ON c.ClientId = e.ClientId
                CROSS JOIN dbo.Service s
                WHERE c.ClientName = N'Covered Ltd' AND s.ServiceCode = 'PROJECT';
                """);
            Step("re-installing over a used database", () => AdminInstaller.Install(a));
            Check("changes none of its data",
                Linked() == linkedBefore && Covered() == coveredBefore,
                $"coverage {coveredBefore} -> {Covered()}, links {linkedBefore} -> {Linked()}");
            Check("and leaves a service somebody corrected by hand alone",
                (adb.Scalar("""
                    SELECT s.ServiceCode FROM dbo.Engagement e
                    JOIN dbo.Client c ON c.ClientId = e.ClientId
                    JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                    WHERE c.ClientName = N'Covered Ltd'
                    """) as string) == "PROJECT",
                adb.Scalar("""
                    SELECT ISNULL(s.ServiceCode, '(none)') FROM dbo.Engagement e
                    JOIN dbo.Client c ON c.ClientId = e.ClientId
                    LEFT JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                    WHERE c.ClientName = N'Covered Ltd'
                    """) as string ?? "(no row)");
            Check("and it is still ready afterwards", AdminInstaller.Inspect(a).State == DbState.Ready);

            /* The classifying backfill itself, which nothing else in any suite reaches. On a fresh
               install every engagement is written by a procedure that sets the service, so the
               UPDATE that works out what EXISTING work is only ever runs on a database coming from
               before 2.9.0 - which is every real one there is. A mutation making it call everything
               project work passed all 289 write-suite tests, because none of them arrive that way.

               Simulated by putting the column back the way the upgrade finds it: nullable, empty,
               with work of each shape already there. */
            adb.Proc("dbo.usp_Engagement_Add", ("@Client", "Covered Ltd"), ("@Name", "Health check of the estate"),
                     ("@BillingMode", "PerInstance"), ("@FirstUnitPrice", 1450m));
            adb.Proc("dbo.usp_Engagement_Add", ("@Client", "Covered Ltd"), ("@Name", "Warehouse migration"),
                     ("@BillingMode", "DayRate"), ("@DayRate", 600m));
            adb.Execute("""
                ALTER TABLE dbo.Engagement ALTER COLUMN ServiceId int NULL;
                UPDATE dbo.Engagement SET ServiceId = NULL;
                """);
            Step("re-installing works out what existing work is", () => AdminInstaller.Install(a));
            Step("the monitoring agreement, the per-instance check and the day-rate project each land right", () =>
                (string)adb.Scalar("""
                    SELECT STRING_AGG(x.Line, ', ') WITHIN GROUP (ORDER BY x.Line) FROM (
                        SELECT CASE WHEN e.EngagementType = 'Monitoring' THEN 'monitoring'
                                    WHEN e.BillingMode = 'PerInstance'   THEN 'per-instance'
                                    ELSE 'day-rate' END + '=' + ISNULL(s.ServiceCode, '(none)') AS Line
                        FROM dbo.Engagement e
                        JOIN dbo.Client c ON c.ClientId = e.ClientId
                        LEFT JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                        WHERE c.ClientName = N'Covered Ltd') x
                    """)!,
                r => r == "day-rate=PROJECT, monitoring=MOLEHILL_WATCH, per-instance=HEALTH_CHECK" ? null : r);
            Check("and the column is NOT NULL again afterwards",
                Convert.ToInt32(adb.Scalar("""
                    SELECT CONVERT(int, is_nullable) FROM sys.columns
                    WHERE object_id = OBJECT_ID('dbo.Engagement') AND name = 'ServiceId'
                    """)) == 0);

            // 4. an existing empty database, with a name that needs quoting
            var b = Config(Db("empty [x]"));
            created.Add(b.Connection.Database);
            master.Execute("CREATE DATABASE [" + b.Connection.Database.Replace("]", "]]") + "];");
            Check("empty database detected", AdminInstaller.Inspect(b).State == DbState.NotInstalled && AdminInstaller.Inspect(b).Message.Contains("empty"), AdminInstaller.Inspect(b).Message);
            seen.Clear();
            Step("start-up installs into it", () => Startup.Connect(prompts, b, path, existed: true, forceSetup: false, loadFailed: false),
                r => r != null ? null : "gave up; saw: " + string.Join(" | ", seen));
            Check("installed and ready", AdminInstaller.Inspect(b).State == DbState.Ready);

            // 5. someone else's database with the same table names: left alone
            var c = Config(Db("other"));
            created.Add(c.Connection.Database);
            master.Execute($"CREATE DATABASE [{c.Connection.Database}];");
            new AdminDb(c.BuildConnectionString()).Execute("CREATE TABLE dbo.Client (Id int); CREATE TABLE dbo.Invoice (Id int);");
            var clash = AdminInstaller.Inspect(c);
            Check("clashing tables refused", clash.State == DbState.Clash && !clash.CanInstall && clash.Message.Contains("dbo.Client"), clash.Message);

            // 6. a server that isn't there
            var bad = Config(Db("x"));
            bad.Connection.Server = "no-such-server-molehill-test"; bad.Connection.ConnectTimeoutSeconds = 3;
            Check("unreachable server is an error, not an install offer", AdminInstaller.Inspect(bad).State == DbState.Error);
        }
        finally
        {
            SqlConnectionPools.Clear();
            foreach (var db in created)
            {
                try { master.Execute($"IF DB_ID(@n) IS NOT NULL BEGIN DECLARE @q nvarchar(300) = QUOTENAME(@n); EXEC (N'ALTER DATABASE ' + @q + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + @q); END", ("@n", db)); }
                catch (Exception ex) { Console.WriteLine($"(could not drop {db}: {ex.Message})"); }
            }
            try { Directory.Delete(folder, true); } catch { }
        }
        return Finish();
    }

    private static class SqlConnectionPools
    {
        public static void Clear() => Microsoft.Data.SqlClient.SqlConnection.ClearAllPools();
    }

    /// <summary>Builds the main window, every agreement window and every form. Read-only.</summary>
    public static int Ui(AdminDb db)
    {
        Application.Init(new FakeDriver(), null);
        try
        {
            RunUi(db);
        }
        finally
        {
            Application.Shutdown();
        }
        return Finish();
    }

    /// <summary>
    ///   Every availability rule, as a plain function of the selection: no screen and no database.
    ///   Each check below is one rule that used to live inside a window, where nothing could reach
    ///   it. Both halves matter - that what applies is offered, and that what does not is refused
    ///   with a reason fit to show the user.
    /// </summary>
    private static void RunRules()
    {
        static string Ids(MhActionSet s) => string.Join(" ", s.Actions.Select(a => a.Enabled ? a.Id : $"({a.Id})"));
        static bool On(MhActionSet s, string id) => s.ById(id)?.Enabled == true;
        static bool Off(MhActionSet s, string id, string reasonHas) =>
            s.ById(id) is { Enabled: false, DisabledReason: { } why } && why.Contains(reasonHas, StringComparison.OrdinalIgnoreCase);

        // every set names its actions once, or looking one up by Id would find the wrong one
        var every = new List<MhActionSet>
        {
            ActionRules.NewOnClients(),
            ActionRules.Clients(null, null, false),
            ActionRules.Clients("ST-1", "Acme", false), ActionRules.Clients("CST-1", "Acme", true),
            ActionRules.TicketsTab(null), ActionRules.TicketsTab("MW-1"),
            ActionRules.BillingTab(null, false), ActionRules.BillingTab("INV-1", true), ActionRules.BillingTab("INV-1", false),
            ActionRules.Dashboard(false, null, null), ActionRules.Dashboard(true, "Acme", "ST-1"), ActionRules.Dashboard(true, "Acme", null),
            ActionRules.Instances(null), ActionRules.Instances("SQL01"),
            ActionRules.Onboarding(null), ActionRules.Onboarding("CONTACTS"),
            ActionRules.Contact(null, null, false), ActionRules.Contact(3, "Pat", true), ActionRules.Contact(3, "Pat", false),
            ActionRules.Weekly(),
            ActionRules.Prepaid(null, null, null, null), ActionRules.Prepaid("PP-1", "Open", null, null),
            ActionRules.Prepaid("PP-1", "Cancelled", null, null), ActionRules.Prepaid("PP-1", "Open", "INV-1", 4m),
            ActionRules.AgreementWide("ST-1", false), ActionRules.AgreementWide("ST-1", true),
            ActionRules.EngagementInvoices(null, false), ActionRules.EngagementInvoices("INV-1", true),
            ActionRules.LoggedWork(null, false, null), ActionRules.LoggedWork(7, false, null), ActionRules.LoggedWork(7, true, "INV-1"),
            ActionRules.DaysWorked(null), ActionRules.DaysWorked("01 Nov 2026"),
            ActionRules.EngagementWide("CST-1", false), ActionRules.EngagementWide("CST-1", true)
        };
        var duplicated = every.Where(s => s.Actions.Select(a => a.Id).Distinct().Count() != s.Actions.Count).ToList();
        Check($"all {every.Count} action sets name each action once", duplicated.Count == 0,
            string.Join(" / ", duplicated.Select(Ids)));
        var mute = every.SelectMany(s => s.Actions).Where(a => !a.Enabled && string.IsNullOrWhiteSpace(a.DisabledReason)).ToList();
        Check("every action that cannot be done says why", mute.Count == 0, string.Join(", ", mute.Select(a => a.Id)));

        // a support agreement and consultancy work offer different things
        var support = ActionRules.Clients("ST-1", "Acme", isConsultancy: false);
        var consultancy = ActionRules.Clients("CST-1", "Acme", isConsultancy: true);
        Check("a support agreement offers tickets and pre-paid hours, not finishing the work",
            On(support, "agreement-open") && On(support, "ticket-new") && On(support, "prepaid-sell")
            && support.ById("engagement-complete") == null, Ids(support));
        Check("consultancy work offers logging work and finishing it, not tickets or pre-paid hours",
            On(consultancy, "engagement-open") && On(consultancy, "work-log") && On(consultancy, "engagement-complete")
            && consultancy.ById("ticket-new") == null && consultancy.ById("prepaid-sell") == null, Ids(consultancy));

        // a quote is reachable from consultancy work, not only from a support agreement. It used to
        // hang off the agreement alone, so a client with no agreement could not be quoted at all
        var engagementWide = ActionRules.EngagementWide("CST-1", finished: false);
        var finishedWork = ActionRules.EngagementWide("CST-1", finished: true);
        Check("a project quote is offered on consultancy work as well as on an agreement",
            On(engagementWide, "engagement-quote") && On(ActionRules.AgreementWide("ST-1", false), "agreement-quote"),
            Ids(engagementWide));
        Check("and still offered once the work is finished, which is when the next one gets quoted",
            On(finishedWork, "engagement-quote"), Ids(finishedWork));

        // adding a client says nothing about how we are engaged with them: one way in, and the
        // work and the quote are separate steps that need no row in the list to start from
        var starting = ActionRules.NewOnClients();
        Check("there is one way to add a client, and the work is a step of its own",
            On(starting, "client-new") && On(starting, "agreement-new") && On(starting, "engagement-new")
            && starting.Actions.Count(a => a.Id.StartsWith("client-new")) == 1, Ids(starting));
        Check("and a quote can be started from there, needing no work to exist",
            On(starting, "quote-new"), Ids(starting));

        // only a draft invoice can have its lines changed
        var draft = ActionRules.BillingTab("INV-1", isDraft: true);
        var sent = ActionRules.BillingTab("INV-1", isDraft: false);
        Check("a draft invoice can have lines added, taken off and adjusted",
            On(draft, "invoice-line-add") && On(draft, "invoice-line-remove") && On(draft, "invoice-adjust"), Ids(draft));
        Check("an invoice that is not a draft cannot, and says so",
            Off(sent, "invoice-line-add", "draft") && Off(sent, "invoice-line-remove", "draft") && Off(sent, "invoice-adjust", "draft")
            && On(sent, "invoice-void") && On(sent, "invoice-paid"), Ids(sent));

        // pre-paid hours: invoiced, used, cancelled
        var fresh = ActionRules.Prepaid("PP-1", "Open", invoice: null, used: null);
        var invoicedPackage = ActionRules.Prepaid("PP-1", "Open", invoice: "INV-9", used: 0m);
        var partUsed = ActionRules.Prepaid("PP-1", "Open", invoice: null, used: 4m);
        var cancelled = ActionRules.Prepaid("PP-1", "Cancelled", invoice: "INV-9", used: 0m);
        // the values come out of a DataRow, where nothing is spelt null: an empty cell is DBNull,
        // and a rule that only tests for null would read every unused package as a used one
        var fromRow = ActionRules.Prepaid("PP-1", "Open", invoice: DBNull.Value, used: DBNull.Value);
        Check("an unused, uninvoiced package can be invoiced on its own or cancelled",
            On(fresh, "prepaid-invoice") && On(fresh, "prepaid-cancel") && On(fresh, "prepaid-update"), Ids(fresh));
        Check("and the same when the empty cells arrive as DBNull, which is how a row gives them",
            On(fromRow, "prepaid-invoice") && On(fromRow, "prepaid-cancel"), Ids(fromRow));
        Check("a package already on an invoice cannot be invoiced again, and names the invoice",
            Off(invoicedPackage, "prepaid-invoice", "INV-9") && On(invoicedPackage, "prepaid-cancel"), Ids(invoicedPackage));
        Check("a part-used package cannot be cancelled, and says how much went",
            Off(partUsed, "prepaid-cancel", "4") && On(partUsed, "prepaid-invoice"), Ids(partUsed));
        Check("a cancelled package can only be looked at",
            On(cancelled, "prepaid-usage") && Off(cancelled, "prepaid-update", "cancelled")
            && Off(cancelled, "prepaid-invoice", "cancelled") && Off(cancelled, "prepaid-cancel", "cancelled"), Ids(cancelled));

        // logged time that is already on an invoice
        var open = ActionRules.LoggedWork(7, invoiced: false, null);
        var billed = ActionRules.LoggedWork(7, invoiced: true, "INV-9");
        Check("time not yet invoiced can be corrected or removed",
            On(open, "entry-correct") && On(open, "entry-remove") && open.ById("entry-invoiced") == null, Ids(open));
        Check("time already on an invoice cannot, and says which invoice to void",
            Off(billed, "entry-correct", "INV-9") && Off(billed, "entry-remove", "INV-9")
            && On(billed, "entry-invoiced"), Ids(billed));

        // a contact is either current or removed, never both
        var currentContact = ActionRules.Contact(3, "Pat", current: true);
        var pastContact = ActionRules.Contact(3, "Pat", current: false);
        Check("a current contact can be removed but not added back",
            On(currentContact, "contact-remove") && Off(currentContact, "contact-readd", "already"), Ids(currentContact));
        Check("a removed contact can be added back but not removed again",
            On(pastContact, "contact-readd") && Off(pastContact, "contact-remove", "not a current"), Ids(pastContact));

        // finished work cannot be finished or cancelled twice
        var running = ActionRules.EngagementWide("CST-1", finished: false);
        var done = ActionRules.EngagementWide("CST-1", finished: true);
        Check("work in progress can be finished or cancelled",
            On(running, "engagement-complete") && On(running, "engagement-cancel"), Ids(running));
        Check("finished work cannot be finished or cancelled again",
            Off(done, "engagement-complete", "already finished") && Off(done, "engagement-cancel", "already finished")
            && On(done, "invoice-new") && On(done, "billing-run"), Ids(done));

        // the dashboard's alert actions
        var noAlert = ActionRules.Dashboard(false, null, null);
        var withAgreement = ActionRules.Dashboard(true, "Acme", "ST-1");
        var noAgreement = ActionRules.Dashboard(true, "Acme", null);
        var noClient = ActionRules.Dashboard(true, null, null);
        Check("with no alert picked, only saving the dashboard is offered",
            Off(noAlert, "alert-show", "pick an alert") && Off(noAlert, "alert-agreement", "pick an alert")
            && On(noAlert, "dashboard-html"), Ids(noAlert));
        Check("an alert about a client with an agreement offers to open it, named",
            On(withAgreement, "alert-agreement") && withAgreement.ById("alert-agreement")!.Label.Contains("Acme's agreement (ST-1)"), Ids(withAgreement));
        Check("an alert whose client has no agreement says that, rather than offering nothing",
            Off(noAgreement, "alert-agreement", "Acme has no agreement") && On(noAgreement, "alert-show"), Ids(noAgreement));
        Check("an alert about no one in particular says that too",
            Off(noClient, "alert-agreement", "not about one client"), Ids(noClient));

        // the pause toggle is one action with two names
        Check("pause and resume are the same action, named for what it will do",
            ActionRules.AgreementWide("ST-1", paused: false).ById("agreement-pause")!.Label.StartsWith("Pause support")
            && ActionRules.AgreementWide("ST-1", paused: true).ById("agreement-pause")!.Label == "Resume support");

        // nothing selected: what is left is the things that need no selection
        Check("with nothing selected a tab still offers what needs no selection",
            ActionRules.Instances(null).Available.Select(a => a.Id).SequenceEqual(new[] { "instance-add" })
            && ActionRules.TicketsTab(null).Available.Select(a => a.Id).SequenceEqual(new[] { "ticket-new" })
            && ActionRules.Prepaid(null, null, null, null).Available.Select(a => a.Id).SequenceEqual(new[] { "prepaid-sell" })
            && ActionRules.LoggedWork(null, false, null).Available.Select(a => a.Id).SequenceEqual(new[] { "work-log" }));
    }

    private static void RunUi(AdminDb db)
    {
        RunRules();
        Step("main window builds and loads every tab", () => { new MainWindow(db).CreateTop(); return 0; });
        // the dashboard's five result sets, each holding what its name says. The screen used to
        // take them by position, so a sixth set or a reordering would have gone unremarked.
        var dash = Step("dashboard returns its five result sets, named", () => Queries.Dashboard(db), d =>
            !d.Alerts.Columns.Contains("Priority") ? "alerts are not the alerts"
            : !d.OpenTickets.Columns.Contains("TicketRef") ? "open tickets are not the tickets"
            : !d.Agreements.Columns.Contains("AgreementRef") ? "agreements are not the agreements"
            : !d.Engagements.Columns.Contains("EngagementRef") ? "engagements are not the engagements"
            : d.Money != null && d.Amount("MonthlyRecurringRevenue") == null ? "money has no recurring revenue in it"
            : null);
        if (dash != null)
            Check("the dashboard's open-ticket count agrees with the Tickets tab",
                dash.OpenTicketCount == Queries.Tickets(db, openOnly: true).Rows.Count,
                $"dashboard {dash.OpenTicketCount}, tab {Queries.Tickets(db, openOnly: true).Rows.Count}");

        var engagements = Queries.Engagements(db, includeEnded: true);
        Check("engagements query", true, $"{engagements.Rows.Count} engagement(s)");
        foreach (DataRow a in engagements.Rows)
        {
            var reference = (string)a["Ref"];
            if ((string)a["Type"] == "Consultancy")
            {
                Step($"engagement window {reference}", () => new EngagementWindow(db, reference).Build());
                Step($"summary {reference}", () => Detail.EngagementSummary(db, reference, includeWork: true), s => s.Contains("not found") ? s : null);
            }
            else
            {
                Step($"agreement window {reference}", () => new AgreementWindow(db, reference).Build());
                Step($"summary {reference}", () => Detail.AgreementSummary(db, reference, includeInstances: true), s => s.Contains("not found") ? s : null);
            }
        }

        // every form builds as a dialog, using real data where the form needs a selection
        var agreements = engagements.Rows.Cast<DataRow>().Where(r => (string)r["Type"] != "Consultancy").ToList();
        var consultancy = engagements.Rows.Cast<DataRow>().FirstOrDefault(r => (string)r["Type"] == "Consultancy");
        var consultancyForms = Array.Empty<FormSpec>();
        var anyRef = agreements.Count > 0 ? (string)agreements[0]["Ref"] : "MWA-0000";
        var anyClient = agreements.Count > 0 ? (string)agreements[0]["Client"] : "Client";
        var anyInstance = agreements.Count > 0 ? Queries.InstanceNames(db, anyRef).FirstOrDefault() ?? "SQL01" : "SQL01";
        var tickets = Queries.Tickets(db, openOnly: false);
        var anyTicket = tickets.Rows.Count > 0 ? (string)tickets.Rows[0]["Ticket"] : "MW-00001";
        var invoices = Queries.Invoices(db, "All");
        var anyInvoice = invoices.Rows.Count > 0 ? (string)invoices.Rows[0]["Invoice"] : "INV-0001";

        // Everything offered has code behind its Id. Matching a chosen action by its label used to
        // mean a renamed or repeated label ran the wrong thing, silently; a missing handler now
        // fails here rather than when someone picks it.
        var missing = new List<string>();
        void Covered(string where, MhActionSet set, IReadOnlyDictionary<string, Action> handlers)
        {
            foreach (var a in set.Available.Where(a => !handlers.ContainsKey(a.Id))) missing.Add($"{where}: {a.Id}");
        }
        var main = new MainWindow(db);
        main.CreateTop();
        for (var i = 0; i < 4; i++)
        {
            var (set, handlers) = main.ActionsOn(i);
            Covered($"main tab {i + 1}", set, handlers);
        }
        if (agreements.Count > 0)
        {
            var aw = new AgreementWindow(db, anyRef);
            aw.Build();
            foreach (var tab in aw.Tabs.ToList())
            {
                var (set, handlers) = aw.ActionsOn(tab);
                Covered($"agreement {tab.Text}", set, handlers);
            }
        }
        if (consultancy != null)
        {
            var ew = new EngagementWindow(db, (string)consultancy["Ref"]);
            ew.Build();
            foreach (var tab in ew.Tabs.ToList())
            {
                var (set, handlers) = ew.ActionsOn(tab);
                Covered($"engagement {tab.Text}", set, handlers);
            }
        }
        Check("every action the screens offer has code behind its Id", missing.Count == 0, string.Join(", ", missing));

        var everyForm = AllForms(db, anyRef, anyClient, anyInstance, anyTicket, anyInvoice).ToList();
        foreach (var spec in everyForm)
            Step($"form '{spec.Title}' builds", () => { using var d = FormDialog.Create(spec, out _); return 0; });

        // and the same specs in the window. This is the suite with a database to build them from,
        // and it also settles whether the two frameworks' Applications can share a process: this
        // one has already called Terminal.Gui's Application.Init with the fake driver.
        RealFormsLayOut(everyForm);

        if (consultancy != null)
        {
            var conRef = (string)consultancy["Ref"];
            consultancyForms = new[] { AdminForms.LogWork(db, conRef), AdminForms.CompleteEngagement(db, conRef), AdminForms.EditEngagement(db, conRef) };
            foreach (var spec in new[] { AdminForms.LogWork(db, conRef), AdminForms.EditEngagement(db, conRef),
                                         AdminForms.CompleteEngagement(db, conRef), AdminForms.CancelEngagement(db, conRef), AdminForms.NewInvoice(db, conRef) })
                Step($"form '{spec.Title}' builds", () => { using var d = FormDialog.Create(spec, out _); return 0; });
        }

        if (tickets.Rows.Count > 0) Step($"ticket detail {anyTicket}", () => Detail.TicketSummary(db, anyTicket));
        if (invoices.Rows.Count > 0) Step($"invoice lines {anyInvoice}", () => Queries.InvoiceLines(db, anyInvoice));

        // MM_SCREENS=<file>: render the screens into the fake console and write them out as text, for checking layout
        var dump = Environment.GetEnvironmentVariable("MM_SCREENS");
        if (!string.IsNullOrEmpty(dump))
            DumpScreens(db, dump, anyRef, AllForms(db, anyRef, anyClient, anyInstance, anyTicket, anyInvoice).Concat(consultancyForms));
    }

    private static string Screen()
    {
        var driver = (FakeDriver)Application.Driver;
        var contents = driver.Contents;
        var sb = new System.Text.StringBuilder();
        for (var r = 0; r < contents.GetLength(0); r++)
        {
            var line = new System.Text.StringBuilder();
            for (var c = 0; c < contents.GetLength(1); c++) line.Append(char.ConvertFromUtf32(Math.Max(32, contents[r, c, 0])));
            sb.AppendLine(line.ToString().TrimEnd());
        }
        return sb.ToString();
    }

    private static void Render(View view)
    {
        view.LayoutSubviews();
        view.Redraw(view.Bounds);
    }

    private static void DumpScreens(AdminDb db, string path, string reference, IEnumerable<FormSpec> forms)
    {
        FakeConsole.SetBufferSize(132, 40);
        FakeConsole.SetWindowSize(132, 40);
        ((FakeDriver)Application.Driver).SetBufferSize(132, 40);
        var sb = new System.Text.StringBuilder();
        var top = new Toplevel();
        top.Frame = new Rect(0, 0, 132, 40);
        Application.Driver.Clip = new Rect(0, 0, 132, 40);
        var main = new MainWindow(db);
        main.Build(top);
        var tabs = FindAll<TabView>(top).First();
        foreach (var tab in tabs.Tabs.ToList())
        {
            tabs.SelectedTab = tab;
            Render(top);
            sb.AppendLine($"===== main: {tab.Text}").AppendLine(Screen());
        }
        var agreement = new AgreementWindow(db, reference).Build();
        agreement.X = 0; agreement.Y = 0; agreement.Width = 131; agreement.Height = 39;
        var inner = FindAll<TabView>(agreement).First();
        foreach (var tab in inner.Tabs.ToList())
        {
            inner.SelectedTab = tab;
            agreement.Frame = new Rect(0, 0, 131, 39);
            Render(agreement);
            sb.AppendLine($"===== agreement: {tab.Text}").AppendLine(Screen());
        }
        if (Queries.Engagements(db, includeEnded: true).Rows.Cast<DataRow>().FirstOrDefault(r => (string)r["Type"] == "Consultancy") is { } con)
        {
            var window = new EngagementWindow(db, (string)con["Ref"]).Build();
            window.X = 0; window.Y = 0; window.Width = 131; window.Height = 39;
            var conTabs = FindAll<TabView>(window).First();
            foreach (var tab in conTabs.Tabs.ToList())
            {
                conTabs.SelectedTab = tab;
                window.Frame = new Rect(0, 0, 131, 39);
                Render(window);
                sb.AppendLine($"===== engagement: {tab.Text}").AppendLine(Screen());
            }
        }
        foreach (var spec in forms)
        {
            var d = FormDialog.Create(spec, out _);
            d.Frame = new Rect(0, 0, 98, Math.Min(38, spec.Fields.Sum(f => f.Kind == FieldKind.Memo ? 4 : 1) + 10));
            Application.Driver.Clip = new Rect(0, 0, 132, 40);
            Render(d);
            sb.AppendLine($"===== form: {spec.Title}").AppendLine(Screen());
        }
        File.WriteAllText(path, sb.ToString());
        Console.WriteLine($"Screens written to {path}");
    }

    private static IEnumerable<T> FindAll<T>(View root) where T : View
    {
        foreach (var v in root.Subviews)
        {
            if (v is T t) yield return t;
            foreach (var x in FindAll<T>(v)) yield return x;
        }
    }

    private static IEnumerable<FormSpec> AllForms(AdminDb db, string reference, string client, string instance, string ticket, string invoice)
    {
        var contact = db.Scalar("SELECT TOP (1) ContactId FROM dbo.Contact ORDER BY ContactId;") is int id ? id : 0;
        var contactForms = contact == 0 ? Array.Empty<FormSpec>()
            : new[] { AdminForms.EditContact(db, contact), AdminForms.RemoveContact(db, contact), AdminForms.ReaddContact(db, contact) };
        return contactForms.Concat(new[]
    {
        AdminForms.NewClient(db), AdminForms.NewAgreement(db), AdminForms.AddQuote(db), AdminForms.AddContact(db, client),
        AdminForms.AddInstance(db, reference), AdminForms.UpdateInstance(db, reference, instance), AdminForms.RemoveInstance(db, reference, instance),
        AdminForms.RiskAcceptance(db, reference, instance), AdminForms.WeeklyReport(db, reference, instance),
        AdminForms.CompleteOnboarding(db, reference, "REMOTE_ACCESS", "Remote access"), AdminForms.RecordReview(db, reference),
        AdminForms.GiveNotice(db, reference), AdminForms.PauseSupport(db, reference, true), AdminForms.PauseSupport(db, reference, false),
        AdminForms.PriceChange(db), AdminForms.AddQuote(db, reference), AdminForms.OpenTicket(db, reference),
        AdminForms.RespondTicket(db, ticket), AdminForms.EstimateTicket(db, ticket), AdminForms.LogTime(db, ticket), AdminForms.SetTicketRate(db, ticket),
        AdminForms.EditTimeEntry(db, db.Scalar("SELECT TOP (1) TimeEntryId FROM dbo.TimeEntry ORDER BY TimeEntryId;") is int te ? te : 0),
        AdminForms.DeleteTimeEntry(db, db.Scalar("SELECT TOP (1) TimeEntryId FROM dbo.TimeEntry ORDER BY TimeEntryId;") is int te2 ? te2 : 0),
        AdminForms.CloseTicket(db, ticket),
        AdminForms.RunBilling(db), AdminForms.AdjustInvoice(db, invoice), AdminForms.SetInvoiceStatus(db, invoice, "Paid"),
        AdminForms.BusinessDetails(db), AdminForms.SellPrepaid(db, reference),
        AdminForms.NewEngagement(db, client), AdminForms.NewInvoice(db), AdminForms.AddInvoiceLine(db, invoice),
        AdminForms.RemoveInvoiceLine(db, invoice, 0, "a line")
    }).Concat(db.Scalar("SELECT TOP (1) PackageRef FROM dbo.PrepaidPackage;") is string pk
        ? new[] { AdminForms.UpdatePrepaid(db, pk), AdminForms.CancelPrepaid(db, pk) } : Array.Empty<FormSpec>())
        // One per service on sale, because each one is a DIFFERENT form: NewWork builds its fields
        // for the service it is given, so "every form lays out and every reader runs" has to mean
        // every shape this one can take, not just the first.
        .Concat(Queries.ServiceChoices(db).Select(s => AdminForms.NewWork(db, client, s.Code)));
    }

    /// <summary>Fills in and submits every form, exactly as the dialogs do, against a test database.</summary>
    public static int Write(AdminDb db)
    {
        var stamp = DateTime.Now.ToString("MMddHHmmss");
        var name = $"Selftest Ltd {stamp}";
        var reference = $"ST-{stamp}";
        var start = DateTime.Today.AddDays(-40);   // so billing has a started cycle, and an ended one for arrears
        string D(DateTime d) => d.ToString("yyyy-MM-dd");

        FormValues Fill(FormSpec spec, params (string Field, string Value)[] values)
        {
            var v = spec.NewValues();
            foreach (var (f, value) in values) v[f] = value;
            return v;
        }
        ProcResult Submit(FormSpec spec, params (string, string)[] values) => spec.Execute(Fill(spec, values));

        Console.WriteLine($"Writing test data as '{name}' ({reference}).");
        Console.WriteLine();

        // A client is a client: adding one agrees nothing. This is the whole of it, and the window
        // reads the name back out to offer what comes next, there being no row in any list yet.
        Step("new client + contact, and nothing else", () => Submit(AdminForms.NewClient(db),
                ("ClientName", name), ("ContactName", "Pat Tester"),
                ("ContactEmail", "pat@selftest.example"), ("ContactReceivesInvoices", "0")),
            r => AdminForms.CreatedClientName(r) == name ? null : AdminForms.CreatedClientName(r) ?? "(nothing)");
        Step("adding a client creates no agreement and no engagement",
            () => db.Query("SELECT Agreements = (SELECT COUNT(*) FROM dbo.Agreement a WHERE a.ClientId = c.ClientId), "
                           + "Engagements = (SELECT COUNT(*) FROM dbo.Engagement e WHERE e.ClientId = c.ClientId) "
                           + "FROM dbo.Client c WHERE c.ClientName = @n", ("@n", name)),
            t => t.Rows.Count == 1 && (int)t.Rows[0]["Agreements"] == 0 && (int)t.Rows[0]["Engagements"] == 0
                 ? null : $"{t.Rows[0]["Agreements"]} agreement(s), {t.Rows[0]["Engagements"]} engagement(s)");
        // they can be quoted on that alone, which is why the client form asks for nothing more
        Step("and they can be quoted on that alone",
            () => Submit(AdminForms.AddQuote(db, name), ("Title", "Estate health check"), ("Price", "2500")),
            r => r.First is { Rows.Count: 1 } t && (string)t.Rows[0]["Title"] == "Estate health check" ? null : "quote not returned");
        // against the client chosen, not whoever the chooser happened to be sitting on. A quote on
        // the wrong client is invisible until it is sent, so the returned row is checked, not just
        // that a row came back - which is what a mutation pass found this step could not tell.
        Step("quoted from the Clients tab, where the form asks who it is for",
            () => Submit(AdminForms.AddQuote(db), ("Client", name), ("Title", "Phase two"), ("Price", "4000")),
            r => r.First is { Rows.Count: 1 } t && t.Rows[0]["ClientId"] is int quoted
                 && quoted == (int)db.Scalar("SELECT ClientId FROM dbo.Client WHERE ClientName = @n", ("@n", name))!
                 ? null : "the quote went to a client other than the one chosen");

        // the work is a second, separate step - and this is where an agreement gets the initial
        // term the old combined form had no field for
        Step("then the agreement, as its own step", () => Submit(AdminForms.NewAgreement(db),
                ("ClientName", name), ("StartDate", D(start)), ("SignedDate", D(start.AddDays(-7))),
                ("AgreementRef", reference), ("InitialTermMonths", "6")),
            r => AdminForms.CreatedAgreementRef(r) == reference ? null : AdminForms.CreatedAgreementRef(r) ?? "(nothing)");
        Step("the initial term it was given is the one on the agreement",
            () => db.Scalar("SELECT InitialTermMonths FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference)),
            n => n is 6 ? null : $"{n}");

        ExpectError("duplicate client is refused before touching the database",
            () => Submit(AdminForms.NewClient(db), ("ClientName", name)), "already exists");
        ExpectError("and says to give the existing one work instead of starting them again",
            () => Submit(AdminForms.NewClient(db), ("ClientName", name)), "New consultancy engagement");
        ExpectError("a quote with no client is refused rather than guessing one",
            () => Submit(AdminForms.AddQuote(db), ("Title", "Nobody's")), "Client is required");
        ExpectError("required field is enforced", () => Submit(AdminForms.AddInstance(db, reference)), "Name is required");
        ExpectError("bad number is caught", () => Submit(AdminForms.AddInstance(db, reference), ("InstanceName", "X"), ("DatabaseCount", "lots")), "not a whole number");

        Step("first contact raises tickets, doesn't receive invoices", () => Queries.Contacts(db, reference),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Name"] == "Pat Tester" && (string)r["Tickets"] == "Yes" && (string)r["Invoices"] == "") ? null : "flags wrong");
        Step("summary says nobody receives invoices yet", () => Detail.AgreementSummary(db, reference, false), s => s.Contains("Invoices to: NO ONE") ? null : "not flagged");
        Step("shared accounts address: receives invoices only", () => Submit(AdminForms.AddContact(db, name), ("FullName", "Accounts"),
            ("Email", "accounts@selftest.example"), ("IsBillingContact", "1"), ("StartDate", D(start))));
        Step("it doesn't raise tickets, and the summary shows where invoices go", () => Detail.AgreementSummary(db, reference, false),
            s => s.Contains("Invoices to: Accounts <accounts@selftest.example>") ? null : s.Split('\n').FirstOrDefault(l => l.StartsWith("Invoices")) ?? "no line");
        Step("add contact from a start date", () => Submit(AdminForms.AddContact(db, name), ("FullName", "Sam Second"), ("Email", "sam@selftest.exmaple"),
            ("Phone", "01234 567890"), ("StartDate", D(start))));
        int SamId() => (int)Queries.Contacts(db, reference, includeRemoved: true).Rows.Cast<DataRow>().First(r => (string)r["Name"] == "Sam Second")["Id"];
        Step("edit contact: fix the e-mail typo, clear the phone", () => Submit(AdminForms.EditContact(db, SamId()),
            ("Email", "sam@selftest.example"), ("Phone", "")));
        Step("edited details saved, the rest unchanged", () => Queries.Contact(db, SamId())!,
            r => (string)r["Email"] == "sam@selftest.example" && r["Phone"] is DBNull && (string)r["FullName"] == "Sam Second" ? null : $"{r["Email"]} / {r["Phone"]}");
        ExpectError("edit contact: bad e-mail refused", () => Submit(AdminForms.EditContact(db, SamId()), ("Email", "sam at selftest")), "does not look like an e-mail");
        ExpectError("add contact: someone already current refused", () => Submit(AdminForms.AddContact(db, name), ("FullName", "Sam Second")), "already a contact");
        Step("remove contact (soft)", () => Submit(AdminForms.RemoveContact(db, SamId()), ("EndDate", D(DateTime.Today.AddDays(-10))), ("Reason", "Left the company")));
        Step("removed contact kept, shown as removed", () => Queries.Contacts(db, reference, includeRemoved: true),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Name"] == "Sam Second" && (string)r["Status"] == "Removed" && r["To"] is DateTime) ? null : "not removed");
        Step("removed contact left out of the current list", () => Queries.Contacts(db, reference),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Name"] == "Sam Second") ? "still listed" : null);
        ExpectError("remove contact: twice refused", () => Submit(AdminForms.RemoveContact(db, SamId())), "not a current contact");
        ExpectError("add back: start before they left refused", () => Submit(AdminForms.ReaddContact(db, SamId()), ("StartDate", D(DateTime.Today.AddDays(-12)))), "must be after");
        Step("add contact back", () => Submit(AdminForms.ReaddContact(db, SamId()), ("StartDate", D(DateTime.Today)), ("Phone", "07000 000000")));
        Step("history has both periods, with the reason", () => Queries.ContactPeriods(db, SamId()),
            t => t.Rows.Count == 2 && (string)t.Rows[0]["Reason"] == "Left the company" && t.Rows[1]["To"] is DBNull ? null : $"{t.Rows.Count} periods");
        Step("back as a current contact with the new phone", () => Queries.Contact(db, SamId())!,
            r => r["IsActive"] is true && (string)r["Phone"] == "07000 000000" ? null : "not current");

        var add = () => AdminForms.AddInstance(db, reference);
        Step("add SQL Server standalone", () => Submit(add(), ("InstanceName", "ST-SQL01"), ("SqlVersion", "2019"), ("Edition", "Standard")));
        Step("add AG primary", () => Submit(add(), ("InstanceName", "ST-SQL02"), ("Role", "AGPrimary"), ("AvailabilityGroup", "AG1"), ("SqlVersion", "2022")));
        Step("add AG secondary", () => Submit(add(), ("InstanceName", "ST-SQL03"), ("Role", "AGSecondary"), ("PrimaryInstanceName", "ST-SQL02"), ("AvailabilityGroup", "AG1"), ("SqlVersion", "2022")));
        Step("add Azure SQL Managed Instance", () => Submit(add(), ("InstanceName", "st-mi01"), ("Platform", "AzureSqlManagedInstance"), ("Edition", "General Purpose")));
        Step("add Azure SQL Database server, 8 databases", () => Submit(add(), ("InstanceName", "st-sqldb"), ("Platform", "AzureSqlDatabaseServer"), ("DatabaseCount", "8")));
        Step("add Azure SQL Database geo-replica", () => Submit(add(), ("InstanceName", "st-sqldb-dr"), ("Platform", "AzureSqlDatabaseServer"), ("Role", "GeoReplica"), ("PrimaryInstanceName", "st-sqldb")));
        Step("add non-production at an agreed fee", () => Submit(add(), ("InstanceName", "ST-DEV01"), ("Environment", "NonProduction"), ("AgreedMonthlyFee", "95.50"), ("SqlVersion", "2022")));
        // the commercial rule in that warning is about the COVER, not about the server: support for
        // a server this agreement does not cover is quoted separately
        Step("a ticket on a server the agreement does not cover says so", () =>
        {
            Submit(add(), ("InstanceName", "ST-UNCOVERED"), ("SqlVersion", "2022"), ("CoveredFrom", D(DateTime.Today.AddDays(30))));
            var r = db.Proc("dbo.usp_Ticket_Open", ("@Client", reference), ("@Title", "Not covered yet"),
                            ("@InstanceName", "ST-UNCOVERED"));
            return string.Join(" | ", r.Messages);
        }, s => ((string)s!).Contains("not a covered instance") ? null : $"said: {s}");
        ExpectError("Azure SQL Database without a database count is refused", () => Submit(add(), ("InstanceName", "st-pool"), ("Platform", "AzureSqlDatabaseElasticPool")), "database");
        ExpectError("non-production without a fee is refused", () => Submit(add(), ("InstanceName", "ST-DEV02"), ("Environment", "NonProduction")), "@AgreedMonthlyFee");

        Step("update Azure database count to 9", () => Submit(AdminForms.UpdateInstance(db, reference, "st-sqldb"), ("DatabaseCount", "9")));
        Step("update keeps untouched fields", () => Queries.Instance(db, reference, "ST-SQL01")!,
            r => (string)r["Edition"] == "Standard" ? null : $"edition is {r["Edition"]}");
        Step("update monitoring date", () => Submit(AdminForms.UpdateInstance(db, reference, "ST-SQL01"), ("MonitoringInstalledDate", D(start))));

        // pricing, straight from the price list the agreement is on
        var fees = Queries.Instances(db, reference);
        var price = db.Query("SELECT p.* FROM dbo.Agreement a JOIN dbo.PriceList p ON p.PriceListId = a.PriceListId WHERE a.AgreementRef = @r", ("@r", reference)).Rows[0];
        decimal Fee(string inst) => fees.Rows.Cast<DataRow>().Where(r => (string)r["Instance"] == inst).Select(r => r["Fee"] is decimal d ? d : -1m).FirstOrDefault(-1m);
        var unit = (decimal)price["AzureSqlDbUnitFee"];
        var extra = (decimal)price["AzureSqlDbExtraDatabaseFee"];
        var included = (int)price["AzureSqlDbIncludedDatabases"];
        Check("Azure SQL Database fee = unit + extra databases", Fee("st-sqldb") == unit + (9 - included) * extra, $"£{Fee("st-sqldb")}");
        Check("geo-replica is included", Fee("st-sqldb-dr") == 0, $"£{Fee("st-sqldb-dr")}");
        Check("Managed Instance priced as the 3rd server (multi-server rate)", Fee("st-mi01") == (decimal)price["ServerFeeTiered"], $"£{Fee("st-mi01")}");
        Check("AG secondary at the secondary rate", Fee("ST-SQL03") == (decimal)price["SecondaryReplicaFee"], $"£{Fee("ST-SQL03")}");
        Check("agreed fee used for non-production", Fee("ST-DEV01") == 95.50m, $"£{Fee("ST-DEV01")}");

        // ---- 2.8.0: an instance is the client's, and an agreement covers it. Both halves are
        // written while the read paths are still on the old column, so both are checked.
        Step("a new instance is the client's, not the agreement's",
            () => db.Query(@"SELECT i.ClientId, a.ClientId AS AgreementClientId
                             FROM dbo.Instance i
                             JOIN dbo.AgreementInstance ai ON ai.InstanceId = i.InstanceId
                             JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId AND a.AgreementRef = @r
                             WHERE i.InstanceName = 'ST-SQL01'", ("@r", reference)),
            t => t.Rows.Count == 1 && t.Rows[0]["ClientId"] is int c && c == (int)t.Rows[0]["AgreementClientId"]
                 ? null : "ClientId missing or not the agreement's client");
        Step("every server the agreement covers has exactly one open coverage row",
            () => db.Query(@"SELECT Servers = COUNT(DISTINCT i.InstanceId),
                                    OpenCovers = SUM(CASE WHEN ai.CoveredTo IS NULL THEN 1 ELSE 0 END)
                             FROM dbo.AgreementInstance ai
                             JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
                             JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId AND a.AgreementRef = @r
                             WHERE i.CoveredTo IS NULL", ("@r", reference)),
            t => (int)t.Rows[0]["Servers"] == (int)t.Rows[0]["OpenCovers"] && (int)t.Rows[0]["Servers"] > 0
                 ? null : $"{t.Rows[0]["Servers"]} server(s) but {t.Rows[0]["OpenCovers"]} open coverage row(s)");
        Step("and its dates are the ones the instance was added with",
            () => db.Query(@"SELECT ai.CoveredFrom, ai.CoveredTo
                             FROM dbo.AgreementInstance ai
                             JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
                             JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId AND a.AgreementRef = @r
                             WHERE i.InstanceName = 'ST-SQL01'", ("@r", reference)),
            t => t.Rows.Count == 1 && (DateTime)t.Rows[0]["CoveredFrom"] == start && t.Rows[0]["CoveredTo"] is DBNull
                 ? null : $"covered from {t.Rows[0]["CoveredFrom"]} to {t.Rows[0]["CoveredTo"]}");
        // the commercial terms of a coverage - what it is priced as, and any agreed fee - belong to
        // the coverage, so check the ones that are not simply NULL came across
        Step("the agreed fee is on the coverage, not just the instance",
            () => db.Query(@"SELECT ai.AgreedMonthlyFee FROM dbo.AgreementInstance ai
                             JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
                             JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId AND a.AgreementRef = @r
                             WHERE i.InstanceName = 'ST-DEV01'", ("@r", reference)),
            t => t.Rows.Count == 1 && (decimal)t.Rows[0]["AgreedMonthlyFee"] == 95.50m
                 ? null : $"{(t.Rows.Count == 0 ? "no coverage row" : t.Rows[0]["AgreedMonthlyFee"].ToString())}");
        // the name has to be free across the client now, not just the agreement, because that is
        // what the unique index will enforce - and case-insensitively, which is the trap
        ExpectError("the same instance name twice for one client is refused",
            () => Submit(AdminForms.AddInstance(db, reference), ("InstanceName", "ST-SQL01"), ("SqlVersion", "2019")),
            "This client already has");
        Step("ending coverage ends the coverage row too, not just the instance",
            () =>
            {
                Submit(AdminForms.AddInstance(db, reference), ("InstanceName", "ST-GOING"), ("SqlVersion", "2022"),
                       // covered from today, so it is not covered at the billed cycle's start and
                       // cannot add a fee line the billing assertions below are counting
                       ("CoveredFrom", D(DateTime.Today)));
                Submit(AdminForms.RemoveInstance(db, reference, "ST-GOING"));
                return db.Query(@"SELECT i.CoveredTo, ai.CoveredTo AS CoverEnds
                                  FROM dbo.Instance i
                                  JOIN dbo.AgreementInstance ai ON ai.InstanceId = i.InstanceId
                                  JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId AND a.AgreementRef = @r
                                  WHERE i.InstanceName = 'ST-GOING'", ("@r", reference));
            },
            t => t.Rows.Count == 1 && t.Rows[0]["CoveredTo"] is DateTime ended && t.Rows[0]["CoverEnds"] is DateTime cover && cover == ended
                 ? null : "the instance and its coverage row do not agree about when cover ended");

        // ---- 2.8.0 G2b: the instance procedures find their row by client, and refuse to guess.
        // The three UPDATEs behind these used to key on (AgreementId, InstanceName) and check only
        // for no rows, never for too many: pointed at the client they could match two and would
        // silently have changed both. The only way to make that shape now is a direct INSERT.
        // The ambiguity that fn_InstanceId's "-1" answer guards against can no longer be created:
        // UQ_Instance_Open forbids two live servers of one name for one client. The guard stays
        // because the three UPDATEs behind it check only for no rows and never for too many, so if
        // that index is ever dropped they would silently change both again - but what is testable
        // now is the index itself.
        Step("one live server of each name per client, enforced by the database", () =>
        {
            var refused = 0;
            try
            {
                db.Execute(@"INSERT dbo.Instance (ClientId, InstanceName, Environment, Role, Platform, CoveredFrom)
                             SELECT i.ClientId, i.InstanceName, i.Environment, i.Role, i.Platform, i.CoveredFrom
                             FROM dbo.Instance i WHERE i.InstanceName = 'ST-SQL02' AND i.CoveredTo IS NULL");
            }
            catch (Exception ex) when (ex.Message.Contains("UQ_Instance_Open")) { refused++; }
            return refused;
        }, n => (int)n! == 1 ? null : "a second live server of the same name was accepted");

        // coverage is a row, so a price change closes it and opens another. That is what keeps a
        // cycle that has already been billed able to re-derive the fee it charged - and it is the
        // only way an agreed fee can be changed, which usp_Instance_Update has never allowed.
        Step("repricing a server closes its cover and opens a new one", () =>
        {
            db.Proc("dbo.usp_Agreement_RepriceInstance", ("@Agreement", reference), ("@InstanceName", "ST-DEV01"),
                    ("@AgreedMonthlyFee", 125.00m), ("@From", DateTime.Today));
            return db.Query(@"SELECT ai.CoveredFrom, ai.CoveredTo, ai.AgreedMonthlyFee
                              FROM dbo.AgreementInstance ai
                              JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
                              JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId AND a.AgreementRef = @r
                              WHERE i.InstanceName = 'ST-DEV01' ORDER BY ai.CoveredFrom", ("@r", reference));
        }, t => t.Rows.Count == 2
                && (decimal)t.Rows[0]["AgreedMonthlyFee"] == 95.50m && t.Rows[0]["CoveredTo"] is DateTime
                && (decimal)t.Rows[1]["AgreedMonthlyFee"] == 125.00m && t.Rows[1]["CoveredTo"] is DBNull
                ? null : $"{t.Rows.Count} coverage row(s), not an old closed one and a new open one");
        Step("the old fee is what it charged before, and the new one from the day it changed",
            () => db.Query(@"SELECT Was = (SELECT MonthlyFee FROM dbo.fn_AgreementFees(a.AgreementId, DATEADD(day, -1, CAST(@today AS date))) f
                                           WHERE f.InstanceName = 'ST-DEV01'),
                                    Now = (SELECT MonthlyFee FROM dbo.fn_AgreementFees(a.AgreementId, CAST(@today AS date)) f
                                           WHERE f.InstanceName = 'ST-DEV01')
                             FROM dbo.Agreement a WHERE a.AgreementRef = @r", ("@r", reference), ("@today", DateTime.Today)),
            t => (decimal)t.Rows[0]["Was"] == 95.50m && (decimal)t.Rows[0]["Now"] == 125.00m
                 ? null : $"was {t.Rows[0]["Was"]}, now {t.Rows[0]["Now"]}");
        ExpectError("and a non-production server cannot have its agreed fee taken away",
            () => db.Proc("dbo.usp_Agreement_RepriceInstance", ("@Agreement", reference), ("@InstanceName", "ST-DEV01"),
                          ("@ClearAgreedFee", true), ("@From", DateTime.Today.AddDays(1))), "agreed fee");
        ExpectError("repricing from a date inside the current cover is refused",
            () => db.Proc("dbo.usp_Agreement_RepriceInstance", ("@Agreement", reference), ("@InstanceName", "ST-SQL01"),
                          ("@PricedAsFullInstance", true), ("@From", D(start))), "must start after");

        // a server can only be covered by one agreement at a time, or its monthly fee lands on two
        // invoices for the same months with nothing saying so
        ExpectError("covering a server that another agreement already covers is refused",
            () => db.Proc("dbo.usp_Agreement_CoverInstance", ("@Agreement", reference), ("@InstanceName", "ST-SQL01")),
            "already covered");
        ExpectError("and covering a server the client has never had is refused",
            () => db.Proc("dbo.usp_Agreement_CoverInstance", ("@Agreement", reference), ("@InstanceName", "ST-NOSUCH")),
            "no server called");

        // ---- 2.8.0 G7: the health-check credit the price sheet promises on page 1. The whole fee
        // back if the agreement covers the same instances, reduced in proportion if it covers only
        // some, and only the instances the check looked at earn anything. None of this could be
        // worked out before a health check recorded WHICH instances it examined.
        var hcRef = $"CSTH-{stamp}";
        Step("a health check records the instances it looked at, and is priced on them", () =>
        {
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "SQL Server health check"),
                   ("BillingMode", "Per instance"), ("FirstUnitPrice", "1450"), ("ExtraUnitPrice", "350"),
                   ("PriceCap", "3500"), ("StartDate", D(start.AddDays(-20))), ("EngagementRef", hcRef));
            // three of the agreement's servers, not all seven
            foreach (var inst in new[] { "ST-SQL01", "ST-SQL02", "ST-SQL03" })
                db.Proc("dbo.usp_Engagement_CoverInstance", ("@Engagement", hcRef), ("@InstanceName", inst));
            db.Execute("UPDATE dbo.Engagement SET CompletedOn = @d WHERE EngagementRef = @r",
                       ("@r", hcRef), ("@d", start.AddDays(-10)));
            return db.Query("SELECT UnitCount, UnitTotal FROM dbo.Engagement WHERE EngagementRef = @r", ("@r", hcRef));
        }, t => (int)t.Rows[0]["UnitCount"] == 3 && (decimal)t.Rows[0]["UnitTotal"] == 2150m
                ? null : $"priced on {t.Rows[0]["UnitCount"]} instance(s) at {t.Rows[0]["UnitTotal"]}");

        Step("the credit is the whole fee where the agreement covers every instance checked",
            () => db.Query(@"SELECT c.Fee, c.Checked, c.Covered, c.Credit, c.Qualifies, c.Why
                             FROM dbo.Agreement a CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) c
                             WHERE a.AgreementRef = @r AND c.EngagementRef = @h",
                           ("@r", reference), ("@h", hcRef)),
            t => t.Rows.Count == 1 && (int)t.Rows[0]["Checked"] == 3 && (int)t.Rows[0]["Covered"] == 3
                 && (decimal)t.Rows[0]["Credit"] == 2150m && (int)t.Rows[0]["Qualifies"] == 1
                 ? null : $"checked {t.Rows[0]["Checked"]}, covered {t.Rows[0]["Covered"]}, credit {t.Rows[0]["Credit"]}: {t.Rows[0]["Why"]}");

        // "cover only some of them and the credit is reduced in proportion"
        Step("and reduced in proportion where it covers only some", () =>
        {
            Submit(AdminForms.RemoveInstance(db, reference, "ST-SQL03"));
            var t = db.Query(@"SELECT c.Checked, c.Covered, c.Credit
                               FROM dbo.Agreement a CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) c
                               WHERE a.AgreementRef = @r AND c.EngagementRef = @h",
                             ("@r", reference), ("@h", hcRef));
            return $"{t.Rows[0]["Checked"]}/{t.Rows[0]["Covered"]}/{t.Rows[0]["Credit"]}";
        }, s2 => (string)s2! == "3/3/2150.00"
                 ? null : $"got {s2}; cover ended today, so at the agreement's start all three were still covered");

        Step("a check the agreement covers none of earns nothing, and says why", () =>
        {
            var lone = $"CSTX-{stamp}";
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Health check, other estate"),
                   ("BillingMode", "Per instance"), ("FirstUnitPrice", "1450"), ("StartDate", D(start.AddDays(-20))),
                   ("EngagementRef", lone));
            // covered only from today, so at the agreement's start it was not covered - which is
            // the question the credit asks: did the agreement cover these instances when it began
            Submit(AdminForms.AddInstance(db, reference), ("InstanceName", "ST-ELSEWHERE"), ("SqlVersion", "2022"),
                   ("CoveredFrom", D(DateTime.Today)));
            db.Proc("dbo.usp_Engagement_CoverInstance", ("@Engagement", lone), ("@InstanceName", "ST-ELSEWHERE"));
            var t = db.Query(@"SELECT c.Covered, c.Credit, c.Qualifies, c.Why
                               FROM dbo.Agreement a CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) c
                               WHERE a.AgreementRef = @r AND c.EngagementRef = @l",
                             ("@r", reference), ("@l", lone));
            return t.Rows.Count == 1 && (int)t.Rows[0]["Covered"] == 0 && (decimal)t.Rows[0]["Credit"] == 0m
                   && (int)t.Rows[0]["Qualifies"] == 0 && ((string)t.Rows[0]["Why"]).Contains("covers none")
                   ? "right" : $"covered {t.Rows[0]["Covered"]}, credit {t.Rows[0]["Credit"]}: {t.Rows[0]["Why"]}";
        }, s2 => (string)s2! == "right" ? null : (string)s2!);

        Step("a check done too long before the agreement does not qualify, and says so", () =>
        {
            db.Execute("UPDATE dbo.Engagement SET CompletedOn = @d WHERE EngagementRef = @r",
                       ("@r", hcRef), ("@d", start.AddDays(-200)));
            var t = db.Query(@"SELECT c.Qualifies, c.WithinDays, c.Why
                               FROM dbo.Agreement a CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) c
                               WHERE a.AgreementRef = @r AND c.EngagementRef = @h",
                             ("@r", reference), ("@h", hcRef));
            db.Execute("UPDATE dbo.Engagement SET CompletedOn = @d WHERE EngagementRef = @r",
                       ("@r", hcRef), ("@d", start.AddDays(-10)));
            return (int)t.Rows[0]["Qualifies"] == 0 && ((string)t.Rows[0]["Why"]).Contains("day window")
                   ? "right" : $"qualifies {t.Rows[0]["Qualifies"]} at {t.Rows[0]["WithinDays"]} days: {t.Rows[0]["Why"]}";
        }, s2 => (string)s2! == "right" ? null : (string)s2!);

        Step("a check done after the agreement started does not qualify either", () =>
        {
            db.Execute("UPDATE dbo.Engagement SET CompletedOn = @d WHERE EngagementRef = @r",
                       ("@r", hcRef), ("@d", start.AddDays(5)));
            var t = db.Query(@"SELECT c.Qualifies, c.WithinDays, c.Why FROM dbo.Agreement a
                               CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) c
                               WHERE a.AgreementRef = @r AND c.EngagementRef = @h", ("@r", reference), ("@h", hcRef));
            db.Execute("UPDATE dbo.Engagement SET CompletedOn = @d WHERE EngagementRef = @r",
                       ("@r", hcRef), ("@d", start.AddDays(-10)));
            return (int)t.Rows[0]["Qualifies"] == 0 && ((string)t.Rows[0]["Why"]).Contains("after the agreement started")
                   ? "right" : $"qualifies {t.Rows[0]["Qualifies"]} at {t.Rows[0]["WithinDays"]} days: {t.Rows[0]["Why"]}";
        }, s2 => (string)s2! == "right" ? null : (string)s2!);

        Step("and one on a term shorter than the credit needs does not either", () =>
        {
            var wasTerm = db.Scalar("SELECT InitialTermMonths FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference));
            db.Execute("UPDATE dbo.Agreement SET InitialTermMonths = 3 WHERE AgreementRef = @r", ("@r", reference));
            var t = db.Query(@"SELECT c.Qualifies, c.Why FROM dbo.Agreement a
                               CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) c
                               WHERE a.AgreementRef = @r AND c.EngagementRef = @h", ("@r", reference), ("@h", hcRef));
            db.Execute("UPDATE dbo.Agreement SET InitialTermMonths = @t WHERE AgreementRef = @r",
                       ("@r", reference), ("@t", wasTerm));
            return (int)t.Rows[0]["Qualifies"] == 0 && ((string)t.Rows[0]["Why"]).Contains("minimum term")
                   ? "right" : $"qualifies {t.Rows[0]["Qualifies"]}: {t.Rows[0]["Why"]}";
        }, s2 => (string)s2! == "right" ? null : (string)s2!);

        Step("onboarding item done", () => Submit(AdminForms.CompleteOnboarding(db, reference, "REMOTE_ACCESS", ""), ("Notes", "VPN")));
        Step("onboarding recorded", () => Queries.Onboarding(db, reference),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Code"] == "REMOTE_ACCESS" && r["Done"] is DateTime) ? null : "not marked done");
        Step("named contact auto-completed", () => Queries.Onboarding(db, reference),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Code"] == "NAMED_CONTACT" && r["Done"] is DateTime) ? null : "not marked done");
        Step("initial review", () => Submit(AdminForms.RecordReview(db, reference), ("Notes", "Delivered")));
        Step("risk acceptance", () => Submit(AdminForms.RiskAcceptance(db, reference, "ST-SQL01"), ("AcceptedBy", "Pat Tester")));
        Step("weekly report", () => Submit(AdminForms.WeeklyReport(db, reference, "ST-SQL01"), ("OverallStatus", "Amber"), ("WarningCount", "2")));
        Step("weekly report recorded", () => Queries.WeeklyReports(db, reference), t => t.Rows.Count == 1 ? null : $"{t.Rows.Count} rows");

        // a ticket through its whole life
        var raised = start.AddDays(3).Date.AddHours(10);
        while (raised.DayOfWeek is DayOfWeek.Saturday or DayOfWeek.Sunday) raised = raised.AddDays(1);
        var opened = Step("open ticket", () => Submit(AdminForms.OpenTicket(db, reference),
            ("Title", "Slow queries"), ("Severity", "Critical"), ("InstanceName", "ST-SQL01"), ("RaisedAt", raised.ToString("yyyy-MM-dd HH:mm")),
            ("Description", "Reports timing out")), r => r.First is { Rows.Count: 1 } ? null : "no ticket returned");
        var ticket = opened?.First?.Rows[0]["TicketRef"] as string ?? "MW-?";
        // a ticket belongs to the client and names the work that bills it
        Step("a ticket knows its client and the work that bills it",
            () => db.Query(@"SELECT t.ClientId, t.EngagementId, a.ClientId AS AgreementClientId, a.EngagementId AS AgreementEngagementId
                             FROM dbo.Ticket t JOIN dbo.Agreement a ON a.EngagementId = t.EngagementId
                             WHERE a.AgreementRef = @r", ("@r", reference)),
            t => t.Rows.Count > 0 && t.Rows.Cast<DataRow>().All(r =>
                     r["ClientId"] is int tc && tc == (int)r["AgreementClientId"]
                     && r["EngagementId"] is int te && te == (int)r["AgreementEngagementId"])
                 ? null : "a ticket is missing its client or its engagement");
        Step("respond", () => Submit(AdminForms.RespondTicket(db, ticket), ("RespondedAt", raised.AddMinutes(30).ToString("yyyy-MM-dd HH:mm"))));
        Step("estimate sent", () => Submit(AdminForms.EstimateTicket(db, ticket), ("EstimateHours", "3")));
        Step("estimate approved", () => Submit(AdminForms.EstimateTicket(db, ticket), ("Approved", "1")));
        Step("log 90 minutes, rate worked out", () => Submit(AdminForms.LogTime(db, ticket), ("Minutes", "90"), ("Description", "Index review"),
            ("WorkStart", raised.AddHours(1).ToString("yyyy-MM-dd HH:mm"))));
        Step("log 30 minutes out of hours, forced rate", () => Submit(AdminForms.LogTime(db, ticket), ("Minutes", "30"), ("Description", "Evening check"),
            ("WorkStart", raised.Date.AddHours(20).ToString("yyyy-MM-dd HH:mm")), ("RateType", "Out of hours")));
        Step("time recorded", () => Queries.TimeEntries(db, ticket), t => t.Rows.Count == 2 && (string)t.Rows[0]["Rate"] == "BusinessHours" ? null : "wrong entries");

        // the ticket's rate decides, not the clock: a normal ticket worked at 21:00 is still business hours
        var late = Step("open a normal ticket in the evening", () => Submit(AdminForms.OpenTicket(db, reference), ("Title", "Evening question"),
            ("RaisedAt", raised.Date.AddHours(21).ToString("yyyy-MM-dd HH:mm"))), r => r.First is { Rows.Count: 1 } ? null : "no ticket");
        var lateRef = late?.First?.Rows[0]["TicketRef"] as string ?? "MW-?";
        Step("its rate defaults to business hours", () => Queries.Ticket(db, lateRef)!, r => (string)r["RateType"] == "BusinessHours" ? null : (string)r["RateType"]);
        Step("time logged late in the day stays business hours", () => Submit(AdminForms.LogTime(db, lateRef), ("Minutes", "20"), ("Description", "Answered"),
            ("WorkStart", raised.Date.AddHours(21).ToString("yyyy-MM-dd HH:mm")), ("IsBillable", "0")));   // not billable: keeps the billing figures below unchanged
        Step("recorded at the business-hours rate", () => Queries.TimeEntries(db, lateRef), t => (string)t.Rows[0]["Rate"] == "BusinessHours" ? null : (string)t.Rows[0]["Rate"]);
        Step("change the ticket to out of hours, re-rating its time", () => Submit(AdminForms.SetTicketRate(db, lateRef), ("RateType", "Out of hours")));
        Step("its time is now out of hours", () => Queries.TimeEntries(db, lateRef), t => (string)t.Rows[0]["Rate"] == "OutOfHours" ? null : (string)t.Rows[0]["Rate"]);
        Step("back to business hours", () => Submit(AdminForms.SetTicketRate(db, lateRef), ("RateType", "Business hours")));
        var planned = Step("planned out-of-hours ticket", () => Submit(AdminForms.OpenTicket(db, reference), ("Title", "Tier change"), ("WorkType", "PlannedOutOfHours"),
            ("RaisedAt", raised.ToString("yyyy-MM-dd HH:mm"))), r => r.First is { Rows.Count: 1 } ? null : "no ticket");
        Step("defaults to out of hours", () => Queries.Ticket(db, planned?.First?.Rows[0]["TicketRef"] as string ?? "?")!,
            r => (string)r["RateType"] == "OutOfHours" ? null : (string)r["RateType"]);
        Step("close the planned ticket unworked", () => Submit(AdminForms.CloseTicket(db, planned?.First?.Rows[0]["TicketRef"] as string ?? "?"), ("Resolution", "Cancelled"), ("Status", "Closed")));

        // time dated outside the agreement's billing period: never billed, and fixable
        var strayDate = start.AddDays(-30).Date.AddHours(10);
        var stray = Step("ticket with work dated before the agreement", () => Submit(AdminForms.OpenTicket(db, reference), ("Title", "Wrong date"),
            ("RaisedAt", strayDate.ToString("yyyy-MM-dd HH:mm"))), r => r.First is { Rows.Count: 1 } ? null : "no ticket");
        var strayRef = stray?.First?.Rows[0]["TicketRef"] as string ?? "MW-?";
        Step("log 2 hours on the wrong date", () => Submit(AdminForms.LogTime(db, strayRef), ("Minutes", "120"), ("Description", "Dated wrongly"),
            ("WorkStart", strayDate.ToString("yyyy-MM-dd HH:mm"))),
            r => r.Messages.Any(m => m.Contains("NEVER be invoiced")) ? null : "no warning: " + string.Join(" | ", r.Messages));
        Step("the entry says it will never be invoiced", () => Queries.TimeEntries(db, strayRef),
            t => ((string)t.Rows[0]["Invoiced"]).StartsWith("NEVER") ? null : (string)t.Rows[0]["Invoiced"]);
        Step("the dashboard flags it", () => db.Proc("dbo.usp_Dashboard", ("@AlertsOnly", true)),
            r => r.First!.Rows.Cast<DataRow>().Any(a2 => ((string)a2["Item"]).StartsWith("Time logged outside the billing period: " + strayRef)) ? null : "not flagged");
        var strayId = (int)Queries.TimeEntries(db, strayRef).Rows[0]["Id"];
        Step("correct the date", () => Submit(AdminForms.EditTimeEntry(db, strayId), ("WorkStart", raised.AddDays(1).ToString("yyyy-MM-dd HH:mm"))));
        Step("now waiting for the next billing run", () => Queries.TimeEntries(db, strayRef),
            t => (string)t.Rows[0]["Invoiced"] == "at the next billing run" ? null : (string)t.Rows[0]["Invoiced"]);
        Step("summary shows time not yet billed", () => Detail.AgreementSummary(db, reference, false),
            s2 => s2.Contains("logged but not yet billed") ? null : "not shown");
        Step("remove the entry again", () => Submit(AdminForms.DeleteTimeEntry(db, strayId)));
        Step("it is gone", () => Queries.TimeEntries(db, strayRef), t => t.Rows.Count == 0 ? null : $"{t.Rows.Count} left");
        Step("close that ticket", () => Submit(AdminForms.CloseTicket(db, strayRef), ("Resolution", "Logged in error"), ("Status", "Closed")));
        Step("close", () => Submit(AdminForms.CloseTicket(db, ticket), ("Resolution", "Added two indexes")));
        Step("ticket detail", () => Detail.TicketSummary(db, ticket), s => s.Contains("Added two indexes") && s.Contains("Index review") ? null : "detail incomplete");
        Step("project quote", () => Submit(AdminForms.AddQuote(db, reference), ("Title", "Upgrade to 2022"), ("EstimatedHours", "12"), ("TicketRef", ticket)));

        // ---- 2.8.0: a quote has a life. Before this, Status, SentDate and DecisionDate existed
        // and nothing ever wrote them, no query returned a quote, and there was no document - so
        // the figure you gave a client lived in your e-mail and nowhere else.
        var quoteRef = Step("a quote can be itemised", () =>
        {
            var made = db.Proc("dbo.usp_Quote_Add", ("@Client", name), ("@Title", "Estate health check"),
                               ("@Scope", "Four instances, read-only access"));
            var q = (string)made.First!.Rows[0]["QuoteRef"];
            db.Proc("dbo.usp_Quote_AddLine", ("@Quote", q), ("@Description", "First instance"),
                    ("@Quantity", 1m), ("@UnitPrice", 1450m));
            db.Proc("dbo.usp_Quote_AddLine", ("@Quote", q), ("@Description", "Each additional instance"),
                    ("@Quantity", 3m), ("@UnitPrice", 350m));
            return q;
        }, q => q is string s && s.StartsWith("MQ-") ? null : "no quote reference came back")!;

        Step("and its price is the lines added up",
            () => db.Query("SELECT Price, Lines = (SELECT COUNT(*) FROM dbo.QuoteLine l WHERE l.QuoteId = q.QuoteId) FROM dbo.Quote q WHERE q.QuoteRef = @q",
                           ("@q", quoteRef)),
            t => (decimal)t.Rows[0]["Price"] == 2500m && (int)t.Rows[0]["Lines"] == 2
                 ? null : $"{t.Rows[0]["Price"]} over {t.Rows[0]["Lines"]} line(s)");

        Step("sending it records when, and when it runs out",
            () => db.Proc("dbo.usp_Quote_Send", ("@Quote", quoteRef)),
            r => r.First is { Rows.Count: 1 } t && (string)t.Rows[0]["Status"] == "Sent"
                 && t.Rows[0]["SentDate"] is DateTime && t.Rows[0]["ExpiresOn"] is DateTime
                 ? null : "sending did not record a date");
        ExpectError("and a sent quote cannot have its lines changed",
            () => db.Proc("dbo.usp_Quote_AddLine", ("@Quote", quoteRef), ("@Description", "Sneaky extra"), ("@Amount", 1m)),
            "already been sent");
        ExpectError("a quote with no price cannot be sent",
            () =>
            {
                var bare = db.Proc("dbo.usp_Quote_Add", ("@Client", name), ("@Title", "No figure yet"));
                db.Proc("dbo.usp_Quote_Send", ("@Quote", (string)bare.First!.Rows[0]["QuoteRef"]));
            }, "no price");

        Step("the document is written, and says what it is",
            () => AdminForms.SaveQuoteHtml(db, quoteRef, Path.Combine(Path.GetTempPath(), "MolehillManager-selftest")),
            p => File.ReadAllText(p) is var h
                 && h.Contains(quoteRef) && h.Contains("Estate health check") && h.Contains("1,450.00")
                 && h.Contains("Four instances, read-only access") && h.Contains("Fixed before the work starts")
                 ? null : "the quote HTML is missing its reference, title, price or scope");
        // both documents take their letterhead from fn_DocumentCss, so a brand change is made once
        // rather than made in one of the two. The invoice half is covered by its own step below.
        Step("and it is on the shared letterhead, not a copy of one",
            () =>
            {
                var q = File.ReadAllText(AdminForms.SaveQuoteHtml(db, quoteRef,
                            Path.Combine(Path.GetTempPath(), "MolehillManager-selftest")));
                return q.Contains((string)db.Scalar("SELECT dbo.fn_DocumentCss()")!);
            }, same => (bool)same! ? null : "the quote does not use fn_DocumentCss");

        // accepting runs usp_Engagement_Add, whose own result set comes back FIRST - so the answer
        // is the table that has the columns, not the first one
        Step("accepting it starts the work and keeps the link",
            () => db.Proc("dbo.usp_Quote_Decide", ("@Quote", quoteRef), ("@Accepted", true),
                          ("@BillingMode", "FixedPrice"), ("@StartDate", DateTime.Today)),
            r => r.Tables.FirstOrDefault(t => t.Columns.Contains("Became")) is { Rows.Count: 1 } t
                 && (string)t.Rows[0]["Status"] == "Accepted"
                 && t.Rows[0]["Became"] is string cr && cr.Length > 0
                 ? null : $"accepting did not produce the work it became ({r.Tables.Count} result set(s))");
        Step("the work it became is priced at what was quoted",
            () => db.Query(@"SELECT e.EngagementRef, e.FixedPrice, e.BillingMode
                             FROM dbo.Quote q JOIN dbo.Engagement e ON e.EngagementId = q.EngagementId
                             WHERE q.QuoteRef = @q", ("@q", quoteRef)),
            t => t.Rows.Count == 1 && (decimal)t.Rows[0]["FixedPrice"] == 2500m
                 && (string)t.Rows[0]["BillingMode"] == "FixedPrice"
                 ? null : $"{(t.Rows.Count == 0 ? "no engagement" : t.Rows[0]["FixedPrice"].ToString())}");
        ExpectError("and it cannot be answered twice",
            () => db.Proc("dbo.usp_Quote_Decide", ("@Quote", quoteRef), ("@Accepted", false)), "already Accepted");

        /* The service is chosen when the quote is written, so accepting it asks nothing more. Worth
           a test of its own because it has to be PASSED THROUGH and not worked out again: this
           quote is for a health check but is accepted at a fixed price, and the derivation would
           call anything fixed-price project work. There is no field for the service on the quote
           form yet, so it is set here the way that form will set it. */
        Step("accepting a quote makes the work the service that was quoted for", () =>
        {
            var made = db.Proc("dbo.usp_Quote_Add", ("@Client", name), ("@Title", "Health check, quoted"), ("@Price", 1450m));
            var qr = (string)made.First!.Rows[0]["QuoteRef"];
            db.Execute(@"UPDATE q SET q.ServiceId = s.ServiceId FROM dbo.Quote q
                         CROSS JOIN dbo.Service s
                         WHERE q.QuoteRef = @q AND s.ServiceCode = 'HEALTH_CHECK'", ("@q", qr));
            db.Proc("dbo.usp_Quote_Decide", ("@Quote", qr), ("@Accepted", true),
                    ("@BillingMode", "FixedPrice"), ("@StartDate", DateTime.Today));
            return (string)db.Scalar(@"SELECT s.ServiceCode FROM dbo.Quote q
                                       JOIN dbo.Engagement e ON e.EngagementId = q.EngagementId
                                       JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                                       WHERE q.QuoteRef = @q", ("@q", qr))!;
        }, r => (string)r! == "HEALTH_CHECK" ? null
                : $"got {r}; wanted the quote's own service to carry over, not the one a fixed price suggests");

        /* A quote could only be accepted at a FIXED PRICE. Every other billing mode was refused,
           because the quote's total was pushed into @FixedPrice whatever was asked for, and
           usp_Engagement_Add then said the figure it actually needed was missing. That is the
           flagship product's own path - a health check is sold by the instance - and the commonest
           consultancy shape, work by the day, as well.

           The quote's total only IS the price when the work is sold at a fixed price. It is not a
           day rate, and for work sold by the instance it is the whole estate rather than the first
           server, so those figures are given when the quote is accepted. */
        Step("a quote can be accepted at any of the four ways work is billed", () =>
        {
            string Accept(string mode, params (string, object?)[] prices)
            {
                var made = db.Proc("dbo.usp_Quote_Add", ("@Client", name), ("@Title", $"Quoted, billed {mode}"), ("@Price", 1450m));
                var qr = (string)made.First!.Rows[0]["QuoteRef"];
                var args = new List<(string, object?)> { ("@Quote", qr), ("@Accepted", true), ("@BillingMode", mode) };
                args.AddRange(prices);
                try
                {
                    db.Proc("dbo.usp_Quote_Decide", args.ToArray());
                    // the mode, and whether the quote's total was left sitting on the work as a
                    // fixed price. It IS the fixed price for one of these four and for none of the
                    // others, and a stray figure trips no guard in usp_Engagement_Add at all - so
                    // without this half, pushing the total into @FixedPrice whatever was asked for
                    // goes unnoticed, which is exactly how the original fault survived.
                    return (string)db.Scalar(@"SELECT e.BillingMode + '/' + ISNULL(CONVERT(varchar(20), e.FixedPrice), 'none')
                                               FROM dbo.Quote q
                                               JOIN dbo.Engagement e ON e.EngagementId = q.EngagementId
                                               WHERE q.QuoteRef = @q", ("@q", qr))!;
                }
                catch (Exception ex) { return "REFUSED: " + AdminDb.Describe(ex).Split('\n')[0]; }
            }
            return string.Join(" ", new[]
            {
                Accept("FixedPrice"),
                Accept("DayRate", ("@DayRate", 600m)),
                Accept("Hourly", ("@HourlyRate", 75m)),
                Accept("PerInstance", ("@FirstUnitPrice", 1450m), ("@ExtraUnitPrice", 350m), ("@UnitCount", 3))
            });
        }, r => (string)r! == "FixedPrice/1450.00 DayRate/none Hourly/none PerInstance/none" ? null
                : $"got {r}; wanted all four accepted, with the quote's total kept as the price only "
                + "where the work is sold at a fixed price");

        // and the refusal when the figure is missing says why the quote's own total will not do
        ExpectError("and accepting one by the instance without a per-instance price says why",
            () =>
            {
                var made = db.Proc("dbo.usp_Quote_Add", ("@Client", name), ("@Title", "Health check, no unit price"), ("@Price", 2150m));
                db.Proc("dbo.usp_Quote_Decide", ("@Quote", (string)made.First!.Rows[0]["QuoteRef"]),
                        ("@Accepted", true), ("@BillingMode", "PerInstance"));
            },
            "whole estate rather than the first server");

        /* What a client's page is actually given. The procedure returns twelve columns, which is
           right for everybody's quotes and wrong for one client's page: MhGrid shows every column
           it is handed, so the client's own name appeared on a page already titled with it, beside
           columns a still-open quote cannot have a value in.

           The second half is the one that matters longer term. The gui suite builds its own quotes
           table, and it used to be a tidy five columns that looked nothing like this - so the page
           could show twelve and every gui test stayed green. Holding the fixture to the real shape
           here is what stops a fixture being tidier than the thing it stands for. */
        Step("a client's own page is not given the client's name, or columns an open quote cannot fill", () =>
        {
            string Cols(DataTable t) => string.Join(",", t.Columns.Cast<DataColumn>().Select(c => c.ColumnName));
            var theirs = Cols(Queries.Quotes(db, name, openOnly: true));
            var everyones = Cols(Queries.Quotes(db));
            if (theirs.Contains("ClientName")) return "their own page repeats their name: " + theirs;
            if (theirs.Contains("DecisionDate") || theirs.Contains("Became")) return "open quotes carry decision columns: " + theirs;
            if (!everyones.Contains("ClientName")) return "the list of everybody's quotes lost the client: " + everyones;
            return theirs == Cols(SomeQuotes()) ? "" : $"the gui fixture is a different shape:\n       real    {theirs}\n       fixture {Cols(SomeQuotes())}";
        }, s2 => (string)s2! == "" ? null : (string)s2!);

        // the work a quote became is found by the notes it was given, not by being the newest row
        Step("the work a quote became is the one carrying its reference", () =>
            db.Scalar(@"SELECT COUNT(*) FROM dbo.Quote q
                        JOIN dbo.Engagement e ON e.EngagementId = q.EngagementId
                        WHERE q.Status = 'Accepted' AND ISNULL(e.Notes, N'') <> q.QuoteRef"),
            n => (int)n! == 0 ? null
                 : $"{n} accepted quote(s) linked to work that does not carry their reference");

        Step("a declined quote records why",
            () =>
            {
                var d = db.Proc("dbo.usp_Quote_Add", ("@Client", name), ("@Title", "Migration"), ("@Price", 9000m));
                var dr = (string)d.First!.Rows[0]["QuoteRef"];
                db.Proc("dbo.usp_Quote_Send", ("@Quote", dr));
                db.Proc("dbo.usp_Quote_Decide", ("@Quote", dr), ("@Accepted", false), ("@Reason", "Budget moved to next year"));
                return db.Query("SELECT Status, DeclineReason, EngagementId FROM dbo.Quote WHERE QuoteRef = @q", ("@q", dr));
            },
            t => (string)t.Rows[0]["Status"] == "Declined"
                 && (string)t.Rows[0]["DeclineReason"] == "Budget moved to next year"
                 && t.Rows[0]["EngagementId"] is DBNull
                 ? null : "a declined quote did not record the reason, or created work anyway");

        Step("and quotes can be listed at last, which nothing could do before",
            () => Queries.Quotes(db, name),
            t => t.Rows.Count >= 3
                 && t.Columns.Contains("Status") && t.Columns.Contains("Became")
                 && t.Rows.Cast<DataRow>().Any(r => (string)r["Status"] == "Accepted")
                 && t.Rows.Cast<DataRow>().Any(r => (string)r["Status"] == "Declined")
                 ? null : $"{t.Rows.Count} quote(s) listed");
        // the engagement page has no agreement reference to pass and hands over the client's name
        // instead. usp_Quote_Add resolves either; what it cannot resolve is a CON-0000 reference
        Step("and one quoted by client name, as the engagement page quotes it",
            () => Submit(AdminForms.AddQuote(db, name), ("Title", "Health check"), ("Price", "1450")),
            r => r.First is { Rows.Count: 1 } t && (string)t.Rows[0]["Title"] == "Health check" ? null : "quote not returned");
        ExpectError("an engagement reference is not something a quote can be hung on",
            () => Submit(AdminForms.AddQuote(db, "CON-9999"), ("Title", "Nothing")), "not found");

        // pre-paid hours, bought at the start; more business-hours work so some of it goes beyond the included hours
        var more = raised.Date.AddDays(1).AddHours(10);
        while (more.DayOfWeek is DayOfWeek.Saturday or DayOfWeek.Sunday) more = more.AddDays(1);
        var tuning = Step("more business-hours work in the first cycle", () => Submit(AdminForms.OpenTicket(db, reference), ("Title", "Index tuning"),
            ("RaisedAt", more.ToString("yyyy-MM-dd HH:mm"))), r => r.First is { Rows.Count: 1 } ? null : "no ticket");
        var extraRef = tuning?.First?.Rows[0]["TicketRef"] as string ?? "MW-?";
        Step("log 150 minutes (with the earlier 90, one hour past the included three)", () => Submit(AdminForms.LogTime(db, extraRef), ("Minutes", "150"),
            ("Description", "Tuning"), ("WorkStart", more.ToString("yyyy-MM-dd HH:mm"))));
        Step("sell pre-paid hours (charged on the next monthly invoice)", () => Submit(AdminForms.SellPrepaid(db, reference),
                ("Hours", "5"), ("HourlyRate", "60"), ("ValidMonths", "12"), ("PurchasedOn", D(start))),
            r => r.First is { Rows.Count: 1 } t && (decimal)t.Rows[0]["Price"] == 300m && t.Rows[0]["InvoiceNo"] is DBNull ? null : "package or invoice wrong");
        var package = (string)Queries.Prepaid(db, reference).Rows[0]["Ref"];
        Step("it says where it will be charged", () => Queries.Prepaid(db, reference),
            t => (string)t.Rows[0]["Charging"] == "on the next monthly invoice" ? null : (string)t.Rows[0]["Charging"]);
        ExpectError("sell pre-paid hours: expiry and months together refused", () => Submit(AdminForms.SellPrepaid(db, reference), ("Hours", "5"), ("HourlyRate", "60"),
            ("ValidMonths", "12"), ("ExpiresOn", D(DateTime.Today.AddMonths(6)))), "not both");
        Step("sell a second package the client has already paid for", () => Submit(AdminForms.SellPrepaid(db, reference),
            ("Hours", "2"), ("HourlyRate", "55"), ("BillWith", "Not at all - already paid for")));
        var spare = Queries.Prepaid(db, reference).Rows.Cast<DataRow>().Select(r => (string)r["Ref"]).First(r => r != package);
        Step("cancel the unused package", () => Submit(AdminForms.CancelPrepaid(db, spare), ("Reason", "Self-test")));
        Step("cancelled", () => Queries.Prepaid(db, reference), t => t.Rows.Cast<DataRow>().Any(r => (string)r["Ref"] == spare && (string)r["State"] == "Cancelled") ? null : "not cancelled");

        // billing
        var billed = Step("run billing for the agreement", () => Submit(AdminForms.RunBilling(db),
                ("Client", Queries.EngagementChoices(db, consultancyOnly: false).First(c => Queries.RefFromChoice(c) == reference))),
            r => r.First is { Rows.Count: > 0 } ? null : "no invoices created");
        var invoice = billed?.First?.Rows[0]["InvoiceNo"] as string ?? "?";
        Step("first invoice charges the first month (instances named during onboarding)", () => Queries.InvoiceLines(db, invoice),
            t => t.Rows.Cast<DataRow>().Count(r => (string)r["Type"] == "MonthlyFee") == 7 ? null : $"{t.Rows.Cast<DataRow>().Count(r => (string)r["Type"] == "MonthlyFee")} fee lines");
        Step("instance added after the first invoice is covered from today", () => { Submit(add(), ("InstanceName", "ST-SQL04")); return Queries.Instance(db, reference, "ST-SQL04")!; },
            r => (DateTime)r["CoveredFrom"] == DateTime.Today ? null : $"covered from {r["CoveredFrom"]}");
        Step("the hour past the included hours came out of the pre-paid hours", () => Queries.Prepaid(db, reference),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Ref"] == package && (decimal)r["Left"] == 4m) ? null
                 : "left: " + string.Join(", ", t.Rows.Cast<DataRow>().Select(r => $"{r["Ref"]} {r["Left"]}")));
        Step("usage shows the ticket it went on", () => Queries.PrepaidUsage(db, package),
            t => t.Rows.Count == 1 && (string)t.Rows[0]["Ticket"] == extraRef && (decimal)t.Rows[0]["Hours"] == 1m ? null : $"{t.Rows.Count} rows");
        Step("the out-of-hours time was billed at the out-of-hours rate, not taken from the package", () => db.Query("""
                SELECT l.Quantity, l.UnitPrice FROM dbo.InvoiceLine l JOIN dbo.vw_Invoice i ON i.InvoiceId = l.InvoiceId
                WHERE i.AgreementRef = @r AND l.LineType = 'OutOfHours';
                """, ("@r", reference)),
            t => t.Rows.Count == 1 && (decimal)t.Rows[0]["Quantity"] == 1m && (decimal)t.Rows[0]["UnitPrice"] == 115m ? null : $"{t.Rows.Count} OOH lines");
        Step("extend the expiry", () => Submit(AdminForms.UpdatePrepaid(db, package), ("ExpiresOn", D(DateTime.Today.AddYears(2)))));
        Step("the package was charged on the monthly invoice, not one of its own", () => Queries.InvoiceLines(db, invoice),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Type"] == "PrepaidPurchase" && (decimal)r["Amount"] == 300m) ? null : "no package line on the cycle invoice");
        Step("and the package now points at that invoice", () => Queries.Prepaid(db, reference),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Ref"] == package && (string)r["Invoice"] == invoice) ? null : "not linked");
        ExpectError("changing how an invoiced package is charged is refused",
            () => Submit(AdminForms.UpdatePrepaid(db, package), ("BillWith", "Not at all - already paid for")), "already on invoice");
        ExpectError("cancel a package in use refused", () => Submit(AdminForms.CancelPrepaid(db, package)), "already been used");
        Step("summary shows pre-paid hours left", () => Detail.AgreementSummary(db, reference, false), s => s.Contains("pre-paid hours left: 4") ? null : "not shown");
        Step("billing again creates nothing", () => Submit(AdminForms.RunBilling(db),
                ("Client", Queries.EngagementChoices(db, consultancyOnly: false).First(c => Queries.RefFromChoice(c) == reference))),
            r => r.First is { Rows.Count: 0 } ? null : $"{r.First?.Rows.Count} more invoice(s)");
        Step("adjustment", () => Submit(AdminForms.AdjustInvoice(db, invoice), ("Description", "Goodwill credit"), ("Amount", "-10")));
        Step("invoice lines include the credit", () => Queries.InvoiceLines(db, invoice),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Type"] == "Adjustment" && (decimal)r["Amount"] == -10m) ? null : "no adjustment line");
        var folder = Path.Combine(Path.GetTempPath(), "MolehillManager-selftest");
        Step("invoice HTML saved", () => AdminForms.SaveInvoiceHtml(db, invoice, folder), p => File.ReadAllText(p).Contains(invoice) ? null : "HTML lacks invoice number");
        Step("invoice is addressed to the contact that receives invoices, not the ticket contact", () => File.ReadAllText(Path.Combine(folder, invoice + ".html")),
            h => h.Contains("For the attention of Accounts") && !h.Contains("Pat Tester") ? null : "wrong recipients");
        Step("invoice carries the logo and the brand", () => File.ReadAllText(Path.Combine(folder, invoice + ".html")),
            h => h.Contains("src=\"data:image/png;base64,") && h.Contains("#44C8F5") && h.Contains("Krungthep") ? null : "brand missing");
        Step("dashboard HTML saved", () => AdminForms.SaveDashboardHtml(db, folder), p => File.ReadAllText(p).Contains("<html", StringComparison.OrdinalIgnoreCase) ? null : "not HTML");
        Step("mark sent", () => Submit(AdminForms.SetInvoiceStatus(db, invoice, "Sent")));
        Step("mark paid", () => Submit(AdminForms.SetInvoiceStatus(db, invoice, "Paid")));
        Step("invoice is paid", () => Queries.Invoices(db, "All"), t => t.Rows.Cast<DataRow>().Any(r => (string)r["Invoice"] == invoice && (string)r["Status"] == "Paid") ? null : "not paid");
        ExpectError("adjusting a paid invoice is refused", () => Submit(AdminForms.AdjustInvoice(db, invoice), ("Description", "x"), ("Amount", "1")), "draft");

        // consultancy: a day-rate engagement for the same client, invoiced monthly in arrears
        var lastMonth = new DateTime(DateTime.Today.Year, DateTime.Today.Month, 1).AddMonths(-1);
        var conRef = $"CST-{stamp}";
        Step("new consultancy engagement", () => Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Warehouse migration"),
                ("BillingMode", "Day rate"), ("DayRate", "600"), ("StartDate", D(lastMonth)), ("PurchaseOrder", "PO-1234"), ("EngagementRef", conRef)),
            r => r.First is { Rows.Count: 1 } t && (string)t.Rows[0]["EngagementRef"] == conRef ? null : "engagement not returned");
        // the whole path for project work: a client, a quote, and only then the engagement - the
        // order it actually happens in, and none of it needing a support agreement to exist
        var projectName = $"Selftest Projects Ltd {stamp}";
        var projectRef = $"CSTP-{stamp}";
        Step("a client for project work is the same client form", () => Submit(AdminForms.NewClient(db),
                ("ClientName", projectName), ("ContactName", "Sam Buyer"), ("ContactEmail", "sam@selftest.example"),
                ("Notes", "Came in through the health check")),
            r => AdminForms.CreatedClientName(r) == projectName ? null : AdminForms.CreatedClientName(r) ?? "(nothing)");
        Step("quoted before any work exists, which is the order it happens in",
            () => Submit(AdminForms.AddQuote(db, projectName), ("Title", "Estate health check"),
                         ("Scope", "4 instances"), ("Price", "2500")),
            r => r.First is { Rows.Count: 1 } ? null : "quote not returned");
        Step("and only then the engagement, once they have said yes", () => Submit(AdminForms.NewEngagement(db, projectName),
                ("ClientName", projectName), ("Name", "Estate health check"),
                ("BillingMode", "Per instance"), ("FirstUnitPrice", "1450"), ("ExtraUnitPrice", "350"),
                ("UnitCount", "4"), ("PriceCap", "3500"), ("StartDate", D(DateTime.Today)), ("EngagementRef", projectRef)),
            r => AdminForms.CreatedEngagementRef(r) == projectRef ? null : AdminForms.CreatedEngagementRef(r) ?? "(nothing)");
        Step("they still have no Molehill Watch agreement, having never bought one",
            () => db.Scalar("SELECT COUNT(*) FROM dbo.Agreement a JOIN dbo.Client c ON c.ClientId = a.ClientId "
                            + "WHERE c.ClientName = @n", ("@n", projectName)),
            n => (int)n! == 0 ? null : $"{n} agreement(s) created");
        Step("the client's notes and contact came through the client form",
            () => db.Query("SELECT c.Notes, ContactCount = (SELECT COUNT(*) FROM dbo.Contact ct WHERE ct.ClientId = c.ClientId) "
                           + "FROM dbo.Client c WHERE c.ClientName = @n", ("@n", projectName)),
            t => t.Rows.Count == 1 && (string)t.Rows[0]["Notes"] == "Came in through the health check"
                 && (int)t.Rows[0]["ContactCount"] == 1 ? null : "client, notes or contact missing");
        Step("and the per-instance price is the one the database works out",
            () => db.Query("SELECT UnitTotal, PriceCap FROM dbo.Engagement WHERE EngagementRef = @r", ("@r", projectRef)),
            t => t.Rows.Count == 1 && (decimal)t.Rows[0]["UnitTotal"] == 2500m && (decimal)t.Rows[0]["PriceCap"] == 3500m
                 ? null : $"UnitTotal {t.Rows[0]["UnitTotal"]}, cap {t.Rows[0]["PriceCap"]}");

        Step("log a full day", () => Submit(AdminForms.LogWork(db, conRef), ("WorkDate", D(lastMonth.AddDays(1))), ("Days", "1"), ("Description", "Discovery")));
        Step("log three hours the next day", () => Submit(AdminForms.LogWork(db, conRef), ("WorkDate", D(lastMonth.AddDays(2))), ("Hours", "3"), ("Description", "Schema review")));
        Step("log two hours and three more the day after", () =>
        {
            Submit(AdminForms.LogWork(db, conRef), ("WorkDate", D(lastMonth.AddDays(3))), ("Hours", "2"), ("Description", "ETL rewrite"));
            return Submit(AdminForms.LogWork(db, conRef), ("WorkDate", D(lastMonth.AddDays(3))), ("Hours", "3"), ("Description", "ETL testing"));
        });
        // 2.8.0: when work can be billed is decided from the ENGAGEMENT, not from an agreement.
        // Monitoring keeps the agreement's dates; consultancy uses its own.
        Step("consultancy work inside its engagement's dates is billable",
            () => db.Scalar(@"SELECT dbo.fn_IsBillableWhen(e.EngagementId, CAST(e.StartDate AS datetime2(0)))
                              FROM dbo.Engagement e WHERE e.EngagementRef = @r", ("@r", conRef)),
            v => Convert.ToInt32(v) == 1 ? null : "the engagement's own start date reads as unbillable");
        Step("and work dated before it starts is not",
            () => db.Scalar(@"SELECT dbo.fn_IsBillableWhen(e.EngagementId, CAST(DATEADD(day, -1, e.StartDate) AS datetime2(0)))
                              FROM dbo.Engagement e WHERE e.EngagementRef = @r", ("@r", conRef)),
            v => Convert.ToInt32(v) == 0 ? null : "work before the engagement started reads as billable");
        // the rename is the mechanism that forced every caller to be updated; this is the tripwire
        // that stops the old name coming back as a trap, since both its parameters were int and a
        // stale caller would have gone on returning a plausible wrong answer
        Step("the old fn_IsBillablePeriod is gone, not kept as a synonym",
            () => db.Scalar("SELECT OBJECT_ID(N'dbo.fn_IsBillablePeriod')"),
            v => v == null || v is DBNull ? null : "fn_IsBillablePeriod still exists");

        // ---- 2.8.0: a ticket can be raised on consultancy work, and when it is, none of the
        // support agreement's machinery may touch it. Three separate ways that could go wrong and
        // every one of them is silent: the hours get eaten, the time gets swept into a support
        // invoice, or it gets swept into neither and vanishes.
        // its own engagement, so the time logged below cannot move the day counts the consultancy
        // billing assertions check - which is exactly what it did when it shared conRef
        var tktRef = $"CSTT-{stamp}";
        Step("a second piece of consultancy work, for the ticket below", () => Submit(AdminForms.NewEngagement(db, name),
            ("ClientName", name), ("Name", "Migration advice"), ("BillingMode", "Hourly"), ("HourlyRate", "55"),
            ("StartDate", D(lastMonth)), ("EngagementRef", tktRef)));
        var conTicket = Step("a ticket can be raised on consultancy work", () => db.Proc("dbo.usp_Ticket_Open",
                ("@Client", name), ("@Engagement", tktRef), ("@Title", "Migration question"), ("@Severity", "Standard")),
            r => r.First is { Rows.Count: 1 } ? null : "no ticket came back");
        var conTicketRef = conTicket?.First?.Rows[0]["TicketRef"] as string ?? "MW-?";
        Step("and it is billed by that work, not by the agreement",
            () => db.Query(@"SELECT t.EngagementId, e.EngagementRef, HasAgreement =
                                    CASE WHEN EXISTS (SELECT 1 FROM dbo.Agreement a WHERE a.EngagementId = t.EngagementId) THEN 1 ELSE 0 END
                             FROM dbo.Ticket t JOIN dbo.Engagement e ON e.EngagementId = t.EngagementId
                             WHERE t.TicketRef = @t", ("@t", conTicketRef)),
            t => t.Rows.Count == 1 && (string)t.Rows[0]["EngagementRef"] == tktRef && (int)t.Rows[0]["HasAgreement"] == 0
                 ? null : $"billed by {t.Rows[0]["EngagementRef"]}");

        var beforeUsage = Queries.AgreementUsage(db, reference);
        static decimal Used(ProcResult u) =>
            u.First is { Rows.Count: > 0 } t && t.Columns.Contains("BusinessHoursLogged")
                ? (decimal)t.Rows[0]["BusinessHoursLogged"] : -1m;
        Step("logging time on it leaves the agreement's included hours alone", () =>
        {
            // dated inside the support agreement's FIRST cycle, which has ended. Arrears are only
            // swept for cycles that are over, so time dated today would never be reached by the
            // sweep at all and a broken one would look innocent.
            db.Proc("dbo.usp_Time_Log", ("@TicketRef", conTicketRef), ("@Minutes", 120),
                    ("@WorkStart", start.AddDays(5).AddHours(10)),
                    ("@Description", "Looked at the migration plan"));
            return Queries.AgreementUsage(db, reference);
        }, u => Used(u) == Used(beforeUsage) ? null
                : $"the agreement's logged business hours went from {Used(beforeUsage)} to {Used(u)}");
        Step("the agreement's arrears invoice does not bill it",
            () => db.Scalar(@"SELECT COUNT(*) FROM dbo.InvoiceLine l
                              JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId
                              JOIN dbo.Agreement a ON a.EngagementId = i.EngagementId AND a.AgreementRef = @r
                              WHERE l.TicketId = (SELECT TicketId FROM dbo.Ticket WHERE TicketRef = @t)",
                            ("@r", reference), ("@t", conTicketRef)),
            n => (int)n! == 0 ? null : $"{n} support invoice line(s) for a consultancy ticket");
        // and the opposite failure, which is the one that loses money quietly: the time belonging
        // to nothing. It is on the engagement, so the consultancy run is what must pick it up.
        // Two separate guards keep this work out of the support invoice, and they protect each
        // other - so each has to be driven on its own or neither shows. The consultancy time above
        // is dated inside the agreement's FIRST cycle, which has ended and has already had its
        // arrears processed.
        //
        // One: a processed cycle is only revisited if it still owes arrears. Consultancy work is
        // not arrears, so the cycle must be left alone.
        Step("a cycle that owes nothing is not revisited because of consultancy work", () =>
        {
            var was = db.Scalar(@"SELECT CONVERT(varchar(30), bc.ArrearsProcessedAt, 126) FROM dbo.BillingCycle bc
                                  JOIN dbo.Agreement a ON a.AgreementId = bc.AgreementId AND a.AgreementRef = @r
                                  WHERE bc.CycleNumber = 1", ("@r", reference)) as string;
            db.Proc("dbo.usp_Billing_Run", ("@Client", reference));
            var now = db.Scalar(@"SELECT CONVERT(varchar(30), bc.ArrearsProcessedAt, 126) FROM dbo.BillingCycle bc
                                  JOIN dbo.Agreement a ON a.AgreementId = bc.AgreementId AND a.AgreementRef = @r
                                  WHERE bc.CycleNumber = 1", ("@r", reference)) as string;
            return $"{was}|{now}";
        }, s => ((string)s!).Split('|') is var p && p[0] == p[1] && p[0].Length > 0
                ? null : $"cycle 1 was reprocessed ({s})");

        // Two: and if the sweep does run, it must not pick the work up. Called directly, because
        // the sweep lives inside the loop over cycles with no fee invoice yet - once every cycle
        // has been invoiced that loop never runs again, so through usp_Billing_Run the sweep is
        // simply unreachable and a broken one would look innocent for the wrong reason.
        Step("and the sweep itself bills nothing from it when it is run", () =>
        {
            var cycle = (int)db.Scalar(@"SELECT bc.BillingCycleId FROM dbo.BillingCycle bc
                                         JOIN dbo.Agreement a ON a.AgreementId = bc.AgreementId AND a.AgreementRef = @r
                                         WHERE bc.CycleNumber = 1", ("@r", reference))!;
            var eng = (int)db.Scalar("SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference))!;
            // usp_Invoice_New hands its id back as an OUTPUT parameter, so it is wrapped to
            // return it as a row
            var invoiceId = (int)db.Scalar(@"DECLARE @id int;
                                             EXEC dbo.usp_Invoice_New @EngagementId = @e, @InvoiceDate = @d, @InvoiceId = @id OUTPUT;
                                             SELECT @id;", ("@e", eng), ("@d", DateTime.Today))!;
            var invoiceNo = (string)db.Scalar("SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", invoiceId))!;
            db.Proc("dbo.usp_Invoice_AddArrears", ("@InvoiceId", invoiceId), ("@BillingCycleId", cycle));
            var leaked = (int)db.Scalar(@"SELECT COUNT(*) FROM dbo.InvoiceLine l
                                          WHERE l.InvoiceId = @i
                                            AND l.TicketId = (SELECT TicketId FROM dbo.Ticket WHERE TicketRef = @t)",
                                        ("@i", invoiceId), ("@t", conTicketRef))!;
            // put the books back: this invoice exists only to be swept into
            db.Proc("dbo.usp_Invoice_SetStatus", ("@InvoiceNo", invoiceNo!), ("@Status", "Void"));
            return leaked;
        }, n => (int)n! == 0 ? null : $"{n} support invoice line(s) built from consultancy work");

        Step("but the work is on the engagement, so the consultancy run can bill it",
            () => db.Scalar(@"SELECT COUNT(*) FROM dbo.TimeEntry e
                              JOIN dbo.Engagement g ON g.EngagementId = e.EngagementId AND g.EngagementRef = @c
                              JOIN dbo.Ticket t ON t.TicketId = e.TicketId AND t.TicketRef = @t
                              WHERE e.IsBillable = 1", ("@c", tktRef), ("@t", conTicketRef)),
            n => (int)n! == 1 ? null : $"{n} entries tie that ticket's time to the engagement");

        // ---- 2.8.0: what work is charged at is decided when it is logged and recorded on the
        // entry, so an invoice can always be re-derived. It stays changeable until the work is
        // billed, which is what keeps usp_Engagement_Update's promise honest.
        //
        // Everything here uses engagements of its own. An earlier version changed conRef's day rate
        // and quietly moved the billing figures three later assertions check - the same trap twice
        // in one evening, so: a test that changes a rate gets its own engagement.
        Step("logged work records the rate it was charged at, and where that came from",
            () => db.Query(@"SELECT te.BaseRate, te.ChargeRate, te.RateMultiplier, te.RateSource
                             FROM dbo.TimeEntry te
                             JOIN dbo.Engagement e ON e.EngagementId = te.EngagementId AND e.EngagementRef = @c
                             WHERE te.InvoiceId IS NULL", ("@c", conRef)),
            t => t.Rows.Count > 0 && t.Rows.Cast<DataRow>().All(r =>
                     r["ChargeRate"] is decimal cr && cr == 600m
                     && (decimal)r["RateMultiplier"] == 1m && (string)r["RateSource"] == "Engagement")
                 ? null : $"{t.Rows.Count} entries, first charge rate {(t.Rows.Count > 0 ? t.Rows[0]["ChargeRate"] : "none")}");

        var rateRef = $"CSTR-{stamp}";
        Step("changing a rate re-prices what is not invoiced, and nothing else", () =>
        {
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Rate change test"),
                   ("BillingMode", "Day rate"), ("DayRate", "500"), ("StartDate", D(lastMonth)), ("EngagementRef", rateRef));
            // one day billed, then one logged afterwards. Logging both and billing once left them
            // BOTH invoiced, so there was no un-invoiced row for a rate change to reach and the
            // assertion below was true for the wrong reason - a mutation pass found that.
            db.Proc("dbo.usp_Work_Log", ("@Engagement", rateRef), ("@Days", 1m), ("@Description", "Day one"),
                    ("@WorkDate", lastMonth.AddDays(1)));
            db.Proc("dbo.usp_Billing_Run", ("@Client", rateRef));
            db.Proc("dbo.usp_Work_Log", ("@Engagement", rateRef), ("@Days", 1m), ("@Description", "Day two"),
                    ("@WorkDate", DateTime.Today));
            Submit(AdminForms.EditEngagement(db, rateRef), ("DayRate", "650"));
            return db.Query(@"SELECT te.ChargeRate, Invoiced = CASE WHEN te.InvoiceId IS NULL THEN 0 ELSE 1 END
                              FROM dbo.TimeEntry te
                              JOIN dbo.Engagement e ON e.EngagementId = te.EngagementId AND e.EngagementRef = @r
                              ORDER BY te.WorkStart", ("@r", rateRef));
        }, t => t.Rows.Count == 2
                && t.Rows.Cast<DataRow>().Count(r => (int)r["Invoiced"] == 1) == 1
                && t.Rows.Cast<DataRow>().All(r => (decimal)r["ChargeRate"] == ((int)r["Invoiced"] == 1 ? 500m : 650m))
                ? null : string.Join(", ", t.Rows.Cast<DataRow>().Select(r => $"{r["ChargeRate"]}{((int)r["Invoiced"] == 1 ? " billed" : " waiting")}")));

        // A client rate instead of the house one. CK_Engagement_Rates means a consultancy
        // engagement always names its own, so the override is reached on SUPPORT hours - which is
        // the case that matters anyway: a client who gets cheaper support than the price list.
        Step("a client rate beats the price list for support hours", () =>
        {
            var listRate = (decimal)db.Scalar(@"SELECT p.BusinessHoursRate FROM dbo.Agreement a
                                                JOIN dbo.PriceList p ON p.PriceListId = a.PriceListId
                                                WHERE a.AgreementRef = @r", ("@r", reference))!;
            var fromList = (decimal)db.Scalar(@"SELECT TOP (1) r.BaseRate
                                                FROM dbo.Agreement a
                                                CROSS APPLY dbo.fn_ChargeRate(a.EngagementId, 'BusinessHours', 'hour', CAST(@d AS date)) r
                                                WHERE a.AgreementRef = @r", ("@r", reference), ("@d", DateTime.Today))!;
            db.Proc("dbo.usp_Client_SetRates", ("@Client", name), ("@BusinessHoursRate", 55.00m));
            var t = db.Query(@"SELECT r.BaseRate, r.RateSource
                               FROM dbo.Agreement a
                               CROSS APPLY dbo.fn_ChargeRate(a.EngagementId, 'BusinessHours', 'hour', CAST(@d AS date)) r
                               WHERE a.AgreementRef = @r", ("@r", reference), ("@d", DateTime.Today));
            db.Proc("dbo.usp_Client_SetRates", ("@Client", name), ("@Clear", true));
            var afterClear = (decimal)db.Scalar(@"SELECT TOP (1) r.BaseRate
                                                  FROM dbo.Agreement a
                                                  CROSS APPLY dbo.fn_ChargeRate(a.EngagementId, 'BusinessHours', 'hour', CAST(@d AS date)) r
                                                  WHERE a.AgreementRef = @r", ("@r", reference), ("@d", DateTime.Today))!;
            return $"{fromList}/{t.Rows[0]["BaseRate"]}/{t.Rows[0]["RateSource"]}/{afterClear}/{listRate}";
        }, s2 => ((string)s2!).Split('/') is var p
                 && p[0] == p[4] && p[1] == "55.00" && p[2] == "ClientOverride" && p[3] == p[4]
                 ? null : $"list/override/source/cleared/listRate = {s2}");

        // and where both are set, the engagement's own figure is the one that applies: a rate
        // agreed for this piece of work beats a standing rate for the client
        Step("an engagement's own rate beats the client's", () =>
        {
            db.Proc("dbo.usp_Client_SetRates", ("@Client", name), ("@DayRate", 111.00m), ("@HourlyRate", 11.00m));
            var t = db.Query(@"SELECT r.BaseRate, r.RateSource
                               FROM dbo.Engagement e
                               CROSS APPLY dbo.fn_ChargeRate(e.EngagementId, 'BusinessHours', 'day', CAST(@d AS date)) r
                               WHERE e.EngagementRef = @c", ("@c", conRef), ("@d", DateTime.Today));
            db.Proc("dbo.usp_Client_SetRates", ("@Client", name), ("@Clear", true));
            return $"{t.Rows[0]["BaseRate"]}/{t.Rows[0]["RateSource"]}";
        }, s2 => (string)s2! == "600.00/Engagement" ? null : $"got {s2}, wanted the engagement's 600.00");

        // out-of-hours work is billed separately and never comes out of the included allowance
        Step("out-of-hours support time is counted apart from the included hours", () =>
        {
            var before = Queries.AgreementUsage(db, reference);
            decimal Bh(ProcResult u) => u.First is { Rows.Count: > 0 } t ? (decimal)t.Rows[0]["BusinessHoursLogged"] : -1m;
            decimal Ooh(ProcResult u) => u.First is { Rows.Count: > 0 } t ? (decimal)t.Rows[0]["OutOfHoursLogged"] : -1m;
            var t2 = db.Proc("dbo.usp_Ticket_Open", ("@Client", reference), ("@Title", "Evening call"),
                             ("@RateType", "OutOfHours"));
            var ref2 = t2.First!.Rows[0]["TicketRef"] as string;
            db.Proc("dbo.usp_Time_Log", ("@TicketRef", ref2!), ("@Minutes", 90), ("@RateType", "OutOfHours"),
                    ("@Description", "Out of hours"));
            var after = Queries.AgreementUsage(db, reference);
            return $"{Bh(before)}/{Bh(after)}/{Ooh(before)}/{Ooh(after)}";
        }, s2 => ((string)s2!).Split('/') is var p && p[0] == p[1] && decimal.Parse(p[3]) - decimal.Parse(p[2]) == 1.5m
                 ? null : $"business/out-of-hours logged went {s2}; wanted business unchanged and 1.5 h added out of hours");

        Step("and clearing it leaves nothing behind on the client",
            () => db.Query("SELECT DayRate, HourlyRate, BusinessHoursRate, OutOfHoursRate FROM dbo.Client WHERE ClientName = @n",
                           ("@n", name)),
            t => t.Rows[0].ItemArray.All(v => v is DBNull) ? null : "a client rate is still set");

        // The form for it. usp_Client_SetRates existed from the moment rates became per-client and
        // neither front end reached it, so a discount could only be given by hand in the table.
        Step("the rates form sets a client rate, and leaves the others alone",
            () =>
            {
                Submit(AdminForms.ClientRates(db, name), ("DayRate", "360"));
                return db.Query("SELECT DayRate, HourlyRate, BusinessHoursRate, OutOfHoursRate FROM dbo.Client WHERE ClientName = @n",
                                ("@n", name));
            },
            t => (decimal?)(t.Rows[0]["DayRate"] as decimal?) == 360m
                 && t.Rows[0]["HourlyRate"] is DBNull && t.Rows[0]["BusinessHoursRate"] is DBNull
                 ? null : string.Join("/", t.Rows[0].ItemArray.Select(v => v is DBNull ? "-" : v.ToString())));

        // A blank box means "leave it", so clearing has to be asked for outright - otherwise the
        // form could never put a client back on the house rate at all.
        Step("and blank leaves a rate alone until clearing is asked for",
            () =>
            {
                decimal? Day() => db.Query("SELECT DayRate FROM dbo.Client WHERE ClientName = @n", ("@n", name))
                                    .Rows[0]["DayRate"] as decimal?;
                // emptied by hand, clearing not asked for: the 360 has to survive. The form fills
                // each box with the rate in force, so the blank must be passed outright - submitting
                // "nothing" sends those defaults straight back and proves none of this.
                Submit(AdminForms.ClientRates(db, name), ("DayRate", ""), ("HourlyRate", ""),
                       ("BusinessHoursRate", ""), ("OutOfHoursRate", ""));
                var kept = Day();
                Submit(AdminForms.ClientRates(db, name), ("DayRate", ""), ("Clear", "1"));
                var cleared = Day();
                return $"{(kept.HasValue ? kept.Value.ToString("0.##") : "-")}/{(cleared.HasValue ? "set" : "-")}";
            },
            s2 => (string)s2! == "360/-" ? null
                  : $"kept/cleared was {s2}; wanted the 360 to survive a blank box and go on asking");

        // The list the tree is built from. The work list is FROM dbo.Engagement, so this is the only
        // query that can see a client we are selling nothing - the one being quoted.
        Step("every client is in the client list, including one with nothing on", () =>
            {
                var fresh = $"Nothing Doing {stamp}";
                db.Proc("dbo.usp_Client_Add", ("@ClientName", fresh));
                var t = Queries.Clients(db);
                var rows = t.Rows.Cast<DataRow>().ToList();
                var mine = rows.FirstOrDefault(r => (string)r["Client"] == name);
                var bare = rows.FirstOrDefault(r => (string)r["Client"] == fresh);
                if (mine == null || bare == null) return $"{rows.Count} clients, missing one of them";
                return $"{(int)mine["Agreements"]}/{(mine["Monthly"] is DBNull ? "-" : "fee")}/"
                     + $"{(int)bare["Agreements"]}/{(bare["Monthly"] is DBNull ? "-" : "fee")}/{(int)bare["Quotes"]}";
            },
            s2 => (string)s2! == "1/fee/0/-/0" ? null
                  : $"got {s2}; wanted the suite's client with an agreement and a fee, and a bare client with neither");

        Step("three hours bills as half a day; two plus three on one day bills as a whole one", () => Queries.ConsultancyWork(db, conRef),
            t => t.Rows.Count == 3 && t.Rows.Cast<DataRow>().Sum(r => (decimal)r["Days"]) == 2.5m ? null
                 : string.Join(", ", t.Rows.Cast<DataRow>().Select(r => $"{Output.Format(r["Date"])} {r["Days"]}")));
        Step("non-billable work is logged but not charged", () => Submit(AdminForms.LogWork(db, conRef),
            ("WorkDate", D(lastMonth.AddDays(4))), ("Hours", "1"), ("Description", "Internal write-up"), ("IsBillable", "0")));
        Step("summary counts 2.5 days waiting to be invoiced", () => Detail.EngagementSummary(db, conRef, includeWork: false),
            s2 => s2.Contains("2.50 days (£1,500.00) not invoiced") ? null : s2.Split('\n').FirstOrDefault(l => l.Contains("not invoiced")) ?? "no line");
        var conChoice = Queries.EngagementChoices(db).First(c => Queries.RefFromChoice(c) == conRef);
        var conBilled = Step("run billing for the engagement", () => Submit(AdminForms.RunBilling(db), ("Client", conChoice)),
            r => r.First is { Rows.Count: 1 } t && (decimal)t.Rows[0]["Total"] == 1500m ? null
                 : $"{r.First?.Rows.Count} invoice(s), total {r.First?.Rows.Cast<DataRow>().FirstOrDefault()?["Total"]}");
        var conInvoice = conBilled?.First?.Rows[0]["InvoiceNo"] as string ?? "?";
        Step("one line per day worked, plus the period it covers", () => Queries.InvoiceLines(db, conInvoice),
            t => t.Rows.Cast<DataRow>().Count(r => (string)r["Type"] == "Consultancy") == 3
                 && t.Rows.Cast<DataRow>().Any(r => (string)r["Type"] == "Info" && ((string)r["Description"]).StartsWith("Work done "))
                 ? null : string.Join(", ", t.Rows.Cast<DataRow>().Select(r => (string)r["Type"])));
        Step("it is dated the last day of the billing period", () => Queries.EngagementInvoices(db, conRef),
            t => (DateTime)t.Rows[0]["Dated"] == lastMonth.AddDays(13) ? null : $"dated {t.Rows[0]["Dated"]}, expected {lastMonth.AddDays(13):d}");
        Step("the invoice names the engagement and the client's PO", () => AdminForms.SaveInvoiceHtml(db, conInvoice, Path.Combine(Path.GetTempPath(), "MolehillManager-selftest")),
            p => File.ReadAllText(p) is var h && h.Contains(conRef) && h.Contains("PO-1234") && h.Contains("Warehouse migration") ? null : "engagement not on the invoice");
        Step("billing again invoices nothing twice", () => Submit(AdminForms.RunBilling(db), ("Client", conChoice)),
            r => r.First is { Rows.Count: 0 } ? null : $"{r.First?.Rows.Count} more invoice(s)");
        Step("nothing left unbilled", () => Queries.Engagement(db, conRef)!, r => (decimal)r["UnbilledDays"] == 0m ? null : $"{r["UnbilledDays"]} days");
        ExpectError("an invoiced engagement cannot be cancelled", () => Submit(AdminForms.CancelEngagement(db, conRef), ("Reason", "Self-test")), "cannot be cancelled");
        Step("rate change applies to work not yet invoiced", () => Submit(AdminForms.EditEngagement(db, conRef), ("DayRate", "650")));
        Step("this month's work uses the new rate", () => { Submit(AdminForms.LogWork(db, conRef), ("WorkDate", D(DateTime.Today)), ("Days", "1"), ("Description", "Cutover")); return Queries.Engagement(db, conRef)!; },
            r => (decimal)r["UnbilledValue"] == 650m ? null : $"£{r["UnbilledValue"]}");
        var periodEnd = (DateTime)db.Scalar("""
            SELECT DATEADD(day, -1, dbo.fn_ConsultancyPeriodStart(e.StartDate,
                   dbo.fn_ConsultancyPeriod(e.StartDate, CAST(dbo.fn_UkNow() AS date), dbo.fn_EngagementBillingDays(e.EngagementId)) + 1,
                   dbo.fn_EngagementBillingDays(e.EngagementId)))
            FROM dbo.Engagement e WHERE e.EngagementRef = @r;
            """, ("@r", conRef))!;
        Step($"the period running now (to {periodEnd:dd MMM}) is only invoiced once it ends", () => Submit(AdminForms.RunBilling(db), ("Client", conChoice)),
            r => (r.First?.Rows.Count > 0) == (periodEnd <= DateTime.Today) ? null
                 : $"{r.First?.Rows.Count} invoice(s) with the period ending {periodEnd:d}");

        // finishing: the form starts on the engagement's end date, and so does the procedure
        var conEnd = DateTime.Today.AddDays(-3);
        Step("give the engagement an end date", () => Submit(AdminForms.EditEngagement(db, conRef), ("EndDate", D(conEnd))));
        Step("the finish form starts on that date", () => AdminForms.CompleteEngagement(db, conRef),
            f => f.Fields.First(x => x.Name == "CompletedOn").Default == D(conEnd) ? null
                 : $"starts on '{f.Fields.First(x => x.Name == "CompletedOn").Default}'");
        Step("finishing with no date given uses it", () => Submit(AdminForms.CompleteEngagement(db, conRef)));
        Step("finished on the end date", () => Queries.Engagement(db, conRef)!,
            r => r["CompletedOn"] is DateTime c && c.Date == conEnd ? null : $"finished {r["CompletedOn"]}");
        Step("anything left goes out dated then, and nothing is left unbilled", () => Submit(AdminForms.RunBilling(db), ("Client", conChoice)),
            r => r.First!.Rows.Cast<DataRow>().Any(x => (DateTime)x["InvoiceDate"] != conEnd) ? "invoice not dated on the finish date"
                 : (decimal)Queries.Engagement(db, conRef)!["UnbilledDays"] == 0m ? null : "days left unbilled");

        /* per-instance work: a health check sold by the server. The price is worked out from the
           count, so the sums are what can go wrong - and the cap only shows itself at a count high
           enough to pass it. */
        var piRef = $"PIN-{stamp}";
        Step("new per-instance engagement", () => Submit(AdminForms.NewEngagement(db, name), ("ClientName", name),
                ("Name", "SQL Server health check"), ("BillingMode", "Per instance"),
                ("FirstUnitPrice", "1450"), ("ExtraUnitPrice", "350"), ("UnitCount", "3"), ("PriceCap", "3500"),
                ("StartDate", D(DateTime.Today)), ("EngagementRef", piRef)),
            r => r.First is { Rows.Count: 1 } t2 && (string)t2.Rows[0]["EngagementRef"] == piRef ? null : "engagement not returned");
        Step("three instances price at 1450 + 2 x 350", () => Queries.Engagement(db, piRef)!,
            r => (decimal)r["UnitTotal"] == 2150m ? null : $"£{r["UnitTotal"]}");
        Step("the summary shows how the price is built", () => Detail.EngagementSummary(db, piRef, includeWork: false),
            s2 => s2.Contains("£2,150.00 for 3 instance(s)") && s2.Contains("£1,450.00 first, then £350.00 each")
                  && s2.Contains("capped at £3,500.00") && s2.Contains("Invoiced when you mark it finished")
                  ? null : s2.Split('\n').Skip(1).FirstOrDefault() ?? "no line");
        var piChoice = Queries.EngagementChoices(db).First(c => Queries.RefFromChoice(c) == piRef);
        Step("nothing is invoiced until it is finished", () => Submit(AdminForms.RunBilling(db), ("Client", piChoice)),
            r => r.First is { Rows.Count: 0 } ? null : $"{r.First?.Rows.Count} invoice(s) raised early");
        /* The days a health check took are still worth recording, they are just not what the client
           is charged for. Logging some is what makes the fortnightly billing visible by its absence:
           without it there is nothing for a period to invoice and the mode is never really tested. */
        Step("the days it took are logged, but they are not what is billed", () =>
            { Submit(AdminForms.LogWork(db, piRef), ("WorkDate", D(DateTime.Today)), ("Days", "2"), ("Description", "Collection and write-up")); return Queries.Engagement(db, piRef)!; },
            r => (decimal)r["TotalDays"] == 2m && r["PeriodEndsOn"] is DBNull ? null
                 : $"{r["TotalDays"]} days, period ends {r["PeriodEndsOn"]}");
        Step("two weeks of work does not raise a fortnightly invoice", () => Submit(AdminForms.RunBilling(db), ("Client", piChoice)),
            r => r.First is { Rows.Count: 0 } ? null : $"{r.First?.Rows.Count} invoice(s) raised by the period");
        Step("and the dashboard does not chase it as unbilled work", () => db.Proc("dbo.usp_Dashboard", ("@AlertsOnly", true)),
            r => r.First!.Rows.Cast<DataRow>().Any(a2 => ((string)a2["Item"]).StartsWith("Unbilled work: " + piRef))
                 ? "listed as unbilled work, but it is invoiced on completion" : null);
        Step("a bigger estate is capped, not charged per instance for ever", () =>
            { Submit(AdminForms.EditEngagement(db, piRef), ("UnitCount", "10")); return Queries.Engagement(db, piRef)!; },
            r => (decimal)r["UnitTotal"] == 3500m ? null : $"£{r["UnitTotal"]} for 10, expected the £3,500 cap");
        ExpectError("an estate of none is refused", () => Submit(AdminForms.EditEngagement(db, piRef), ("UnitCount", "0")), "1 or more");
        Step("finish it", () => Submit(AdminForms.CompleteEngagement(db, piRef), ("CompletedOn", D(DateTime.Today))));
        var piBilled = Step("the completion invoice is the capped total", () => Submit(AdminForms.RunBilling(db), ("Client", piChoice)),
            r => r.First is { Rows.Count: 1 } t2 && (decimal)t2.Rows[0]["Total"] == 3500m ? null
                 : $"{r.First?.Rows.Count} invoice(s), total {r.First?.Rows.Cast<DataRow>().FirstOrDefault()?["Total"]}");
        var piInvoice = piBilled?.First?.Rows[0]["InvoiceNo"] as string ?? "?";
        Step("it shows the first instance, the other nine, and what the cap took off", () => Queries.InvoiceLines(db, piInvoice),
            t2 =>
            {
                var l = t2.Rows.Cast<DataRow>().ToList();
                var first = l.FirstOrDefault(r => ((string)r["Description"]).Contains("first SQL Server instance"));
                var extra = l.FirstOrDefault(r => ((string)r["Description"]).Contains("further instance"));
                // 'CapDiscount', not 'Adjustment'. The credit reads a negative adjustment on an
                // engagement as credit it has already given, which a cap is not: see 2.9.0.
                var cap = l.FirstOrDefault(r => (string)r["Type"] == "CapDiscount");
                return first != null && (decimal)first["Amount"] == 1450m
                       && extra != null && (decimal)extra["Qty"] == 9m && (decimal)extra["Amount"] == 3150m
                       && cap != null && (decimal)cap["Amount"] == -1100m
                       ? null : string.Join(" | ", l.Select(r => $"{r["Type"]} {r["Qty"]}x{r["Price"]}={r["Amount"]}"));
            });
        // The cap is not a line anyone may pick off. The billing run wrote it and it is part of how
        // the estate was priced, so deleting it would quietly charge the client the uncapped total.
        // It only became removable at all when it stopped being an 'Adjustment' in 2.9.0, which the
        // protected list has never covered - so the list and the new type had to move together.
        ExpectError("and the cap itself cannot be picked off the invoice", () =>
        {
            var cap = Queries.InvoiceLines(db, piInvoice).Rows.Cast<DataRow>().First(r => (string)r["Type"] == "CapDiscount");
            Submit(AdminForms.RemoveInvoiceLine(db, piInvoice, (int)cap["Id"], "the cap"));
        }, "billing run");
        Step("billing again raises nothing twice", () => Submit(AdminForms.RunBilling(db), ("Client", piChoice)),
            r => r.First is { Rows.Count: 0 } ? null : $"{r.First?.Rows.Count} more invoice(s)");
        ExpectError("a per-instance engagement with no first-instance price is refused", () =>
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "No price"),
                   ("BillingMode", "Per instance"), ("EngagementRef", $"PIX-{stamp}")), "FirstUnitPrice");

        // an invoice typed by hand
        var typed = Step("new invoice typed by hand", () => Submit(AdminForms.NewInvoice(db), ("ClientName", name)),
            r => r.First is { Rows.Count: 1 } ? null : "no invoice");
        var typedNo = typed?.First?.Rows[0]["InvoiceNo"] as string ?? "?";
        Step("add a quantity x price line", () => Submit(AdminForms.AddInvoiceLine(db, typedNo), ("Description", "SQL Server licence"), ("Quantity", "3"), ("UnitPrice", "120")));
        Step("add a flat amount", () => Submit(AdminForms.AddInvoiceLine(db, typedNo), ("Description", "Courier"), ("Amount", "40")));
        Step("it totals 400", () => Queries.Invoices(db, "All"),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Invoice"] == typedNo && (decimal)r["Total"] == 400m) ? null : "wrong total");
        Step("remove the courier line", () =>
        {
            var line = Queries.InvoiceLines(db, typedNo).Rows.Cast<DataRow>().First(r => (string)r["Description"] == "Courier");
            return Submit(AdminForms.RemoveInvoiceLine(db, typedNo, (int)line["Id"], "Courier"));
        }, r => r.First is { Rows.Count: 1 } t && (decimal)t.Rows[0]["Total"] == 360m ? null : "still there");
        ExpectError("a line the billing run made cannot be picked off", () =>
        {
            var day = Queries.InvoiceLines(db, conInvoice).Rows.Cast<DataRow>().First(r => (string)r["Type"] == "Consultancy");
            Submit(AdminForms.RemoveInvoiceLine(db, conInvoice, (int)day["Id"], "a day of work"));
        }, "billing run");

        // agreement lifecycle
        Step("pause support", () => Submit(AdminForms.PauseSupport(db, reference, true)));
        Step("summary shows paused", () => Detail.AgreementSummary(db, reference, false), s => s.Contains("SUPPORT PAUSED") ? null : "not shown");
        Step("resume support", () => Submit(AdminForms.PauseSupport(db, reference, false)));
        Step("notice preview records nothing", () => Submit(AdminForms.GiveNotice(db, reference)),
            r => r.First?.Rows[0]["Recorded"] as string == "No (WhatIf)" && Queries.Agreement(db, reference)!["EndDate"] is DBNull ? null : "notice was recorded");
        Step("remove instance", () => Submit(AdminForms.RemoveInstance(db, reference, "ST-DEV01"), ("CoveredTo", D(DateTime.Today))));
        Step("removed instance keeps its history", () => Queries.Instances(db, reference),
            t => t.Rows.Cast<DataRow>().Any(r => (string)r["Instance"] == "ST-DEV01" && ((string)r["Cover"]).StartsWith("Ends")) ? null : "cover not ended");
        Step("new agreement for the existing client", () => Submit(AdminForms.NewAgreement(db), ("ClientName", name), ("StartDate", D(DateTime.Today.AddMonths(2))), ("AgreementRef", reference + "b")));

        // A second agreement for the same client is the only way to reach the client-wide name
        // check: on one agreement the older per-agreement check fires first and says something
        // different, so asserting on the wording is what tells the two apart. A mutation pass
        // found both of these passing for the wrong reason when they were written against one
        // agreement and matched on the word "already".
        ExpectError("the same instance name on the client's other agreement is refused",
            () => Submit(AdminForms.AddInstance(db, reference + "b"), ("InstanceName", "ST-SQL01"), ("SqlVersion", "2019")),
            "This client already has");
        ExpectError("and refused whatever case it is typed in",
            () => Submit(AdminForms.AddInstance(db, reference + "b"), ("InstanceName", "st-sql01"), ("SqlVersion", "2019")),
            "This client already has");
        Step("a name the client is not using is still accepted on the other agreement",
            () => Submit(AdminForms.AddInstance(db, reference + "b"), ("InstanceName", "ST-SQL99"), ("SqlVersion", "2022")));

        // a server comes back into scope when another agreement picks it up, and only stops being
        // a live record when nothing covers it at all
        Step("a server whose cover ended can be covered again, and is live once more", () =>
        {
            Submit(AdminForms.AddInstance(db, reference), ("InstanceName", "ST-RECOVER"), ("SqlVersion", "2022"),
                   ("CoveredFrom", D(DateTime.Today)));
            Submit(AdminForms.RemoveInstance(db, reference, "ST-RECOVER"));
            var afterRemoval = db.Scalar("SELECT CONVERT(varchar(10), CoveredTo) FROM dbo.Instance WHERE InstanceName = 'ST-RECOVER'") as string;
            db.Proc("dbo.usp_Agreement_CoverInstance", ("@Agreement", reference + "b"), ("@InstanceName", "ST-RECOVER"));
            var afterRecover = db.Scalar("SELECT CONVERT(varchar(10), CoveredTo) FROM dbo.Instance WHERE InstanceName = 'ST-RECOVER'") as string;
            var covers = db.Scalar(@"SELECT COUNT(*) FROM dbo.AgreementInstance ai
                                     JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
                                     WHERE i.InstanceName = 'ST-RECOVER'");
            return $"{afterRemoval ?? "live"}/{afterRecover ?? "live"}/{covers}";
        }, s => (string)s! is var v && v.EndsWith("/live/2") && !v.StartsWith("live/")
                ? null : $"removal then re-cover gave {s} (want ended, then live, with 2 coverage rows)");

        // one live coverage per server is now the database's rule rather than a procedure's, so
        // even a direct INSERT cannot make the shape that would bill one server on two agreements.
        // Dated tomorrow on purpose: from today it would collide on (agreement, server, date) and
        // be caught by the wrong index, which is how this passed while UQ_AgreementInstance_Open
        // was missing altogether.
        Step("two agreements cannot cover one server at once, whatever route is taken", () =>
        {
            var refused = 0;
            try
            {
                db.Execute(@"INSERT dbo.AgreementInstance (AgreementId, InstanceId, CoveredFrom)
                             SELECT a.AgreementId, i.InstanceId, CAST(@when AS date)
                             FROM dbo.Instance i, dbo.Agreement a
                             WHERE i.InstanceName = 'ST-RECOVER' AND a.AgreementRef = @r",
                           ("@r", reference), ("@when", DateTime.Today.AddDays(1)));
            }
            catch (Exception ex) when (ex.Message.Contains("UQ_AgreementInstance_Open")) { refused++; }
            return refused;
        }, n => (int)n! == 1 ? null : "a second live coverage was accepted");

        // and the same coverage twice over the same dates, which only the other index can catch
        Step("and one agreement cannot record the same cover twice from the same date", () =>
        {
            var refused = 0;
            try
            {
                db.Execute(@"INSERT dbo.AgreementInstance (AgreementId, InstanceId, CoveredFrom, CoveredTo)
                             SELECT ai.AgreementId, ai.InstanceId, ai.CoveredFrom, ai.CoveredTo
                             FROM dbo.AgreementInstance ai
                             JOIN dbo.Instance i ON i.InstanceId = ai.InstanceId
                             WHERE i.InstanceName = 'ST-RECOVER' AND ai.CoveredTo IS NOT NULL");
            }
            catch (Exception ex) when (ex.Message.Contains("UQ_AgreementInstance")) { refused++; }
            return refused;
        }, n => (int)n! == 1 ? null : "the same coverage was recorded twice");

        // the migration either finished or it did not, and that is worth asserting outright rather
        // than inferring from behaviour
        Step("the move is finished: old columns gone, new ones required, invariants indexed",
            () => db.Query(@"SELECT OldInstance = CASE WHEN COL_LENGTH(N'dbo.Instance', N'AgreementId') IS NULL THEN 1 ELSE 0 END,
                                    OldTicket   = CASE WHEN COL_LENGTH(N'dbo.Ticket', N'AgreementId') IS NULL THEN 1 ELSE 0 END,
                                    OldTerms    = CASE WHEN COL_LENGTH(N'dbo.Instance', N'AgreedMonthlyFee') IS NULL THEN 1 ELSE 0 END,
                                    Required    = (SELECT COUNT(*) FROM sys.columns
                                                   WHERE is_nullable = 0 AND
                                                   ((object_id = OBJECT_ID(N'dbo.Instance') AND name = N'ClientId')
                                                 OR (object_id = OBJECT_ID(N'dbo.Ticket') AND name IN (N'ClientId', N'EngagementId')))),
                                    Indexed     = (SELECT COUNT(*) FROM sys.indexes
                                                   WHERE name IN (N'UQ_Instance_Open', N'UQ_AgreementInstance_Open', N'UQ_AgreementInstance'))"),
            t => (int)t.Rows[0]["OldInstance"] == 1 && (int)t.Rows[0]["OldTicket"] == 1 && (int)t.Rows[0]["OldTerms"] == 1
                 && (int)t.Rows[0]["Required"] == 3 && (int)t.Rows[0]["Indexed"] == 3
                 ? null : $"old columns {t.Rows[0]["OldInstance"]}/{t.Rows[0]["OldTicket"]}/{t.Rows[0]["OldTerms"]}, "
                          + $"{t.Rows[0]["Required"]} of 3 required, {t.Rows[0]["Indexed"]} of 3 indexed");

        // the onboarding tick is scoped to what THIS agreement covers. Nothing asserted it before,
        // which is how a mutation that widened it to every server the client has went unnoticed.
        Step("the monitoring item ticks on what this agreement covers, not everything the client has", () =>
        {
            // the other agreement has ST-SQL99 with no monitoring date, so a tick that looked at
            // the whole client would never fire
            db.Execute(@"UPDATE i SET i.MonitoringInstalledDate = CAST(@today AS date)
                         FROM dbo.Instance i
                         JOIN dbo.AgreementInstance ai ON ai.InstanceId = i.InstanceId AND ai.CoveredTo IS NULL
                         JOIN dbo.Agreement a ON a.AgreementId = ai.AgreementId AND a.AgreementRef = @r
                         WHERE i.MonitoringInstalledDate IS NULL", ("@r", reference), ("@today", DateTime.Today));
            db.Execute(@"UPDATE o SET o.CompletedDate = NULL FROM dbo.OnboardingItem o
                         JOIN dbo.Agreement a ON a.AgreementId = o.AgreementId AND a.AgreementRef = @r
                         WHERE o.ItemCode = 'MONITORING'", ("@r", reference));
            Submit(AdminForms.UpdateInstance(db, reference, "ST-SQL01"), ("Notes", "monitoring in"));
            return db.Scalar(@"SELECT CONVERT(varchar(10), o.CompletedDate) FROM dbo.OnboardingItem o
                               JOIN dbo.Agreement a ON a.AgreementId = o.AgreementId AND a.AgreementRef = @r
                               WHERE o.ItemCode = 'MONITORING'", ("@r", reference)) as string;
        }, s => s != null ? null : "the monitoring item was not ticked even though every covered server has it");

        // the screens over the new data
        Application.Init(new FakeDriver(), null);
        try
        {
            Step("main window over the test data", () => { new MainWindow(db).CreateTop(); return 0; });
            Step("agreement window over the test data", () => new AgreementWindow(db, reference).Build());

            // F4 lists what fits the tab and row showing
            var aw = new AgreementWindow(db, reference);
            aw.Build();
            foreach (var tab in aw.Tabs.ToList())
            {
                var labels = aw.ActionLabels(tab);
                var tabName = tab.Text.ToString();
                var expected = tabName switch
                {
                    "Instances" => "Update versions",
                    "Onboarding" => "Mark '",
                    "Contacts" => "Edit details",
                    "Tickets" => "Change rate",
                    "Weekly reports" => "Log a weekly report",
                    _ => "Where the hours went"
                };
                Check($"agreement F4 on {tabName}: {labels[0]}", labels.Skip(1).Any(l => l.StartsWith(expected))
                      && !labels.Any(l => l.StartsWith("Pause support") || l.StartsWith("Notice")), string.Join(" | ", labels.Skip(1)));
            }
            var mw = new MainWindow(db);
            mw.CreateTop();
            var mainExpect = new[] { "Save the dashboard", "Open the agreement", "Change rate", "Mark paid" };
            for (var i = 0; i < 4; i++)
            {
                var labels = mw.ActionLabels(i);
                Check($"main F4 on tab {i + 1}: {labels[0]}", labels.Skip(1).Any(l => l.StartsWith(mainExpect[i])), string.Join(" | ", labels.Skip(1)));
            }
            Submit(AdminForms.RemoveContact(db, SamId()), ("Reason", "Toggle test"));
            var win = new AgreementWindow(db, reference);
            win.Build();
            bool Listed(string who) => win.ContactsTable.Table.Rows.Cast<DataRow>().Any(r => (string)r["Name"] == who);
            Check("contacts tab hides removed contacts by default", !Listed("Sam Second") && Listed("Pat Tester"), win.RemovedNote);
            Check("and says how many are hidden", win.RemovedNote.StartsWith("1 removed contact hidden"), win.RemovedNote);
            win.SetShowRemoved(true);
            Check("ticking 'Show removed contacts' lists them", Listed("Sam Second") && Listed("Pat Tester"), win.RemovedNote);
            win.SetShowRemoved(false);
            Check("unticking hides them again", !Listed("Sam Second"));

            // ---- the availability rules over real rows, not made-up ones. RunRules checks the
            // rules themselves; these check that each screen hands them the right data, which is
            // where the old code went wrong by reading the words out of a formatted cell.
            static bool On(MhActionSet s, string id) => s.ById(id)?.Enabled == true;
            static bool Off(MhActionSet s, string id, string reasonHas) =>
                s.ById(id) is { Enabled: false, DisabledReason: { } why } && why.Contains(reasonHas, StringComparison.OrdinalIgnoreCase);
            static string Ids(MhActionSet s) => string.Join(" ", s.Actions.Select(a => a.Enabled ? a.Id : $"({a.Id})"));

            // the monthly fee, three ways: the figure the summary prints, the instances it lists,
            // and what the dashboard reports for the same agreement. The summary used to add the
            // Fee column up in the screen, which was a second implementation of invoiced money.
            var fee = Queries.AgreementMonthlyFee(db, reference);
            var listed = Queries.Instances(db, reference).Rows.Cast<DataRow>().Where(r => r["Fee"] is decimal).Sum(r => (decimal)r["Fee"]);
            var reported = Queries.Dashboard(db).Agreements.Rows.Cast<DataRow>()
                .Where(r => (string)r["AgreementRef"] == reference).Select(r => r["MonthlyFee"] as decimal?).FirstOrDefault();
            Check("the monthly fee is the instances' fees added up", fee > 0m && fee == listed, $"fee £{fee}, instances £{listed}");
            Check("and it is the figure the dashboard reports", fee == reported, $"fee £{fee}, dashboard £{reported}");

            Check("a draft invoice is known to be one", Queries.IsDraftInvoice(db, typedNo));
            Check("an invoice that has been sent and paid is not", !Queries.IsDraftInvoice(db, invoice));
            var found = Queries.AgreementRefForClient(db, name);
            Check("the dashboard can find the client's agreement from the alert", found != null && found.StartsWith(reference), found ?? "(none)");

            var picked = new MainWindow(db);
            picked.CreateTop();
            var onSupport = picked.ClientActions(reference);
            var onConsultancy = picked.ClientActions(conRef);
            Check("the Clients tab offers agreement actions for the support agreement",
                On(onSupport, "agreement-open") && On(onSupport, "ticket-new") && On(onSupport, "prepaid-sell")
                && onSupport.ById("engagement-complete") == null, Ids(onSupport));
            Check("and consultancy actions for the engagement on the same tab",
                On(onConsultancy, "engagement-open") && On(onConsultancy, "work-log")
                && onConsultancy.ById("ticket-new") == null, Ids(onConsultancy));

            var packages = new AgreementWindow(db, reference);
            packages.Build();
            var invoiced = packages.PrepaidActions(package);
            var dead = packages.PrepaidActions(spare);
            Check("the package already on an invoice is not offered for invoicing again",
                Off(invoiced, "prepaid-invoice", invoice), Ids(invoiced));
            Check("and the hour taken out of it stops it being cancelled",
                Off(invoiced, "prepaid-cancel", "already been used"), Ids(invoiced));
            Check("the cancelled package offers nothing but where its hours went",
                dead.Available.Select(a => a.Id).SequenceEqual(new[] { "prepaid-usage", "prepaid-sell" }), Ids(dead));

            var logged = new EngagementWindow(db, conRef);
            logged.Build();
            var onInvoice = logged.EntryActions(invoiced: true);
            var notYet = logged.EntryActions(invoiced: false);
            Check("logged time that is already invoiced cannot be corrected or removed",
                Off(onInvoice, "entry-correct", "void that invoice") && Off(onInvoice, "entry-remove", "void that invoice")
                && On(onInvoice, "entry-invoiced"), Ids(onInvoice));
            Check("logged time not on an invoice still can be",
                On(notYet, "entry-correct") && On(notYet, "entry-remove"), Ids(notYet));
            var finished = logged.EngagementWideSet();
            Check("a finished engagement is not offered for finishing or cancelling again",
                Off(finished, "engagement-complete", "already finished") && Off(finished, "engagement-cancel", "already finished")
                && On(finished, "billing-run"), Ids(finished));
        }
        finally
        {
            Application.Shutdown();
        }

        // ---- The point of stamping the rate: an invoice can be worked out again and come out the
        // same. Last in the suite, because it voids and re-raises invoices, and self-contained,
        // because where this was first written there was no support-hours invoice to compare and it
        // passed by saying so.
        Step("a support invoice re-derives to the same figures after a price change", () =>
        {
            // Logged while this client is on a support rate of their own, so the figure on the
            // entry (60) differs from the price list (75) AND from what the client rate will be
            // changed to later (999). Only the entry's own stamp can produce 60, which is what
            // makes this able to tell the three apart - priced from the list it read 75 both times
            // and the test could not see the difference.
            db.Proc("dbo.usp_Client_SetRates", ("@Client", name), ("@BusinessHoursRate", 60.00m));
            var tkt = db.Proc("dbo.usp_Ticket_Open", ("@Client", reference), ("@Title", "Re-derivation check"),
                              ("@RateType", "BusinessHours"));
            var tktNo = tkt.First!.Rows[0]["TicketRef"] as string;
            // comfortably past the 3 included hours, so there is definitely something chargeable:
            // 2.5 hours sat entirely inside the allowance and the sweep billed nothing at all
            db.Proc("dbo.usp_Time_Log", ("@TicketRef", tktNo!), ("@Minutes", 600),
                    ("@WorkStart", start.AddDays(3).AddHours(11)), ("@Description", "Support work"));

            var cycle = (int)db.Scalar(@"SELECT bc.BillingCycleId FROM dbo.BillingCycle bc
                                         JOIN dbo.Agreement a ON a.AgreementId = bc.AgreementId AND a.AgreementRef = @r
                                         WHERE bc.CycleNumber = 1", ("@r", reference))!;
            var eng = (int)db.Scalar("SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference))!;

            int Sweep()
            {
                var id = (int)db.Scalar(@"DECLARE @id int;
                                          EXEC dbo.usp_Invoice_New @EngagementId = @e, @InvoiceDate = @d, @InvoiceId = @id OUTPUT;
                                          SELECT @id;", ("@e", eng), ("@d", DateTime.Today))!;
                db.Proc("dbo.usp_Invoice_AddArrears", ("@InvoiceId", id), ("@BillingCycleId", cycle));
                return id;
            }
            // the RATE is what must not move. The quantity can, and does: voiding an invoice
            // resets the cycle's IncludedHoursUsed to zero (usp_Invoice_SetStatus), so the second
            // sweep has the whole allowance to spend again. That is a pre-existing bug this test
            // happens to demonstrate, not something rate-stamping causes, and it is why this
            // compares the price per hour rather than the hours.
            string Rates(int id) => string.Join(" | ", db.Query(
                @"SELECT DISTINCT l.LineType, l.UnitPrice FROM dbo.InvoiceLine l
                  WHERE l.InvoiceId = @i AND l.LineType IN ('BusinessHours', 'OutOfHours')
                  ORDER BY l.LineType, l.UnitPrice", ("@i", id))
                .Rows.Cast<DataRow>().Select(r => $"{r["LineType"]}@{r["UnitPrice"]}"));

            var first = Sweep();
            var billed = Rates(first);
            if (billed.Length == 0) return "the sweep billed nothing, so there is nothing to re-derive";

            // change the rate the work would be priced at TODAY, then void and bill it again.
            // Nothing about the re-raised invoice may move: the rate lives on the time entry.
            db.Proc("dbo.usp_Client_SetRates", ("@Client", name), ("@BusinessHoursRate", 999.00m));
            var no = (string)db.Scalar("SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", first))!;
            db.Proc("dbo.usp_Invoice_SetStatus", ("@InvoiceNo", no), ("@Status", "Void"));
            var second = Sweep();
            var again = Rates(second);
            db.Proc("dbo.usp_Client_SetRates", ("@Client", name), ("@Clear", true));

            if (billed != again) return $"the rate moved: was [{billed}] now [{again}]";
            if (!billed.Contains("@60.00")) return $"billed at {billed}, not the 60.00 the entry was stamped with";
            return $"identical: {billed}";
        }, s2 => ((string)s2!).StartsWith("identical:") ? null : (string)s2!);

        // ---- and the credit being allowed. Last in the suite, because it changes invoice totals.
        Step("the credit goes on a draft invoice, capped at what the invoice is for", () =>
        {
            var eng = (int)db.Scalar("SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference))!;
            var id = (int)db.Scalar(@"DECLARE @id int;
                                      EXEC dbo.usp_Invoice_New @EngagementId = @e, @InvoiceDate = @d, @InvoiceId = @id OUTPUT;
                                      SELECT @id;", ("@e", eng), ("@d", DateTime.Today))!;
            var no = (string)db.Scalar("SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", id))!;
            // something to credit against: less than the 2,150 the check earned, so the credit is
            // capped and the rest has to be carried
            db.Proc("dbo.usp_Invoice_AddLine", ("@InvoiceNo", no), ("@Description", "Monthly fee"),
                    ("@Quantity", 1m), ("@UnitPrice", 900m));
            db.Proc("dbo.usp_Agreement_ApplyHealthCheckCredit", ("@Client", reference), ("@InvoiceNo", no));
            var t = db.Query(@"SELECT l.Description, l.Amount FROM dbo.InvoiceLine l
                               WHERE l.InvoiceId = @i AND l.LineType = 'Adjustment' AND l.Amount < 0", ("@i", id));
            var total = (decimal)db.Scalar("SELECT Total FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", id))!;
            return $"{t.Rows.Count}|{(t.Rows.Count > 0 ? t.Rows[0]["Amount"].ToString() : "none")}|{total}|"
                 + (t.Rows.Count > 0 && ((string)t.Rows[0]["Description"]).Contains("carried") ? "carried" : "not carried");
        }, s2 => ((string)s2!).Split('|') is var p && p[0] == "1" && p[1] == "-900.00" && p[2] == "0.00" && p[3] == "carried"
                 ? null : $"got {s2}; wanted one line of -900.00 taking the invoice to nil, with the rest carried");

        Step("what is left of the credit is still owed to the client",
            () => db.Query(@"SELECT c.Credit, Allowed = ISNULL((SELECT -SUM(l.Amount) FROM dbo.InvoiceLine l
                                                                JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
                                                                WHERE l.EngagementId = c.EngagementId AND l.LineType = 'Adjustment' AND l.Amount < 0), 0)
                             FROM dbo.Agreement a CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) c
                             WHERE a.AgreementRef = @r AND c.Qualifies = 1", ("@r", reference)),
            t => t.Rows.Count == 1 && (decimal)t.Rows[0]["Credit"] == 2150m && (decimal)t.Rows[0]["Allowed"] == 900m
                 ? null : $"earned {t.Rows[0]["Credit"]}, allowed {t.Rows[0]["Allowed"]}");

        // the rest of the credit carries to the next invoice, and only the rest - what was already
        // allowed is not handed out a second time
        Step("the rest carries to the next invoice, and only the rest", () =>
        {
            var eng = (int)db.Scalar("SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference))!;
            var id = (int)db.Scalar(@"DECLARE @id int;
                                      EXEC dbo.usp_Invoice_New @EngagementId = @e, @InvoiceDate = @d, @InvoiceId = @id OUTPUT;
                                      SELECT @id;", ("@e", eng), ("@d", DateTime.Today))!;
            var no = (string)db.Scalar("SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", id))!;
            // 2,000 is more than the 1,250 still owed, so a second full 2,150 would be visible
            db.Proc("dbo.usp_Invoice_AddLine", ("@InvoiceNo", no), ("@Description", "Monthly fee"),
                    ("@Quantity", 1m), ("@UnitPrice", 2000m));
            db.Proc("dbo.usp_Agreement_ApplyHealthCheckCredit", ("@Client", reference), ("@InvoiceNo", no));
            return db.Scalar(@"SELECT ISNULL(-SUM(l.Amount), 0) FROM dbo.InvoiceLine l
                               WHERE l.InvoiceId = @i AND l.LineType = 'Adjustment' AND l.Amount < 0", ("@i", id));
        }, v => (decimal)v! == 1250.00m ? null : $"allowed {v} the second time, not the 1,250.00 still owed");

        // "End the agreement inside the six months and the credit, together with the remaining
        // months of the term, falls due on the final invoice."
        Step("ending inside the term owes back the credit given plus the months not served",
            () => db.Query(@"SELECT k.CreditGiven, k.MonthsUnserved, k.RemainingTerm, k.Clawback
                             FROM dbo.Agreement a
                             CROSS APPLY dbo.fn_HealthCheckClawback(a.AgreementId, CAST(@when AS date)) k
                             WHERE a.AgreementRef = @r", ("@r", reference), ("@when", DateTime.Today)),
            t => t.Rows.Count == 1 && (decimal)t.Rows[0]["CreditGiven"] == 2150m
                 && (int)t.Rows[0]["MonthsUnserved"] > 0
                 && (decimal)t.Rows[0]["Clawback"] == 2150m + (decimal)t.Rows[0]["RemainingTerm"]
                 ? null : $"given {t.Rows[0]["CreditGiven"]}, {t.Rows[0]["MonthsUnserved"]} month(s) unserved, clawback {t.Rows[0]["Clawback"]}");

        Step("and nothing is owed back once the term has been served",
            () => db.Query(@"SELECT k.Clawback, k.MonthsUnserved FROM dbo.Agreement a
                             CROSS APPLY dbo.fn_HealthCheckClawback(a.AgreementId, DATEADD(month, 24, a.StartDate)) k
                             WHERE a.AgreementRef = @r", ("@r", reference)),
            t => (decimal)t.Rows[0]["Clawback"] == 0m && (int)t.Rows[0]["MonthsUnserved"] == 0
                 ? null : $"clawback {t.Rows[0]["Clawback"]} with {t.Rows[0]["MonthsUnserved"]} month(s) unserved");

        // ---- 2.8.0 G5: the out-of-hours bands the price sheet sells. Time and a half on weekday
        // evenings and Saturdays, double time overnight, Sundays and bank holidays.
        Step("a moment falls in the band the price sheet would put it in", () =>
        {
            // a Wednesday, a Saturday, a Sunday and a bank holiday
            var wed = new DateTime(2026, 11, 4);
            var sat = new DateTime(2026, 11, 7);
            var sun = new DateTime(2026, 11, 8);
            var bank = (DateTime)db.Scalar("SELECT MIN(HolidayDate) FROM dbo.BankHoliday WHERE HolidayDate >= @d", ("@d", wed))!;
            string Band(DateTime at) => (string)db.Scalar("SELECT dbo.fn_RateBand(@at)", ("@at", at))!;
            return string.Join("/", new[]
            {
                Band(wed.AddHours(11)),       // Wednesday morning
                Band(wed.AddHours(19)),       // Wednesday evening
                Band(wed.AddHours(23)),       // Wednesday night
                Band(wed.AddHours(3)),        // small hours
                Band(sat.AddHours(11)),       // Saturday
                Band(sun.AddHours(11)),       // Sunday
                Band(bank.AddHours(11)),      // bank holiday
            });
        }, s2 => (string)s2! == "BusinessHours/Evening/Overnight/Overnight/Saturday/Sunday/BankHoliday"
                 ? null : $"got {s2}");

        // The trap: an out-of-hours rate somebody has set is ALREADY a premium figure. Multiplying
        // it by the band as well would charge 82.50 x 1.5. The multiplier only applies where there
        // is no explicit out-of-hours rate to use.
        Step("an explicit out-of-hours rate is used as it stands, not multiplied again", () =>
        {
            var ref1 = $"CSTO-{stamp}";
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Evening work, rate given"),
                   ("BillingMode", "Hourly"), ("HourlyRate", "55"), ("OutOfHoursRate", "82.50"),
                   ("StartDate", D(lastMonth)), ("EngagementRef", ref1));
            db.Proc("dbo.usp_Work_Log", ("@Engagement", ref1), ("@Hours", 1m), ("@RateType", "Saturday"),
                    ("@Description", "Saturday work"), ("@WorkDate", DateTime.Today));
            return db.Query(@"SELECT te.BaseRate, te.RateMultiplier, te.ChargeRate, te.RateSource
                              FROM dbo.TimeEntry te
                              JOIN dbo.Engagement e ON e.EngagementId = te.EngagementId AND e.EngagementRef = @r",
                            ("@r", ref1));
        }, t => t.Rows.Count == 1 && (decimal)t.Rows[0]["ChargeRate"] == 82.50m
                && (decimal)t.Rows[0]["RateMultiplier"] == 1m
                ? null : $"charged {t.Rows[0]["ChargeRate"]} with multiplier {t.Rows[0]["RateMultiplier"]}");

        Step("and where none is given, the band multiplies the ordinary rate", () =>
        {
            var ref2 = $"CSTM-{stamp}";
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Evening work, no rate given"),
                   ("BillingMode", "Hourly"), ("HourlyRate", "55"),
                   ("StartDate", D(lastMonth)), ("EngagementRef", ref2));
            db.Proc("dbo.usp_Work_Log", ("@Engagement", ref2), ("@Hours", 1m), ("@RateType", "Saturday"),
                    ("@Description", "Saturday work"), ("@WorkDate", DateTime.Today));
            db.Proc("dbo.usp_Work_Log", ("@Engagement", ref2), ("@Hours", 1m), ("@RateType", "Sunday"),
                    ("@Description", "Sunday work"), ("@WorkDate", DateTime.Today.AddDays(1)));
            return db.Query(@"SELECT te.RateBand, te.RateMultiplier, te.ChargeRate
                              FROM dbo.TimeEntry te
                              JOIN dbo.Engagement e ON e.EngagementId = te.EngagementId AND e.EngagementRef = @r
                              ORDER BY te.RateBand", ("@r", ref2));
        }, t => t.Rows.Count == 2
                && (decimal)t.Rows[0]["ChargeRate"] == 82.50m && (decimal)t.Rows[0]["RateMultiplier"] == 1.5m
                && (decimal)t.Rows[1]["ChargeRate"] == 110.00m && (decimal)t.Rows[1]["RateMultiplier"] == 2.0m
                ? null : string.Join(", ", t.Rows.Cast<DataRow>().Select(r => $"{r["RateBand"]} {r["ChargeRate"]}")));

        // The minimum charge is one per TICKET, not one per band: ten minutes on a Saturday and ten
        // on a Sunday is one chargeable hour, not two. It is charged at the higher band, because
        // that is the band the top-up is owed at.
        Step("a ticket under the minimum is one out-of-hours line at the higher band", () =>
        {
            var t1 = db.Proc("dbo.usp_Ticket_Open", ("@Client", reference), ("@Title", "Weekend call"),
                             ("@RateType", "OutOfHours"));
            var tr = (string)t1.First!.Rows[0]["TicketRef"];
            db.Proc("dbo.usp_Time_Log", ("@TicketRef", tr), ("@Minutes", 10), ("@RateType", "Saturday"),
                    ("@WorkStart", start.AddDays(4).AddHours(11)), ("@Description", "Saturday"));
            db.Proc("dbo.usp_Time_Log", ("@TicketRef", tr), ("@Minutes", 10), ("@RateType", "Sunday"),
                    ("@WorkStart", start.AddDays(5).AddHours(11)), ("@Description", "Sunday"));

            var cycle = (int)db.Scalar(@"SELECT bc.BillingCycleId FROM dbo.BillingCycle bc
                                         JOIN dbo.Agreement a ON a.AgreementId = bc.AgreementId AND a.AgreementRef = @r
                                         WHERE bc.CycleNumber = 1", ("@r", reference))!;
            var eng = (int)db.Scalar("SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference))!;
            var id = (int)db.Scalar(@"DECLARE @id int;
                                      EXEC dbo.usp_Invoice_New @EngagementId = @e, @InvoiceDate = @d, @InvoiceId = @id OUTPUT;
                                      SELECT @id;", ("@e", eng), ("@d", DateTime.Today))!;
            db.Proc("dbo.usp_Invoice_AddArrears", ("@InvoiceId", id), ("@BillingCycleId", cycle));
            var t = db.Query(@"SELECT l.RateType, l.Quantity, l.UnitPrice FROM dbo.InvoiceLine l
                               WHERE l.InvoiceId = @i AND l.LineType = 'OutOfHours'
                                 AND l.TicketId = (SELECT TicketId FROM dbo.Ticket WHERE TicketRef = @t)",
                             ("@i", id), ("@t", tr));
            var no = (string)db.Scalar("SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", id))!;
            db.Proc("dbo.usp_Invoice_SetStatus", ("@InvoiceNo", no), ("@Status", "Void"));
            return t.Rows.Count == 1
                   ? $"{t.Rows[0]["RateType"]}/{t.Rows[0]["Quantity"]}/{t.Rows[0]["UnitPrice"]}"
                   : $"{t.Rows.Count} out-of-hours lines";
        }, s2 => ((string)s2!).StartsWith("Sunday/1.00/")
                 ? null : $"got {s2}; wanted one Sunday line of 1.00 h");

        // Over the minimum there is no top-up to place, so the hours stay with the band they were
        // worked in: one line each. Under support pricing both bands charge the same flat figure -
        // the sheet sells one out-of-hours rate for support, not time-and-a-half and double time -
        // so what this protects is the attribution, not the total. An invoice saying 3 h of Sunday
        // work when two of them were a Saturday is wrong on its face.
        Step("over the minimum, each band keeps its own hours on its own line", () =>
        {
            var t2 = db.Proc("dbo.usp_Ticket_Open", ("@Client", reference), ("@Title", "Long weekend call"),
                             ("@RateType", "OutOfHours"));
            var tr = (string)t2.First!.Rows[0]["TicketRef"];
            db.Proc("dbo.usp_Time_Log", ("@TicketRef", tr), ("@Minutes", 120), ("@RateType", "Saturday"),
                    ("@WorkStart", start.AddDays(4).AddHours(13)), ("@Description", "Saturday"));
            db.Proc("dbo.usp_Time_Log", ("@TicketRef", tr), ("@Minutes", 60), ("@RateType", "Sunday"),
                    ("@WorkStart", start.AddDays(5).AddHours(13)), ("@Description", "Sunday"));

            var cycle = (int)db.Scalar(@"SELECT bc.BillingCycleId FROM dbo.BillingCycle bc
                                         JOIN dbo.Agreement a ON a.AgreementId = bc.AgreementId AND a.AgreementRef = @r
                                         WHERE bc.CycleNumber = 1", ("@r", reference))!;
            var eng = (int)db.Scalar("SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference))!;
            var listOoh = (decimal)db.Scalar(@"SELECT TOP (1) p.OutOfHoursRate FROM dbo.PriceList p
                                               JOIN dbo.Agreement a ON a.AgreementRef = @r
                                               ORDER BY p.EffectiveFrom DESC", ("@r", reference))!;
            var id = (int)db.Scalar(@"DECLARE @id int;
                                      EXEC dbo.usp_Invoice_New @EngagementId = @e, @InvoiceDate = @d, @InvoiceId = @id OUTPUT;
                                      SELECT @id;", ("@e", eng), ("@d", DateTime.Today))!;
            db.Proc("dbo.usp_Invoice_AddArrears", ("@InvoiceId", id), ("@BillingCycleId", cycle));
            var t = db.Query(@"SELECT l.RateType, l.Quantity, l.UnitPrice FROM dbo.InvoiceLine l
                               WHERE l.InvoiceId = @i AND l.LineType = 'OutOfHours'
                                 AND l.TicketId = (SELECT TicketId FROM dbo.Ticket WHERE TicketRef = @t)
                               ORDER BY l.RateType", ("@i", id), ("@t", tr));
            var no = (string)db.Scalar("SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", id))!;
            db.Proc("dbo.usp_Invoice_SetStatus", ("@InvoiceNo", no), ("@Status", "Void"));
            return (t, listOoh);
        }, r =>
        {
            var (t, listOoh) = r;
            var got = string.Join(", ", t.Rows.Cast<DataRow>().Select(x => $"{x["RateType"]} {x["Quantity"]} h at {x["UnitPrice"]}"));
            if (t.Rows.Count != 2) return $"got {t.Rows.Count} out-of-hours lines ({got}); wanted one per band";
            return (string)t.Rows[0]["RateType"] == "Saturday" && (decimal)t.Rows[0]["Quantity"] == 2.00m
                && (string)t.Rows[1]["RateType"] == "Sunday" && (decimal)t.Rows[1]["Quantity"] == 1.00m
                && (decimal)t.Rows[0]["UnitPrice"] == listOoh && (decimal)t.Rows[1]["UnitPrice"] == listOoh
                ? null : $"got {got}; wanted Saturday 2 h and Sunday 1 h, both at {listOoh}";
        });

        // Three screens used to spell out the two old values in a CASE, so a Saturday entry read as
        // "Business hours" on every one of them. They all ask this now.
        Step("a band is named from the one place the names live", () =>
            string.Join("/", new[] { "Saturday", "BankHoliday", "OutOfHours", "ByTimeOfWork", "Nonsense" }
                .Select(b => (string)db.Scalar("SELECT dbo.fn_RateBandName(@b)", ("@b", b))!)),
            s2 => (string)s2! == "Saturday/Bank holiday/Out of hours/By time/Nonsense"
                  ? null : $"got {s2}");

        // usp_Ticket_Open validates @RateType against dbo.RateBand, so the table has to allow what
        // it accepts. This is the assertion that would have caught CK_Ticket_RateType being left at
        // its three old values while the procedure moved on.
        Step("a ticket can be opened as work in a named band", () =>
        {
            var t3 = db.Proc("dbo.usp_Ticket_Open", ("@Client", reference), ("@Title", "Sunday maintenance"),
                             ("@RateType", "Sunday"));
            var tr = (string)t3.First!.Rows[0]["TicketRef"];
            return (string)db.Scalar("SELECT RateType FROM dbo.Ticket WHERE TicketRef = @t", ("@t", tr))!;
        }, s2 => (string)s2! == "Sunday" ? null : $"ticket rate type came back as {s2}");

        /* 2.9.0 S0: a price cap is part of the price, not credit already given.

           The cap discount was written as a negative 'Adjustment' carrying the engagement's id -
           exactly the shape fn_HealthCheckClawback, usp_Agreement_HealthCheckCredit and
           usp_Agreement_ApplyHealthCheckCredit all read as "credit already handed over", because
           that is how the credit itself is written. So a capped health check had its own cap
           counted against the credit it had earned: the client was under-credited by the size of
           the discount and the clawback over-stated what was owed back by the same figure.

           Nothing caught it because this fixture did not exist. Every credit test above prices
           under the cap, so no cap line is ever written; the cap test is a different engagement
           that credit is never applied to. One health check that is BOTH capped and creditable is
           the whole premise, and it belongs here, at the end, for the same reason the credit tests
           say they do: it moves invoice totals. By now the other check's credit is fully allowed,
           so what is handed over here is this engagement's and nothing else's. */
        var capRef = $"CSTD-{stamp}";
        Step("a capped health check is credited its capped fee, not the fee less its own cap", () =>
        {
            // one instance at 1,450 with the cap under it: a clean -250, and no dependence on how
            // many of the agreement's servers are still covered by the time the suite gets here
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Health check, capped estate"),
                   ("BillingMode", "Per instance"), ("FirstUnitPrice", "1450"), ("PriceCap", "1200"),
                   ("StartDate", D(start.AddDays(-20))), ("EngagementRef", capRef));
            db.Proc("dbo.usp_Engagement_CoverInstance", ("@Engagement", capRef), ("@InstanceName", "ST-SQL01"));
            Submit(AdminForms.CompleteEngagement(db, capRef), ("CompletedOn", D(start.AddDays(-10))));
            var choice = Queries.EngagementChoices(db).First(c => Queries.RefFromChoice(c) == capRef);
            Submit(AdminForms.RunBilling(db), ("Client", choice));

            // what the completion invoice says about the cap
            var lines = db.Query(@"SELECT l.LineType, l.Amount FROM dbo.InvoiceLine l
                                   JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
                                   WHERE l.EngagementId = (SELECT EngagementId FROM dbo.Engagement WHERE EngagementRef = @r)
                                   ORDER BY l.InvoiceLineId", ("@r", capRef)).Rows.Cast<DataRow>().ToList();
            var cap = lines.Where(r => (string)r["LineType"] == "CapDiscount").ToList();
            var adj = lines.Count(r => (string)r["LineType"] == "Adjustment" && (decimal)r["Amount"] < 0);

            // and what the credit makes of it. AlreadyAllowed is the figure that was wrong: 250.
            // Read off the procedure, not recomputed here - a first draft of this test wrote the
            // subquery out again and so asserted its own arithmetic, which the mutation pass caught
            // by changing the procedure and watching the test carry on passing.
            var seen = db.Proc("dbo.usp_Agreement_HealthCheckCredit", ("@Client", reference)).First!
                         .Rows.Cast<DataRow>().Where(r => (string)r["EngagementRef"] == capRef).ToList();
            if (seen.Count != 1) return $"the credit does not see {capRef} at all";
            var row = seen[0];

            // What the clawback believes it has handed over, as a figure and not as a change in one.
            // A first draft compared the before and after and the mutation pass walked straight
            // through it: the cap line is already there before the credit is applied, so counting
            // it inflates both ends equally and the difference comes out right anyway. By here
            // exactly 2,150 has been allowed, to the other health check, so that is the number.
            decimal Clawed() => (decimal)db.Scalar(@"SELECT k.CreditGiven FROM dbo.Agreement a
                                                     CROSS APPLY dbo.fn_HealthCheckClawback(a.AgreementId, CAST(@w AS date)) k
                                                     WHERE a.AgreementRef = @r", ("@r", reference), ("@w", DateTime.Today))!;
            var clawedBefore = Clawed();

            // against an invoice larger than the credit, so what is handed over is the whole of it
            // or it is short by the cap and nothing else
            var engId = (int)db.Scalar("SELECT EngagementId FROM dbo.Agreement WHERE AgreementRef = @r", ("@r", reference))!;
            var id = (int)db.Scalar(@"DECLARE @id int;
                                      EXEC dbo.usp_Invoice_New @EngagementId = @e, @InvoiceDate = @d, @InvoiceId = @id OUTPUT;
                                      SELECT @id;", ("@e", engId), ("@d", DateTime.Today))!;
            var no = (string)db.Scalar("SELECT InvoiceNo FROM dbo.Invoice WHERE InvoiceId = @i", ("@i", id))!;
            db.Proc("dbo.usp_Invoice_AddLine", ("@InvoiceNo", no), ("@Description", "Monthly fee"),
                    ("@Quantity", 1m), ("@UnitPrice", 1500m));
            db.Proc("dbo.usp_Agreement_ApplyHealthCheckCredit", ("@Client", reference), ("@InvoiceNo", no));
            var given = (decimal)db.Scalar(@"SELECT ISNULL(-SUM(l.Amount), 0) FROM dbo.InvoiceLine l
                                             WHERE l.InvoiceId = @i AND l.LineType = 'Adjustment' AND l.Amount < 0
                                               AND l.EngagementId = (SELECT EngagementId FROM dbo.Engagement WHERE EngagementRef = @r)",
                                           ("@i", id), ("@r", capRef))!;
            return $"{cap.Count}/{(cap.Count == 1 ? cap[0]["Amount"].ToString() : "none")}/{adj}/"
                 + $"{row["Fee"]}/{row["Credit"]}/{row["Qualifies"]}/{row["AlreadyAllowed"]}/{given}/"
                 + $"{clawedBefore}/{Clawed()}";
        }, s2 => (string)s2! == "1/-250.00/0/1200.00/1200.00/Yes/0.00/1200.00/2150.00/3350.00" ? null
                 : $"got {s2}; wanted one CapDiscount line of -250.00 and no negative adjustment, a capped fee "
                 + "and credit of 1,200.00 with nothing already allowed, the whole 1,200.00 handed over, and a "
                 + "clawback of 2,150.00 before it and 3,350.00 after - never 2,400.00, which is the cap counted in");

        /* Covering another server REPRICES a per-instance engagement, because the count it is sold
           by is counted from the coverage rows. capRef has just been invoiced at its capped price,
           and Engagement.UnitTotal is persisted, so letting this through would leave the engagement
           priced on two servers while the invoice the client holds says one - and the health-check
           credit reads the engagement, not the invoice. usp_Engagement_Update has refused this
           since it gained the price arguments; this door had no check at all.

           It goes here because it needs an engagement that has been invoiced, and the test above
           has just made one. */
        ExpectError("covering another server is refused once the work has been invoiced",
            () => db.Proc("dbo.usp_Engagement_CoverInstance", ("@Engagement", capRef), ("@InstanceName", "ST-SQL02")),
            "already been invoiced");
        // the refusal has to come before the INSERT, or the coverage is added and only the price is
        // saved. Nothing in that procedure opens a transaction, so counting the rows is the proof.
        Step("and no second server was recorded against it", () =>
            db.Scalar(@"SELECT COUNT(*) FROM dbo.EngagementInstance ei
                        JOIN dbo.Engagement e ON e.EngagementId = ei.EngagementId
                        WHERE e.EngagementRef = @r", ("@r", capRef)),
            r => (int)r! == 1 ? null : $"{r} servers covered, wanted the one it was invoiced for");

        /* Work that nothing will ever invoice. usp_Billing_Run covers everything between two loops
           - step 2 invoices an agreement's billing cycles, step 4 invoices every engagement with no
           agreement - and an engagement billed by 'AgreementCycle' with no Agreement row sits in
           the gap. Step 2 drives off the Agreement table so it never sees it, and step 4's branches
           cover DayRate, Hourly, FixedPrice and PerInstance only, so it falls straight through. No
           invoice, no error, nothing anywhere to say so.

           The form offers four billing modes and AgreementCycle is not one of them, so the shape
           cannot be reached through the app at all. It is made here the way it would arrive in real
           life: by hand, in SSMS, which the Admin Guide tells you to use. */
        var orphanRef = $"CSTN-{stamp}";
        Step("work billed by a cycle it has no agreement for is invoiced by nothing", () =>
        {
            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Retainer, agreement never signed"),
                   ("BillingMode", "Fixed price"), ("FixedPrice", "500"),
                   ("StartDate", D(start.AddDays(-20))), ("EngagementRef", orphanRef));
            db.Execute("UPDATE dbo.Engagement SET BillingMode = 'AgreementCycle' WHERE EngagementRef = @r", ("@r", orphanRef));
            Submit(AdminForms.CompleteEngagement(db, orphanRef), ("CompletedOn", D(start.AddDays(-5))));
            db.Proc("dbo.usp_Billing_Run", ("@Client", orphanRef));
            return (int)db.Scalar(@"SELECT COUNT(*) FROM dbo.Invoice
                                    WHERE EngagementId = (SELECT EngagementId FROM dbo.Engagement WHERE EngagementRef = @r)",
                                  ("@r", orphanRef))!;
        }, n => n == 0 ? null : $"{n} invoice(s) raised for work no cycle exists for");
        // and the only thing that makes it visible. Completing it put it beyond the alert's reach,
        // so it is reopened: a completed engagement nobody is billing any more is not a problem.
        Step("but the dashboard says so, which is the only place it shows", () =>
        {
            db.Execute("UPDATE dbo.Engagement SET Status = 'Active', CompletedOn = NULL WHERE EngagementRef = @r", ("@r", orphanRef));
            return db.Proc("dbo.usp_Dashboard", ("@AlertsOnly", true));
        }, r => r.First!.Rows.Cast<DataRow>().Any(a2 => (string)a2["Item"] == "Nothing will invoice " + orphanRef)
                ? null : "not flagged: " + string.Join(" | ", r.First!.Rows.Cast<DataRow>().Select(a2 => (string)a2["Item"]).Take(4)));
        // and it must not cry wolf. Every real agreement's engagement is billed by 'AgreementCycle'
        // too, so an alert that forgot to ask whether the agreement exists would fire on all of
        // them, every day, which is how an alert stops being read at all.
        Step("and it does not fire for an agreement that does exist", () =>
            db.Proc("dbo.usp_Dashboard", ("@AlertsOnly", true)),
            r => r.First!.Rows.Cast<DataRow>().All(a2 => (string)a2["Item"] != "Nothing will invoice " + reference)
                 ? null : $"{reference} has an agreement and was flagged anyway");
        Step("and cancelling it stops the nagging, because nothing is owed either way", () =>
        {
            db.Execute("UPDATE dbo.Engagement SET Status = 'Cancelled' WHERE EngagementRef = @r", ("@r", orphanRef));
            return db.Proc("dbo.usp_Dashboard", ("@AlertsOnly", true));
        }, r => r.First!.Rows.Cast<DataRow>().All(a2 => (string)a2["Item"] != "Nothing will invoice " + orphanRef)
                ? null : "still flagged after being cancelled");

        /* The column the window branches on, from the real query rather than a hand-made table.
           Nav.Opening reads NavNode.HasAgreement, the node is built from _HasAgreement, and the gui
           suite builds that table itself - so dropping the column from the query would send every
           agreement to the consultancy page with every one of those tests still passing. */
        Step("the work list says which engagements have an agreement behind them", () =>
        {
            var work = Queries.Engagements(db, includeEnded: true);
            if (!work.Columns.Contains("_HasAgreement")) return "the query does not carry _HasAgreement at all";
            string State(string reff) => work.Rows.Cast<DataRow>()
                .Where(r2 => (string)r2["Ref"] == reff)
                .Select(r2 => Convert.ToBoolean(r2["_HasAgreement"]) ? "yes" : "no").FirstOrDefault() ?? "missing";
            return $"{State(reference)}/{State(conRef)}";
        }, s2 => (string)s2! == "yes/no" ? null
                 : $"got {s2}; wanted the agreement to say yes and the day-rate engagement to say no");

        /* The invariant the billing run rests on, and the one shape that can tell the old test from
           the new one. Step 4 used to select on EngagementType = 'Consultancy'; it asks whether an
           Agreement row exists instead, because what keeps the money right is that the two loops
           are DISJOINT. An engagement in both has its recurring side invoiced by step 2 and is
           then invoiced all over again by step 4.

           On today's data the two tests pick exactly the same engagements, because every agreement
           happens to be Monitoring and every piece of consultancy happens to have no agreement. So
           nothing here could tell them apart until something other than monitoring is sold on an
           agreement - which is the whole point of 2.9.0, and is made here by hand because no form
           offers it yet. Fixed price and finished, so step 4 would raise a fee for it; the
           agreement covers no instances, so step 2 raises nothing and the only invoice that could
           appear is the wrong one.

           Under the old test this engagement was in @Engs AND @Ags, and step 4 charged the client
           500 for work their agreement already covers. */
        // STX, not CSTX: the suite already uses CSTX further up, and an agreement carries an
        // agreement-style reference anyway. A clash here surfaces as a duplicate-key error
        // from somewhere in the middle of a Submit, which takes a while to recognise.
        var mixRef = $"STX-{stamp}";
        Step("an agreement's own work is never invoiced again by the consultancy loop", () =>
        {
            Submit(AdminForms.NewAgreement(db), ("ClientName", name),
                   ("StartDate", D(start.AddDays(-20))), ("AgreementRef", mixRef));
            db.Execute(@"UPDATE e SET e.EngagementType = 'Consultancy', e.BillingMode = 'FixedPrice',
                                      e.FixedPrice = 500, e.Status = 'Completed', e.CompletedOn = @d
                         FROM dbo.Engagement e
                         JOIN dbo.Agreement a ON a.EngagementId = e.EngagementId
                         WHERE a.AgreementRef = @r", ("@r", mixRef), ("@d", start.AddDays(-5)));
            db.Proc("dbo.usp_Billing_Run", ("@Client", mixRef));
            return (int)db.Scalar(@"SELECT COUNT(*) FROM dbo.InvoiceLine l
                                    JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
                                    JOIN dbo.Agreement a ON a.EngagementId = l.EngagementId
                                    WHERE a.AgreementRef = @r AND l.LineType = 'FixedFee'", ("@r", mixRef))!;
        }, n => n == 0 ? null
                : $"{n} fixed-fee line(s) raised for work that sits on an agreement. The consultancy loop billed "
                + "an engagement the agreement loop already has, which is the double charge the membership test exists to stop");

        /* The whole premise of the catalogue, as one assertion. Before this, a health check was
           recognised as "EngagementType = 'Consultancy' AND BillingMode = 'PerInstance'" wherever
           it mattered, so ANYTHING else sold by the server earned health-check credit against a
           support agreement by accident. There was no way to sell a fourth thing at all without
           changing the schema.

           A security review, sold by the server like a health check, is one INSERT. It covers the
           same servers, it is per-instance, it is priced, it is finished - every condition the old
           sniff tested - and it earns nothing, because earning credit is a property of the service
           and this service does not have it. */
        var otherRef = $"CSTS-{stamp}";
        Step("a fourth thing sold by the server is one INSERT, and earns no agreement credit", () =>
        {
            db.Execute(@"INSERT dbo.Service (ServiceCode, Name, DefaultBillingMode, UnitNoun, RefPrefix, EarnsAgreementCredit, SortOrder)
                         SELECT 'SECURITY_REVIEW', N'SQL Server security review', 'PerInstance', N'SQL Server instance', 'SEC', 0, 40
                         WHERE NOT EXISTS (SELECT 1 FROM dbo.Service WHERE ServiceCode = 'SECURITY_REVIEW')");

            // what the agreement is owed before it exists at all
            decimal Credit() => (decimal)db.Scalar(@"SELECT ISNULL(SUM(k.Credit), 0) FROM dbo.Agreement a
                                                     CROSS APPLY dbo.fn_HealthCheckCredit(a.AgreementId) k
                                                     WHERE a.AgreementRef = @r", ("@r", reference))!;
            var before = Credit();

            Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Security review of the estate"),
                   ("BillingMode", "Per instance"), ("FirstUnitPrice", "900"),
                   ("StartDate", D(start.AddDays(-20))), ("EngagementRef", otherRef));
            // there is no @Service parameter yet, so the service is set the way it will be set from
            // the form once there is one. Everything else about the work is a health check's shape.
            db.Execute(@"UPDATE e SET e.ServiceId = s.ServiceId FROM dbo.Engagement e
                         CROSS JOIN dbo.Service s
                         WHERE e.EngagementRef = @r AND s.ServiceCode = 'SECURITY_REVIEW'", ("@r", otherRef));
            db.Proc("dbo.usp_Engagement_CoverInstance", ("@Engagement", otherRef), ("@InstanceName", "ST-SQL01"));
            Submit(AdminForms.CompleteEngagement(db, otherRef), ("CompletedOn", D(start.AddDays(-9))));

            var sees = db.Proc("dbo.usp_Agreement_HealthCheckCredit", ("@Client", reference)).First!
                         .Rows.Cast<DataRow>().Count(r2 => (string)r2["EngagementRef"] == otherRef);
            return $"{sees}/{before}/{Credit()}";
        }, s2 => (string)s2! is var got && got.StartsWith("0/") && got.Split('/')[1] == got.Split('/')[2] ? null
                 : $"got {got}; wanted the credit not to see it at all (0) and the agreement's credit to be "
                 + "unchanged either side of it. Anything else means a service that does not earn credit earned some");

        /* And the reference series belongs to the service, not to one house-wide setting. Proved by
           moving it: a service whose RefPrefix changes starts numbering its work differently, with
           the ConsultancyRefPrefix setting left exactly as it was. */
        Step("the reference series comes from the service, not from one setting for all of them", () =>
        {
            var setting = (string)db.Scalar("SELECT Value FROM dbo.Setting WHERE Name = 'ConsultancyRefPrefix'")!;
            db.Execute("UPDATE dbo.Service SET RefPrefix = 'HCX' WHERE ServiceCode = 'HEALTH_CHECK'");
            try
            {
                Submit(AdminForms.NewEngagement(db, name), ("ClientName", name), ("Name", "Health check, own series"),
                       ("BillingMode", "Per instance"), ("FirstUnitPrice", "100"), ("StartDate", D(start.AddDays(-20))));
                var made = (string)db.Scalar(@"SELECT TOP (1) EngagementRef FROM dbo.Engagement
                                               WHERE Name = N'Health check, own series' ORDER BY EngagementId DESC")!;
                var stillSet = (string)db.Scalar("SELECT Value FROM dbo.Setting WHERE Name = 'ConsultancyRefPrefix'")!;
                return $"{made.Split('-')[0]}/{setting}/{stillSet}";
            }
            finally
            {
                db.Execute(@"UPDATE dbo.Service SET RefPrefix = ISNULL(NULLIF((SELECT Value FROM dbo.Setting WHERE Name = 'ConsultancyRefPrefix'), N''), 'CON')
                             WHERE ServiceCode = 'HEALTH_CHECK'");
            }
        }, s2 => (string)s2! is var got2 && got2.StartsWith("HCX/") && got2.Split('/')[1] == got2.Split('/')[2] ? null
                 : $"got {got2}; wanted the new work to take the service's HCX prefix while the house setting stayed put");

        /* The service is said rather than guessed. usp_Engagement_Add is the chokepoint - both
           forms, usp_Quote_Decide and SSMS all arrive through it - so naming a service, refusing
           one that does not exist, and refusing one that cannot work are all its job. */
        var saidRef = $"CSTV-{stamp}";
        Step("work can be told what it is, instead of having it worked out", () =>
        {
            db.Proc("dbo.usp_Engagement_Add", ("@Client", name), ("@Name", "Security review, named outright"),
                    ("@BillingMode", "PerInstance"), ("@FirstUnitPrice", 900m),
                    ("@EngagementRef", saidRef), ("@Service", "SECURITY_REVIEW"));
            return (string)db.Scalar(@"SELECT s.ServiceCode FROM dbo.Engagement e
                                       JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                                       WHERE e.EngagementRef = @r", ("@r", saidRef))!;
        }, r => (string)r! == "SECURITY_REVIEW" ? null
                // the derivation would have called this a health check, because it is per instance
                : $"got {r}; wanted the service it was told, not the one its billing mode suggests");

        Step("and what it is decides whether it earns credit, so this one does not", () =>
            db.Proc("dbo.usp_Agreement_HealthCheckCredit", ("@Client", reference)).First!
              .Rows.Cast<DataRow>().Count(r2 => (string)r2["EngagementRef"] == saidRef),
            n => n == 0 ? null : $"the credit sees {saidRef}, which is not a health check");

        ExpectError("a service that does not exist is refused, and says what is on sale",
            () => db.Proc("dbo.usp_Engagement_Add", ("@Client", name), ("@Name", "Something we do not do"),
                          ("@BillingMode", "DayRate"), ("@DayRate", 500m), ("@Service", "TIME_TRAVEL")),
            "no service called");

        /* The refusal that matters, and the one the old shape made structurally impossible. A
           service billed by the agreement's monthly cycle needs the agreement to exist first,
           because cycles hang off it - so an engagement with that mode and no Agreement row is
           invoiced by nobody at all, in silence. usp_Dashboard shouts about any that exist; this
           is what stops another being made. */
        ExpectError("and work on a recurring agreement cannot be started here at all",
            () => db.Proc("dbo.usp_Engagement_Add", ("@Client", name), ("@Name", "Support, the wrong way round"),
                          ("@BillingMode", "FixedPrice"), ("@FixedPrice", 500m), ("@Service", "MOLEHILL_WATCH")),
            "has to exist before the work can");
        Step("so nothing was created for it", () =>
            db.Scalar(@"SELECT COUNT(*) FROM dbo.Engagement
                        WHERE Name = N'Support, the wrong way round'"),
            n => (int)n! == 0 ? null : $"{n} created anyway");

        // and a retired service is not sold again, while the work already sold under it stands
        Step("a retired service cannot be sold, and what was sold under it is untouched", () =>
        {
            db.Execute("UPDATE dbo.Service SET Active = 0 WHERE ServiceCode = 'SECURITY_REVIEW'");
            try
            {
                var refused = false;
                try
                {
                    db.Proc("dbo.usp_Engagement_Add", ("@Client", name), ("@Name", "Another security review"),
                            ("@BillingMode", "PerInstance"), ("@FirstUnitPrice", 900m), ("@Service", "SECURITY_REVIEW"));
                }
                catch { refused = true; }
                var kept = (string)db.Scalar(@"SELECT s.ServiceCode FROM dbo.Engagement e
                                               JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                                               WHERE e.EngagementRef = @r", ("@r", saidRef))!;
                return $"{refused}/{kept}";
            }
            finally { db.Execute("UPDATE dbo.Service SET Active = 1 WHERE ServiceCode = 'SECURITY_REVIEW'"); }
        }, r => (string)r! == "True/SECURITY_REVIEW" ? null
                : $"got {r}; wanted the sale refused and the work already sold left as it was");

        /* What a per-instance invoice is MADE OF, for the five shapes it can take. Types and
           amounts, never words - the point is to pin the arithmetic and the line structure now, so
           that rewriting the wording later (the prose at these lines still says "SQL Server
           instance" in so many words, which is what stops a fourth thing being sold by the unit)
           can be shown to have changed nothing but the words.

           The fifth is the one worth having: a cap set to exactly the listed price. The cap line is
           written when UnitTotal < Listed, so at equality there must be NO line at all. Written as
           <= it would put a cheerful "capped at" line of 0.00 on the invoice, and every total in
           the suite would still be right. */
        Step("a per-instance invoice is built from the same five shapes, to the penny", () =>
        {
            string Shape(string suffix, string first, string? extra, int? units, string? cap)
            {
                var reff = $"CSTF{suffix}-{stamp}";
                var fields = new List<(string, string)>
                {
                    ("ClientName", name), ("Name", $"Health check shape {suffix}"),
                    ("BillingMode", "Per instance"), ("FirstUnitPrice", first),
                    ("StartDate", D(start.AddDays(-20))), ("EngagementRef", reff)
                };
                if (extra != null) fields.Add(("ExtraUnitPrice", extra));
                if (units != null) fields.Add(("UnitCount", units.Value.ToString()));
                if (cap != null) fields.Add(("PriceCap", cap));
                Submit(AdminForms.NewEngagement(db, name), fields.ToArray());
                Submit(AdminForms.CompleteEngagement(db, reff), ("CompletedOn", D(start.AddDays(-8))));
                var choice = Queries.EngagementChoices(db).First(c => Queries.RefFromChoice(c) == reff);
                Submit(AdminForms.RunBilling(db), ("Client", choice));

                var lines = db.Query(@"SELECT l.LineType, l.Quantity, l.UnitPrice, l.Amount
                                       FROM dbo.InvoiceLine l
                                       JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
                                       WHERE l.EngagementId = (SELECT EngagementId FROM dbo.Engagement WHERE EngagementRef = @r)
                                       ORDER BY l.InvoiceLineId", ("@r", reff)).Rows.Cast<DataRow>()
                    .Select(r2 => $"{r2["LineType"]} {r2["Quantity"]}x{r2["UnitPrice"]}={r2["Amount"]}");
                var total = db.Scalar(@"SELECT SUM(l.Amount) FROM dbo.InvoiceLine l
                                        JOIN dbo.Invoice i ON i.InvoiceId = l.InvoiceId AND i.Status <> 'Void'
                                        WHERE l.EngagementId = (SELECT EngagementId FROM dbo.Engagement WHERE EngagementRef = @r)",
                                      ("@r", reff));
                return string.Join(" + ", lines) + $" => {total}";
            }

            return string.Join("\n       ", new[]
            {
                "one instance:        " + Shape("A", "1450", null, null, null),
                "extras priced:       " + Shape("B", "1450", "350", 3, null),
                "extras included:     " + Shape("C", "1450", "0", 3, null),
                "capped:              " + Shape("D", "1450", "350", 10, "3500"),
                "capped at the price: " + Shape("E", "1450", "350", 3, "2150")
            });
        }, s2 =>
        {
            var want = string.Join("\n       ", new[]
            {
                // one instance, nothing else: one line, and no cap line for 1450 = 1450
                "one instance:        FixedFee 1.00x1450.00=1450.00 => 1450.00",
                // two more at 350 each, on their own line as a quantity
                "extras priced:       FixedFee 1.00x1450.00=1450.00 + FixedFee 2.00x350.00=700.00 => 2150.00",
                // included rather than free: an Info line that charges nothing, so the client can
                // see the other two were reviewed and not forgotten
                "extras included:     FixedFee 1.00x1450.00=1450.00 + Info 0.00x0.00=0.00 => 1450.00",
                // 1450 + 9x350 = 4600 listed, capped to 3500, so the discount is exactly -1100
                "capped:              FixedFee 1.00x1450.00=1450.00 + FixedFee 9.00x350.00=3150.00 + CapDiscount 1.00x-1100.00=-1100.00 => 3500.00",
                // the cap equals the listed price: no line, not a line of zero
                "capped at the price: FixedFee 1.00x1450.00=1450.00 + FixedFee 2.00x350.00=700.00 => 2150.00"
            });
            return (string)s2! == want ? null : $"got\n       {s2}\n   wanted\n       {want}";
        });

        /* Every piece of work is something, and the database says so rather than trusting that it
           will be. Asserted as the constraint and not only as a count of rows, because the whole
           value of the catalogue downstream - a credit flag that can be relied on, an invoice noun
           that can be read off the service - rests on the column never being empty. A migration
           that quietly left it nullable would pass every other test in this suite. */
        Step("every piece of work and every quote names a service, and has to", () =>
            db.Scalar(@"SELECT CONVERT(varchar(10), (SELECT COUNT(*) FROM dbo.Engagement WHERE ServiceId IS NULL))
                      + '/' + CONVERT(varchar(10), (SELECT COUNT(*) FROM dbo.Quote WHERE ServiceId IS NULL))
                      + '/' + (SELECT CONVERT(varchar(5), is_nullable) FROM sys.columns
                               WHERE object_id = OBJECT_ID('dbo.Engagement') AND name = 'ServiceId')
                      + '/' + (SELECT CONVERT(varchar(5), is_nullable) FROM sys.columns
                               WHERE object_id = OBJECT_ID('dbo.Quote') AND name = 'ServiceId')"),
            r => (string)r! == "0/0/0/0" ? null
                 : $"got {r}; wanted no work and no quote without a service, and both columns NOT NULL");

        /* One way to start work, and the fields on it are the ones that service needs. The old form
           had eighteen fields with six prices on it, where exactly one applied to whatever was
           being sold, and you had to know which of two buttons to press before you saw it.

           Fields, not words: what matters is that the price fields for the OTHER modes are absent,
           because that is what was wrong with the one form. Asserted by name so that renaming a
           label cannot quietly put a day rate back on a health check's form. */
        Step("the form for starting work has only the fields that service needs", () =>
        {
            string Shape(string code) =>
                code + ": " + string.Join(" ", AdminForms.NewWork(db, name, code).Fields.Select(f => f.Name));
            return string.Join("\n       ", new[] { Shape("MOLEHILL_WATCH"), Shape("HEALTH_CHECK"), Shape("PROJECT") });
        }, s2 =>
        {
            var want = string.Join("\n       ", new[]
            {
                // the recurring one is an agreement: its terms, and no price fields at all, because
                // the fees come from the price list and the servers it covers
                "MOLEHILL_WATCH: StartDate SignedDate PriceListName InitialTermMonths TicketChannel AgreementRef",
                // sold by the instance: the two unit prices, the count and the cap. No day rate.
                "HEALTH_CHECK: Name FirstUnitPrice ExtraUnitPrice UnitCount PriceCap StartDate EndDate PurchaseOrder EngagementRef Notes",
                // by the day: a day rate and rounding. No unit prices and no cap.
                "PROJECT: Name DayRate OutOfHoursRate DayRounding BillingEveryDays StartDate EndDate PurchaseOrder EngagementRef Notes"
            });
            return (string)s2! == want ? null : $"got\n       {s2}\n   wanted\n       {want}";
        });

        // and the unit noun reaches the labels, which is what lets something else be sold by the
        // unit without the form calling it a SQL Server instance
        Step("and the labels name the unit the service is sold by", () =>
            string.Join(" | ", AdminForms.NewWork(db, name, "SECURITY_REVIEW").Fields
                .Where(f => f.Name is "FirstUnitPrice" or "UnitCount").Select(f => f.Label)),
            s2 => (string)s2! == "First SQL Server instance (£) | SQL Server instances covered" ? null
                  : $"got {s2}");

        /* The form works end to end, through the one way in - and it is the security review rather
           than the health check on purpose. Both are sold by the instance, so both get the same
           form; but the old derivation turns anything per-instance into a health check, so only
           this one can tell whether the form told the database what the work IS or let it guess
           again. A test that started a health check here would pass either way. */
        var viaFormRef = $"CSTW-{stamp}";
        Step("starting work through it creates the work as the service that was picked", () =>
        {
            var spec = AdminForms.NewWork(db, name, "SECURITY_REVIEW");
            Submit(spec, ("Name", "Security review, started the new way"), ("FirstUnitPrice", "900"),
                   ("StartDate", D(start.AddDays(-20))), ("EngagementRef", viaFormRef));
            return (string)db.Scalar(@"SELECT s.ServiceCode + '/' + e.BillingMode FROM dbo.Engagement e
                                       JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                                       WHERE e.EngagementRef = @r", ("@r", viaFormRef))!;
        }, r => (string)r! == "SECURITY_REVIEW/PerInstance" ? null
                : $"got {r}; wanted the service the form was built for, billed per instance");

        // and a recurring service goes through the agreement form instead, because the agreement
        // has to exist before the work can - usp_Engagement_Add refuses the shape outright
        var viaAgreementRef = $"STW-{stamp}";
        Step("and starting the recurring one makes an agreement, not a bare engagement", () =>
        {
            var spec = AdminForms.NewWork(db, name, "MOLEHILL_WATCH");
            Submit(spec, ("StartDate", D(start.AddDays(-15))), ("AgreementRef", viaAgreementRef));
            return (string)db.Scalar(@"SELECT s.ServiceCode + '/' + CONVERT(varchar(10), COUNT(a.AgreementId))
                                       FROM dbo.Engagement e
                                       JOIN dbo.Service s ON s.ServiceId = e.ServiceId
                                       LEFT JOIN dbo.Agreement a ON a.EngagementId = e.EngagementId
                                       WHERE e.EngagementRef = @r
                                       GROUP BY s.ServiceCode", ("@r", viaAgreementRef))!;
        }, r => (string)r! == "MOLEHILL_WATCH/1" ? null
                : $"got {r}; wanted monitoring work with an agreement behind it");

        // The catalogue as the window shows it. Read-only, and off the client list rather than a
        // nav node of its own: a sixth top-level node is a navigation decision, and this one is
        // reference data about the business, which is where "What we sell" belongs.
        Step("the catalogue can be read in the app, and says what each service is billed by", () =>
        {
            var shown = Detail.ServicesSummary(db);
            var want = new[] { "Molehill Watch SQL Server support", "monthly cycle",
                               "SQL Server health check", "by the SQL Server instance",
                               "Project work", "by the day", "SQL Server security review" };
            var missing = want.Where(w => !shown.Contains(w)).ToList();
            return missing.Count > 0 ? "missing: " + string.Join(", ", missing) : "";
        }, s2 => (string)s2! == "" ? null : (string)s2!);

        Console.WriteLine();
        Console.WriteLine(Detail.AgreementSummary(db, reference, includeInstances: true));
        return Finish();
    }
}

/// <summary>
///   Start-up's questions, answered by a script. The third implementation of
///   <see cref="IStartupPrompts"/>, and the one that shows the other two are only presentation: it
///   needs no console, no driver and no window, so the whole first-run path - missing settings, a
///   password, create, install, upgrade - can be walked and then asked what it was asked, in order.
/// </summary>
internal sealed class ScriptedPrompts : IStartupPrompts
{
    /// <summary>Everything asked or shown, in the order it happened. This is what the tests assert on.</summary>
    public readonly List<string> Seen = new();

    /// <summary>The settings screen as it was handed over, before the script typed into it.</summary>
    public SettingsDraft? Offered { get; private set; }

    /// <summary>The sentence the settings screen was given, saying what brought it up.</summary>
    public string? Why { get; private set; }

    /// <summary>Why a save or a sign-in did not go through, when one did not.</summary>
    public string? Refused { get; private set; }

    /// <summary>Types into the settings screen. Returns null - or is left null - to close it instead.</summary>
    public Func<SettingsDraft, SettingsDraft?>? Fill;

    /// <summary>Answers the password prompt: a password, "" for "Settings...", or null to give up (the default).</summary>
    public Func<string, string?>? Secret;

    /// <summary>Picks a button, by title and message. Left null, the first one.</summary>
    public Func<string, string, int>? Answer;

    /// <summary>Fills a form in. Left null, the form is closed without submitting.</summary>
    public Func<FormSpec, FormValues>? FillForm;

    /// <summary>Whether to save settings the server would not answer for, as "Save anyway" does. Off by default.</summary>
    public bool SaveUnreachable;

    public string Trail => Seen.Count == 0 ? "(nothing asked)" : string.Join(" | ", Seen);

    public SetupResult AskSettings(AppConfig config, string path, string why)
    {
        Seen.Add("settings");
        Why = why;
        Offered = SettingsDraft.From(config);           // a record of what was offered: a second draft,
        if (Fill == null) return SetupResult.Cancelled;  // so a Fill that edits in place cannot rewrite it
        var filled = Fill(SettingsDraft.From(config));
        if (filled == null) return SetupResult.Cancelled;
        var examined = Setup.Examine(filled, config);
        if (examined.Verdict == SaveVerdict.Invalid) { Refused = examined.Problem; return SetupResult.Cancelled; }
        if (examined.Verdict == SaveVerdict.Unreachable && !SaveUnreachable)
        {
            Refused = examined.Database!.Message;      // the screen's "Keep editing"
            return SetupResult.Cancelled;
        }
        Refused = Setup.Commit(config, path, examined.Candidate!);
        return Refused == null ? SetupResult.Saved : SetupResult.Cancelled;
    }

    public string? AskSecret(AppConfig config, string path, string prompt)
    {
        Seen.Add("password");
        var value = Secret?.Invoke(prompt);
        if (string.IsNullOrEmpty(value)) return value;            // null gave up, "" asked for the settings
        var tried = Setup.TrySecret(config, path, value, remember: true);
        Refused = tried.Problem ?? tried.WriteProblem;
        return tried.Worked ? value : null;
    }

    /// <summary>
    /// Whether this script is allowed to actually install. FALSE, and deliberately so.
    /// RunInstall installs into whatever database the config names, and the setup suite's config
    /// names the REAL one. With no scripted Answer, Choose picks the FIRST button, and for a
    /// start-up prompt the first button is "Create and install" or "Upgrade" - so a self test
    /// could upgrade production simply by being run while the script was ahead of it. That is how
    /// an upgrade once reached live by accident. A test that means to install says so.
    /// </summary>
    public bool MayInstall;

    /// <summary>Set when an install was asked for and refused, so a test can say why it stopped.</summary>
    public string? InstallRefused { get; private set; }

    public int Choose(string title, string message, params string[] buttons)
    {
        Seen.Add(title);
        // Asked again after a refusal: quit rather than answer the same way and loop for ever.
        if (InstallRefused != null)
        {
            var quit = Array.IndexOf(buttons, "Quit");
            if (quit >= 0) return quit;
        }
        return Answer?.Invoke(title, message) ?? 0;
    }

    public void ShowText(string title, string text) => Seen.Add(title);

    public string? RunInstall(AppConfig config, out List<string> messages)
    {
        messages = new List<string>();
        if (!MayInstall)
        {
            InstallRefused = $"A self test was about to install or upgrade [{config.Connection.Database}] on "
                           + $"{config.Connection.Server}. Refused: set MayInstall on the ScriptedPrompts if that "
                           + "is genuinely what the test is for. If this is the setup suite, the configured "
                           + "database is behind the script and wants upgrading deliberately, not by a test run.";
            return InstallRefused;
        }
        try { messages = AdminInstaller.Install(config); return null; }
        catch (Exception ex) { return ex is InvalidOperationException ? ex.Message : AdminDb.Describe(ex); }
    }

    public void RunForm(FormSpec spec)
    {
        Seen.Add(spec.Title);
        if (FillForm != null) spec.Execute(FillForm(spec));
    }
}

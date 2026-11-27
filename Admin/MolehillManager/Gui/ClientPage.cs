using System.Data;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

// MolehillManager.Grid is the terminal grid helper and wins over WPF's in here, being nearer.
using WpfGrid = System.Windows.Controls.Grid;

namespace MolehillManager.Gui;

/// <summary>
///   One client: what we are selling them, what we have quoted them, and what we could start.
///
///   This page is the answer to a flow that read the wrong way round. The work list is built
///   <c>FROM dbo.Engagement</c>, so a client we are not currently selling anything had no row and no
///   node, and "new client" sat in the same menu as "new Molehill Watch agreement" and "new
///   consultancy engagement" - three creations at once, two of them needing a client that might not
///   exist yet. Creating a client then had nowhere to send you, so the window asked "what are they
///   for?" in a box that appeared once and never again.
///
///   A client is a client. They exist on their own, they get a node of their own, and what they are
///   for is a choice on their own page, which you can come back to.
/// </summary>
internal sealed class ClientPage : UserControl, IShellPage
{
    private readonly MhGrid _work = new();
    private readonly MhGrid _quotes = new();
    private readonly TextBlock _summary;
    private readonly string _client;
    private readonly bool _hasWork;
    private readonly Action<NavKind, string?> _go;
    private readonly IReadOnlyDictionary<string, Action> _handlers;

    public ClientPage(string client, DataRow? details, DataTable work, DataTable quotes,
        Action<NavKind, string?> go, IReadOnlyDictionary<string, Action> handlers)
    {
        _client = client;
        _hasWork = work.Rows.Count > 0;
        _go = go;
        // "Open their work" is the page's own, not the window's: it needs the grid's selection, and
        // the window cannot see that. Until it was added here the action was declared by
        // ActionRules.Client, wired by nobody, and so greyed out on every client's page with the
        // reason "Not in the window yet - run with --tui for this one", which was untrue. Only()
        // greys an action with no handler rather than throwing, which is right for a front end that
        // is half moved over, and is exactly why nothing noticed for a whole release.
        _handlers = new Dictionary<string, Action>(handlers) { ["client-work"] = Open };

        _summary = new TextBlock
        {
            TextWrapping = TextWrapping.Wrap,
            Foreground = AppResources.Resource<Brush>("Muted"),
            Margin = new Thickness(0, 0, 0, 10),
            MaxWidth = 900,
            HorizontalAlignment = HorizontalAlignment.Left,
            Text = Describe(client, details, work, quotes)
        };

        _work.MouseDoubleClick += (_, _) => Report.Try("Work", Open);

        var rows = new WpfGrid { Margin = new Thickness(16, 6, 16, 16) };
        foreach (var h in new[] { GridLength.Auto, new GridLength(2, GridUnitType.Star), GridLength.Auto, new GridLength(1, GridUnitType.Star) })
            rows.RowDefinitions.Add(new RowDefinition { Height = h });

        var children = new UIElement[]
        {
            _summary,
            Section("Work", _work, work.Rows.Count == 0
                ? "Nothing agreed yet. \"New Molehill Watch agreement\" for support, \"New consultancy engagement\" for a project."
                : null),
            new TextBlock
            {
                Text = "Quotes",
                Margin = new Thickness(0, 14, 0, 4),
                Foreground = AppResources.Resource<Brush>("InkSecondary"),
                FontFamily = AppResources.Resource<FontFamily>("BodyFont")
            },
            Section("Quotes", _quotes, quotes.Rows.Count == 0
                ? "No quotes. A quote needs only the client, so one can be raised now."
                : null)
        };
        for (var i = 0; i < children.Length; i++)
        {
            WpfGrid.SetRow(children[i], i);
            rows.Children.Add(children[i]);
        }

        Content = rows;
        FontFamily = AppResources.Resource<FontFamily>("BodyFont");
        Foreground = AppResources.Resource<Brush>("Ink");
        _work.Bind(work);
        _quotes.Bind(quotes);
    }

    /// <summary>
    ///   A grid, or a sentence where there is nothing to put in it. An empty grid with headings and
    ///   no rows says "something is missing"; a sentence says which thing and what to do about it.
    /// </summary>
    private static UIElement Section(string _, MhGrid grid, string? empty)
    {
        if (empty == null) return grid;
        return new TextBlock
        {
            Text = empty,
            TextWrapping = TextWrapping.Wrap,
            Foreground = AppResources.Resource<Brush>("Muted"),
            MaxWidth = 900,
            HorizontalAlignment = HorizontalAlignment.Left,
            Margin = new Thickness(0, 2, 0, 0)
        };
    }

    /// <summary>The grids and the line above them. For the self-test.</summary>
    public MhGrid Work => _work;

    public MhGrid Quotes => _quotes;

    public string Summary => _summary.Text;

    UIElement IShellPage.Content => this;

    public MhActionSet Actions => ActionRules.Client(_client, _hasWork).Only(_handlers.Keys, ClientsPage.NotYet);

    public IReadOnlyDictionary<string, Action> Handlers => _handlers;

    public event Action? Changed;

    /// <summary>Opens the selected piece of work, or the only one when nothing is picked.</summary>
    public void Open()
    {
        var reference = _work.Selected("Ref")
            ?? (_work.Table?.Rows.Count == 1 && _work.Table.Columns.Contains("Ref")
                ? _work.Table.Rows[0]["Ref"] as string : null);
        if (!string.IsNullOrEmpty(reference)) _go(NavKind.Engagement, reference);
    }

    /// <summary>
    ///   One sentence about the client, in the order you would ask: what they are worth a month,
    ///   what is running, what is outstanding. A count of nothing is left out - "0 quotes" on a page
    ///   that already says "No quotes" below is noise.
    /// </summary>
    private static string Describe(string client, DataRow? details, DataTable work, DataTable quotes)
    {
        var parts = new List<string>();
        string? Text(string column) =>
            details != null && details.Table.Columns.Contains(column) && details[column] != DBNull.Value
                ? Output.Format(column, details[column]) : null;

        if (Text("Monthly") is { } monthly) parts.Add($"£{monthly} a month");
        if (work.Rows.Count > 0) parts.Add($"{work.Rows.Count} piece(s) of work");
        if (quotes.Rows.Count > 0) parts.Add($"{quotes.Rows.Count} open quote(s)");
        if (Text("Rates") != null) parts.Add("on rates of their own");
        if (Text("Address") is { } address) parts.Add(address);
        return parts.Count == 0
            ? $"{client}. Nothing agreed, nothing quoted, nothing billed."
            : string.Join("   ·   ", parts);
    }
}

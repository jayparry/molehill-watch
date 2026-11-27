// The left-hand tree, decided apart from how it is drawn. Nothing here touches a database or a
// screen: Build is handed the engagements table and returns the whole tree, so what the window
// offers - and where you are in it - can be asserted with no window at all.
using System.Data;

namespace MolehillManager;

/// <summary>Which part of the app a node leads to. The window switches on this, never on a label.</summary>
public enum NavKind { Today, Clients, Client, Engagement, Tickets, Billing, Settings }

/// <summary>
///   One line in the tree. <paramref name="Key"/> is the client name or the engagement reference -
///   what the page needs to load itself - and is null for the fixed nodes, which need nothing.
/// </summary>
public sealed record NavNode(NavKind Kind, string Label, string? Key = null)
{
    public IReadOnlyList<NavNode> Children { get; init; } = Array.Empty<NavNode>();

    /// <summary>
    ///   <c>Monitoring</c> or <c>Consultancy</c>, straight from the column the query carries for the
    ///   purpose, and null on every other kind of node. This is the most load-bearing branch in the
    ///   app - it picks which page opens - and it used to be decided by comparing a cell against the
    ///   word "Consultancy" that a CASE in the query had just produced.
    /// </summary>
    public string? EngagementType { get; init; }

    /// <summary>
    ///   Whether this engagement has an agreement attached, from the column the query carries for
    ///   the purpose. This, not <see cref="EngagementType"/>, is what decides which page opens.
    ///
    ///   The difference matters because the two are not the same question. An agreement IS an
    ///   engagement with recurring terms on it, and the agreement page is the page that shows
    ///   those terms: billing cycles, included hours, onboarding, a weekly report. Asking "is it
    ///   called Monitoring?" happened to pick the right page only because monitoring is the one
    ///   thing sold on a recurring contract today. Asking "does it have terms?" is the question
    ///   the page itself is the answer to, and it keeps working when something else is sold that
    ///   way - which is the whole point of 2.9.0.
    /// </summary>
    public bool HasAgreement { get; init; }
}

/// <summary>
///   Which page a node in the tree opens. Separate from <see cref="NavKind"/> because one kind of
///   node opens two different pages: a support agreement and a piece of consultancy work are both
///   engagements in the tree and share nothing but a client.
/// </summary>
public enum Opens { Today, Clients, Client, Agreement, Engagement, Tickets, Billing, Settings, NotBuilt }

public static class Nav
{
    /// <summary>
    ///   What clicking a node should open. This is the most load-bearing branch in the app - it
    ///   picks the whole screen - and it lived inside the window, where it needed a database and a
    ///   message loop to reach and so was never tested at all. A mutation pass noticed: sending
    ///   every agreement to the consultancy page broke nothing. It is a function of the node now.
    ///
    ///   The test is on whether the engagement has an agreement, not on what kind of work it is
    ///   called. The agreement page exists to show recurring terms, so having them is the thing
    ///   that should open it. It was a comparison against the raw EngagementType, which is a
    ///   different question that gave the same answer only while monitoring was the one recurring
    ///   product. Never on the words in the Type cell either, which read "Molehill Watch" for a
    ///   health check.
    /// </summary>
    public static Opens Opening(NavNode node) => node.Kind switch
    {
        NavKind.Today => Opens.Today,
        NavKind.Clients => Opens.Clients,
        // A client opens the client's own page. It used to open the work list with their row picked
        // out, which meant selecting a client whose work did not exist yet did nothing at all - and
        // that client, the one being quoted, is the whole reason the node is there.
        NavKind.Client when node.Key != null => Opens.Client,
        NavKind.Tickets => Opens.Tickets,
        NavKind.Billing => Opens.Billing,
        NavKind.Settings => Opens.Settings,
        NavKind.Engagement when node.Key != null =>
            node.HasAgreement ? Opens.Agreement : Opens.Engagement,
        _ => Opens.NotBuilt
    };
    /// <summary>The breadcrumb separator. One place, so the window does not spell it twice.</summary>
    public const string Separator = " › ";

    /// <summary>
    ///   The whole tree. The five fixed nodes are always there, in this order, so the window opens
    ///   and is navigable before any data arrives - and when there is no data at all, which is what
    ///   a brand new database looks like.
    /// </summary>
    /// <summary>
    ///   The tree from the work alone, where the clients are not to hand. Every client who has work
    ///   still gets a node - that is the fallback in <see cref="Clients"/> - so this is the tree as
    ///   it was before clients were a list of their own, minus the clients we are selling nothing.
    /// </summary>
    public static IReadOnlyList<NavNode> Build(DataTable? engagements) => Build(null, engagements);

    public static IReadOnlyList<NavNode> Build(DataTable? clients, DataTable? engagements) => new[]
    {
        new NavNode(NavKind.Today, "Today"),
        new NavNode(NavKind.Clients, "Clients") { Children = Clients(clients, engagements) },
        new NavNode(NavKind.Tickets, "Tickets"),
        new NavNode(NavKind.Billing, "Billing"),
        new NavNode(NavKind.Settings, "Settings")
    };

    /// <summary>
    ///   The client nodes come from the CLIENTS table and the work hangs underneath. Built from the
    ///   engagements alone - which is what it did - a client we are not currently selling anything
    ///   has no node, so there is nowhere to put them and nowhere to send you after creating one.
    ///   Work whose client is somehow not in the client list still gets a node, so nothing can
    ///   disappear from the tree because two queries disagree.
    /// </summary>
    private static IReadOnlyList<NavNode> Clients(DataTable? clients, DataTable? engagements)
    {
        var work = engagements != null && engagements.Columns.Contains("Client") && engagements.Columns.Contains("Ref")
            ? engagements.Rows.Cast<DataRow>().GroupBy(r => Text(r, "Client") ?? "")
                .ToDictionary(g => g.Key, g => g.ToList(), StringComparer.CurrentCultureIgnoreCase)
            : new Dictionary<string, List<DataRow>>(StringComparer.CurrentCultureIgnoreCase);

        var named = clients != null && clients.Columns.Contains("Client")
            ? clients.Rows.Cast<DataRow>().Select(r => Text(r, "Client") ?? "")
            : Enumerable.Empty<string>();

        // in the order a person would look for a name, not the order a query happened to return
        return named.Concat(work.Keys)
            .Where(n => n.Length > 0)
            .Distinct(StringComparer.CurrentCultureIgnoreCase)
            .OrderBy(n => n, StringComparer.CurrentCultureIgnoreCase)
            .Select(name => new NavNode(NavKind.Client, name, name)
            {
                Children = work.TryGetValue(name, out var rows)
                    ? rows.Select(r => new NavNode(NavKind.Engagement, EngagementLabel(r), Text(r, "Ref"))
                      {
                          EngagementType = Text(r, "_EngagementType"),
                          HasAgreement = Flag(r, "_HasAgreement")
                      }).ToList()
                    : Array.Empty<NavNode>()
            })
            .ToList();
    }

    /// <summary>
    ///   What an engagement is called in the tree. A support agreement is "Molehill Watch" - its
    ///   What column says "3 instance(s) monitored", which is worth knowing on the page and not in
    ///   a list of names - and a consultancy engagement is its project name, which is exactly what
    ///   you would be looking for.
    /// </summary>
    private static string EngagementLabel(DataRow row)
    {
        if (Text(row, "_EngagementType") == "Monitoring") return Text(row, "Type") ?? "Molehill Watch";
        var name = Text(row, "What");
        return string.IsNullOrWhiteSpace(name) ? Text(row, "Ref") ?? "" : name;
    }

    private static string? Text(DataRow row, string column) =>
        row.Table.Columns.Contains(column) && row[column] is string s ? s : null;

    /// <summary>
    ///   A yes/no column, false when it is not there at all. It takes an int as well as a bit,
    ///   because a hand-written test table is easier to read with 1 and 0 in it than with
    ///   true and false, and both arrive here as the same question.
    /// </summary>
    private static bool Flag(DataRow row, string column) =>
        row.Table.Columns.Contains(column) && row[column] switch
        {
            bool b => b,
            int i => i != 0,
            _ => false
        };

    /// <summary>The node for a kind and key, or null when the tree has no such thing any more.</summary>
    public static NavNode? Find(IReadOnlyList<NavNode> roots, NavKind kind, string? key = null) =>
        Path(roots, kind, key)?.LastOrDefault();

    /// <summary>
    ///   The nodes from the top down to the one asked for, which is what the breadcrumb is made of.
    ///   Empty when it is not in the tree - a client who was removed while the window was open.
    /// </summary>
    public static IReadOnlyList<NavNode> Trail(IReadOnlyList<NavNode> roots, NavKind kind, string? key = null) =>
        (IReadOnlyList<NavNode>?)Path(roots, kind, key) ?? Array.Empty<NavNode>();

    /// <summary>The breadcrumb itself, so the window joins nothing up for itself.</summary>
    public static string Breadcrumb(IReadOnlyList<NavNode> roots, NavKind kind, string? key = null) =>
        string.Join(Separator, Trail(roots, kind, key).Select(n => n.Label));

    private static List<NavNode>? Path(IEnumerable<NavNode> nodes, NavKind kind, string? key)
    {
        foreach (var node in nodes)
        {
            if (node.Kind == kind && node.Key == key) return new List<NavNode> { node };
            var below = Path(node.Children, kind, key);
            if (below == null) continue;
            below.Insert(0, node);
            return below;
        }
        return null;
    }
}

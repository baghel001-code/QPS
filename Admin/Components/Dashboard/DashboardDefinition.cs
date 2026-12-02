namespace Admin.Components.Dashboard;

/// <summary>Everything a home dashboard shows (built by LiveDashboards, rendered by RoleDashboard).</summary>
/// <param name="Table">Main table; null on a dashboard without lists.</param>
/// <param name="Side">Right-hand panel; null on a dashboard without lists.</param>
/// <param name="Notice">Message shown when the dashboard has no table and no panel.</param>
public sealed record DashboardDefinition(
    string Title,
    string Subtitle,
    IReadOnlyList<DashAction> Actions,
    IReadOnlyList<Kpi> Kpis,
    DashTable? Table,
    DashSide? Side,
    string? Badge = null,
    string? Notice = null);

/// <param name="Value">The figure, or "—" when it could not be loaded.</param>
/// <param name="Tone">pink, blue, green, amber or red.</param>
public sealed record Kpi(string Label, string Value, string? Note, string Tone, string Icon);

public sealed record DashAction(string Label, string Href, string Icon, bool Primary = true);

/// <summary>A table; if the last column is "Status" or "Result" its cells are shown as status chips.
/// Empty: the text shown when there are no rows (also used for "could not load").</summary>
public sealed record DashTable(string Title, string? Link, string[] Columns, string[][] Rows, string Empty = "Nothing to show.");

public enum SideKind { Bars, List }

/// <summary>Right-hand panel: horizontal bars (one colour, values printed) or a short list.</summary>
public sealed record DashSide(string Title, string? Link, SideKind Kind, IReadOnlyList<SideItem> Items,
    string? Hint = null, double? Max = null, string Suffix = "");

public sealed record SideItem(string Label, string Detail = "", string? Status = null, double Value = 0);

using System.Globalization;
using System.Security.Claims;
using Application.Interfaces.V1.User;
using Domain.Entities.Modals;
using Domain.Entities.Response;
using I = MudBlazor.Icons.Material.Outlined;
using R = Admin.Auth.QpsRoles;

namespace Admin.Components.Dashboard;

/// <summary>
/// The home dashboard of every role, built from live data (DashboardDataService). Each dashboard shows only data
/// from the pages in that role's menu, and every number links to (and equals) the list it summarises.
/// A figure that could not be loaded shows "—" with "Could not load"; the rest of the dashboard still works.
/// </summary>
public static class LiveDashboards
{
    private const string NotLoaded = "Could not load";
    private static readonly CultureInfo In = CultureInfo.GetCultureInfo("en-IN");

    public static async Task<DashboardDefinition> Build(string roleKey, ClaimsPrincipal principal, ICurrentUserService user, DashboardDataService data)
    {
        var commands = InspectionCommands.For(user);
        return roleKey switch
        {
            R.QAAdmin when commands is not null => await QAAdmin(data, commands),
            R.QAM when commands is not null => await QAM(data, commands),
            R.Merchandiser when commands is not null => await Merchandiser(data, commands),
            R.QA when commands is not null => await QA(data, commands),
            R.CategoryHead or R.AssociateCategoryHead or R.Buyer when commands is not null => await Buyer(roleKey, data, commands),
            R.Vendor when commands is not null => await Vendor(data, commands),
            R.Administrator => await Administrator(principal, data, withPps: true),
            R.Admin when R.HasModule(principal, R.ModuleUserManagement) => await Administrator(principal, data, withPps: false),
            R.QC or R.View => await Pps(roleKey, data),
            R.ASN or R.BFT => await Asn(roleKey, data),
            _ => NoLists(roleKey),
        };
    }

    // ---------------------------------------------------------------- inspection roles

    private static async Task<DashboardDefinition> QAAdmin(DashboardDataService d, InspectionCommands c)
    {
        var snapshot = d.Snapshot(c);
        var queue = d.QamReceivedQueue();
        var audits = d.Audits();
        await Task.WhenAll(snapshot, queue, audits);
        var s = snapshot.Result;

        return new("QA admin dashboard", "Inspection requests in your regions, reports and vendor audits.",
            [new("Received requests", "/InspectionList", I.FactCheck), new("Bulk download", "/bulk-download", I.Download, false)],
            [WaitingForInspector(queue.Result), Count("Ongoing today", s.Ongoing, "Inspection date is today", "blue", I.PlayCircle),
             Count("Pending", s.Pending, "Date passed, report not done (30 days)", "amber", I.Schedule), PassRate(s)],
            AuditTable(audits.Result),
            Pipeline(s));
    }

    private static async Task<DashboardDefinition> QAM(DashboardDataService d, InspectionCommands c)
    {
        var snapshot = d.Snapshot(c);
        var queue = d.QamReceivedQueue();
        await Task.WhenAll(snapshot, queue);
        var s = snapshot.Result;

        return new("QA manager dashboard", "Requests to assign in your regions, today's inspections and pending reports.",
            [new("Received requests", "/InspectionList", I.FactCheck), new("Pending", "/PendingInspectionListNew", I.Schedule, false)],
            [WaitingForInspector(queue.Result), Count("Ongoing today", s.Ongoing, "Inspection date is today", "blue", I.PlayCircle),
             Count("Pending", s.Pending, "Date passed, report not done (30 days)", "amber", I.Schedule), PassRate(s)],
            InspectionTable("Today's inspections", "/OngoingInspections", s.Ongoing, showVendor: true, "No inspections are planned for today."),
            ReceivedByDate(queue.Result));
    }

    private static async Task<DashboardDefinition> Merchandiser(DashboardDataService d, InspectionCommands c)
    {
        var s = await d.Snapshot(c);
        return new("Merchandiser dashboard", "Inspection requests, today's inspections and the latest reports.",
            [new("All inspections", "/AllRecPenOngInspections", I.FactCheck), new("Reports", "/InspectionsReportNew", I.Description, false)],
            [Count("Received", s.Received, "Inspection date still ahead", "pink", I.Inbox), Count("Ongoing today", s.Ongoing, "Inspection date is today", "blue", I.PlayCircle),
             Count("Pending", s.Pending, "Date passed, report not done (30 days)", "amber", I.Schedule), PassRate(s)],
            InspectionTable("Today's inspections", "/OngoingInspections", s.Ongoing, showVendor: true, "No inspections are planned for today."),
            Pipeline(s));
    }

    private static async Task<DashboardDefinition> Buyer(string roleKey, DashboardDataService d, InspectionCommands c)
    {
        var s = await d.Snapshot(c);
        var title = roleKey switch
        {
            R.CategoryHead => "Category head dashboard",
            R.AssociateCategoryHead => "Associate category head dashboard",
            _ => "Buyer dashboard",
        };
        return new(title, "Inspections of your POs and your team's: what is coming, what is late and how the reports came out.",
            [new("All inspections", "/AllRecPenOngInspections", I.FactCheck), new("Reports", "/InspectionsReportNew", I.Description, false)],
            [Count("Submitted", s.Received, "Inspection date still ahead", "pink", I.Inbox), Count("Ongoing today", s.Ongoing, "Inspection date is today", "blue", I.PlayCircle),
             Count("Pending", s.Pending, "Date passed, report not done (30 days)", "amber", I.Schedule), PassRate(s)],
            ReportTable(s.Reports, showVendor: true),
            Pipeline(s));
    }

    private static async Task<DashboardDefinition> Vendor(DashboardDataService d, InspectionCommands c)
    {
        var s = await d.Snapshot(c);
        return new("Vendor dashboard", "Your inspection requests and the results of your inspections.",
            [new("All inspections", "/AllRecPenOngInspections", I.FactCheck), new("Reports", "/InspectionsReportNew", I.Description, false)],
            [Count("Upcoming inspections", s.Received, "Inspection date still ahead", "pink", I.Event), Count("Inspections today", s.Ongoing, "Keep the goods ready", "blue", I.PlayCircle),
             Count("Pending", s.Pending, "Date passed, report not done (30 days)", "amber", I.Schedule), PassRate(s)],
            ReportTable(s.Reports, showVendor: false),
            Pipeline(s));
    }

    private static async Task<DashboardDefinition> QA(DashboardDataService d, InspectionCommands c)
    {
        var s = await d.Snapshot(c);
        var failedNote = s.Reports.Ok ? $"Of {N(s.Reports.Total)} reports, last 30 days" : "Last 30 days";
        return new("QA dashboard", "Your inspections today and the reports still to submit.",
            [new("Ongoing inspections", "/OngoingInspections", I.PlayCircle), new("Pending", "/PendingInspectionListNew", I.Schedule, false)],
            [Count("Today's inspections", s.Ongoing, "Assigned to you", "blue", I.CalendarMonth),
             Count("Pending reports", s.Pending, "Date passed, report not done (30 days)", "amber", I.Description),
             Count("Reports submitted", s.Reports, "Last 30 days", "green", I.TaskAlt),
             Count("Failed", s.Failed, failedNote, "red", I.ReportProblem)],
            InspectionTable("Today's inspections", "/OngoingInspections", s.Ongoing, showVendor: true, "No inspections are assigned to you for today."),
            new("Reports waiting for you", "/PendingInspectionListNew", SideKind.List,
                s.Pending.Rows.OrderBy(r => ParseDate(DateOfInspection(r)) ?? DateTime.MaxValue).Select(r => new SideItem(Text(r.VENDOR), $"PO {Text(r.PO_NUMBER)} · {Text(r.CATEGORY)} · {ShortDate(DateOfInspection(r))}", "Overdue")).ToList(),
                Hint: s.Pending.Ok ? (s.Pending.Total == 0 ? "No reports are pending." : null) : NotLoaded));
    }

    // ---------------------------------------------------------------- other roles

    private static async Task<DashboardDefinition> Administrator(ClaimsPrincipal principal, DashboardDataService d, bool withPps)
    {
        var usersModule = R.HasModule(principal, R.ModuleUserManagement);
        var pps = withPps ? d.Pps() : Task.FromResult<List<PpsRequest>?>(null);
        var users = usersModule ? d.Users() : Task.FromResult<List<UserDetails>?>(null);
        var vendors = usersModule ? d.Vendors() : Task.FromResult<List<VendorModel>?>(null);
        await Task.WhenAll(pps, users, vendors);

        if (!usersModule)
            return PpsDefinition("Administrator dashboard", "PPS requests.", pps.Result);

        var u = users.Result;
        var v = vendors.Result;
        var monthStart = new DateTime(DateTime.Today.Year, DateTime.Today.Month, 1);
        var activeUsers = u?.Count(x => x.Emp_Status && !x.Is_Resign);
        var inactiveUsers = u?.Count(x => !x.Emp_Status || x.Is_Resign);
        var activeVendors = v?.Count(x => x.IS_ACTIVE);
        var newVendors = v?.Count(x => ParseDate(x.CREATED_DATE) >= monthStart);
        var ppsNew = pps.Result?.Count(x => x.STATUS_ID == 1);

        var recentVendors = (v ?? []).OrderByDescending(x => ParseDate(x.CREATED_DATE) ?? DateTime.MinValue).Take(5)
            .Select(x => new[] { Text(x.VENDOR_CODE), Text(x.VENDOR_NAME), ShortDate(x.CREATED_DATE), ShortDate(x.LAST_LOGIN_DATE, "Never"), x.IS_ACTIVE ? "Active" : "Inactive" })
            .ToArray();
        var byRole = (u ?? []).Where(x => x.Emp_Status && !x.Is_Resign)
            .GroupBy(x => string.IsNullOrWhiteSpace(x.Role_Name) ? "No role" : x.Role_Name!.Trim())
            .OrderByDescending(g => g.Count()).Take(8)
            .Select(g => new SideItem(g.Key, Value: g.Count())).ToList();

        var lastKpi = withPps
            ? new Kpi("New PPS requests", N(ppsNew), pps.Result is null ? NotLoaded : $"{N(pps.Result.Count)} requests in total", "pink", I.Checkroom)
            : new Kpi("Inactive vendors", N(v?.Count(x => !x.IS_ACTIVE)), v is null ? NotLoaded : "Cannot sign in", "amber", I.Block);

        return new(withPps ? "Administrator dashboard" : "Admin dashboard", withPps ? "Users, vendors and PPS requests." : "Users and vendors.",
            [new("Users", "/User-Master", I.ManageAccounts), new("Vendors", "/Vendor-Master", I.Storefront, false)],
            [new("Active users", N(activeUsers), u is null ? NotLoaded : $"{N(u.Count)} users in total", "blue", I.People),
             new("Resigned or inactive users", N(inactiveUsers), u is null ? NotLoaded : "Check that their access is removed", "red", I.PersonOff),
             new("Active vendors", N(activeVendors), v is null ? NotLoaded : $"{N(newVendors)} added this month", "green", I.Storefront),
             lastKpi],
            new("Vendors added recently", "/Vendor-Master", ["Code", "Vendor", "Added", "Last sign-in", "Status"], recentVendors,
                v is null ? NotLoaded + " the vendors." : "No vendors yet."),
            new("Active users by role", "/User-Master", SideKind.Bars, byRole,
                Hint: u is null ? NotLoaded + " the users." : byRole.Count == 0 ? "No active users." : "Users per primary role."));
    }

    private static async Task<DashboardDefinition> Pps(string roleKey, DashboardDataService d)
    {
        var title = roleKey == R.QC ? "QC dashboard" : "PPS dashboard";
        return PpsDefinition(title, "PPS (pre-production sample) requests and where they stand.", await d.Pps());
    }

    private static DashboardDefinition PpsDefinition(string title, string subtitle, List<PpsRequest>? pps)
    {
        int? Status(int id) => pps?.Count(x => x.STATUS_ID == id);
        var rows = (pps ?? []).OrderByDescending(x => x.Created_At).Take(5)
            .Select(x => new[] { x.Request_Id.ToString(In), Text(x.Generic_Article ?? x.Title), Text(x.Vendor_Name), x.Created_At.ToString("dd MMM yyyy", In), Text(x.Status) })
            .ToArray();
        var byStatus = (pps ?? []).GroupBy(x => string.IsNullOrWhiteSpace(x.Status) ? "Unknown" : x.Status.Trim())
            .OrderByDescending(g => g.Count())
            .Select(g => new SideItem(g.Key, Value: g.Count())).ToList();
        var note = pps is null ? NotLoaded : null;

        return new(title, subtitle,
            [new("PPS requests", "/pps-list", I.Checkroom)],
            [new("PPS requests", N(pps?.Count), note ?? "All requests", "blue", I.Checkroom),
             new("New", N(Status(1)), note ?? "Waiting to be accepted", "pink", I.Inbox),
             new("Passed", N(Status(4)), note ?? "Sample approved", "green", I.TaskAlt),
             new("Failed or declined", N(pps is null ? null : Status(5) + Status(3)), note ?? "Sample failed or request declined", "red", I.ReportProblem)],
            new("Latest PPS requests", "/pps-list", ["Request", "Article", "Vendor", "Created", "Status"], rows,
                pps is null ? NotLoaded + " the PPS requests." : "No PPS requests yet."),
            new("PPS requests by status", "/pps-list", SideKind.Bars, byStatus,
                Hint: pps is null ? NotLoaded + " the PPS requests." : byStatus.Count == 0 ? "No PPS requests yet." : null));
    }

    private static async Task<DashboardDefinition> Asn(string roleKey, DashboardDataService d)
    {
        var pendingTask = d.Asn(completed: false);
        var doneTask = d.Asn(completed: true);
        await Task.WhenAll(pendingTask, doneTask);
        var pending = pendingTask.Result;
        var done = doneTask.Result;

        var rows = (pending ?? []).OrderBy(x => x.DateOfCreation).Take(5)
            .Select(x => new[] { Text(x.PoNumberWithLinkPo is { Length: > 0 } p ? p : x.PoNumber), Text(x.InspectionNumber), Text(x.VENDOR_NAME),
                                 x.RequestedQty.ToString("#,0.##", In), x.DateOfCreation.ToString("dd MMM yyyy", In), Text(x.Status, "Pending") })
            .ToArray();
        var recent = (done ?? []).OrderByDescending(x => x.DateOfCreation).Take(5)
            .Select(x => new SideItem(Text(x.AsnNumber), $"PO {Text(x.PoNumber)} · {Text(x.VENDOR_NAME)} · requested {x.DateOfCreation.ToString("dd MMM yyyy", In)}", "Generated"))
            .ToList();

        return new(roleKey == R.BFT ? "BFT dashboard" : "ASN dashboard", "ASN requests waiting for an ASN number, and the ASNs generated.",
            [new("ASN requests", "/AsnReqList", I.LocalShipping), new("ASN generated", "/AsnGenList", I.TaskAlt, false)],
            [new("Waiting for an ASN", N(pending?.Count), pending is null ? NotLoaded : "Open ASN requests", "pink", I.Inbox),
             new("Quantity waiting", pending is null ? "—" : pending.Sum(x => x.RequestedQty).ToString("#,0", In), pending is null ? NotLoaded : "Requested, not yet on an ASN", "amber", I.Inventory2),
             new("ASNs generated", N(done?.Count), done is null ? NotLoaded : "All requests with an ASN number", "green", I.TaskAlt)],
            new("Oldest ASN requests waiting", "/AsnReqList", ["PO", "Inspection", "Vendor", "Requested qty", "Requested on", "Status"], rows,
                pending is null ? NotLoaded + " the ASN requests." : "No ASN requests are waiting."),
            new("Latest ASNs generated", "/AsnGenList", SideKind.List, recent,
                Hint: done is null ? NotLoaded + " the generated ASNs." : recent.Count == 0 ? "No ASNs generated yet." : null));
    }

    private static DashboardDefinition NoLists(string roleKey) => new(
        "Welcome to QPS", "Your role has no lists to summarise here.",
        [], [], null, null,
        Notice: roleKey == HomeDashboards.NoRole
            ? "No QPS role is assigned to your account yet. Ask the QPS administrator to give you a role."
            : "Use the menu on the left for the pages you can open. If you need more, ask the QPS administrator.");

    // ---------------------------------------------------------------- parts

    private static Kpi Count(string label, InspectionPage page, string note, string tone, string icon) =>
        new(label, page.Ok ? N(page.Total) : "—", page.Ok ? note : NotLoaded, tone, icon);

    private static Kpi WaitingForInspector(ReceivedQueue? q) => q is null
        ? new("Waiting for an inspector", "—", NotLoaded, "pink", I.PersonSearch)
        : new("Waiting for an inspector", N(q.WithoutInspector), $"Of {N(q.Total)} received · {N(q.WithoutConfirmedDate)} without a confirmed date", "pink", I.PersonSearch);

    private static Kpi PassRate(InspectionSnapshot s)
    {
        if (!s.Reports.Ok) return new("Pass rate, 30 days", "—", NotLoaded, "green", I.TrendingUp);
        var (passed, failed, _, sampled) = s.Results;
        if (passed + failed == 0) return new("Pass rate, 30 days", "—", "No reports in the last 30 days", "green", I.TrendingUp);
        var rate = Math.Round(100.0 * passed / (passed + failed));
        var of = s.Reports.Total > sampled ? $" (latest {sampled})" : "";
        return new("Pass rate, 30 days", $"{rate}%", $"{N(passed)} passed · {N(failed)} failed{of}", rate >= 90 ? "green" : rate >= 75 ? "amber" : "red", I.TrendingUp);
    }

    private static DashSide Pipeline(InspectionSnapshot s)
    {
        var items = new List<SideItem>();
        void Add(string label, InspectionPage p) { if (p.Ok) items.Add(new(label, Value: p.Total!.Value)); }
        Add("Received", s.Received);
        Add("Ongoing today", s.Ongoing);
        Add("Pending", s.Pending);
        Add("Reports, 30 days", s.Reports);
        Add("Cancelled", s.Cancelled);
        var missing = new[] { s.Received, s.Ongoing, s.Pending, s.Reports, s.Cancelled }.Any(p => !p.Ok);
        return new("Inspection requests by status", "/AllRecPenOngInspections", SideKind.Bars, items,
            Hint: missing ? "Some figures could not be loaded." : "Open requests by inspection date; reports and cancellations of the last 30 days.");
    }

    private static DashSide ReceivedByDate(ReceivedQueue? q)
    {
        var items = (q?.Days ?? []).Select(x => new SideItem(x.Day.ToString("ddd dd MMM", In), Value: x.Count)).ToList();
        return new("Received requests by inspection date", "/InspectionList", SideKind.Bars, items,
            Hint: q is null ? NotLoaded + " the received requests."
                : items.Count == 0 ? "No received requests in your regions."
                : $"Next {items.Count} inspection dates in your regions. {N(q.WithoutInspector)} requests still need an inspector.");
    }

    private static DashTable InspectionTable(string title, string link, InspectionPage page, bool showVendor, string empty)
    {
        string[] columns = showVendor ? ["Inspection", "PO", "Vendor", "Category", "Inspector", "Status"] : ["Inspection", "PO", "Category", "Inspector", "Status"];
        var rows = page.Rows.Select(r => showVendor
                ? new[] { Text(r.INSPECTION_REPORT_NO), Text(r.PO_NUMBER_WITH_LINK_PO_NUMBER ?? r.PO_NUMBER), Text(r.VENDOR), Text(r.CATEGORY), Text(r.INSPECTOR, "Not assigned"), Text(r.INSP_REQ_STATUS ?? r.STATUS) }
                : new[] { Text(r.INSPECTION_REPORT_NO), Text(r.PO_NUMBER_WITH_LINK_PO_NUMBER ?? r.PO_NUMBER), Text(r.CATEGORY), Text(r.INSPECTOR, "Not assigned"), Text(r.INSP_REQ_STATUS ?? r.STATUS) })
            .ToArray();
        return new(title, link, columns, rows, page.Ok ? empty : NotLoaded + " this list.");
    }

    private static DashTable ReportTable(InspectionPage reports, bool showVendor)
    {
        string[] columns = showVendor ? ["Report", "PO", "Vendor", "Category", "Completed", "Result"] : ["Report", "PO", "Category", "Inspector", "Completed", "Result"];
        var rows = reports.Rows.OrderByDescending(r => ParseDate(r.DATE_OF_COMPLETION) ?? DateTime.MinValue).Take(5).Select(r => showVendor
                ? new[] { Text(r.INSPECTION_REPORT_NO), Text(r.PO_NUMBER_WITH_LINK_PO_NUMBER ?? r.PO_NUMBER), Text(r.VENDOR), Text(r.CATEGORY), ShortDate(r.DATE_OF_COMPLETION), Result(r) }
                : new[] { Text(r.INSPECTION_REPORT_NO), Text(r.PO_NUMBER_WITH_LINK_PO_NUMBER ?? r.PO_NUMBER), Text(r.CATEGORY), Text(r.INSPECTOR), ShortDate(r.DATE_OF_COMPLETION), Result(r) })
            .ToArray();
        return new("Latest inspection reports", "/InspectionsReportNew", columns, rows,
            reports.Ok ? "No reports in the last 30 days." : NotLoaded + " the reports.");
    }

    private static DashTable AuditTable(List<FactoryAuditRequestDto>? audits)
    {
        var waiting = (audits ?? []).Where(a => string.Equals(a.REQ_STATUS, "SUBMITTED", StringComparison.OrdinalIgnoreCase))
            .OrderBy(a => a.AUDIT_DATE).ToList();
        var rows = waiting.Take(5)
            .Select(a => new[] { a.AUDIT_REQ_ID.ToString(In), Text(a.VENDOR_NAME), Text(a.CATEGORY), a.AUDIT_DATE == default ? "—" : a.AUDIT_DATE.ToString("dd MMM yyyy", In), "Awaiting review" })
            .ToArray();
        var title = audits is null ? "Vendor audit requests waiting for review" : $"Vendor audit requests waiting for review ({N(waiting.Count)})";
        return new(title, "/NewAuditRequests", ["Request", "Vendor", "Category", "Audit date", "Status"], rows,
            audits is null ? NotLoaded + " the audit requests." : "No audit requests are waiting for review.");
    }

    private static string Result(INSPECTION_REQUEST_LIST_MODEL r) =>
        r.STATUS_CODE == 10 || r.INSPECTION_RESULT == 4 ? "Abortive" : r.INSPECTION_RESULT == 1 ? "Passed" : r.INSPECTION_RESULT == 2 ? "Failed" : Text(r.INSP_RESULT);

    private static string DateOfInspection(INSPECTION_REQUEST_LIST_MODEL r) =>
        string.IsNullOrWhiteSpace(r.QA_ASSIGNED_DOI) ? r.DATE_OF_INSPECTION : r.QA_ASSIGNED_DOI!;

    private static string N(int? value) => value is null ? "—" : value.Value.ToString("#,0", In);

    private static string Text(string? value, string empty = "—") => string.IsNullOrWhiteSpace(value) ? empty : value.Trim();

    private static DateTime? ParseDate(string? value) =>
        DateTime.TryParse(value, In, DateTimeStyles.AllowWhiteSpaces, out var d) ? d
        : DateTime.TryParse(value, CultureInfo.InvariantCulture, DateTimeStyles.AllowWhiteSpaces, out d) ? d
        : null;

    private static string ShortDate(string? value, string empty = "—") =>
        string.IsNullOrWhiteSpace(value) ? empty : ParseDate(value)?.ToString("dd MMM yyyy", In) ?? value.Trim();
}

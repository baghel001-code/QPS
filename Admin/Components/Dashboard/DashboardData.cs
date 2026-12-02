using Application.Interfaces.V1;
using Application.Interfaces.V1.User;
using Domain.Entities.Base;
using Domain.Entities.Common;
using Domain.Entities.Modals;
using Domain.Entities.Request;
using Domain.Entities.Response;

namespace Admin.Components.Dashboard;

/// <summary>Which inspection lists a user sees, by the same rule the list pages use (InspectionListPageBase).</summary>
public sealed record InspectionCommands(string Group, string List, string Report, string? Cancelled, string? Failed)
{
    public static readonly InspectionCommands Admin = new("Admin", "GET_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS", "GET_REPORT_INSPECTIONS", "GET_ALL_CANCEL_INSPECTIONS", null);
    public static readonly InspectionCommands Buyer = new("Buyer", "GET_BUYER_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS", "GET_REPORT_INSPECTIONS_BUYER_WISE", "GET_BUYER_WISE_CANCEL_INSPECTIONS", null);
    public static readonly InspectionCommands Vendor = new("Vendor", "GET_VENDOR_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS", "GET_REPORT_INSPECTIONS_VENDOR_WISE", "GET_VENDOR_WISE_CANCEL_INSPECTIONS", null);
    public static readonly InspectionCommands QA = new("QA", "GET_QA_WISE_INSPECTIONS_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS", "GET_REPORT_INSPECTIONS_INSPECTOR_WISE", null, "GET_INSPECTOR_WISE_FAILED_INSPECTIONS_REPORT");

    public bool IsQA => Group == "QA";

    public static InspectionCommands? For(ICurrentUserService u) =>
        (u.IsQAM || u.IsQAAdmin || u.IsMerchandiser) ? Admin :
        (u.IsBuyer || u.IsACH || u.IsCH) ? Buyer :
        u.IsQA ? QA :
        u.IsVendor ? Vendor :
        null;
}

/// <summary>A page of an inspection list with its total. Total is null when the list could not be loaded.</summary>
public sealed record InspectionPage(int? Total, IReadOnlyList<INSPECTION_REQUEST_LIST_MODEL> Rows)
{
    public static readonly InspectionPage Failed = new(null, []);
    public bool Ok => Total is not null;
}

/// <summary>Inspection figures for the home dashboards, with the same filters (and default dates) as the list pages,
/// so a number on the dashboard equals the count on the page it links to.</summary>
public sealed record InspectionSnapshot(
    InspectionPage Received,   // inspection date after today            (/InspectionList)
    InspectionPage Ongoing,    // inspection date today                   (/OngoingInspections)
    InspectionPage Pending,    // date passed, report not done, last 30 d (/PendingInspectionListNew)
    InspectionPage Reports,    // reports completed in the last 30 days   (/InspectionsReportNew)
    InspectionPage Cancelled,  // cancelled, inspection date in range     (/CanceledInspections)
    InspectionPage Failed)     // QA: failed reports, last 30 days        (/FailedInspections)
{
    /// <summary>Pass / fail among the loaded report rows (up to ReportSample, newest first).</summary>
    public (int Passed, int Failed, int Abortive, int Sampled) Results =>
        (Reports.Rows.Count(r => r.STATUS_CODE != 10 && r.INSPECTION_RESULT == 1),
         Reports.Rows.Count(r => r.STATUS_CODE != 10 && r.INSPECTION_RESULT == 2),
         Reports.Rows.Count(r => r.STATUS_CODE == 10 || r.INSPECTION_RESULT == 4),
         Reports.Rows.Count);
}

/// <summary>QA manager / QA admin: received requests (date after today) in the user's regions, as on the date cards of /InspectionList.</summary>
public sealed record ReceivedQueue(int Total, int WithoutInspector, int WithoutConfirmedDate, IReadOnlyList<(DateTime Day, int Count, int WithoutInspector)> Days);

/// <summary>
/// Loads the data for the home dashboards through the API (IAPICall), the same calls the list pages make.
/// Every method catches its own errors and returns null / a failed page, so one failing source leaves the rest
/// of the dashboard working; the dashboard shows "—" for what did not load.
/// </summary>
public sealed class DashboardDataService(IAPICall api, ICurrentUserService user, ILogger<DashboardDataService> log)
{
    public const int ReportSample = 200;

    public async Task<InspectionPage> Inspections(string cmd, string subType, int pageSize)
    {
        try
        {
            // FromDate / ToDate keep the class defaults (today-30 .. today+15), exactly as the list pages
            var filter = new InspectionSearchFilterMultiSelection
            {
                Cmd = cmd, SubType = subType, StrField = user.UserCode, RequestType = "VIEW",
                PageNumber = 1, PageSize = Math.Max(1, pageSize),
            };
            var res = await api.CallingAPI<ReceivedPendingOngoingInspections, InspectionSearchFilterMultiSelection>(AllApiNames.PENDING_RECEIVED_ONGOING_INSPECTIONS, filter);
            if (res is null || res.responseCode != 0)
            {
                log.LogWarning("Dashboard: {Cmd}/{SubType} failed: {Message}", cmd, subType, res?.responseMessage);
                return InspectionPage.Failed;
            }
            var rows = res.InspectionList ?? [];
            return new(rows.Count == 0 ? 0 : res.TotalRows, rows);
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Dashboard: {Cmd}/{SubType} failed", cmd, subType);
            return InspectionPage.Failed;
        }
    }

    public async Task<InspectionSnapshot> Snapshot(InspectionCommands c, int tableRows = 5)
    {
        var none = Task.FromResult(new InspectionPage(null, []));
        var received = c.IsQA ? none : Inspections(c.List, "RECEIVED", tableRows);
        var ongoing = Inspections(c.List, "ONGOING", tableRows);
        var pending = Inspections(c.List, "PENDING", tableRows);
        var reports = Inspections(c.Report, "ALL", ReportSample);
        var cancelled = c.Cancelled is null ? none : Inspections(c.Cancelled, "ALL", 1);
        var failed = c.Failed is null ? none : Inspections(c.Failed, "ALL", tableRows);
        await Task.WhenAll(received, ongoing, pending, reports, cancelled, failed);
        return new(received.Result, ongoing.Result, pending.Result, reports.Result, cancelled.Result, failed.Result);
    }

    public async Task<ReceivedQueue?> QamReceivedQueue()
    {
        try
        {
            var req = new SelectListReq { Id = 0, StrField = user.UserCode, Cmd = "QA_DASHBOARD" };
            var res = await api.CallingAPI<DashboardModelResponse, SelectListReq>(AllApiNames.GET_DASHBOARD_DATA, req);
            if (res is null || res.responseCode != 0) return null;
            var rows = (res.ListofInspections ?? [])
                .Where(r => user.QAMAdminRegions.Contains(r.REGION_ID.ToString()))
                .ToList();
            var days = rows.GroupBy(r => r.DOI.Date).OrderBy(g => g.Key).Take(7)
                .Select(g => (g.Key, g.Count(), g.Count(r => !r.IS_INSPECTOR_ASSIGNED))).ToList();
            return new(rows.Count, rows.Count(r => !r.IS_INSPECTOR_ASSIGNED), rows.Count(r => !r.IS_DATE_ASSIGNED_BY_QA), days);
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Dashboard: QA_DASHBOARD failed");
            return null;
        }
    }

    public async Task<List<PpsRequest>?> Pps()
    {
        try
        {
            var req = new SelectListReq { Id = 0, Cmd = CmdNames.Get_All_PPSRequest, ResponseType = "PpsRequest" };
            return await api.CallingAPI<List<PpsRequest>, SelectListReq>(AllApiNames.SELECT_ALL_PPSREQUEST, req) ?? [];
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Dashboard: PPS requests failed");
            return null;
        }
    }

    public async Task<List<AsnSummaryFlatRow>?> Asn(bool completed)
    {
        try
        {
            var req = new ASNRequest_PendingComplete
            {
                CMD = completed ? "GET_COMPLETED" : "GET_PENDING",
                UserType = user.RoleTypeCode, UserCode = user.UserCode, UserId = user.UserId,
            };
            var res = await api.CallingAPI<PendingASNList, ASNRequest_PendingComplete>(AllApiNames.GET_PENDING_ASN_REQUEST!, req);
            return res?.asnSummaryFlatRows ?? [];
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Dashboard: ASN list failed");
            return null;
        }
    }

    public async Task<List<FactoryAuditRequestDto>?> Audits()
    {
        try
        {
            var req = new FactoryAuditListRequest { PAGE_NUMBER = 1, PAGE_SIZE = 500 };
            var res = await api.CallingAPI<GetFactoryAuditListResponse, FactoryAuditListRequest>(AllApiNames.GET_ALL_AUDIT_REQUEST, req);
            return Ok(res) ? res.ITEMS ?? [] : null;
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Dashboard: audit requests failed");
            return null;
        }
    }

    public async Task<List<UserDetails>?> Users()
    {
        try
        {
            var req = new SelectListReq { Id = 0, Cmd = CmdNames.Get_All_Users };
            var res = await api.CallingAPI<GetAllUsersRes, SelectListReq>(AllApiNames.GET_ALL_USERS, req);
            return Ok(res) ? res.UserDetailsList ?? [] : null;
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Dashboard: users failed");
            return null;
        }
    }

    public async Task<List<VendorModel>?> Vendors()
    {
        try
        {
            var req = new SelectListReq { Id = 0, Cmd = CmdNames.Get_All_Vendors };
            var res = await api.CallingAPI<GetAllVendors, SelectListReq>(AllApiNames.GET_ALL_VENDORS, req);
            return Ok(res) ? res.VendorsList ?? [] : null;
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Dashboard: vendors failed");
            return null;
        }
    }

    private static bool Ok(BaseResponse? res) => res is not null && res.responseCode == 0;
}

using System.Security.Claims;
using Admin.Auth;
using Admin.Components.Dashboard;
using Application.Interfaces.V1;
using Application.Interfaces.V1.User;
using Domain.Entities.Common;
using Domain.Entities.Modals;
using Domain.Entities.Request;
using Domain.Entities.Response;
using Microsoft.Extensions.Logging.Abstractions;

namespace QPS.Tests.Platform
{
    /// <summary>The home dashboards (LiveDashboards): the same commands as the list pages, real figures, "—" for what fails.</summary>
    public class LiveDashboardTests
    {
        [Theory]
        [InlineData(nameof(FakeUser.IsQAM), "Admin")]
        [InlineData(nameof(FakeUser.IsQAAdmin), "Admin")]
        [InlineData(nameof(FakeUser.IsMerchandiser), "Admin")]
        [InlineData(nameof(FakeUser.IsBuyer), "Buyer")]
        [InlineData(nameof(FakeUser.IsCH), "Buyer")]
        [InlineData(nameof(FakeUser.IsACH), "Buyer")]
        [InlineData(nameof(FakeUser.IsQA), "QA")]
        [InlineData(nameof(FakeUser.IsVendor), "Vendor")]
        [InlineData(nameof(FakeUser.IsQC), null)]
        [InlineData(nameof(FakeUser.IsASN), null)]
        public void Roles_use_the_inspection_commands_of_their_list_pages(string flag, string? group)
        {
            Assert.Equal(group, InspectionCommands.For(FakeUser.With(flag))?.Group);
        }

        [Fact]
        public async Task QA_dashboard_counts_come_from_the_QA_lists_with_the_list_page_dates()
        {
            var api = new FakeApi();
            api.Counts[("GET_QA_WISE_INSPECTIONS_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS", "ONGOING")] = 4;
            api.Counts[("GET_QA_WISE_INSPECTIONS_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS", "PENDING")] = 7;
            api.Counts[("GET_REPORT_INSPECTIONS_INSPECTOR_WISE", "ALL")] = 30;
            api.Counts[("GET_INSPECTOR_WISE_FAILED_INSPECTIONS_REPORT", "ALL")] = 2;
            var user = FakeUser.With(nameof(FakeUser.IsQA));

            var d = await Build(QpsRoles.QA, user, api);

            Assert.Equal(["4", "7", "30", "2"], d.Kpis.Select(k => k.Value));
            Assert.Equal("Of 30 reports, last 30 days", d.Kpis[3].Note);
            Assert.All(api.Searches, s =>
            {
                Assert.Equal(user.UserCode, s.StrField);
                Assert.Equal(DateTime.Today.AddDays(-30), s.FromDate);   // same defaults as the list pages
                Assert.Equal(DateTime.Today.AddDays(15), s.ToDate);
            });
            Assert.DoesNotContain(api.Searches, s => s.SubType == "RECEIVED");   // QA has no Received list
        }

        [Fact]
        public async Task A_list_that_fails_shows_a_dash_and_the_rest_still_loads()
        {
            var api = new FakeApi { FailSubType = "ONGOING" };
            api.Counts[("GET_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS", "RECEIVED")] = 9;

            var d = await Build(QpsRoles.Merchandiser, FakeUser.With(nameof(FakeUser.IsMerchandiser)), api);

            Assert.Equal("9", d.Kpis[0].Value);
            Assert.Equal("—", d.Kpis[1].Value);
            Assert.Equal("Could not load", d.Kpis[1].Note);
            Assert.StartsWith("Could not load", d.Table!.Empty);
            Assert.Equal("Some figures could not be loaded.", d.Side!.Hint);
        }

        [Fact]
        public async Task Pass_rate_counts_passed_and_failed_reports_and_leaves_out_abortive_ones()
        {
            var api = new FakeApi();
            api.Counts[("GET_REPORT_INSPECTIONS_VENDOR_WISE", "ALL")] = 4;
            api.ReportRows =
            [
                new() { INSPECTION_RESULT = 1, STATUS_CODE = 7, DATE_OF_COMPLETION = "01 Dec, 2026 10:00:00 AM" },
                new() { INSPECTION_RESULT = 1, STATUS_CODE = 7, DATE_OF_COMPLETION = "28 Nov, 2026 10:00:00 AM" },
                new() { INSPECTION_RESULT = 2, STATUS_CODE = 7, DATE_OF_COMPLETION = "30 Nov, 2026 10:00:00 AM" },
                new() { INSPECTION_RESULT = 4, STATUS_CODE = 10, DATE_OF_COMPLETION = "29 Nov, 2026 10:00:00 AM" },
            ];

            var d = await Build(QpsRoles.Vendor, FakeUser.With(nameof(FakeUser.IsVendor)), api);

            var pass = d.Kpis.Single(k => k.Label.StartsWith("Pass rate"));
            Assert.Equal("67%", pass.Value);
            Assert.Equal("2 passed · 1 failed", pass.Note);
            Assert.Equal(["Passed", "Failed", "Abortive", "Passed"], d.Table!.Rows.Select(r => r[^1]));   // newest first
        }

        [Fact]
        public async Task A_role_without_lists_gets_a_notice_instead_of_figures()
        {
            var d = await Build(QpsRoles.CM, FakeUser.With(nameof(FakeUser.IsCM)), new FakeApi());

            Assert.Empty(d.Kpis);
            Assert.Null(d.Table);
            Assert.Null(d.Side);
            Assert.NotNull(d.Notice);
        }

        [Fact]
        public async Task Administrator_without_the_user_module_sees_only_PPS()
        {
            var api = new FakeApi();
            var d = await Build(QpsRoles.Administrator, FakeUser.With(nameof(FakeUser.IsAdminstrator)), api);

            Assert.Equal("Latest PPS requests", d.Table!.Title);
            Assert.DoesNotContain(api.Calls, t => t == typeof(GetAllUsersRes) || t == typeof(GetAllVendors));
        }

        private static Task<DashboardDefinition> Build(string role, FakeUser user, FakeApi api, params Claim[] claims) =>
            LiveDashboards.Build(role, new ClaimsPrincipal(new ClaimsIdentity(claims, "test")), user,
                new DashboardDataService(api, user, NullLogger<DashboardDataService>.Instance));

        /// <summary>QPSApi stand-in: inspection searches answer with Counts[(cmd, subtype)]; everything else is empty.</summary>
        private sealed class FakeApi : IAPICall
        {
            public Dictionary<(string Cmd, string SubType), int> Counts { get; } = new();
            public List<INSPECTION_REQUEST_LIST_MODEL> ReportRows { get; set; } = [];
            public string? FailSubType { get; init; }
            public List<InspectionSearchFilterMultiSelection> Searches { get; } = [];
            public List<Type> Calls { get; } = [];

            public Task<RepT> CallingAPI<RepT, ReqT>(string ApiName, ReqT requestBody)
            {
                lock (Calls) Calls.Add(typeof(RepT));
                object res = requestBody switch
                {
                    InspectionSearchFilterMultiSelection f => Search(f),
                    _ when typeof(RepT) == typeof(List<PpsRequest>) => new List<PpsRequest>(),
                    _ => Activator.CreateInstance<RepT>()!,
                };
                return Task.FromResult((RepT)res);
            }

            private ReceivedPendingOngoingInspections Search(InspectionSearchFilterMultiSelection f)
            {
                lock (Searches) Searches.Add(f);
                if (f.SubType == FailSubType) throw new HttpRequestException("API down");
                var total = Counts.GetValueOrDefault((f.Cmd!, f.SubType));
                var rows = f.Cmd!.StartsWith("GET_REPORT") && ReportRows.Count > 0
                    ? ReportRows
                    : Enumerable.Range(0, Math.Min(total, f.PageSize)).Select(_ => new INSPECTION_REQUEST_LIST_MODEL()).ToList();
                return new ReceivedPendingOngoingInspections { InspectionList = rows, TotalRows = total };
            }

            public Task<RepT> CallingSAPAPI<RepT, ReqT>(ReqT requestBody, ApiData apiData) => throw new NotSupportedException();
            public Task<RepT> CallingGSTAPI<RepT, ReqT>(ReqT requestBody, ApiData apiData) => throw new NotSupportedException();
        }

        public sealed class FakeUser : ICurrentUserService
        {
            public static FakeUser With(string flag)
            {
                var u = new FakeUser();
                typeof(FakeUser).GetProperty(flag)!.SetValue(u, true);
                return u;
            }

            public int UserId { get; set; } = 7;
            public string UserCode { get; set; } = "E7777";
            public string UserName { get; set; } = "Test User";
            public string Email { get; set; } = "";
            public string MobileNo { get; set; } = "";
            public List<string> QAMAdminRegions { get; set; } = ["1"];
            public bool IsVendor { get; set; }
            public bool IsBuyer { get; set; }
            public bool IsQC { get; set; }
            public bool IsView { get; set; }
            public bool IsAdmin { get; set; }
            public bool IsQAM { get; set; }
            public bool IsQA { get; set; }
            public bool IsQAAdmin { get; set; }
            public bool IsACH { get; set; }
            public bool IsCH { get; set; }
            public bool IsMerchandiser { get; set; }
            public bool IsBFT { get; set; }
            public bool IsASN { get; set; }
            public bool IsAdminstrator { get; set; }
            public bool IsCM { get; set; }
            public string RoleTypeCode => "Test";
            public Task<CurrentUserResult> EnsureInitialized() => throw new NotSupportedException();
            public Task Logout() => Task.CompletedTask;
            public string? ConsumeLoginNotice() => null;
        }
    }
}

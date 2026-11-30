using System.Data;
using Application.Interfaces.V1.Asn;
using Dapper;
using System.Data.SqlClient;
#pragma warning disable CS0618 // the fixture uses System.Data.SqlClient

namespace QPS.Tests.Database
{
    /// <summary>
    /// The stored-procedure fixes of Database/migrations/2026-11-30-review-bug-fixes.sql.
    /// Every test makes its own PO / request so it does not depend on (or change) the shared seed rows.
    /// </summary>
    [Collection(QpsDatabaseCollection.Name)]
    public class ReviewBugFixTests(QpsDatabaseFixture db)
    {
        private static int _po = 7000;

        /// <summary>A new PO (TOTAL_QTY) with one inspection request (offered, status). Returns (POID, INSP_ID).</summary>
        private static (int PoId, long InspId) NewRequest(SqlConnection c, int totalQty, int offered, int status)
        {
            var poNumber = "47" + Interlocked.Increment(ref _po).ToString("00000000");
            var poId = c.ExecuteScalar<int>(@"
                INSERT INTO POHEADER (PO_NUMBER, VENDOR_CODE, VENDOR_NAME, FABRIC, COLOR, TOTAL_QTY, CREATED_ON, CREATED_BY, APPARELS, CATEGORY,
                                      BUYER_NAME, BUYER_ID, MC, MC_TEXT, MRP, BRAND_ID, FIT)
                VALUES (@poNumber, 'V0001', 'Acme Textiles', 'Cotton', 'Blue', @totalQty, GETDATE(), 1, 'Apparel', 'Mens Shirts',
                        'Karan Buyer', 'E1004', 'MC101', 'Mens Casual Shirt', 799.00, 'BRAND-A', 'Slim');
                SELECT CAST(SCOPE_IDENTITY() AS INT);", new { poNumber, totalQty });
            var inspId = c.ExecuteScalar<long>(@"
                INSERT INTO INSPECTION_REQUESTS (POID, OFFERED_QTY, DATE_OF_INSPECTION, ADDRESS_ID, CREATED_ON, CREATED_BY, REGION_ID, QA_ASSIGNED_DOI,
                                                 INSPECTOR_EMP_CODE, IS_DATE_ASSIGNED_BY_QA, IS_INSPECTOR_ASSIGNED, STATUS_CODE, INSPECTION_TYPE_ID, IS_QC_AT_DC)
                VALUES (@poId, @offered, '2026-12-10', 1, GETDATE(), 1, 1, NULL, NULL, 0, 0, @status, 1, 0);
                SELECT CAST(SCOPE_IDENTITY() AS BIGINT);", new { poId, offered, status });
            return (poId, inspId);
        }

        private static (int Code, string Message) Exec(SqlConnection c, string proc, object args)
        {
            var p = new DynamicParameters(args);
            p.Add("@ERROR_CODE", dbType: DbType.Int32, direction: ParameterDirection.Output);
            p.Add("@ERROR_MESSAGE", dbType: DbType.String, size: 500, direction: ParameterDirection.Output);
            c.Execute(proc, p, commandType: CommandType.StoredProcedure);
            return (p.Get<int?>("@ERROR_CODE") ?? 0, p.Get<string?>("@ERROR_MESSAGE") ?? "");
        }

        private static decimal Offered(SqlConnection c, long inspId) =>
            c.ExecuteScalar<decimal>("SELECT OFFERED_QTY FROM INSPECTION_REQUESTS WHERE INSP_ID = @inspId", new { inspId });

        // ── quantity rules ─────────────────────────────────────────────────────────────

        [SqlServerFact]
        public void Inspector_can_change_the_offered_qty_up_to_110_percent_of_the_PO()
        {
            using var c = db.Open();
            var (_, insp) = NewRequest(c, totalQty: 1000, offered: 500, status: 5);

            Assert.Equal(0, Exec(c, "SP_CHANGE_OFFERED_QTY_BY_INSPECTOR", new { USER_ID = 2, INSP_ID = insp, OFFERED_QTY = 1100m }).Code);
            Assert.Equal(1100m, Offered(c, insp));

            var (code, msg) = Exec(c, "SP_CHANGE_OFFERED_QTY_BY_INSPECTOR", new { USER_ID = 2, INSP_ID = insp, OFFERED_QTY = 1101m });
            Assert.NotEqual(0, code);
            Assert.Contains("(1100)", msg);
            Assert.Equal(1100m, Offered(c, insp));
        }

        [SqlServerFact]
        public void Offered_qty_of_other_open_requests_on_the_PO_counts_against_the_limit()
        {
            using var c = db.Open();
            var (po, first) = NewRequest(c, totalQty: 1000, offered: 600, status: 5);
            var second = c.ExecuteScalar<long>(@"
                INSERT INTO INSPECTION_REQUESTS (POID, OFFERED_QTY, DATE_OF_INSPECTION, ADDRESS_ID, CREATED_ON, CREATED_BY, REGION_ID, STATUS_CODE, INSPECTION_TYPE_ID, IS_QC_AT_DC)
                VALUES (@po, 100, '2026-12-11', 1, GETDATE(), 1, 1, 1, 1, 0); SELECT CAST(SCOPE_IDENTITY() AS BIGINT);", new { po });

            var (code, msg) = Exec(c, "SP_CHANGE_OFFERED_QTY_BY_INSPECTOR", new { USER_ID = 2, INSP_ID = second, OFFERED_QTY = 501m });
            Assert.NotEqual(0, code);
            Assert.Contains("(500)", msg);

            // a cancelled request no longer holds quantity
            c.Execute("UPDATE INSPECTION_REQUESTS SET STATUS_CODE = 9 WHERE INSP_ID = @first", new { first });
            Assert.Equal(0, Exec(c, "SP_CHANGE_OFFERED_QTY_BY_INSPECTOR", new { USER_ID = 2, INSP_ID = second, OFFERED_QTY = 1100m }).Code);
        }

        [SqlServerFact]
        public void Assigning_a_date_without_a_quantity_keeps_the_offered_qty()
        {
            using var c = db.Open();
            var (_, insp) = NewRequest(c, totalQty: 1000, offered: 400, status: 1);

            var (code, msg) = Exec(c, "SP_DOI_ASSIGNED_BY_QA", new { USER_ID = 3, INSP_ID = insp, QA_ASSIGNED_DOI = new DateTime(2026, 12, 12), OFFERED_QTY = (decimal?)null });
            Assert.True(code == 0, msg);
            Assert.Equal(400m, Offered(c, insp));
            Assert.Equal(new DateTime(2026, 12, 12), c.ExecuteScalar<DateTime>("SELECT QA_ASSIGNED_DOI FROM INSPECTION_REQUESTS WHERE INSP_ID = @insp", new { insp }));
        }

        [SqlServerFact]
        public void Assigning_a_date_with_a_quantity_over_the_limit_is_refused()
        {
            using var c = db.Open();
            var (_, insp) = NewRequest(c, totalQty: 1000, offered: 400, status: 1);

            var (code, _) = Exec(c, "SP_DOI_ASSIGNED_BY_QA", new { USER_ID = 3, INSP_ID = insp, QA_ASSIGNED_DOI = new DateTime(2026, 12, 12), OFFERED_QTY = 1200m });
            Assert.NotEqual(0, code);
            Assert.Equal(400m, Offered(c, insp));
        }

        [SqlServerTheory]
        [InlineData(7)]
        [InlineData(9)]
        [InlineData(10)]
        public void A_closed_request_cannot_get_a_date_or_an_inspector(int closedStatus)
        {
            using var c = db.Open();
            var (_, insp) = NewRequest(c, totalQty: 1000, offered: 400, status: closedStatus);

            Assert.NotEqual(0, Exec(c, "SP_DOI_ASSIGNED_BY_QA", new { USER_ID = 3, INSP_ID = insp, QA_ASSIGNED_DOI = new DateTime(2026, 12, 12) }).Code);
            Assert.NotEqual(0, Exec(c, "SP_ASSIGNED_INSPECTOR", new { USER_ID = 3, INSP_ID = insp, INSPECTOR_EMP_CODE = "E1002" }).Code);
            Assert.Equal(closedStatus, c.ExecuteScalar<int>("SELECT STATUS_CODE FROM INSPECTION_REQUESTS WHERE INSP_ID = @insp", new { insp }));
        }

        [SqlServerFact]
        public void Assigning_an_inspector_gives_a_number_but_a_call_without_one_uses_no_number()
        {
            using var c = db.Open();
            var (_, insp) = NewRequest(c, totalQty: 1000, offered: 400, status: 3);
            string? Tracker() => c.ExecuteScalar<string?>("SELECT CAST(LASTNO AS VARCHAR(10)) FROM DF_NUMBERTRACKER WHERE YEARMONTH = FORMAT(GETDATE(), 'yyyyMM')");

            var before = Tracker();
            Assert.Equal(0, Exec(c, "SP_ASSIGNED_INSPECTOR", new { USER_ID = 3, INSP_ID = insp, INSPECTOR_EMP_CODE = (string?)null }).Code);
            Assert.Equal(before, Tracker());

            Assert.Equal(0, Exec(c, "SP_ASSIGNED_INSPECTOR", new { USER_ID = 3, INSP_ID = insp, INSPECTOR_EMP_CODE = "E1002" }).Code);
            var row = c.QuerySingle<(int STATUS_CODE, string INSPECTOR_EMP_CODE, string INSPECTION_NO)>(
                "SELECT STATUS_CODE, INSPECTOR_EMP_CODE, INSPECTION_NO FROM INSPECTION_REQUESTS WHERE INSP_ID = @insp", new { insp });
            Assert.Equal(5, row.STATUS_CODE);
            Assert.Equal("E1002", row.INSPECTOR_EMP_CODE);
            Assert.Equal(DateTime.Now.ToString("yyyyMM") + Tracker()!.PadLeft(4, '0'), row.INSPECTION_NO);
        }

        [SqlServerFact]
        public void The_inspection_search_without_a_command_returns_nothing_instead_of_failing()
        {
            using var c = db.Open();
            var p = new DynamicParameters(new { CMD = (string?)null, STRFIELD = "E1002" });
            p.Add("@TotalCount", dbType: DbType.Int32, direction: ParameterDirection.Output);
            var rows = c.Query("SP_SEARCH_INSPECTIONS", p, commandType: CommandType.StoredProcedure).ToList();   // threw: CMD NOT NULL in the debug log
            Assert.Empty(rows);
        }

        // ── ASN ────────────────────────────────────────────────────────────────────────

        [SqlServerFact]
        public async Task An_ASN_request_uses_the_completed_inspections_qty_and_is_read_back_by_id()
        {
            using var c = db.Open();
            var (_, insp) = NewRequest(c, totalQty: 1000, offered: 300, status: 7);
            // a completed inspection of 250 pieces: a copy of the seeded report, for this request
            var cols = string.Join(", ", c.Query<string>(@"SELECT QUOTENAME(name) FROM sys.columns WHERE object_id = OBJECT_ID('INSPECTIONS')
                AND is_identity = 0 AND is_computed = 0 AND name NOT IN ('INSPECTION_ID', 'OFFERED_QTY') ORDER BY column_id"));
            c.Execute($"INSERT INTO INSPECTIONS (INSPECTION_ID, OFFERED_QTY, {cols}) SELECT @insp, 250, {cols} FROM INSPECTIONS WHERE INSPECT_ID = 2", new { insp });

            var p = new DynamicParameters(new { CMD = "CREATE", INSP_ID = insp, SHIP_QTY = 99999, REQUESTED_QTY = 200, CREATED_BY = 4, PO_NET_VALUE = 1234.50m });
            p.Add("@ERROR_CODE", dbType: DbType.Int32, direction: ParameterDirection.Output);
            p.Add("@ERROR_MESSAGE", dbType: DbType.String, size: 500, direction: ParameterDirection.Output);
            var id = c.ExecuteScalar<long>("asn.POIR_ASN_Request_CRUD", p, commandType: CommandType.StoredProcedure);
            Assert.True((p.Get<int?>("@ERROR_CODE") ?? 0) == 0, p.Get<string>("@ERROR_MESSAGE"));

            // a second request may only take what is left of the real 250 (not of the 99999 the screen sent)
            Assert.NotEqual(0, Exec(c, "asn.POIR_ASN_Request_CRUD", new { CMD = "CREATE", INSP_ID = insp, SHIP_QTY = 99999, REQUESTED_QTY = 51, CREATED_BY = 4 }).Code);

            var asn = await db.Service<IAsnRequestService>().GetByIdAsync(id);
            Assert.NotNull(asn);
            Assert.Equal(insp, asn!.InspId);
            Assert.Equal(250, asn.ShipQty);
            Assert.Equal(200, asn.RequestedQty);
            Assert.Equal(50, asn.BalanceQty);
            Assert.Equal(1234.50m, asn.PoNetValue);
            Assert.Equal("Pending", asn.Status);
        }

        [SqlServerFact]
        public void No_ASN_can_be_requested_before_the_inspection_is_completed()
        {
            using var c = db.Open();
            var (_, insp) = NewRequest(c, totalQty: 1000, offered: 300, status: 5);
            var (code, msg) = Exec(c, "asn.POIR_ASN_Request_CRUD", new { CMD = "CREATE", INSP_ID = insp, SHIP_QTY = 300, REQUESTED_QTY = 100, CREATED_BY = 4 });
            Assert.NotEqual(0, code);
            Assert.Contains("not completed", msg);
            Assert.Equal(0, c.ExecuteScalar<int>("SELECT COUNT(*) FROM asn.POIR_ASN_REQUEST WHERE INSP_ID = @insp", new { insp }));
        }

        // ── factory audit ──────────────────────────────────────────────────────────────

        /// <summary>An empty DataTable with the columns of a table type (a TVP needs at least the columns).</summary>
        private static DataTable EmptyTable(SqlConnection c, string tableType)
        {
            var t = new DataTable();
            foreach (var col in c.Query<string>(@"SELECT c.name FROM sys.table_types tt JOIN sys.columns c ON c.object_id = tt.type_table_object_id
                                                  WHERE tt.name = @tableType ORDER BY c.column_id", new { tableType }))
                t.Columns.Add(col);
            return t;
        }

        private static (long Id, int Code, string Message) SaveAudit(SqlConnection c, long id, string? status, string vendor = "New Factory")
        {
            var p = new DynamicParameters(new
            {
                USER_ID = 4, BUSINESS_HEAD = 1, AUDIT_DATE = new DateTime(2026, 11, 30), GST_NUMBER = "27ZZZZZ9999Z1Z5", VENDOR_NAME = vendor,
                REGISTERED_ADDRESS = "1 Road", FACTORY_LOCATION = "Pune", CONTACT_NAME = "Amit", CONTACT_NUMBER = "9300000001", CATEGORY = "Shirts",
                REQUESTED_BUYER_CODE = "E1004", PRODUCT_CATEGORY = "Mens", FACTORY_LICENCE_NUMBER = "LIC-1", REQ_STATUS = status,
                Checklist = EmptyTable(c, "TVP_ChecklistUpsert").AsTableValuedParameter("dbo.TVP_ChecklistUpsert"),
            });
            p.Add("@AUDIT_REQ_ID", id, DbType.Int64, ParameterDirection.InputOutput);
            p.Add("@ERROR_CODE", dbType: DbType.Int32, direction: ParameterDirection.Output);
            p.Add("@ERROR_MESSAGE", dbType: DbType.String, size: 500, direction: ParameterDirection.Output);
            c.Execute("SP_FACTORY_AUDIT_REQUEST_SAVE", p, commandType: CommandType.StoredProcedure);
            return (p.Get<long?>("@AUDIT_REQ_ID") ?? 0, p.Get<int?>("@ERROR_CODE") ?? 0, p.Get<string?>("@ERROR_MESSAGE") ?? "");
        }

        private static string Status(SqlConnection c, long id) =>
            c.ExecuteScalar<string>("SELECT REQ_STATUS FROM FACTORY_AUDIT_REQUESTS WHERE AUDIT_REQ_ID = @id", new { id });

        [SqlServerFact]
        public void New_factory_audits_get_consecutive_temp_vendor_codes()
        {
            using var c = db.Open();
            var a = SaveAudit(c, 0, null, "Factory A");
            var b = SaveAudit(c, 0, null, "Factory B");
            Assert.True(a.Code == 0, a.Message);
            Assert.True(b.Code == 0, b.Message);

            var codes = c.Query<string>("SELECT TEMP_VENDOR_CODE FROM FACTORY_AUDIT_REQUESTS WHERE AUDIT_REQ_ID IN @ids ORDER BY AUDIT_REQ_ID",
                new { ids = new[] { a.Id, b.Id } }).ToList();
            Assert.Equal(2, codes.Count);
            Assert.Equal(int.Parse(codes[0][^4..]) + 1, int.Parse(codes[1][^4..]));
            Assert.Equal(c.ExecuteScalar<int>("SELECT LASTNO FROM VENDOR_TEMP_CODE_TRACKER WHERE YEARMONTH = @ym", new { ym = codes[1][3..^4] }),
                         int.Parse(codes[1][^4..]));
        }

        [SqlServerFact]
        public void A_blank_status_on_save_keeps_the_status_and_an_approved_audit_stays_locked()
        {
            using var c = db.Open();
            var a = SaveAudit(c, 0, null);
            Assert.Equal("DRAFT", Status(c, a.Id));

            Assert.Equal(0, SaveAudit(c, a.Id, "").Code);                  // what the portal sends for a plain save
            Assert.Equal("DRAFT", Status(c, a.Id));

            c.Execute("UPDATE FACTORY_AUDIT_REQUESTS SET REQ_STATUS = 'APPROVED' WHERE AUDIT_REQ_ID = @id", new { a.Id });
            Assert.NotEqual(0, SaveAudit(c, a.Id, "").Code);
            Assert.NotEqual(0, SaveAudit(c, a.Id, "SUBMITTED").Code);       // sending a status no longer skips the lock
            Assert.Equal("APPROVED", Status(c, a.Id));
        }

        [SqlServerFact]
        public void Rejecting_an_audit_that_is_not_submitted_is_an_error()
        {
            using var c = db.Open();
            var a = SaveAudit(c, 0, null);
            var r = SaveAudit(c, a.Id, "REJECTED");
            Assert.NotEqual(0, r.Code);                                     // severity 6 used to report "Success"
            Assert.Contains("Only SUBMITTED", r.Message);
            Assert.Equal("DRAFT", Status(c, a.Id));
        }

        [SqlServerFact]
        public void Audit_codes_continue_from_the_highest_code_of_the_year()
        {
            using var c = db.Open();
            var year = DateTime.Now.Year.ToString();
            string Next()
            {
                var p = new DynamicParameters();
                p.Add("@AUDIT_CODE", dbType: DbType.String, size: 30, direction: ParameterDirection.Output);
                c.Execute("SP_FACTORY_AUDIT_CODE_GENERATE", p, commandType: CommandType.StoredProcedure);
                return p.Get<string>("@AUDIT_CODE");
            }
            var first = Next();
            Assert.StartsWith($"VMM-{year}-", first);
            Assert.Equal(first, Next());                                    // nothing saved yet: same number again
        }

        // ── login / masters ────────────────────────────────────────────────────────────

        [SqlServerFact]
        public void Vendor_login_lookup_returns_no_employee_modules_or_menus()
        {
            using var c = db.Open();
            using var grid = c.QueryMultiple("auth.PRO_LOGIN_LOOKUP", new { ACCOUNT_TYPE = "Vendor", USER_CODE = "V0001" }, commandType: CommandType.StoredProcedure);
            var sets = new List<int>();
            while (!grid.IsConsumed) sets.Add(grid.Read().Count());
            Assert.True(sets[0] == 1, string.Join(",", sets));               // the vendor
            Assert.All(sets.Skip(1), n => Assert.True(n <= 1, string.Join(",", sets)));
        }

        [SqlServerFact]
        public void Adding_an_address_for_an_unknown_vendor_names_the_vendor()
        {
            using var c = db.Open();
            var p = new DynamicParameters(new { VENDOR_CODE = "NOPE99", ADDRESSES = EmptyTable(c, "AddressDetails").AsTableValuedParameter("dbo.AddressDetails"), INSERTED_UPDATED_BY = 1 });
            p.Add("@RECORD_ID", dbType: DbType.Int32, direction: ParameterDirection.Output);
            p.Add("@ERROR_CODE", dbType: DbType.Int32, direction: ParameterDirection.Output);
            p.Add("@ERROR_MESSAGE", dbType: DbType.String, size: 500, direction: ParameterDirection.Output);
            c.Execute("PRO_INSERT_NEW_VENDOR_ADDRESS", p, commandType: CommandType.StoredProcedure);
            Assert.NotEqual(0, p.Get<int?>("@ERROR_CODE") ?? 0);
            Assert.Contains("NOPE99", p.Get<string>("@ERROR_MESSAGE"));
        }

        [SqlServerFact]
        public void Current_week_has_a_default_when_the_BSR_table_is_empty()
        {
            using var c = db.Open();
            if (c.ExecuteScalar<int>("SELECT COUNT(*) FROM APPS_BSR") > 0) return;
            Assert.Equal("202529", c.ExecuteScalar<string>("SELECT dbo.GetCurrentWeek()"));
        }

        [SqlServerFact]
        public void Changing_an_employee_code_does_not_lose_the_region_history()
        {
            using var c = db.Open();
            c.Execute(@"INSERT INTO USER_MASTER (EMP_CODE, EMP_NAME, EMP_LOCATION, EMP_LOC_CODE, EMP_DEPT_NAME, EMP_DESIG, EMP_CONTACT_NO, EMP_MAIL_ID,
                                                 IS_RESIGN, EMP_STATUS, ROLE_ID, REGION_ID, REGION_IDS, INSERTED_BY)
                        VALUES ('E7001', 'Temp QA', 'Delhi DC', 'DC1', 'Quality', 'Inspector', '9000007001', 'temp.qa@example.com', 0, 1, 1006, 1, '1', 1)");
            c.Execute("UPDATE USER_MASTER SET EMP_CODE = 'E7002', REGION_IDS = '1,2', UPDATED_BY = 1 WHERE EMP_CODE = 'E7001'");

            var h = c.QuerySingle<(string OLD_REGION_IDS, string NEW_REGION_IDS)>(
                "SELECT OLD_REGION_IDS, NEW_REGION_IDS FROM USER_MASTER_AUDIT_HISTORY WHERE EMP_CODE IN ('E7001', 'E7002')");
            Assert.Equal(("1", "1,2"), h);
        }
    }
}

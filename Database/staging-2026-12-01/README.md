# Staging database: missing objects (export of 01-12-2026)

The staging export was compared with the current `Database/qps.sql`, object by object, by loading both into SQL Server:
tables, columns, keys, indexes, table types and the code of every procedure, function, view and trigger.
Staging already has the update of 2026-12-01 (`Database/update-2026-12-01`): the snapshot columns and all 28 updated
routines are there.

| File | Creates |
|---|---|
| `01-missing-indexes-and-keys.sql` | **Run this.** 22 indexes and 1 foreign key the application relies on |
| `02-missing-unused-objects-optional.sql` | Optional. 4 leftovers that nothing uses, for exact parity with `qps.sql` |

```bash
sqlcmd -S <server> -d VMM_QPS -E -b -f 65001 -i 01-missing-indexes-and-keys.sql -o missing.log
```

Both scripts create only what is not there yet, so they can be run again. The last line must be `DONE`.

## 1. Missing, and needed: `01-missing-indexes-and-keys.sql`

| Table | Missing indexes |
|---|---|
| `INSPECTION_REQUESTS` | `IX_INSPECTION_REQUESTS` (POID), `IX_INSPECTION_REQUESTS_1` (date of inspection), `IX_INSPECTION_REQUESTS_STATUS_REGION` |
| `POHEADER` | `IX_POHeader_1` (PO number), `IX_POHEADER_BUYER_VENDOR` |
| `PODETAIL` | `IX_PODETAIL_POID_LINEITEM` |
| `INSPECTION_DEFECTS` | `IX_INSPECTION_DEFECTS_INSPID` |
| `asn.POIR_ASN_REQUEST` | `IX_PO_ASN_Request_INSP_ID`, `UX_PO_ASN_REQ_ASN_NUMBER` (unique ASN number) |
| `auth.PasswordResetToken` | `IX_PasswordResetToken_ExpiresUtc`, `_UserId`, `_User`, `UX_PasswordResetToken_TokenHash` (unique) |
| `AUDIT_REPORT` | `IX_AUDIT_REPORT_AUDIT_DATE`, `_IS_DELETED`, `_STATUS_ID` |
| Audit detail tables | `IX_ACTIVITYLOG_AUDIT_ID`, `IX_CPRESPONSE_AUDIT_ID`, `IX_DOCRESPONSE_AUDIT_ID`, `IX_ELEMENTSCORE_AUDIT_ID` |
| `MASTER_AUDIT_CHECK_POINT` | `IX_CHECK_POINT_ELEMENT_ID`, `IX_CHECK_POINT_IS_ACTIVE` |

Foreign key `FK_INSPECTIONS_MASTER_PASSFAIL2`: `INSPECTIONS.DEFECTS_STATUS` → `MASTER_PASSFAIL`. The other three keys
from `INSPECTIONS` to `MASTER_PASSFAIL` are already there.

Existing data is checked first:

- **Unique indexes:** if the table already holds duplicate values, the unique index is skipped with a message and
  the run ends `NOT COMPLETE`. Remove the duplicates and run again.
- **Foreign key:** if existing rows break it, the key is created `WITH NOCHECK` (it checks new rows only) and the bad
  rows are counted.

## 2. Missing, not used: `02-missing-unused-objects-optional.sql`

These objects are not used by the application (C#) or by any routine:

- **`dbo.DOWNLOADTEST`, `dbo.ProcParaTest`:** debug tables.
- **`dbo.IdListType`, `dbo.usp_Inspection_Search`:** an older version of the inspection search; the application uses
  `SP_SEARCH_INSPECTIONS`.

Not scripted: `dbo.VENDORS_MASTER1` and `dbo.VENDOR_ADDRESS1`. In the development database these are the original
vendor tables, renamed. On staging the originals are still `VENDORS_MASTER` / `VENDOR_ADDRESS`, with their primary key,
unique vendor code, foreign key and defaults, and those constraint names are taken. Staging is right here, see 4.

## 3. On staging only (not in `qps.sql`)

| Object | Note |
|---|---|
| `dbo.SP_AUTO_SAVE_INSPECTION` | Not called by the application |
| `dbo.TBL_UPLOAD_FILES`, `dbo.TBL_UPLOAD_TEMP`, `dbo.TESTTBLSELECTALL` | Not used by the application |

Left alone. Drop them only if you know they are not used outside this application.

## 4. Different on the two sides (not missing, needs a decision)

| Object | Staging | `qps.sql` | Suggestion |
|---|---|---|---|
| `TRG_INSPECTION_AUDIT_TRAIL` | auto-save updates the **latest** audit row (`ORDER BY AUDIT_ID DESC`) | updates the **first** row (`ASC`) | staging is right; take it into `qps.sql` |
| `QPS_QUERY_PROC` | PPS list newest first (`ORDER BY CREATED_AT DESC`) | no order | staging is better; take it into `qps.sql` |
| `PRO_MASTER_LOOKUPS` (`GET_INSPECTION_TYPE`) | offers every remaining inspection type | offers only the next one (`TOP 1`) | business rule: decide which is wanted |
| `PRO_USER_ROLE_MENUS` | no `Get_IsUserActive` command | has it | the application does not use it; no action |
| `TVP_ChecklistUpsert.ATTACHMENTS` | `varchar(500)` | `nvarchar(1000)` | check what the factory audit checklist needs |
| `VENDORS_MASTER`, `VENDOR_ADDRESS` | primary key, unique vendor code, foreign key, `CREATED_DATE` defaults | none of these | **the development database lacks them**; add them there and to `qps.sql` |
| `PRO_GET_ALL_API`, `PRO_GET_LIST_BASED_ON_CMD`, `PRO_INSERT_UPDATE_VENDOR_MASTER` | | | comments and blank lines only |

## How it was tested

The staging export was loaded into an empty SQL Server database (views in a second pass: the export lists them before
the tables they read), then:

- `01` created the 22 indexes and the key; run again, it found all 23 present.
- `02` created the 4 objects; run again, it found them present. `usp_Inspection_Search` executes.
- With duplicate ASN numbers and an inspection with an unknown defect status, `01` skipped the unique index with its
  message, created the key `WITH NOCHECK` with the row count, and ended `NOT COMPLETE` (exit code 1). After the
  duplicates were removed, it completed.
- Afterwards, the only differences from `qps.sql` are the ones in sections 2 to 4.

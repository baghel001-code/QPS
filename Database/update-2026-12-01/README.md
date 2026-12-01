# QPS database update of 2026-12-01

Brings the production database, which matches the export of 23-11-2026 (the original `Database/qps.sql`,
repository commit `5504c9e`), up to the current `Database/qps.sql`.

| File | What it does |
|---|---|
| `01-update.sql` | The update, in 6 steps, each ending with a check |
| `02-rollback.sql` | Puts 25 of the 28 changed routines back exactly as they are in the export (see Rollback) |

## What changes

- **Tables:** `dbo.INSPECTIONS` gets 4 new NULL columns: `PO_TOTAL_QTY_AT_COMPLETION`, `PO_FABRIC_AT_COMPLETION`,
  `PO_COLOR_AT_COMPLETION` and `PO_MRP_AT_COMPLETION`. Nothing is dropped or renamed.
- **Routines:** 28 procedures, functions and triggers are replaced. None are added or removed.
- **Data:** completed inspection reports get the 4 columns filled with today's PO values (one time, without audit
  entries). Rows in `dbo.ProcParaTest` that hold password-reset token hashes are deleted.

| Step | Contents | Routines |
|---|---|---|
| 0 | Checks this is a QPS database; otherwise nothing runs | |
| 1 | Sign-in: failed sign-in / lockout of a user without a security row no longer fails | 2 |
| 2 | Security: password-reset procedures stop logging token hashes; logged rows deleted | 3 |
| 3 | PO sync: per-PO lock, PO line sync, report snapshot columns + back-fill, QA Admin-only reset | 4 |
| 4 | Bug fixes from the full review | 25 |
| 5 | Final verification: all 28 routines, the columns and the data | |

Steps 1 to 4 are the four files in `Database/migrations/`, in the order they were written. Some routines are changed
in two steps; the later step wins.

## How it was tested

On copies built from the export of 23-11-2026, with test data that includes completed reports and a logged token row:

- **After the update:** the tables, columns, indexes, keys, types and the code of all 85 routines are the same as a
  fresh `Database/qps.sql`. Before the update there were 32 differences.
- **Data:** the reports were back-filled, the token rows deleted, the audit trigger is enabled again, and no audit
  entries were added.
- **Running it twice:** safe.
- **Rollback, then update again:** both work. After the rollback the database equals the export, apart from the 4
  columns.
- **A step that fails:** run without stop-on-error (as in SSMS), the step reports `FAILED` with the routine's name and
  no later step runs. After the cause was fixed, the same script completed.
- **A check that itself crashes:** the next step refuses to start and nothing after it runs. Each step records its
  success in the session (`SESSION_CONTEXT`), and the next step checks for it.
- **A database without `dbo.ProcParaTest`:** the update and the rollback both complete. The table is a debug leftover
  that nothing needs.
- **Wrong database** (for example `master`): stops at step 0 without changing anything.

## If you ran the first version of this script (before 01-12-2026, 10:30)

On a database without `dbo.ProcParaTest`, the first version stopped in step 2 with
`Msg 208 ... Invalid object name 'dbo.ProcParaTest'`. That error came from the step's *check*, not from the update. In
SSMS the script then went on: steps 3 to 5 ran, and the update itself was applied. Run the current `01-update.sql`
once more. It must end with `UPDATE COMPLETE`. Running it again is safe.

## Running it

1. **Check the starting point.** If anyone changed one of the 28 routines in production after 23-11-2026, that change
   is replaced. In that case compare those routines first. The list of 28 is in step 5 of `01-update.sql`.
2. **Back up** the database (full backup).
3. **Stop the portal and the API** for the few seconds the update takes, so no request runs a half-replaced procedure.
4. **Run the update**, with a login that may alter routines and tables (for example `db_owner`):

   ```bash
   sqlcmd -S <server> -d VMM_QPS -E -b -f 65001 -i 01-update.sql -o update.log
   ```

   `-b` stops at the first error and `-f 65001` reads the file as UTF-8 (some routines have typographic dashes in
   their comments). In SSMS: open the file, select the QPS database, press F5 and read the Messages tab.
5. **Check the end of the output.** Every step prints `STEP n done`, and the last line must be
   `UPDATE COMPLETE: the database matches Database/qps.sql of 2026-12-01.` If a step prints `FAILED`, nothing after it
   ran. Fix the error shown above it and run the whole file again; every step is safe to repeat.
6. **Deploy the matching portal and API build** (this repository), then start them.

## Rollback

```bash
sqlcmd -S <server> -d VMM_QPS -E -b -f 65001 -i 02-rollback.sql -o rollback.log
```

This restores 25 routines as they were in the export. Three things are kept on purpose:

- **The 4 columns and their values:** the old routines ignore them. A commented block at the end of the file drops
  them if you really need to.
- **The deleted token rows:** they were a security leak.
- **The 3 password-reset procedures** (`auth.PRO_PASSWORD_RESET_TOKEN_ISSUE`, `_FIND`, `_REDEEM`): the exported
  versions write token hashes to `dbo.ProcParaTest` and fail where that table does not exist. The updated versions only
  stopped that logging, and the previous portal works with them.

Use the rollback together with the previous portal and API build. If you need the database exactly as before,
including data, restore the backup from step 2 instead.

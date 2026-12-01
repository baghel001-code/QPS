/*
    QPS database update - 01-update.sql                                         (generated 2026-12-01)

    Brings a QPS database that matches the original script (export of 23-11-2026, repository commit 5504c9e)
    up to the current Database/qps.sql. Checked: a copy built from that export, after this script, has exactly the
    same tables, columns, indexes, keys, types and routine code as a fresh Database/qps.sql.

    What changes
      Tables     dbo.INSPECTIONS: 4 new NULL columns (PO_TOTAL_QTY_AT_COMPLETION, PO_FABRIC_AT_COMPLETION,
                 PO_COLOR_AT_COMPLETION, PO_MRP_AT_COMPLETION). Nothing is dropped or renamed.
      Routines   28 procedures / functions / triggers replaced (CREATE OR ALTER). No new or removed routines.
      Data       - completed inspection reports get the snapshot columns filled with today's PO values (one time)
                 - dbo.ProcParaTest: rows holding password-reset token hashes are deleted
    Steps
      STEP 0  checks this is a QPS database (otherwise nothing runs)
      STEP 1  Sign-in: failed sign-in / lockout of a user without a security row no longer fails
      STEP 2  Security: password-reset procedures stop logging token hashes; logged rows deleted
      STEP 3  PO sync: per-PO lock, PO line sync, report snapshot columns (+ back-fill), QA Admin-only reset
      STEP 4  Bug fixes from the full review: 25 routines (23 procedures, 1 function, 1 trigger)
      STEP 5  final verification
    Each step ends with a check. If a step fails, everything after it is skipped (SET NOEXEC), so the database is
    never left half-way through a later step. Every step is re-runnable: fix the cause and run the whole file again.

    Run (stops at the first error, returns a non-zero exit code on failure):
        sqlcmd -S <server> -d VMM_QPS -E -b -f 65001 -i 01-update.sql -o update.log
    or open in SSMS on the QPS database and press F5; read the Messages tab (each step prints "done").

    BEFORE: take a full backup of the database. AFTER: deploy the matching portal and API build.
    Undo (routines only): 02-rollback.sql.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
GO
EXEC sys.sp_set_session_context @key = N'qps_update_step', @value = -1;   -- a new run starts from step 0
GO
PRINT N'';
PRINT N'=== STEP 0 of 5: pre-checks';
PRINT CONCAT(N'    started ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
DECLARE @db SYSNAME = DB_NAME();
IF DB_NAME() IN (N'master', N'model', N'msdb', N'tempdb')
   OR OBJECT_ID(N'dbo.INSPECTIONS', N'U') IS NULL OR OBJECT_ID(N'dbo.INSPECTION_REQUESTS', N'U') IS NULL
   OR OBJECT_ID(N'dbo.POHEADER', N'U') IS NULL OR SCHEMA_ID(N'auth') IS NULL OR SCHEMA_ID(N'asn') IS NULL
   OR OBJECT_ID(N'asn.POIR_ASN_Request_CRUD', N'P') IS NULL OR OBJECT_ID(N'dbo.TRG_INSPECTION_AUDIT_TRAIL', N'TR') IS NULL
BEGIN
    RAISERROR(N'STEP 0 FAILED: database [%s] is not a QPS database (QPS tables / schemas not found). Nothing was changed.', 16, 1, @db);
    SET NOEXEC ON;
END
ELSE
BEGIN
    PRINT CONCAT(N'    database: ', DB_NAME(), N' on ', @@SERVERNAME, N', login ', SUSER_SNAME());
    IF COL_LENGTH(N'dbo.INSPECTIONS', N'PO_TOTAL_QTY_AT_COMPLETION') IS NOT NULL
        PRINT N'    note: the snapshot columns already exist - this update was (partly) run before; running it again is safe.';
    PRINT N'STEP 0 done.';
    EXEC sys.sp_set_session_context @key = N'qps_update_step', @value = 0;
END
GO

IF ISNULL(CAST(SESSION_CONTEXT(N'qps_update_step') AS INT), -1) <> 0
BEGIN
    RAISERROR(N'STEP 1 not started: STEP 0 did not finish (see the error above). Nothing from here on runs. Fix the cause and run the whole script again.', 16, 1);
    SET NOEXEC ON;
END
PRINT N'';
PRINT N'=== STEP 1 of 5: Sign-in: failed sign-in / lockout of a user without a security row no longer fails';
PRINT CONCAT(N'    started ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
PRINT N'    (Database/migrations/2026-11-23-user-security-stamp.sql)';
GO

/*
    2026-11-23 — fix: a failed sign-in (or lockout) of a user who has no auth.UserSecurity row yet raised
    "Cannot insert the value NULL into column 'SecurityStamp'". Both procedures now give the new row a random
    SecurityStamp, the same way the other auth procedures do.

    Run once on each existing QPS database (new databases get the fixed procedures from Database/qps.sql):
        sqlcmd -S <server> -d VMM_QPS -b -i Database/migrations/2026-11-23-user-security-stamp.sql
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_LOGIN_LOCKOUT]
    @ACCOUNT_TYPE     VARCHAR(20),
    @USER_CODE        VARCHAR(10),
    @LOCKOUT_END_UTC  DATETIMEOFFSET,
    @NOW_UTC          DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Lock the row (or the key range if it doesn't exist yet) so a concurrent
        -- failed-login call can't insert a duplicate between the UPDATE and INSERT.
        UPDATE s WITH (UPDLOCK, HOLDLOCK)
           SET s.FailedLoginCount = 0,          -- fresh attempts once the lockout expires
               s.LockoutEndUtc    = @LOCKOUT_END_UTC,
               s.UpdatedUtc       = @NOW_UTC
          FROM auth.UserSecurity AS s
         WHERE s.UserId      = @USER_CODE
           AND s.AccountType = @ACCOUNT_TYPE;

        -- Replaces EnsureSecurityRow: create the row already locked out.
        IF @@ROWCOUNT = 0
        BEGIN
            INSERT INTO auth.UserSecurity (UserId, AccountType, SecurityStamp, FailedLoginCount, LockoutEndUtc, UpdatedUtc)
            VALUES (@USER_CODE, @ACCOUNT_TYPE, CONVERT(NVARCHAR(64), NEWID()), 0, @LOCKOUT_END_UTC, @NOW_UTC);   -- SecurityStamp is NOT NULL
        END

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_LOGIN_RECORD_FAILED_COUNT]
    @ACCOUNT_TYPE  VARCHAR(20),
    @USER_CODE     VARCHAR(10),
    @NOW_UTC       DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Result TABLE (FAILED_LOGIN_COUNT INT);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- UPDLOCK + HOLDLOCK: two simultaneous wrong-password attempts can't both
        -- miss the row and insert twice, and increments are never lost.
        UPDATE s WITH (UPDLOCK, HOLDLOCK)
           SET s.FailedLoginCount = ISNULL(s.FailedLoginCount, 0) + 1,
               s.UpdatedUtc       = @NOW_UTC
        OUTPUT inserted.FailedLoginCount INTO @Result (FAILED_LOGIN_COUNT)
          FROM auth.UserSecurity AS s
         WHERE s.UserId      = @USER_CODE
           AND s.AccountType = @ACCOUNT_TYPE;

        IF @@ROWCOUNT = 0
        BEGIN
            INSERT INTO auth.UserSecurity (UserId, AccountType, SecurityStamp, FailedLoginCount, UpdatedUtc)
            OUTPUT inserted.FailedLoginCount INTO @Result (FAILED_LOGIN_COUNT)
            VALUES (@USER_CODE, @ACCOUNT_TYPE, CONVERT(NVARCHAR(64), NEWID()), 1, @NOW_UTC);   -- SecurityStamp is NOT NULL
        END

        COMMIT TRANSACTION;

        SELECT FAILED_LOGIN_COUNT FROM @Result;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO

/* STEP 1: check that every routine of this step now has the expected code */
DECLARE @missing NVARCHAR(MAX) = N'';
SELECT @missing += v.name + N' '
  FROM (VALUES
    (N'auth.PRO_LOGIN_LOCKOUT', 0x426E8B3E2A378650A87FEA17BADF3BEABDF23D1ECDFF9020E0F3DDD158B8B04A),
    (N'auth.PRO_LOGIN_RECORD_FAILED_COUNT', 0xF1E1B7CF3452100F33282CEF78ECD39B4EEF83FA9D243998A2350BDE189BDC9D)
  ) v(name, expected)
 WHERE OBJECT_ID(v.name) IS NULL OR ISNULL(HASHBYTES('SHA2_256', REPLACE(REPLACE(REPLACE(REPLACE(OBJECT_DEFINITION(OBJECT_ID(v.name)), CHAR(13), ''), CHAR(10), ''), CHAR(9), ''), ' ', '')), 0x00) <> v.expected;
IF @missing <> N''
BEGIN
    RAISERROR(N'STEP 1 FAILED. Not as expected: %s. Nothing after this point runs. Fix the error shown above and run the whole script again (it is safe to re-run).', 16, 1, @missing);
    SET NOEXEC ON;
END
ELSE
BEGIN
    PRINT N'STEP 1 done (2 routines checked).';
    EXEC sys.sp_set_session_context @key = N'qps_update_step', @value = 1;
END
GO

IF ISNULL(CAST(SESSION_CONTEXT(N'qps_update_step') AS INT), -1) <> 1
BEGIN
    RAISERROR(N'STEP 2 not started: STEP 1 did not finish (see the error above). Nothing from here on runs. Fix the cause and run the whole script again.', 16, 1);
    SET NOEXEC ON;
END
PRINT N'';
PRINT N'=== STEP 2 of 5: Security: password-reset procedures stop logging token hashes; logged rows deleted';
PRINT CONCAT(N'    started ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
PRINT N'    (Database/migrations/2026-11-23-remove-reset-token-debug-log.sql)';
GO

/*
    2026-11-23 — security: stop the password-reset procedures writing token hashes to the debug table ProcParaTest.

    auth.PRO_PASSWORD_RESET_TOKEN_ISSUE, _FIND and _REDEEM each inserted the token hash (and the user code) into
    dbo.ProcParaTest on every call, a leftover from debugging. The procedures are recreated without it, and the rows
    they already logged are deleted. Nothing else uses ProcParaTest, so the table itself is left in place.

    Run once on each existing QPS database (new databases get the fixed procedures from Database/qps.sql);
    re-running it is harmless:
        sqlcmd -S <server> -d VMM_QPS -b -i Database/migrations/2026-11-23-remove-reset-token-debug-log.sql
*/

SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_PASSWORD_RESET_TOKEN_ISSUE]
    @ACCOUNT_TYPE  VARCHAR(20),
    @USER_CODE     VARCHAR(10),
    @TOKEN_HASH    VARCHAR(128),        -- match your column: e.g. NVARCHAR(128) if you store hex/Base64
    @EXPIRES_UTC   DATETIMEOFFSET,
    @NOW_UTC       DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        -- Only one live token per user: issuing a new one invalidates the previous link.
        -- UPDLOCK + HOLDLOCK keeps two simultaneous "forgot password" clicks from
        -- both inserting and leaving two valid links.
        DELETE t
          FROM auth.PasswordResetToken AS t WITH (UPDLOCK, HOLDLOCK)
         WHERE t.UserId      = @USER_CODE
           AND t.AccountType = @ACCOUNT_TYPE;

        INSERT INTO auth.PasswordResetToken (TokenHash, UserId, AccountType, ExpiresUtc, CreatedUtc)
        VALUES (@TOKEN_HASH, @USER_CODE, @ACCOUNT_TYPE, @EXPIRES_UTC, @NOW_UTC);

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    -- Housekeeping outside the transaction: expired tokens of ALL users.
    -- Kept separate so it never holds locks on other users' rows during the issue.
    DELETE FROM auth.PasswordResetToken
     WHERE ExpiresUtc <= @NOW_UTC;
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_PASSWORD_RESET_TOKEN_FIND]
    @TOKEN_HASH  VARCHAR(128),        -- same type as in PRO_PASSWORD_RESET_TOKEN_ISSUE
    @NOW_UTC     DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SELECT TOP (1)
           t.UserId      AS USER_CODE,
           t.AccountType AS ACCOUNT_TYPE
      FROM auth.PasswordResetToken AS t
     WHERE t.TokenHash  = @TOKEN_HASH
       AND t.ExpiresUtc > @NOW_UTC;
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_PASSWORD_RESET_TOKEN_REDEEM]
    @TOKEN_HASH  VARCHAR(128),        -- same type as ISSUE / FIND
    @NOW_UTC     DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Deleted TABLE
    (
        USER_CODE     VARCHAR(10),
        ACCOUNT_TYPE  VARCHAR(20),
        EXPIRES_UTC   DATETIMEOFFSET
    );
    -- Atomic: two requests racing with the same link can't both get a row back.
    -- Expired tokens are deleted too, but return no user.
    DELETE FROM auth.PasswordResetToken
    OUTPUT deleted.UserId, deleted.AccountType, deleted.ExpiresUtc
      INTO @Deleted (USER_CODE, ACCOUNT_TYPE, EXPIRES_UTC)
     WHERE TokenHash = @TOKEN_HASH;

    SELECT TOP (1) USER_CODE, ACCOUNT_TYPE
      FROM @Deleted
     WHERE EXPIRES_UTC > @NOW_UTC;
END
GO
-- Rows those three procedures already wrote (each contains 'Token :').
IF OBJECT_ID(N'dbo.ProcParaTest', N'U') IS NOT NULL
    DELETE FROM dbo.ProcParaTest WHERE ColumnValues LIKE '%Token :%';
GO

/* STEP 2: check that every routine of this step now has the expected code */
DECLARE @missing NVARCHAR(MAX) = N'';
SELECT @missing += v.name + N' '
  FROM (VALUES
    (N'auth.PRO_PASSWORD_RESET_TOKEN_ISSUE', 0xDE003D5CBDA4C8E287988002DF6760EBE0E2274303E9B33C05BF2418D05D673A),
    (N'auth.PRO_PASSWORD_RESET_TOKEN_FIND', 0x87A6291F6E20FAED2A49C7163EA70AB5D5B5EE2CE79BE0A45C92815346176D53),
    (N'auth.PRO_PASSWORD_RESET_TOKEN_REDEEM', 0x58F16AB980801925A64FD3149460CAD2228FDE37D8C5F8F30C983930DA864B41)
  ) v(name, expected)
 WHERE OBJECT_ID(v.name) IS NULL OR ISNULL(HASHBYTES('SHA2_256', REPLACE(REPLACE(REPLACE(REPLACE(OBJECT_DEFINITION(OBJECT_ID(v.name)), CHAR(13), ''), CHAR(10), ''), CHAR(9), ''), ' ', '')), 0x00) <> v.expected;
IF OBJECT_ID(N'dbo.ProcParaTest', N'U') IS NOT NULL   -- the table is optional: some databases do not have it
BEGIN
    DECLARE @tokenRows INT = 0;   -- dynamic SQL: naming a missing table directly fails the whole batch
    EXEC sys.sp_executesql N'SELECT @n = COUNT(*) FROM dbo.ProcParaTest WHERE ColumnValues LIKE N''%Token :%''', N'@n INT OUTPUT', @n = @tokenRows OUTPUT;
    IF @tokenRows > 0 SET @missing += N'dbo.ProcParaTest still has token rows ';
END
IF @missing <> N''
BEGIN
    RAISERROR(N'STEP 2 FAILED. Not as expected: %s. Nothing after this point runs. Fix the error shown above and run the whole script again (it is safe to re-run).', 16, 1, @missing);
    SET NOEXEC ON;
END
ELSE
BEGIN
    PRINT N'STEP 2 done (3 routines checked).';
    EXEC sys.sp_set_session_context @key = N'qps_update_step', @value = 2;
END
GO

IF ISNULL(CAST(SESSION_CONTEXT(N'qps_update_step') AS INT), -1) <> 2
BEGIN
    RAISERROR(N'STEP 3 not started: STEP 2 did not finish (see the error above). Nothing from here on runs. Fix the cause and run the whole script again.', 16, 1);
    SET NOEXEC ON;
END
PRINT N'';
PRINT N'=== STEP 3 of 5: PO sync: per-PO lock, PO line sync, report snapshot columns (+ back-fill), QA Admin-only reset';
PRINT CONCAT(N'    started ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
PRINT N'    (Database/migrations/2026-11-23-po-sync-phase2.sql)';
GO

/*
    2026-11-23 — PO Sync Case Analysis, remaining items:
      N11  SP_SAVE_PO and SP_SAVE_INSPECTION take a per-PO application lock (QPS_PO_QTY_<POID>) and validate the
           quantity inside the transaction, so two saves for the same PO cannot together exceed the 110% limit.
      N9   SP_UPDATE_POHEADER also syncs the PO line items (MERGE on POID + LINE_ITEM; PO_DETAILS_ID stays stable).
      E12  INSPECTIONS stores the PO quantity, fabric, colour and MRP when the report is completed; the PDF report
           (PRO_INSPECTION_DETAIL / INSPECTION_REPORT_PDF) reads those values. Reports completed before this
           migration are frozen with today's PO values (decision 23-Nov-2026).
      Reset SP_SAVE_INSPECTION allows "Reset by Admin" only for QA Admin (role 1008) (open point 7).

    Run once on each existing QPS database; re-running it is harmless:
        sqlcmd -S <server> -d VMM_QPS -b -i Database/migrations/2026-11-23-po-sync-phase2.sql
*/
SET NOCOUNT ON;
GO
/* E12: snapshot columns */
IF COL_LENGTH('dbo.INSPECTIONS', 'PO_TOTAL_QTY_AT_COMPLETION') IS NULL
    ALTER TABLE dbo.INSPECTIONS ADD PO_TOTAL_QTY_AT_COMPLETION DECIMAL(18, 3) NULL;
IF COL_LENGTH('dbo.INSPECTIONS', 'PO_FABRIC_AT_COMPLETION') IS NULL
    ALTER TABLE dbo.INSPECTIONS ADD PO_FABRIC_AT_COMPLETION VARCHAR(255) NULL;
IF COL_LENGTH('dbo.INSPECTIONS', 'PO_COLOR_AT_COMPLETION') IS NULL
    ALTER TABLE dbo.INSPECTIONS ADD PO_COLOR_AT_COMPLETION VARCHAR(100) NULL;
IF COL_LENGTH('dbo.INSPECTIONS', 'PO_MRP_AT_COMPLETION') IS NULL
    ALTER TABLE dbo.INSPECTIONS ADD PO_MRP_AT_COMPLETION DECIMAL(18, 2) NULL;
GO
/* E12: freeze the reports that are already complete with today's PO values. The inspection audit trigger is
   switched off for this one-off update so it does not add an audit entry for every completed report. */
BEGIN TRY
    BEGIN TRAN;
    DISABLE TRIGGER dbo.TRG_INSPECTION_AUDIT_TRAIL ON dbo.INSPECTIONS;
    UPDATE I
       SET PO_TOTAL_QTY_AT_COMPLETION = P.TOTAL_QTY,
           PO_FABRIC_AT_COMPLETION    = P.FABRIC,
           PO_COLOR_AT_COMPLETION     = P.COLOR,
           PO_MRP_AT_COMPLETION       = P.MRP
      FROM dbo.INSPECTIONS I
      JOIN dbo.INSPECTION_REQUESTS R ON R.INSP_ID = I.INSPECTION_ID
      JOIN dbo.POHEADER P ON P.POID = R.POID
     WHERE I.IS_COMPLETE = 1 AND I.PO_TOTAL_QTY_AT_COMPLETION IS NULL;
    ENABLE TRIGGER dbo.TRG_INSPECTION_AUDIT_TRAIL ON dbo.INSPECTIONS;
    COMMIT;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK;      -- also undoes the DISABLE TRIGGER
    THROW;
END CATCH
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_UPDATE_POHEADER]
(
    @POID INT OUTPUT,
    @PO_NUMBER VARCHAR(30),
    @FABRIC VARCHAR(255),
    @COLOR VARCHAR(100),
    @TOTAL_QTY DECIMAL(18,3),
    @APPARELS VARCHAR(50) = NULL,
    @CATEGORY VARCHAR(50) = NULL,
    @MC VARCHAR(50) = NULL,
    @MC_TEXT VARCHAR(250) = NULL,
    @MRP DECIMAL(18,3) = NULL,
    @BUYER_ID VARCHAR(20) = NULL,
    @BRAND_ID VARCHAR(250) = NULL,
    @BRAND_ID2 VARCHAR(250) = NULL,
    @FIT VARCHAR(250) = NULL,
    @VENDOR_NAME VARCHAR(100) = NULL,              -- NEW (E13)
    @BUYER_NAME VARCHAR(50) = NULL,                -- NEW (E13)
    @PO_DETAILS dbo.TVP_PODETAIL READONLY,         -- N9: SAP line items; leave empty to sync the header only
    @USER_ID INT,
    @RECORD_ID INT OUTPUT,
    @ERROR_CODE INT = 0 OUTPUT,
    @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT,
    @WARNING_MESSAGE VARCHAR(500) = NULL OUTPUT    -- NEW (quantity impact warning)
)
AS
BEGIN
    SET NOCOUNT ON;
 
    DECLARE @DB_PO_NUMBER VARCHAR(30), @OLD_TOTAL_QTY DECIMAL(18,3),
            @NORM_DB_PO VARCHAR(30), @NORM_SAP_PO VARCHAR(30),
            @NEW_LIMIT INT = 0, @OPEN_IR_QTY INT = 0, @PASSED_QTY INT = 0, @COMMITTED_QTY INT = 0,
            @LOG_OLD_VALUE VARCHAR(MAX), @LOG_NEW_VALUE VARCHAR(MAX);
 
    BEGIN TRY
        SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Success';
        SET @WARNING_MESSAGE = NULL;
        SET @RECORD_ID = 0;
 
        /* 1. The PO must already exist in QPS (N6) */
        IF (ISNULL(@POID, 0) <= 0)
            RAISERROR('PO %s cannot be synchronized because it is not saved in QPS (POID is missing).', 16, 1, @PO_NUMBER);
 
        SELECT @DB_PO_NUMBER = PO_NUMBER, @OLD_TOTAL_QTY = TOTAL_QTY
        FROM POHEADER WHERE POID = @POID;
 
        IF (@DB_PO_NUMBER IS NULL)
            RAISERROR('PO %s was not found in QPS for POID %d.', 16, 1, @PO_NUMBER, @POID);
 
        /* 2. SAP PO number must match the QPS PO number, ignoring spaces and leading zeros (N5) */
        SET @NORM_DB_PO  = LTRIM(RTRIM(@DB_PO_NUMBER));
        SET @NORM_SAP_PO = LTRIM(RTRIM(@PO_NUMBER));
        SET @NORM_DB_PO  = SUBSTRING(@NORM_DB_PO,  PATINDEX('%[^0]%', @NORM_DB_PO  + '.'), 30);
        SET @NORM_SAP_PO = SUBSTRING(@NORM_SAP_PO, PATINDEX('%[^0]%', @NORM_SAP_PO + '.'), 30);
 
        IF (@NORM_DB_PO <> @NORM_SAP_PO)
            RAISERROR('SAP returned PO %s, which does not match QPS PO %s. Sync stopped.', 16, 1, @PO_NUMBER, @DB_PO_NUMBER);
 
        /* 3. Never overwrite with a zero or negative quantity (N2) */
        IF (ISNULL(@TOTAL_QTY, 0) <= 0)
            RAISERROR('SAP returned zero quantity for PO %s. Sync stopped and the existing details are retained.', 16, 1, @PO_NUMBER);
 
        /* 4. Quantity impact check - the sync is applied, but a warning is returned (E2, E3, E16, E17) */
        SELECT @OPEN_IR_QTY = ISNULL(SUM(OFFERED_QTY), 0)
        FROM INSPECTION_REQUESTS
        WHERE POID = @POID AND STATUS_CODE NOT IN (7, 9, 10);
 
        SELECT @PASSED_QTY = ISNULL(SUM(B.OFFERED_QTY), 0)
        FROM INSPECTION_REQUESTS A
        INNER JOIN INSPECTIONS B ON A.INSP_ID = B.INSPECTION_ID
        WHERE A.POID = @POID AND A.STATUS_CODE = 7 AND B.INSPECTION_RESULT = 1;
 
        SET @COMMITTED_QTY = @OPEN_IR_QTY + @PASSED_QTY;
        SET @NEW_LIMIT = CEILING(@TOTAL_QTY * 1.10);
 
        IF (@NEW_LIMIT < @COMMITTED_QTY)
            SET @WARNING_MESSAGE = CONCAT('WARNING: PO quantity changed in SAP from ', CAST(@OLD_TOTAL_QTY AS INT),
                ' to ', CAST(@TOTAL_QTY AS INT), '. Allowed quantity (110%) is ', @NEW_LIMIT, ' but ', @COMMITTED_QTY,
                ' is already offered or passed (open ', @OPEN_IR_QTY, ', passed ', @PASSED_QTY,
                '). Open requests must be reduced by ', @COMMITTED_QTY - @NEW_LIMIT, '.');
 
        /* 5. Audit values (same format as before, plus the new fields) */
        SELECT @LOG_OLD_VALUE =
              'PO_NUMBER = ' + ISNULL(CAST(PO_NUMBER AS VARCHAR(MAX)), '')
            + ', FABRIC = ' + ISNULL(CAST(FABRIC AS VARCHAR(MAX)), '')
            + ', COLOR = ' + ISNULL(CAST(COLOR AS VARCHAR(MAX)), '')
            + ', TOTAL_QTY = ' + ISNULL(CAST(TOTAL_QTY AS VARCHAR(MAX)), '')
            + ', APPARELS = ' + ISNULL(CAST(APPARELS AS VARCHAR(MAX)), '')
            + ', CATEGORY = ' + ISNULL(CAST(CATEGORY AS VARCHAR(MAX)), '')
            + ', MC = ' + ISNULL(CAST(MC AS VARCHAR(MAX)), '')
            + ', BUYER_ID = ' + ISNULL(CAST(BUYER_ID AS VARCHAR(MAX)), '')
            + ', MC_TEXT = ' + ISNULL(CAST(MC_TEXT AS VARCHAR(MAX)), '')
            + ', MRP = ' + ISNULL(CAST(MRP AS VARCHAR(MAX)), '')
            + ', BRAND_ID = ' + ISNULL(CAST(BRAND_ID AS VARCHAR(MAX)), '')
            + ', BRAND_ID2 = ' + ISNULL(CAST(BRAND_ID2 AS VARCHAR(MAX)), '')
            + ', FIT = ' + ISNULL(CAST(FIT AS VARCHAR(MAX)), '')
            + ', VENDOR_NAME = ' + ISNULL(CAST(VENDOR_NAME AS VARCHAR(MAX)), '')
            + ', BUYER_NAME = ' + ISNULL(CAST(BUYER_NAME AS VARCHAR(MAX)), '')
            + ', UPDATED_BY = ' + ISNULL(CAST((CASE WHEN ISNULL(UPDATED_BY, 0) = 0 THEN CREATED_BY ELSE UPDATED_BY END) AS VARCHAR(MAX)), '')
            + ', LAST_UPDATED_ON = ' + ISNULL(CONVERT(VARCHAR(19), LAST_UPDATED_ON, 120), '')
        FROM POHEADER WHERE POID = @POID;
 
        SET @LOG_NEW_VALUE =
              'PO_NUMBER = ' + ISNULL(CAST(@PO_NUMBER AS VARCHAR(MAX)), '')
            + ', FABRIC = ' + ISNULL(CAST(@FABRIC AS VARCHAR(MAX)), '')
            + ', COLOR = ' + ISNULL(CAST(@COLOR AS VARCHAR(MAX)), '')
            + ', TOTAL_QTY = ' + ISNULL(CAST(@TOTAL_QTY AS VARCHAR(MAX)), '')
            + ', APPARELS = ' + ISNULL(CAST(@APPARELS AS VARCHAR(MAX)), '')
            + ', CATEGORY = ' + ISNULL(CAST(@CATEGORY AS VARCHAR(MAX)), '')
            + ', MC = ' + ISNULL(CAST(@MC AS VARCHAR(MAX)), '')
            + ', BUYER_ID = ' + ISNULL(CAST(@BUYER_ID AS VARCHAR(MAX)), '')
            + ', MC_TEXT = ' + ISNULL(CAST(@MC_TEXT AS VARCHAR(MAX)), '')
            + ', MRP = ' + ISNULL(CAST(@MRP AS VARCHAR(MAX)), '')
            + ', BRAND_ID = ' + ISNULL(CAST(@BRAND_ID AS VARCHAR(MAX)), '')
            + ', BRAND_ID2 = ' + ISNULL(CAST(@BRAND_ID2 AS VARCHAR(MAX)), '')
            + ', FIT = ' + ISNULL(CAST(@FIT AS VARCHAR(MAX)), '')
            + ', VENDOR_NAME = ' + ISNULL(CAST(@VENDOR_NAME AS VARCHAR(MAX)), '')
            + ', BUYER_NAME = ' + ISNULL(CAST(@BUYER_NAME AS VARCHAR(MAX)), '')
            + ', UPDATED_BY = ' + ISNULL(CAST(@USER_ID AS VARCHAR(MAX)), '')
            + ', LAST_UPDATED_ON = ' + CONVERT(VARCHAR(19), GETDATE(), 120)
            + ISNULL(', ' + @WARNING_MESSAGE, '');
 
        /* 6. Apply the update */
        BEGIN TRANSACTION;
 
        UPDATE POHEADER SET
            FABRIC          = @FABRIC,
            COLOR           = @COLOR,
            TOTAL_QTY       = @TOTAL_QTY,
            APPARELS        = @APPARELS,
            CATEGORY        = @CATEGORY,
            MC              = @MC,
            BUYER_ID        = @BUYER_ID,
            MC_TEXT         = @MC_TEXT,
            MRP             = @MRP,
            BRAND_ID        = @BRAND_ID,
            BRAND_ID2       = @BRAND_ID2,
            FIT             = @FIT,
            VENDOR_NAME     = ISNULL(NULLIF(LTRIM(RTRIM(@VENDOR_NAME)), ''), VENDOR_NAME),
            BUYER_NAME      = ISNULL(NULLIF(LTRIM(RTRIM(@BUYER_NAME)), ''), BUYER_NAME),
            UPDATED_BY      = @USER_ID,
            LAST_UPDATED_ON = GETDATE()
        WHERE POID = @POID;
 
        IF (@@ROWCOUNT = 0)
            RAISERROR('PO %s was not updated. Please retry.', 16, 1, @PO_NUMBER);

        /* 7. Line items (N9): MERGE on (POID, LINE_ITEM) so PO_DETAILS_ID stays stable. Only when SAP lines were sent. */
        IF EXISTS (SELECT 1 FROM @PO_DETAILS)
        BEGIN
            IF EXISTS (SELECT 1 FROM @PO_DETAILS WHERE ISNULL(LTRIM(RTRIM(LINE_ITEM)), '') = '')
               OR EXISTS (SELECT LTRIM(RTRIM(LINE_ITEM)) FROM @PO_DETAILS GROUP BY LTRIM(RTRIM(LINE_ITEM)) HAVING COUNT(*) > 1)
            BEGIN
                -- the header is still updated; the lines are left as they are
                SET @WARNING_MESSAGE = CONCAT(@WARNING_MESSAGE + ' ',
                    'WARNING: SAP returned blank or repeated line item numbers, so the PO lines were not updated.');
            END
            ELSE
            BEGIN
                DECLARE @LINE_ACTIONS TABLE (ACT NVARCHAR(10));
                WITH T AS (SELECT * FROM PODETAIL WHERE POID = @POID)
                MERGE T
                USING (
                    SELECT LTRIM(RTRIM(LINE_ITEM)) AS LINE_ITEM, ISNULL(ARTICLE, '') AS ARTICLE, ARTICLE_DESC,
                           ISNULL(PREPACK_QTY, 0) AS PREPACK_QTY, ISNULL(PURCHASE_TOT_QTY, 0) AS PURCHASE_TOT_QTY,
                           ISNULL(PREPACK_QTY_EACHES, 0) AS PREPACK_QTY_EACHES, ISNULL(EACHES, 0) AS EACHES, MRP, ATTYP
                    FROM @PO_DETAILS
                ) AS S
                ON T.LINE_ITEM = S.LINE_ITEM
                WHEN MATCHED AND (
                       T.ARTICLE <> S.ARTICLE
                    OR ISNULL(T.ARTICLE_DESC, '') <> ISNULL(S.ARTICLE_DESC, '')
                    OR ISNULL(T.PREPACK_QTY, 0) <> S.PREPACK_QTY
                    OR ISNULL(T.PURCHASE_TOT_QTY, 0) <> S.PURCHASE_TOT_QTY
                    OR ISNULL(T.PREPACK_QTY_EACHES, 0) <> S.PREPACK_QTY_EACHES
                    OR ISNULL(T.EACHES, 0) <> S.EACHES
                    OR ISNULL(T.MRP, 0) <> ISNULL(S.MRP, 0)
                    OR ISNULL(T.ATTYP, '') <> ISNULL(S.ATTYP, '')) THEN
                    UPDATE SET ARTICLE = S.ARTICLE, ARTICLE_DESC = S.ARTICLE_DESC, PREPACK_QTY = S.PREPACK_QTY,
                               PURCHASE_TOT_QTY = S.PURCHASE_TOT_QTY, PREPACK_QTY_EACHES = S.PREPACK_QTY_EACHES,
                               EACHES = S.EACHES, MRP = S.MRP, ATTYP = S.ATTYP,
                               UPDATED_BY = @USER_ID, LAST_UPDATED_ON = GETDATE()
                WHEN NOT MATCHED BY TARGET THEN
                    INSERT (POID, LINE_ITEM, ARTICLE, ARTICLE_DESC, PREPACK_QTY, PURCHASE_TOT_QTY, PREPACK_QTY_EACHES, EACHES, MRP, ATTYP, CREATED_ON, CREATED_BY)
                    VALUES (@POID, S.LINE_ITEM, S.ARTICLE, S.ARTICLE_DESC, S.PREPACK_QTY, S.PURCHASE_TOT_QTY, S.PREPACK_QTY_EACHES, S.EACHES, S.MRP, S.ATTYP, GETDATE(), @USER_ID)
                WHEN NOT MATCHED BY SOURCE THEN
                    DELETE    -- line removed from the PO in SAP
                OUTPUT $action INTO @LINE_ACTIONS (ACT);

                IF EXISTS (SELECT 1 FROM @LINE_ACTIONS)
                    SET @LOG_NEW_VALUE = CONCAT(@LOG_NEW_VALUE,
                        ', PODETAIL: ', (SELECT COUNT(*) FROM @LINE_ACTIONS WHERE ACT = 'UPDATE'), ' updated, ',
                        (SELECT COUNT(*) FROM @LINE_ACTIONS WHERE ACT = 'INSERT'), ' added, ',
                        (SELECT COUNT(*) FROM @LINE_ACTIONS WHERE ACT = 'DELETE'), ' removed');
            END
        END
 
        INSERT INTO [dbo].[SPTRACE]([SP_OLDVALUES], [SP_NEWVALUES]) VALUES (@LOG_OLD_VALUE, @LOG_NEW_VALUE);
 
        SET @RECORD_ID = @POID;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
 
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
        SET @WARNING_MESSAGE = NULL;
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_SAVE_PO]
(
    @POID INT OUTPUT,                    -- if 0 -> INSERT, else UPDATE
    @PO_NUMBER VARCHAR(30),
    @VENDOR_CODE VARCHAR(30),
    @VENDOR_NAME VARCHAR(100),
    @FABRIC VARCHAR(255),
    @COLOR VARCHAR(100),
    @TOTAL_QTY DECIMAL(18,3),
	@APPARELS VARCHAR(50)= NULL,
	@CATEGORY VARCHAR(50)= NULL,
	@BUYER_NAME VARCHAR(50)= NULL,
	@MC VARCHAR(50)= NULL,
	@MC_TEXT VARCHAR(250)= NULL,
	@MRP DECIMAL(18,3)=NULL,
	@BUYER_ID VARCHAR(20)= NULL,
	@BRAND_ID VARCHAR(250)= NULL,
	@BRAND_ID2 VARCHAR(250)= NULL,
	@FIT VARCHAR(250)= NULL,
    @USER_ID INT,                        -- created/updated by
    @IS_CANCELLED BIT = 0,  
    -- Inspection Request (optional)
	@INSP_ID BIGINT = NULL,
    @INSPECTION_DATE DATETIME = NULL,
    @OFFERED_QTY DECIMAL(18,3) = NULL,
    @ADDRESS_ID INT = NULL,
	@REGION_ID INT= NULL,

	@INSPECTION_TYPE_ID INT= NULL,
	
	@IS_QC_AT_DC BIT = 0,
    -- TABLE TYPE
    @DETAILS TVP_PODETAIL READONLY,
	@RECORD_ID INT OUTPUT,  
	@ERROR_CODE INT = 0 OUTPUT,             
    @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
	DECLARE @AvailableQty int,
	@avlqty Varchar(20),
    @Now DATETIME,
    @MinAllowedDT DATETIME,
	@InitialTarget DATETIME,
    @SundayCount INT;
	
    BEGIN TRY
		SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Success';
		SET @RECORD_ID = 0;
        BEGIN TRANSACTION;

		IF(@IS_CANCELLED=1)
		BEGIN
			UPDATE INSPECTION_REQUESTS						
			SET 							
				LAST_UPDATED_ON = GETDATE(),
				UPDATED_BY = @USER_ID,
				STATUS_CODE= case when @IS_CANCELLED = 1 then 9 else 2 end
			WHERE INSP_ID = @INSP_ID;
			SET @RECORD_ID = @INSP_ID;
		END
		ELSE
		BEGIN

		-- FIX 1: NULL means "new". Treat NULL as 0 so every "= 0" and "!= @INSP_ID" check below works
		-- (with NULL, "!=" is never true, so the quantity sums ignored every row and the checks were skipped).
		SET @INSP_ID = ISNULL(@INSP_ID, 0);
		SET @POID    = ISNULL(@POID, 0);

		-- N11: one quantity-changing save per PO at a time (same lock as SP_SAVE_INSPECTION). The transaction is
		-- already open, so the quantity validation below runs under the lock. A PO that is new to QPS is locked
		-- by its number, so two vendors cannot create it twice at the same moment.
		DECLARE @LOCK_RESOURCE NVARCHAR(255) =
			IIF(@POID > 0, CONCAT(N'QPS_PO_QTY_', @POID), CONCAT(N'QPS_PO_NEW_', LTRIM(RTRIM(@PO_NUMBER)))),
			@LOCK_RESULT INT;
		EXEC @LOCK_RESULT = sp_getapplock @Resource = @LOCK_RESOURCE, @LockMode = 'Exclusive', @LockOwner = 'Transaction', @LockTimeout = 10000;
		IF (@LOCK_RESULT < 0)
			RAISERROR('Another request for PO %s is being saved. Please try again in a moment.', 16, 1, @PO_NUMBER);

		-- CHANGE 1: existing PO -> validate against the quantity stored in QPS (last SAP sync),
		-- never the value sent by the screen (E5, N10).
		IF (@POID > 0)
		BEGIN
			SELECT @TOTAL_QTY = TOTAL_QTY FROM POHEADER WHERE POID = @POID;

			-- FIX 4: an unknown POID must not fall back to the screen's quantity.
			IF (@@ROWCOUNT = 0)
			BEGIN
				RAISERROR('PO %s (POID %d) was not found in QPS. Refresh the PO from SAP and try again.', 16, 1, @PO_NUMBER, @POID);
			END
		END

		IF(@INSP_ID=0)
		BEGIN
			IF EXISTS (SELECT 1 FROM INSPECTION_REQUESTS WHERE POID = @POID AND STATUS_CODE NOT IN (7,9,10))
			BEGIN
				-- FIX 2: no RETURN after RAISERROR (severity 16 inside TRY jumps straight to CATCH).
				RAISERROR('Last Inspection request is under process. PO: %s', 16, 1,@PO_NUMBER);
		   
			END
		END
		
		IF(@IS_QC_AT_DC=0)
			BEGIN
				IF(@INSP_ID=0)
					BEGIN
						SET @Now  = GETDATE();
					END
				ELSE
					BEGIN
						SELECT @Now = CREATED_ON FROM INSPECTION_REQUESTS WHERE INSP_ID = @INSP_ID;
					END
					-- Initial 48-hour target
				SET @InitialTarget  = DATEADD(HOUR, 48, @Now);

				-- Count number of Sundays crossed
				SET @SundayCount =
				(
					SELECT COUNT(*)
					FROM
					(
						SELECT TOP (DATEDIFF(DAY, @Now, @InitialTarget) + 1)
								DATEADD(DAY, ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1, CAST(@Now AS DATE)) AS D
						FROM master..spt_values
					) X
					WHERE DATENAME(WEEKDAY, D) = 'Sunday'
				);

				SET @MinAllowedDT = DATEADD(HOUR, 48 + (@SundayCount * 24), @Now);

				DECLARE @InspIdStr VARCHAR(500);
				SET @InspIdStr ='MINIMUM ALLOWD : '+ CONVERT(VARCHAR(50), @MinAllowedDT)+ ',  INSERTED : ' + CONVERT(VARCHAR(50), @INSPECTION_DATE);
				IF @INSPECTION_DATE IS NOT NULL   AND @INSPECTION_DATE < @MinAllowedDT
					BEGIN
						RAISERROR (
							'Please select a Date of Inspection that is at least 48 working hours  later (Sundays excluded).  %s.',
							16,
							1,
							 @InspIdStr
						);
					END
			END
		IF(@IS_QC_AT_DC=1)
			BEGIN
				SET @REGION_ID=1;-- All QC AT DC Request will go to Ram Prakash Soni Ji.
			END
		-----------------------------------------
		-- 1. INSERT or UPDATE POHEADER
		-----------------------------------------

		 -- Change here to apply 10% exceed logic 
	  
			IF (@OFFERED_QTY > CEILING(@TOTAL_QTY * 1.10)) --(@TOTAL_QTY<@OFFERED_QTY)
				BEGIN
					RAISERROR (
						'Offered quantity exceeds the allowed 10 percent additional limit of the total quantity.',
						16,
						1,
						 ''
					);
				END
		
			IF(@POID = 0)
			BEGIN
			   IF EXISTS (SELECT 1 FROM POHEADER WHERE PO_NUMBER = @PO_NUMBER)
                 BEGIN
                     -- FIX 2: no RETURN after RAISERROR.
                     RAISERROR('PO_NUMBER %s already exists.', 16, 1, @PO_NUMBER);
							
                 END
				INSERT INTO POHEADER
				(
					PO_NUMBER, VENDOR_CODE, VENDOR_NAME, FABRIC, COLOR,TOTAL_QTY, APPARELS,CATEGORY,BUYER_NAME,BUYER_ID,MC,MC_TEXT,MRP,BRAND_ID,BRAND_ID2,FIT, CREATED_ON, CREATED_BY
				)
				VALUES
				(
					@PO_NUMBER, @VENDOR_CODE, @VENDOR_NAME, @FABRIC, @COLOR, @TOTAL_QTY, @APPARELS, @CATEGORY, @BUYER_NAME, @BUYER_ID,@MC,@MC_TEXT,@MRP, @BRAND_ID,@BRAND_ID2,@FIT,GETDATE(), @USER_ID
				);

				SET @POID = SCOPE_IDENTITY();

					-----------------------------------------
					-- 2. UPSERT PODETAIL using MERGE
					-----------------------------------------
					MERGE PODETAIL AS Target
					USING (
						SELECT 
							PO_DETAILS_ID,
							LINE_ITEM, ARTICLE, ARTICLE_DESC, 
							PREPACK_QTY, PURCHASE_TOT_QTY,
							PREPACK_QTY_EACHES, EACHES,MRP,ATTYP,
							CREATED_BY, UPDATED_BY
						FROM @DETAILS
					) AS Source
					ON Target.PO_DETAILS_ID = Source.PO_DETAILS_ID  AND Target.POID = @POID

					WHEN MATCHED THEN 
						UPDATE SET
							LINE_ITEM = Source.LINE_ITEM,
							ARTICLE = Source.ARTICLE,
							ARTICLE_DESC = Source.ARTICLE_DESC,
							PREPACK_QTY = Source.PREPACK_QTY,
							PURCHASE_TOT_QTY = Source.PURCHASE_TOT_QTY,
							PREPACK_QTY_EACHES = Source.PREPACK_QTY_EACHES,
							EACHES = Source.EACHES,
							MRP = Source.MRP,
							ATTYP = Source.ATTYP,
							LAST_UPDATED_ON = GETDATE(),
							UPDATED_BY = Source.UPDATED_BY

					WHEN NOT MATCHED BY TARGET THEN
						INSERT 
						(
							POID, LINE_ITEM, ARTICLE, ARTICLE_DESC,
							PREPACK_QTY, PURCHASE_TOT_QTY, 
							PREPACK_QTY_EACHES, EACHES,MRP,ATTYP,
							CREATED_ON, CREATED_BY
						)
						VALUES
						(
							@POID, Source.LINE_ITEM, Source.ARTICLE, Source.ARTICLE_DESC,
							Source.PREPACK_QTY, Source.PURCHASE_TOT_QTY,
							Source.PREPACK_QTY_EACHES, Source.EACHES,Source.MRP,Source.ATTYP,
							GETDATE(), Source.CREATED_BY
						)

					WHEN NOT MATCHED BY SOURCE AND Target.POID = @POID THEN
						DELETE;     -- remove deleted rows
				-----------------------------------------

			END
			-----------------------------------------
			--Offered quantity exceeds the allowed 10% additional limit of the total quantity.
			-- 3. UPSERT INSPECTION REQUEST
			-- Validation Logic
			-- 1. Fetch all inspection requests for the same PO where inspection is not completed (STATUS_CODE <> 7), excluding the current inspection request.
			-- 2. Fetch only completed inspection requests (STATUS_CODE = 7) where the inspection result is PASS (INSPECTION_RESULT = 1).
			-- 3. Calculate Available Quantity = Total PO Quantity – Sum of Offered Quantities.
			-- 4. Validate that the current Offered Quantity does not exceed 110% of the Available Quantity.
			-----------------------------------------
			-- FIX 3: same type as the quantities (DECIMAL(18,3)), so 10.5 is no longer cut to 10.
			DECLARE @IROFFEREDQTY DECIMAL(18,3), @QAOFFEREDQTY DECIMAL(18,3), @AVAILABLE_QTY DECIMAL(18,3)
			-- 1. Fetch all inspection requests for the same PO where inspection is not completed (STATUS_CODE <> 7), excluding the current inspection request.
			SELECT @IROFFEREDQTY= ISNULL(SUM(A.OFFERED_QTY),0) FROM INSPECTION_REQUESTS A 
			LEFT JOIN POHEADER C on A.POID=C.POID 
			WHERE C.POID=@POID AND STATUS_CODE NOT IN (7,9,10) AND A.INSP_ID !=@INSP_ID

			-- 2. Fetch only completed inspection requests (STATUS_CODE = 7) where the inspection result is PASS (INSPECTION_RESULT = 1).
			-- 3. Calculate Available Quantity = Total PO Quantity – Sum of Offered Quantities.
			SELECT @AVAILABLE_QTY =
				(
				(CEILING(@TOTAL_QTY * 1.10)) - (@IROFFEREDQTY+ISNULL(SUM(B.OFFERED_QTY),0))
				)
			FROM INSPECTION_REQUESTS A 
			LEFT JOIN INSPECTIONS B on A.INSP_ID=B.INSPECTION_ID 
			LEFT JOIN POHEADER C on A.POID=C.POID 
			WHERE C.POID=@POID AND STATUS_CODE=7  AND B.INSPECTION_RESULT=1 AND A.INSP_ID !=@INSP_ID
	
			-- 4. Validate that the current Offered Quantity does not exceed 110% of the Available Quantity.
	   
			-- FIX 3: show 120 or 10.5, not 120.000 or 10.500.
			SET @avlqty = FORMAT(@AVAILABLE_QTY, '0.###')
			IF(@AVAILABLE_QTY >0 )
				BEGIN
					IF(@OFFERED_QTY > @AVAILABLE_QTY) -- Check the 10% logic here
						BEGIN
							RAISERROR (
								'Offered quantity exceeds the permitted 10 percent tolerance above the total quantity. Available quantity: %s.',
								16,
								1,
								@avlqty 
							);
						END
				END
			ELSE
				BEGIN
					-- CHANGE 2 (E3): no confusing negative "available" figure.
					SET @avlqty = FORMAT(IIF(@AVAILABLE_QTY < 0, 0, ISNULL(@AVAILABLE_QTY, 0)), '0.###');
					RAISERROR (
						'PO %s quantity is fully consumed (available quantity: %s). No further inspection request can be raised.',
						16,
						1,
						@PO_NUMBER,
						@avlqty
					);
				END
	   
	   
			INSERT INTO [dbo].[IROFRQTYLOGICCHECK]([PONumber],[IRId],[OfferedQty],[TotalQty],[FirstCheck],[IROfferedQty],[QAOfferedQty],[AvailableQty],[AvgQty],[SecondCheck])
			VALUES (@PO_NUMBER, @INSP_ID, @OFFERED_QTY , @TOTAL_QTY, (IIF(@OFFERED_QTY > CEILING(@TOTAL_QTY * 1.10), 1, 0)) ,@IROFFEREDQTY, @QAOFFEREDQTY, @AVAILABLE_QTY, @avlqty,(IIF(@OFFERED_QTY > CEILING(@AVAILABLE_QTY * 1.10), 1, 0)));

			IF(@INSPECTION_DATE IS NOT NULL AND @OFFERED_QTY > 0 AND @ADDRESS_ID IS NOT NULL)
				BEGIN
					IF(@INSP_ID = 0)
						BEGIN
							INSERT INTO INSPECTION_REQUESTS
							(
								POID, OFFERED_QTY, DATE_OF_INSPECTION, ADDRESS_ID, REGION_ID,STATUS_CODE, 
								INSPECTION_TYPE_ID, IS_QC_AT_DC, CREATED_ON, CREATED_BY, LAST_UPDATED_ON, UPDATED_BY
							)
							VALUES
							(
								@POID, @OFFERED_QTY, @INSPECTION_DATE, @ADDRESS_ID, @REGION_ID,1, 
								@INSPECTION_TYPE_ID, @IS_QC_AT_DC, GETDATE(), @USER_ID, GETDATE(), @USER_ID
							);
							SET @RECORD_ID = SCOPE_IDENTITY();
						END
					ELSE
						BEGIN
							UPDATE INSPECTION_REQUESTS
							SET 
								OFFERED_QTY = @OFFERED_QTY,
								DATE_OF_INSPECTION = @INSPECTION_DATE,
								ADDRESS_ID = @ADDRESS_ID,
								REGION_ID = @REGION_ID,
								INSPECTION_TYPE_ID = @INSPECTION_TYPE_ID, 
								IS_QC_AT_DC=@IS_QC_AT_DC,
								LAST_UPDATED_ON = GETDATE(),
								UPDATED_BY = @USER_ID,
								STATUS_CODE= case when @IS_CANCELLED = 1 then 9 else 2 end
							WHERE INSP_ID = @INSP_ID;
							SET @RECORD_ID = @INSP_ID;
						END
			END
			ELSE
				BEGIN
					RAISERROR (
						'Date of Inspection & Offered Qty and Address field is required.',
						16,
						1,
						 ''
					);
				END
		END
        COMMIT TRANSACTION;
		
    END TRY

    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_SAVE_INSPECTION]
(
    @INSPECT_ID BIGINT = 0,              -- 0 = INSERT, >0 = UPDATE
    @INSPECTION_ID BIGINT,
    @INSPECTOR_CODE VARCHAR(50),
	@OFFERED_QTY INT=0,
	@SHIP_QTY INT=0,
    @GPT_NO VARCHAR(50),
    @GPT_STATUS INT,
    @GPT_APPROVED_BY VARCHAR(150) = NULL,
    @GPT_APPROVED_DATE DATE = NULL,

	@IS_RESET_BY_ADMIN BIT = 0,

    @NO_OF_BAGS_CARTONS_QTY INT,
    @NO_OF_BAGS_CARTONS_UNIT INT,
    @PACKING_STATUS INT = NULL,
    @INLINE_DONE INT,
    @PACKING_LIST INT,

    @PPS_RELEASE_DATE DATE = NULL,
    @PPS_EXPIRY_DATE DATE = NULL,

    @FIBER_CONTENT_ON_PO VARCHAR(250),
    @FIBER_CONTENT_ON_TEST_REPORT VARCHAR(250),
    @FIBER_CONTENT_ON_WC VARCHAR(250),

    @GSM_ON_PO VARCHAR(150),
    @GSM_ON_TEST_REPORT VARCHAR(150),
    @GSM_ON_BULK VARCHAR(150) = NULL,

    @MEASUREMENT_SAMPLE_SIZE INT,
    @MEASUREMENT_ATTACHMENT VARCHAR(150) = NULL,

    @NO_OF_CHECK INT,
    @NO_OF_CHECK_UNIT INT,
    @NO_OF_PREPACK_CHECK INT = NULL,

    @WORKMANSHIP VARCHAR(50) = NULL,
    @INSPECTION_RESULT INT,

    @REMARK_COMMENT VARCHAR(500) = NULL,
    @NOTE VARCHAR(500) = NULL,
    @NAME_OF_FACTORY_REPRESENTATIVE VARCHAR(150),

    @TEST_REPORT_ATTACHMENT VARCHAR(1000) = NULL,  
    @GEN_ATTACHMENT_FIRST VARCHAR(1000) = NULL,
    @GEN_ATTACHMENT_SECOND VARCHAR(150) = NULL,

    @IS_COMPLETE BIT,
    @USER_ID INT,

	@RESEAN_FOR_FAIL INT,
	@COLOR_CODE INT,
	@MFG_DATE DATE = NULL,
	@GPT_COMM_APPROVAL_DATE DATE = NULL,
	@DATE_OF_COMPLETION DATETIME = NULL,
	@SEASON VARCHAR(50) = NULL,
	@AREA_OF_FAIL_GPTR VARCHAR(50) = NULL,
	@GPT_COMM_APPROVED_BY VARCHAR(50) = NULL,
	@IS_EDIT_BY_ADMIN BIT,
	@GPT_ELASTIC_NO varchar(50)	,
    @GPT_ELASTIC_STATUS int,
    @GPT_ELASTIC_APPROVED_BY varchar(150),
    @GPT_ELASTIC_APPROVED_DATE date,
    @CONFORMITY_SIZE varchar(150),
    @CONFORMITY_SIZE_STATUS int,
    @CONFORMITY_PREPACK varchar(150),
    @CONFORMITY_PREPACK_STATUS int,
    @EMBROIDERY_PF int,
    @ACCESSORIES_PF int,
    @BARCODE_PF int,
    @NO_PLASTIC_PF int,
    @BOGO_PF int,
    @THREAD_YN int,
    @BUTTON_YN int,
    @ZIPPER_YN int,
    @INTERLINING_YN int,
    @ELASTIC_YN int,
    @MEASUREMENT_SAMPLE_QTY int,

	@ZIPPER_RPT_NO VARCHAR(500)= NULL,
	@ZIPPER_STATUS INT= NULL,
	@ZIPPER_APPROVED_BY VARCHAR(150)= NULL,
	@ZIPPER_APPROVED_DATE DATE= NULL,
	@FIT VARCHAR(150)= NULL,
	@COMM_APPROVAL_DOC VARCHAR(500)= NULL,
	@DEBIT_AMOUNT DECIMAL(12,2)= NULL,
	@ADMIN_REMARK VARCHAR(250)= NULL,
	@ABORTIVE_REASON_IDS VARCHAR(250)= NULL,
	@OTHER_ABORTIVE_REASON VARCHAR(MAX)=NULL,
	@AMT_TRAVELLING int,
	@SELECTED_BAG_CARTONS_NO VARCHAR(100),

    @DEFECTS DBO.TVP_INSPECTION_DEFECTS READONLY,

    -- OUTPUT PARAMETERS
	@OUT_INSPECT_ID BIGINT=0 OUTPUT,  
	@ERROR_CODE INT OUTPUT,             
    @ERROR_MESSAGE VARCHAR(500)  OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
		
		SET @OUT_INSPECT_ID = @INSPECT_ID;
		SET @ERROR_CODE = 0;
		SET @ERROR_MESSAGE = 'Success';

		        /* ===== REPLACES: from "DECLARE @PONUMBER ..." down to (not including) "BEGIN TRAN;" ===== */
 
        DECLARE @PONUMBER VARCHAR(30), @AQL_ID INT, @DEFECTS_STATUS INT, @AQL2_5_SAMPLE_SIZE INT,
                @DEFECTS_ALLOWED_MAJOR INT = 0, @DEFECTS_ALLOWED_MINOR INT = 0,
                @TOTAL_QTY DECIMAL(18,3), @POID INT, @IsAllreadyComplete BIT,
                @LAST_UPDATE_DATE_BY_ADMIN DATETIME = NULL;
 
        DECLARE @QA_EMP_CODE_IN_REQUEST VARCHAR(20), @EMP_CODE_IN_REPORT VARCHAR(20),
                @INSP_ID BIGINT = @INSPECTION_ID, @ROLEID INT;
 
        DECLARE @IROFFEREDQTY INT = 0, @PASSED_QTY INT = 0, @QAOFFEREDQTY INT, @CIROFFEREDQTY INT,
                @STORED_SHIP_QTY INT = NULL, @QTY_LIMIT INT = 0, @AVAILABLE_QTY INT = 0,
                @DO_QTY_CHECK BIT = 0;
 
        SELECT @ROLEID = ROLE_ID, @EMP_CODE_IN_REPORT = EMP_CODE
        FROM USER_MASTER WHERE ID = @USER_ID;
 
        SELECT @IsAllreadyComplete = IS_COMPLETE,
               @QA_EMP_CODE_IN_REQUEST = INSPECTOR_CODE,
               @STORED_SHIP_QTY = OFFERED_QTY
        FROM INSPECTIONS WHERE INSPECT_ID = @INSPECT_ID;
 
        SELECT @CIROFFEREDQTY = OFFERED_QTY, @POID = POID
        FROM INSPECTION_REQUESTS WHERE INSP_ID = @INSPECTION_ID;
        /* Only QA Admin (1008) may re-open a completed report (PO Sync Case Analysis, open point 7) */
        IF (@IS_RESET_BY_ADMIN = 1 AND ISNULL(@ROLEID, 0) <> 1008)
        BEGIN
            SET @ERROR_CODE = 50005;
            SET @ERROR_MESSAGE = 'Only QA Admin can reset a completed inspection.';
            RETURN;
        END
        /* N11: one quantity-changing save per PO at a time. The transaction and the PO lock start BEFORE the
           quantity validation, so two saves for the same PO cannot both pass it. SP_SAVE_PO takes the same lock. */
        DECLARE @LOCK_RESOURCE NVARCHAR(255) = CONCAT(N'QPS_PO_QTY_', ISNULL(@POID, 0)), @LOCK_RESULT INT;
        BEGIN TRAN;
        EXEC @LOCK_RESULT = sp_getapplock @Resource = @LOCK_RESOURCE, @LockMode = 'Exclusive', @LockOwner = 'Transaction', @LockTimeout = 10000;
        IF (@LOCK_RESULT < 0)
        BEGIN
            ROLLBACK TRAN;
            SET @ERROR_CODE = 50006;
            SET @ERROR_MESSAGE = 'Another save for this PO is in progress. Please try again in a moment.';
            RETURN;
        END
        /* E12: PO values as they are when the report is completed (first completion, or completion after a reset) */
        DECLARE @TAKE_SNAPSHOT BIT = IIF(@IS_RESET_BY_ADMIN = 0 AND @IS_COMPLETE = 1 AND ISNULL(@IsAllreadyComplete, 0) = 0, 1, 0),
                @SNAP_QTY DECIMAL(18,3), @SNAP_FABRIC VARCHAR(255), @SNAP_COLOR VARCHAR(100), @SNAP_MRP DECIMAL(18,2);
        SELECT @SNAP_QTY = TOTAL_QTY, @SNAP_FABRIC = FABRIC, @SNAP_COLOR = COLOR, @SNAP_MRP = MRP FROM POHEADER WHERE POID = @POID;
 
        /* Admin reset only re-opens the report, so no data validation is needed (E4, E17) */
        IF (@IS_RESET_BY_ADMIN = 0)
        BEGIN
            IF (@SHIP_QTY < 1 AND @IS_COMPLETE = 1)
            BEGIN
                SET @ERROR_CODE = 50000;
                SET @ERROR_MESSAGE = 'Ship quantity is zero.';
                ROLLBACK TRAN;
                RETURN;
            END
 
            IF (@INSPECTION_RESULT = 4 AND @AMT_TRAVELLING = 0)
            BEGIN
                SET @ERROR_CODE = 50001;
                SET @ERROR_MESSAGE = 'Please enter the travelling amount.';
                ROLLBACK TRAN;
                RETURN;
            END
 
            IF (@IS_COMPLETE = 1 AND @ROLEID != 1008 AND @QA_EMP_CODE_IN_REQUEST = @EMP_CODE_IN_REPORT
                AND (@TEST_REPORT_ATTACHMENT IS NULL OR LTRIM(RTRIM(@TEST_REPORT_ATTACHMENT)) = ''))
            BEGIN
                SET @ERROR_CODE = 50002;
                SET @ERROR_MESSAGE = 'Attachment is required.';
                ROLLBACK TRAN;
                RETURN;
            END
 
            /* ---------- Quantity validation ---------- */
            SELECT @TOTAL_QTY = TOTAL_QTY, @PONUMBER = PO_NUMBER FROM POHEADER WHERE POID = @POID;
            SET @QTY_LIMIT = CEILING(ISNULL(@TOTAL_QTY, 0) * 1.10);
 
            -- Open requests of the same PO (not completed / cancelled / abortive), excluding this one
            SELECT @IROFFEREDQTY = ISNULL(SUM(OFFERED_QTY), 0)
            FROM INSPECTION_REQUESTS
            WHERE POID = @POID AND STATUS_CODE NOT IN (7, 9, 10) AND INSP_ID <> @INSP_ID;
 
            -- Ship quantity already PASSED on completed requests, excluding this one
            SELECT @PASSED_QTY = ISNULL(SUM(B.OFFERED_QTY), 0)
            FROM INSPECTION_REQUESTS A
            INNER JOIN INSPECTIONS B ON A.INSP_ID = B.INSPECTION_ID
            WHERE A.POID = @POID AND A.STATUS_CODE = 7 AND B.INSPECTION_RESULT = 1 AND A.INSP_ID <> @INSP_ID;
 
            SET @AVAILABLE_QTY = @QTY_LIMIT - (@IROFFEREDQTY + @PASSED_QTY);
            SET @QAOFFEREDQTY = @SHIP_QTY;
 
            -- Validate only when quantities are being changed, or on the first submission (E2, E4, E16, E17)
            IF (ISNULL(@STORED_SHIP_QTY, -1) <> @SHIP_QTY
                OR ISNULL(@CIROFFEREDQTY, -1) <> @OFFERED_QTY
                OR (@IS_COMPLETE = 1 AND ISNULL(@IsAllreadyComplete, 0) = 0))
                SET @DO_QTY_CHECK = 1;
 
            IF (@DO_QTY_CHECK = 1 AND (@SHIP_QTY > @AVAILABLE_QTY OR @OFFERED_QTY > @AVAILABLE_QTY))
            BEGIN
                SET @ERROR_CODE = 50001;
                SET @ERROR_MESSAGE =
                    CASE
                        WHEN @AVAILABLE_QTY <= 0 THEN
                            CONCAT('PO ', @PONUMBER, ' quantity is fully consumed. PO qty ', CAST(@TOTAL_QTY AS INT),
                                   ' (+10% = ', @QTY_LIMIT, '), already passed ', @PASSED_QTY,
                                   ', other open requests ', @IROFFEREDQTY, '.')
                        WHEN @SHIP_QTY > @AVAILABLE_QTY THEN
                            CONCAT('Ship quantity (', @SHIP_QTY, ') exceeds the available quantity (', @AVAILABLE_QTY,
                                   ') for PO ', @PONUMBER, '. PO qty ', CAST(@TOTAL_QTY AS INT), ' +10% = ', @QTY_LIMIT,
                                   ', already passed ', @PASSED_QTY, ', other open requests ', @IROFFEREDQTY, '.')
                        ELSE
                            CONCAT('Offered quantity (', @OFFERED_QTY, ') exceeds the available quantity (', @AVAILABLE_QTY,
                                   ') for PO ', @PONUMBER, '. PO qty ', CAST(@TOTAL_QTY AS INT), ' +10% = ', @QTY_LIMIT,
                                   ', already passed ', @PASSED_QTY, ', other open requests ', @IROFFEREDQTY, '.')
                    END;
                ROLLBACK TRAN;
                RETURN;
            END
 
            IF (@IS_COMPLETE = 1)
            BEGIN
                INSERT INTO [dbo].[IROFRQTYLOGICCHECK]
                    ([PONumber],[IRId],[InspId],[OfferedQty],[TotalQty],[FirstCheck],[IROfferedQty],[QAOfferedQty],[AvailableQty],[SecondCheck])
                VALUES
                    (@PONUMBER, @INSP_ID, @INSPECT_ID, @CIROFFEREDQTY, @TOTAL_QTY,
                     IIF(@SHIP_QTY > CEILING(@TOTAL_QTY * 1.10), 1, 0),
                     @IROFFEREDQTY, @QAOFFEREDQTY, @AVAILABLE_QTY,
                     IIF(@SHIP_QTY > CEILING(@AVAILABLE_QTY * 1.10), 1, 0));
            END
 
            /* ---------- AQL, PPS and defects (unchanged) ---------- */
            SELECT @AQL_ID = AQL_ID, @AQL2_5_SAMPLE_SIZE = SAMPLE_SIZE,
                   @DEFECTS_ALLOWED_MAJOR = AQL_2_5_MAJOR, @DEFECTS_ALLOWED_MINOR = AQL_2_5_MINOR
            FROM [dbo].[MASTER_AQL]
            WHERE @SHIP_QTY BETWEEN BATCH_SIZE_MIN AND BATCH_SIZE_MAX;
 
            IF @PPS_RELEASE_DATE IS NOT NULL AND @PPS_EXPIRY_DATE IS NOT NULL
               AND @PPS_EXPIRY_DATE < DATEADD(DAY, -1, DATEADD(MONTH, 6, @PPS_RELEASE_DATE))
            BEGIN
                SET @ERROR_CODE = 50001;
                SET @ERROR_MESSAGE = 'PPS Expiry Date must be 6 months greater than Release Date';
                ROLLBACK TRAN;
                RETURN;
            END
 
            IF (SELECT SUM(ISNULL(MAJOR, 0)) FROM @DEFECTS) > @DEFECTS_ALLOWED_MAJOR
               OR (SELECT SUM(ISNULL(MINOR, 0)) FROM @DEFECTS) > @DEFECTS_ALLOWED_MINOR
                SET @DEFECTS_STATUS = 2;
            ELSE
                SET @DEFECTS_STATUS = 1;
 
            IF @INSPECTION_RESULT = 2 AND NOT EXISTS (SELECT 1 FROM @DEFECTS)
            BEGIN
                SET @ERROR_CODE = 50003;
                SET @ERROR_MESSAGE = 'Defects are mandatory when inspection result is FAIL';
                ROLLBACK TRAN;
                RETURN;
            END
        END
 
        /* ===== END OF REPLACED BLOCK - the transaction is already open (see N11 above) ===== */

		IF(@IS_RESET_BY_ADMIN=1)
			BEGIN
				UPDATE dbo.INSPECTIONS SET DATE_OF_COMPLETION=NULL,IS_COMPLETE = 0, TEST_REPORT_ATTACHMENT = NULL, LAST_UPDATE_DATE_BY_ADMIN=NULL, GEN_ATTACHMENT_FIRST = NULL, MODIFIED_DATE = GETDATE(),MODIFIED_BY = @USER_ID WHERE INSPECT_ID = @INSPECT_ID;
				UPDATE INSPECTION_REQUESTS	SET STATUS_CODE=8, LAST_UPDATED_ON = GETDATE(), UPDATED_BY = @USER_ID WHERE INSP_ID = @INSPECTION_ID;
			END
		ELSE
			BEGIN

				 /* NEW position: the IR offered quantity is now updated INSIDE the transaction,
                   so it rolls back if any later step fails (N12) */
                IF (@OFFERED_QTY <> @CIROFFEREDQTY)
                BEGIN
                    UPDATE INSPECTION_REQUESTS  SET OFFERED_QTY = @OFFERED_QTY, LAST_UPDATED_ON = GETDATE(), UPDATED_BY = @USER_ID WHERE INSP_ID = @INSPECTION_ID;
                END
				/* =============================
				    INSERT / UPDATE INSPECTION
				 ==============================*/
				IF ISNULL(@INSPECT_ID, 0) = 0
					BEGIN
						INSERT INTO dbo.INSPECTIONS
						(
						    INSPECTION_ID, INSPECTOR_CODE,OFFERED_QTY,AQL_ID, GPT_NO, GPT_STATUS,
						    GPT_APPROVED_BY, GPT_APPROVED_DATE,
						    NO_OF_BAGS_CARTONS_QTY, NO_OF_BAGS_CARTONS_UNIT,
						    PACKING_STATUS, INLINE_DONE, PACKING_LIST,
						    PPS_RELEASE_DATE, PPS_EXPIRY_DATE,
						    FIBER_CONTENT_ON_PO, FIBER_CONTENT_ON_TEST_REPORT, FIBER_CONTENT_ON_WC,
						    GSM_ON_PO, GSM_ON_TEST_REPORT, GSM_ON_BULK,
						    MEASUREMENT_SAMPLE_SIZE, MEASUREMENT_ATTACHMENT,
						    NO_OF_CHECK, NO_OF_CHECK_UNIT, NO_OF_PREPACK_CHECK,
						    WORKMANSHIP, DEFECTS_STATUS, INSPECTION_RESULT,
						    REMARK_COMMENT, NOTE, NAME_OF_FACTORY_REPRESENTATIVE,
						    TEST_REPORT_ATTACHMENT, GEN_ATTACHMENT_FIRST, GEN_ATTACHMENT_SECOND,
						    IS_COMPLETE, CREATED_BY, RESEAN_FOR_FAIL, COLOR_CODE, MFG_DATE, GPT_COMM_APPROVAL_DATE, 
							DATE_OF_COMPLETION, SEASON, AREA_OF_FAIL_GPTR, GPT_COMM_APPROVED_BY, IS_EDIT_BY_ADMIN,
							GPT_ELASTIC_NO,GPT_ELASTIC_STATUS,GPT_ELASTIC_APPROVED_BY,GPT_ELASTIC_APPROVED_DATE,CONFORMITY_SIZE,
							CONFORMITY_SIZE_STATUS,CONFORMITY_PREPACK,CONFORMITY_PREPACK_STATUS,EMBROIDERY_PF,ACCESSORIES_PF,
							BARCODE_PF,NO_PLASTIC_PF,BOGO_PF,THREAD_YN,BUTTON_YN,ZIPPER_YN,INTERLINING_YN,ELASTIC_YN,MEASUREMENT_SAMPLE_QTY,
							ZIPPER_RPT_NO,ZIPPER_STATUS,ZIPPER_APPROVED_BY,	ZIPPER_APPROVED_DATE,FIT,COMM_APPROVAL_DOC,DEBIT_AMOUNT,ADMIN_REMARK,
							ABORTIVE_REASON_IDS,OTHER_ABORTIVE_REASON, AMT_TRAVELLING, SELECTED_BAG_CARTONS_NO,
							PO_TOTAL_QTY_AT_COMPLETION, PO_FABRIC_AT_COMPLETION, PO_COLOR_AT_COMPLETION, PO_MRP_AT_COMPLETION
						)
						VALUES
						(
						    @INSPECTION_ID, @INSPECTOR_CODE,@SHIP_QTY,@AQL_ID, @GPT_NO, @GPT_STATUS,
						    @GPT_APPROVED_BY, @GPT_APPROVED_DATE,
						    @NO_OF_BAGS_CARTONS_QTY, @NO_OF_BAGS_CARTONS_UNIT,
						    @PACKING_STATUS, @INLINE_DONE, @PACKING_LIST,
						    @PPS_RELEASE_DATE, @PPS_EXPIRY_DATE,
						    @FIBER_CONTENT_ON_PO, @FIBER_CONTENT_ON_TEST_REPORT, @FIBER_CONTENT_ON_WC,
						    @GSM_ON_PO, @GSM_ON_TEST_REPORT, @GSM_ON_BULK,
						    @MEASUREMENT_SAMPLE_SIZE, @MEASUREMENT_ATTACHMENT,
						    @NO_OF_CHECK, @NO_OF_CHECK_UNIT, @NO_OF_PREPACK_CHECK,
						    @WORKMANSHIP, @DEFECTS_STATUS, @INSPECTION_RESULT,
						    @REMARK_COMMENT, @NOTE, @NAME_OF_FACTORY_REPRESENTATIVE,
						    @TEST_REPORT_ATTACHMENT, @GEN_ATTACHMENT_FIRST, @GEN_ATTACHMENT_SECOND,
						    @IS_COMPLETE, @USER_ID,@RESEAN_FOR_FAIL, @COLOR_CODE, @MFG_DATE, @GPT_COMM_APPROVAL_DATE, 
							@DATE_OF_COMPLETION, @SEASON, @AREA_OF_FAIL_GPTR, @GPT_COMM_APPROVED_BY, @IS_EDIT_BY_ADMIN,
							@GPT_ELASTIC_NO,@GPT_ELASTIC_STATUS,@GPT_ELASTIC_APPROVED_BY,@GPT_ELASTIC_APPROVED_DATE,@CONFORMITY_SIZE,
							@CONFORMITY_SIZE_STATUS,@CONFORMITY_PREPACK,@CONFORMITY_PREPACK_STATUS,@EMBROIDERY_PF,@ACCESSORIES_PF,
							@BARCODE_PF,@NO_PLASTIC_PF,@BOGO_PF,@THREAD_YN,@BUTTON_YN,@ZIPPER_YN,@INTERLINING_YN,@ELASTIC_YN,@MEASUREMENT_SAMPLE_QTY,
							@ZIPPER_RPT_NO,@ZIPPER_STATUS,@ZIPPER_APPROVED_BY,@ZIPPER_APPROVED_DATE,@FIT,@COMM_APPROVAL_DOC,@DEBIT_AMOUNT,@ADMIN_REMARK,
							@ABORTIVE_REASON_IDS,@OTHER_ABORTIVE_REASON, @AMT_TRAVELLING,@SELECTED_BAG_CARTONS_NO,
							IIF(@TAKE_SNAPSHOT = 1, @SNAP_QTY, NULL), IIF(@TAKE_SNAPSHOT = 1, @SNAP_FABRIC, NULL), IIF(@TAKE_SNAPSHOT = 1, @SNAP_COLOR, NULL), IIF(@TAKE_SNAPSHOT = 1, @SNAP_MRP, NULL)
						);
						
						SET @OUT_INSPECT_ID = SCOPE_IDENTITY();
					END
				-- =======================
				-- UPDATE
				-- =======================
				ELSE
					BEGIN

					   -- Is this an admin/supervisor editing someone else's (a child's) record?
					   IF((@ROLEID=1008 OR @ROLEID=1007) AND (@QA_EMP_CODE_IN_REQUEST != @EMP_CODE_IN_REPORT))
					        BEGIN
					            SET @IS_EDIT_BY_ADMIN = 1;
								SET @LAST_UPDATE_DATE_BY_ADMIN = GETDATE();
					        END
					   ELSE
					        BEGIN
					            SET @IS_EDIT_BY_ADMIN = 0
					        END
					   
					   IF (@IsAllreadyComplete = 0)
					      OR (@IsAllreadyComplete = 1 AND @ROLEID = 1008)
					      OR (@IsAllreadyComplete = 1 AND @ROLEID = 1007 AND @QA_EMP_CODE_IN_REQUEST != @EMP_CODE_IN_REPORT)
					        BEGIN
					   
					            IF (@IsAllreadyComplete = 0)
					                BEGIN
					                    INSERT INTO TESTAUTOSAVE (USERID, INSPECITON_ID, IS_COMPLETE, DATEOFCOMPLETION, TESTVALUES)
					                    VALUES (@USER_ID,@INSPECT_ID, @IS_COMPLETE, @DATE_OF_COMPLETION, 'F-:'+@TEST_REPORT_ATTACHMENT+' :-|-: S-:'+@GEN_ATTACHMENT_FIRST);
					                END
					   
					            UPDATE dbo.INSPECTIONS
					            SET
					                AQL_ID=@AQL_ID,
					                OFFERED_QTY= @SHIP_QTY,
					                GPT_NO=@GPT_NO,
					                GPT_STATUS = @GPT_STATUS,
					                GPT_APPROVED_BY = @GPT_APPROVED_BY,
					                GPT_APPROVED_DATE = @GPT_APPROVED_DATE,
					                NO_OF_BAGS_CARTONS_QTY=@NO_OF_BAGS_CARTONS_QTY,
					                NO_OF_BAGS_CARTONS_UNIT=@NO_OF_BAGS_CARTONS_UNIT,
					                PACKING_STATUS = @PACKING_STATUS,
					                INLINE_DONE = @INLINE_DONE,
					                PACKING_LIST = @PACKING_LIST,
					                PPS_RELEASE_DATE = @PPS_RELEASE_DATE,
					                PPS_EXPIRY_DATE = @PPS_EXPIRY_DATE,
					                FIBER_CONTENT_ON_PO=@FIBER_CONTENT_ON_PO,
					                FIBER_CONTENT_ON_TEST_REPORT=@FIBER_CONTENT_ON_TEST_REPORT,
					                FIBER_CONTENT_ON_WC=@FIBER_CONTENT_ON_WC,
					                GSM_ON_PO=@GSM_ON_PO,
					                GSM_ON_TEST_REPORT=@GSM_ON_TEST_REPORT,
					                GSM_ON_BULK=@GSM_ON_BULK,
					                MEASUREMENT_SAMPLE_SIZE=@MEASUREMENT_SAMPLE_SIZE,
					                MEASUREMENT_ATTACHMENT=@MEASUREMENT_ATTACHMENT,
					                NO_OF_CHECK=@NO_OF_CHECK,
					                NO_OF_CHECK_UNIT=@NO_OF_CHECK_UNIT,
					                NO_OF_PREPACK_CHECK=@NO_OF_PREPACK_CHECK,
					                WORKMANSHIP=@WORKMANSHIP,
					                DEFECTS_STATUS = @DEFECTS_STATUS,
					                INSPECTION_RESULT = @INSPECTION_RESULT,
					                REMARK_COMMENT = @REMARK_COMMENT,
					                NOTE = @NOTE,
					                NAME_OF_FACTORY_REPRESENTATIVE=@NAME_OF_FACTORY_REPRESENTATIVE,
					                TEST_REPORT_ATTACHMENT=@TEST_REPORT_ATTACHMENT,
					                GEN_ATTACHMENT_FIRST=@GEN_ATTACHMENT_FIRST,
					                GEN_ATTACHMENT_SECOND=@GEN_ATTACHMENT_SECOND,
					                IS_COMPLETE = @IS_COMPLETE,
					                MODIFIED_BY = @USER_ID,
					                MODIFIED_DATE = GETDATE(),
					                RESEAN_FOR_FAIL=@RESEAN_FOR_FAIL,
					                COLOR_CODE=@COLOR_CODE,
					                MFG_DATE=@MFG_DATE,
					                GPT_COMM_APPROVAL_DATE=@GPT_COMM_APPROVAL_DATE,
					                DATE_OF_COMPLETION=@DATE_OF_COMPLETION,
					                SEASON=@SEASON,
					                AREA_OF_FAIL_GPTR=@AREA_OF_FAIL_GPTR,
					                GPT_COMM_APPROVED_BY=@GPT_COMM_APPROVED_BY,
					                IS_EDIT_BY_ADMIN=@IS_EDIT_BY_ADMIN,
									LAST_UPDATE_DATE_BY_ADMIN=@LAST_UPDATE_DATE_BY_ADMIN,
					   
					                GPT_ELASTIC_NO=@GPT_ELASTIC_NO,
					                GPT_ELASTIC_STATUS=@GPT_ELASTIC_STATUS,
					                GPT_ELASTIC_APPROVED_BY=@GPT_ELASTIC_APPROVED_BY,
					                GPT_ELASTIC_APPROVED_DATE=@GPT_ELASTIC_APPROVED_DATE,
					                CONFORMITY_SIZE=@CONFORMITY_SIZE,
					                CONFORMITY_SIZE_STATUS=@CONFORMITY_SIZE_STATUS,
					                CONFORMITY_PREPACK=@CONFORMITY_PREPACK,
					                CONFORMITY_PREPACK_STATUS=@CONFORMITY_PREPACK_STATUS,
					                EMBROIDERY_PF=@EMBROIDERY_PF,
					                ACCESSORIES_PF=@ACCESSORIES_PF,
					                BARCODE_PF=@BARCODE_PF,
					                NO_PLASTIC_PF=@NO_PLASTIC_PF,
					                BOGO_PF=@BOGO_PF,
					                THREAD_YN=@THREAD_YN,
					                BUTTON_YN=@BUTTON_YN,
					                ZIPPER_YN=@ZIPPER_YN,
					                INTERLINING_YN=@INTERLINING_YN,
					                ELASTIC_YN=@ELASTIC_YN,
					                MEASUREMENT_SAMPLE_QTY=@MEASUREMENT_SAMPLE_QTY,
					   
					                ZIPPER_RPT_NO=@ZIPPER_RPT_NO,
					                ZIPPER_STATUS=@ZIPPER_STATUS,
					                ZIPPER_APPROVED_BY=@ZIPPER_APPROVED_BY,
					                ZIPPER_APPROVED_DATE=@ZIPPER_APPROVED_DATE,
					                FIT=@FIT,
					                COMM_APPROVAL_DOC=@COMM_APPROVAL_DOC,
					                DEBIT_AMOUNT=@DEBIT_AMOUNT,
					                ADMIN_REMARK=@ADMIN_REMARK,
					                ABORTIVE_REASON_IDS=@ABORTIVE_REASON_IDS,
					                OTHER_ABORTIVE_REASON=@OTHER_ABORTIVE_REASON,
					                AMT_TRAVELLING=@AMT_TRAVELLING,
					                SELECTED_BAG_CARTONS_NO=@SELECTED_BAG_CARTONS_NO,
					                PO_TOTAL_QTY_AT_COMPLETION = IIF(@TAKE_SNAPSHOT = 1, @SNAP_QTY,    PO_TOTAL_QTY_AT_COMPLETION),
					                PO_FABRIC_AT_COMPLETION    = IIF(@TAKE_SNAPSHOT = 1, @SNAP_FABRIC, PO_FABRIC_AT_COMPLETION),
					                PO_COLOR_AT_COMPLETION     = IIF(@TAKE_SNAPSHOT = 1, @SNAP_COLOR,  PO_COLOR_AT_COMPLETION),
					                PO_MRP_AT_COMPLETION       = IIF(@TAKE_SNAPSHOT = 1, @SNAP_MRP,    PO_MRP_AT_COMPLETION)
					            WHERE INSPECT_ID = @INSPECT_ID;
					   
					            SET @OUT_INSPECT_ID = @INSPECT_ID;
					        END
					   ELSE
					        BEGIN
					            -- No permission: record is complete and caller is neither
					            -- 1008 admin nor a 1007 supervisor editing a child's record.
					            IF @@TRANCOUNT > 0
					                ROLLBACK TRAN;
					   
					            SET @ERROR_CODE = 50004;
					            SET @ERROR_MESSAGE = 'Inspection is already complete. Only Admin (1008) or a Supervisor (1007) editing a child inspector''s record can modify it.';
					            RETURN;
					        END
					END

				 /* =============================
				    MERGE DEFECTS
				 ==============================*/
				 MERGE dbo.INSPECTION_DEFECTS AS T
				 USING @DEFECTS AS S
				 ON T.DEFECTS_ID = S.DEFECTS_ID  AND T.INSPECTION_ID = @INSPECTION_ID
				 
				 WHEN MATCHED THEN
				     UPDATE SET
				         T.DEFECTS = S.DEFECTS,
				         T.DIMENSION = S.DIMENSION,
				         T.MAJOR = S.MAJOR,
				         T.MINOR = S.MINOR,
				         T.MODIFIED_BY = @USER_ID,
				         T.MODIFIED_DATE = GETDATE()
				 
				 WHEN NOT MATCHED BY TARGET THEN
				     INSERT
				     (
				         INSPECTION_ID, DEFECTS, DIMENSION,
				         MAJOR, MINOR, CREATED_BY, CREATED_DATE
				     )
				     VALUES
				     (
				         @INSPECTION_ID, S.DEFECTS, S.DIMENSION,
				         S.MAJOR, S.MINOR, @USER_ID, GETDATE()
				     )
				 
				 WHEN NOT MATCHED BY SOURCE  AND T.INSPECTION_ID = @INSPECTION_ID
				 THEN DELETE;
				 
				 IF( @IS_COMPLETE =1)
				 BEGIN
				 	IF( @INSPECTION_RESULT=4)
				 		BEGIN
				 			UPDATE INSPECTION_REQUESTS	SET STATUS_CODE=10, LAST_UPDATED_ON = GETDATE(), UPDATED_BY = @USER_ID WHERE INSP_ID = @INSPECTION_ID;
				 		END
				 	ELSE
				 		BEGIN
				 			UPDATE INSPECTION_REQUESTS	SET STATUS_CODE=7, LAST_UPDATED_ON = GETDATE(), UPDATED_BY = @USER_ID WHERE INSP_ID = @INSPECTION_ID;
				 		END
				 END
			END
        COMMIT TRAN;

        SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Inspection saved successfully';
    END TRY
    BEGIN CATCH
	IF @@TRANCOUNT>0
        ROLLBACK TRAN;

        SET @ERROR_CODE = 1;
        SET @ERROR_MESSAGE = ERROR_MESSAGE();

    END CATCH
END



SET QUOTED_IDENTIFIER ON
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[PRO_INSPECTION_DETAIL]
	@ID INT,
	@STRFIELD VARCHAR(50),
	@CMD VARCHAR(100)
AS
BEGIN
	SET NOCOUNT ON;
	DECLARE @SDATE DATETIME=GETDATE();
	IF(@CMD='Get_InspRequest_By_Id')
		BEGIN
			SELECT A.INSP_ID, A.POID,B.PO_NUMBER,
			ISNULL(B.LINK_PO_NUMBER,'') as LINK_PO_NUMBER,B.VENDOR_CODE,B.VENDOR_NAME,B.FABRIC,B.COLOR,B.TOTAL_QTY , A.OFFERED_QTY,A.DATE_OF_INSPECTION, 
			E.ADDRESS_LINE1 + E.CITY + E.REGION_DESCRIPTION+ E.PINCODE as LOCATION,A.ADDRESS_ID,
			A.CREATED_ON, C.VENDOR_NAME as CREATED_BY, D.VENDOR_NAME as UPDATED_BY, A.LAST_UPDATED_ON,A.REGION_ID,A.QA_ASSIGNED_DOI,
			CONVERT(int, A.INSPECTOR_EMP_CODE) as INSPECTOR_EMP_CODE, A.IS_DATE_ASSIGNED_BY_QA, A.IS_INSPECTOR_ASSIGNED,
			ISNULL(S.INSP_STATUS,'Created') as INSP_REQ_STATUS,A.INSPECTION_TYPE_ID,B.APPARELS,B.CATEGORY,B.BUYER_NAME,B.BUYER_ID,
			A.INSPECTION_NO, U.EMP_NAME as INSPECTOR,B.MC,B.MC_TEXT, B.MRP, B.BRAND_ID, B.BRAND_ID2,B.FIT,A.STATUS_CODE, A.IS_QC_AT_DC
			FROM [dbo].[INSPECTION_REQUESTS] A 
			left join DBO.POHEADER B on A.POID=B.POID
			left join [dbo].[USER_MASTER] U on A.INSPECTOR_EMP_CODE=U.EMP_CODE
			left join [dbo].[VENDORS_MASTER] C on A.CREATED_BY=C.VENDOR_ID
			left join [dbo].[VENDORS_MASTER] D on A.UPDATED_BY=D.VENDOR_ID
			left join DBO.VENDOR_ADDRESS E on A.ADDRESS_ID=E.ADDRESS_ID
			left join DBO.INSPECTION_REQUEST_STATUS S on A.STATUS_CODE=S.INSP_STATUS_ID
			WHERE  A.INSP_ID =@ID

			SELECT PO_DETAILS_ID, POID,LINE_ITEM,ARTICLE,ARTICLE_DESC,PREPACK_QTY,PREPACK_QTY_EACHES,PURCHASE_TOT_QTY,EACHES,MRP,ATTYP,
			CREATED_ON,
			LAST_UPDATED_ON,
			CREATED_BY,	isnull(UPDATED_BY,0) UPDATED_BY 
			FROM   [DBO].[PODETAIL] A WHERE POID=(SELECT POID FROM  [DBO].[INSPECTION_REQUESTS] WHERE INSP_ID =@ID) 
			
			SELECT ADDRESS_ID, VENDOR_ID,ADDRESS_LINE1,CITY,PINCODE,EMAIL_IDS,MOBILE_NUMBERS,CONTACT_PERSON,REGION_CODE,REGION_DESCRIPTION,IS_DEFAULT,
			CREATED_DATE,
			MODIFIED_DATE,
			CREATED_BY,	isnull(MODIFIED_BY,0) MODIFIED_BY 
			FROM   [DBO].[VENDOR_ADDRESS] A WHERE VENDOR_ID=(SELECT VENDOR_ID FROM  [DBO].[VENDORS_MASTER] WHERE VENDOR_CODE=(SELECT VENDOR_CODE FROM  [DBO].[POHEADER] WHERE POID=(SELECT POID FROM  [DBO].[INSPECTION_REQUESTS] WHERE INSP_ID =@ID) ) ) ORDER BY A.MODIFIED_DATE DESC
	
	   
		
		END
	IF(@CMD='INSPECT_DETAILS_BY_INSPECTION_ID')
		BEGIN
			SELECT I.INSPECT_ID,I.INSPECTION_ID,I.INSPECTOR_CODE, I.OFFERED_QTY,I.GPT_NO,I.GPT_STATUS,I.GPT_APPROVED_BY,I.GPT_APPROVED_DATE,I.NO_OF_BAGS_CARTONS_QTY,I.NO_OF_BAGS_CARTONS_UNIT,
			I.PACKING_STATUS,I.INLINE_DONE,I.PACKING_LIST,I.PPS_RELEASE_DATE,I.PPS_EXPIRY_DATE,I.FIBER_CONTENT_ON_PO, I.FIBER_CONTENT_ON_TEST_REPORT, I.FIBER_CONTENT_ON_WC, I.GSM_ON_PO,I.GSM_ON_TEST_REPORT,
			I.GSM_ON_BULK,I.MEASUREMENT_SAMPLE_SIZE,I.MEASUREMENT_ATTACHMENT, I.NO_OF_CHECK,I.NO_OF_CHECK_UNIT,NO_OF_PREPACK_CHECK,I.WORKMANSHIP,I.DEFECTS_STATUS,
			I.INSPECTION_RESULT,I.REMARK_COMMENT, I.NOTE, I.NAME_OF_FACTORY_REPRESENTATIVE, I.TEST_REPORT_ATTACHMENT,I.GEN_ATTACHMENT_FIRST,I.GEN_ATTACHMENT_SECOND, I.IS_COMPLETE,I.CREATED_BY,I.CREATED_DATE,
			I.MODIFIED_BY, I.MODIFIED_DATE, A.SAMPLE_SIZE as AQL_SAMPLE_SIZE, A.AQL_2_5_MAJOR,A.AQL_2_5_MINOR,
			I.RESEAN_FOR_FAIL,	I.COLOR_CODE,	I.MFG_DATE,	I.GPT_COMM_APPROVAL_DATE,	I.SEASON,	I.AREA_OF_FAIL_GPTR,	I.GPT_COMM_APPROVED_BY,
			GPT_ELASTIC_NO,GPT_ELASTIC_STATUS,GPT_ELASTIC_APPROVED_BY,GPT_ELASTIC_APPROVED_DATE,CONFORMITY_SIZE,CONFORMITY_SIZE_STATUS,CONFORMITY_PREPACK,
			CONFORMITY_PREPACK_STATUS,EMBROIDERY_PF	,ACCESSORIES_PF,BARCODE_PF,NO_PLASTIC_PF,BOGO_PF,THREAD_YN,BUTTON_YN,ZIPPER_YN,INTERLINING_YN,ELASTIC_YN,MEASUREMENT_SAMPLE_QTY,
			I.DATE_OF_COMPLETION,
			ZIPPER_RPT_NO,ZIPPER_STATUS,ZIPPER_APPROVED_BY,ZIPPER_APPROVED_DATE,I.FIT,COMM_APPROVAL_DOC,DEBIT_AMOUNT,ADMIN_REMARK,
			I.ABORTIVE_REASON_IDS,I.OTHER_ABORTIVE_REASON ,I.AMT_TRAVELLING ,I.SELECTED_BAG_CARTONS_NO,I.LAST_UPDATE_DATE_BY_ADMIN 
			FROM INSPECTIONS I 
			LEFT JOIN MASTER_AQL A ON  I.AQL_ID=A.AQL_ID
			WHERE I.INSPECTION_ID=@ID

			SELECT  DEFECTS_ID, INSPECTION_ID, DEFECTS, DIMENSION, MAJOR, MINOR
			FROM INSPECTION_DEFECTS WHERE INSPECTION_ID=@ID

			SELECT BATCH_SIZE_MIN, BATCH_SIZE_MAX, SAMPLE_SIZE,AQL_2_5_MAJOR,AQL_2_5_MINOR  FROM MASTER_AQL ORDER BY AQL_ID
		END
	IF(@CMD='INSPECTION_REPORT_PDF')
		BEGIN
			
			SET NOCOUNT ON;

			;WITH PODETAIL_CTE AS
			(
				SELECT PD.POID, STRING_AGG(CONCAT(PD.Article, '~',CAST( ISNULL(PD.MRP,0) as INT), '/-'), ' | ')  WITHIN GROUP (ORDER BY PD.LINE_ITEM) AS ARTICLES
				FROM PODETAIL PD
				INNER JOIN INSPECTION_REQUESTS ir ON ir.POID = PD.POID
				INNER JOIN INSPECTIONS i ON i.INSPECTION_ID = ir.INSP_ID
				WHERE  PD.LINE_ITEM % 100 = 0 AND i.INSPECT_ID = @ID
				GROUP BY PD.POID
			)

			SELECT

			    I.DATE_OF_COMPLETION,
				ISNULL(A.INSPECTION_NO,'NA') AS INSPECTION_REPORT_NO,
				IT.INSPECTION_TYPE AS TYPE_OF_INSPECTION,
				P.PASSFAIL AS INSPECTION_RESULT,

				CASE WHEN ISNULL(B.BUYER_NAME,'') <> '' AND ISNULL(B.BUYER_ID,'') <> '' THEN B.BUYER_NAME + '[' + B.BUYER_ID + ']' ELSE '-' END AS BUYER_NAME,
				CONCAT (B.PO_NUMBER, CASE WHEN ISNULL(B.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + B.LINK_PO_NUMBER ELSE '' END ) AS PO_NUMBER,

				B.VENDOR_CODE,
				B.VENDOR_NAME,
				E.ADDRESS_LINE1 +', '+ E.CITY +', '+ E.REGION_DESCRIPTION +', '+ E.PINCODE+ ', '+RM.REGION AS LOCATION,
				E.ADDRESS_LINE1 +', '+ E.CITY +', '+ E.REGION_DESCRIPTION +', '+ E.PINCODE AS ADDRESS,
				CAST(COALESCE(I.PO_TOTAL_QTY_AT_COMPLETION, B.TOTAL_QTY) AS FLOAT) AS PO_QTY,   -- E12: values frozen at completion
				
				B.MC_TEXT AS DESCRIPTION,
				B.FIT AS PO_FIT,
				COALESCE(I.PO_MRP_AT_COMPLETION, B.MRP) AS MRP,

				CAST(A.OFFERED_QTY AS FLOAT) AS OFFERED_QTY,
				CAST(I.OFFERED_QTY AS FLOAT) AS SHIP_QTY,

				B.CATEGORY,
				CASE WHEN ISNULL(B.BRAND_ID2,'') <> '' AND ISNULL(B.BRAND_ID,'') <> '' THEN B.BRAND_ID2 + ' [ ' + B.BRAND_ID + ' ]' ELSE '-' END AS BRAND_LABEL,
				COALESCE(I.PO_COLOR_AT_COMPLETION, B.COLOR) AS COLOR,
				PD.ARTICLES ,
			   
			    I.GPT_NO AS GPT_NO,
				CASE WHEN I.GPT_STATUS > 0 THEN GSPF.PASSFAIL ELSE '' END AS GPT_STATUS,
				I.GPT_APPROVED_BY AS APPROVED_BY_IF_GPT_FAILS,
				I.GPT_APPROVED_DATE AS APPROVED_DATE,
				I.AREA_OF_FAIL_GPTR AS AREA_OF_FAILURE_GPTR	,

				I.GPT_ELASTIC_NO,
				CASE WHEN I.GPT_ELASTIC_STATUS > 0 THEN ESPF.PASSFAIL ELSE '' END AS ELASTIC_STATUS,
				I.GPT_ELASTIC_APPROVED_BY,
				I.GPT_ELASTIC_APPROVED_DATE,

				I.ZIPPER_RPT_NO AS ZIPPER_REPORT_NO,
				CASE WHEN I.ZIPPER_STATUS > 0 THEN ZSPF.PASSFAIL ELSE '' END AS ZIPPER_REPORT_STATUS,
				I.ZIPPER_APPROVED_BY AS IF_FAIL_ZIPPER_APPROVED_BY,
				I.ZIPPER_APPROVED_DATE,
				
				CASE WHEN I.NO_OF_BAGS_CARTONS_QTY > 0 THEN CAST(I.NO_OF_BAGS_CARTONS_QTY AS VARCHAR) + ' ' + ISNULL(UNOB.UNIT,'') ELSE ''
				END AS NO_OF_BAGS_CARTON,
				CASE WHEN I.PACKING_STATUS > 0 THEN PSYN.YESNO ELSE '' END AS PACKING_STATUS,

				CASE WHEN I.INLINE_DONE > 0 THEN IDYN.YESNO ELSE '' END AS INLINE_DONE,
				CASE WHEN I.PACKING_LIST > 0 THEN PLYN.YESNO ELSE '' END AS PACKING_LIST,
				
				CONVERT(VARCHAR(11), I.PPS_RELEASE_DATE, 106) AS PPS_RELEASE_DATE,
				CONVERT(VARCHAR(11), I.PPS_EXPIRY_DATE, 106) AS PPS_EXPIRY_DATE,
				CONVERT(VARCHAR(11), I.MFG_DATE, 106) AS MFG_DATE,

				I.SEASON,
				CC.COLOR_CODE,

				I.FIBER_CONTENT_ON_PO,
				I.FIBER_CONTENT_ON_TEST_REPORT,
				I.FIBER_CONTENT_ON_WC AS FIBER_CONTENT_ON_LABEL,
				
				I.GSM_ON_PO,
				I.GSM_ON_TEST_REPORT,
				I.GSM_ON_BULK,

				I.FIT AS INSPECTION_FIT,
				ISNULL(I.SELECTED_BAG_CARTONS_NO,'') AS SELECTED_BAGS_CARTON_NO,

				ISNULL(MFR.FAIL_REASON,'') AS FAIL_REASON,
				MAQL.SAMPLE_SIZE,
				

				I.CONFORMITY_SIZE,
				CASE WHEN I.CONFORMITY_SIZE_STATUS > 0 THEN  SSPF.PASSFAIL ELSE '' END AS CONFORMITY_SIZE_STATUS,
				CASE WHEN I.EMBROIDERY_PF > 0 THEN EMPF.PASSFAIL ELSE '' END AS EMBRIODERY_PRINT_SHOULD_BE_AS_PER_PPS,
				CASE WHEN I.ACCESSORIES_PF > 0 THEN ACPF.PASSFAIL ELSE '' END AS ACCESSORIES_SHOULD_BE_AS_PER_PPS,
				CASE WHEN I.BARCODE_PF > 0 THEN BAPF.PASSFAIL ELSE '' END AS BARCODE_COMPLIANCES,
				CASE WHEN I.NO_PLASTIC_PF > 0 THEN NPPF.PASSFAIL ELSE '' END AS NO_PLASTIC_TAG_KIMBLE_TAG,
				CASE WHEN I.BOGO_PF > 0 THEN BOPF.PASSFAIL ELSE '' END AS BOGO_DISCOUNT_TAG,

				I.CONFORMITY_PREPACK ,
				CASE WHEN I.CONFORMITY_PREPACK_STATUS > 0 THEN PPRYN.YESNO ELSE '' END AS CONFORMITY_PREPACK_STATUS,
				CASE WHEN I.THREAD_YN > 0 THEN THYN.YESNO ELSE '' END AS THREAD_FROM_NOMINATED_Y_N,
				CASE WHEN I.BUTTON_YN > 0 THEN BUYN.YESNO ELSE '' END AS BUTTON_FROM_NOMINATED_Y_N,
				CASE WHEN I.ZIPPER_YN > 0 THEN ZIYN.YESNO ELSE '' END AS ZIPPER_FROM_NOMINATED_Y_N,
				CASE WHEN I.INTERLINING_YN > 0 THEN INYN.YESNO ELSE '' END AS INTERLINING_FROM_NOMINATED_VENDOR_Y_N,
				CASE WHEN I.ELASTIC_YN > 0 THEN ELYN.YESNO ELSE '' END AS ELASTIC_FROM_NOMINATED_Y_N,

				I.MEASUREMENT_SAMPLE_QTY AS MESUREMENT_SAMPLE_SIZE,
				CASE WHEN I.MEASUREMENT_SAMPLE_SIZE > 0 THEN MPF.PASSFAIL ELSE '' END AS MEASUREMENT_PASS_FAIL,

				MAQL.AQL_2_5_MAJOR AS ALLOWED_MAJOR,
				MAQL.AQL_2_5_MINOR AS ALLOWED_MINOR,

				CASE WHEN I.NO_OF_CHECK > 0 THEN CAST(I.NO_OF_CHECK AS VARCHAR) + ' ' + ISNULL(UCOB.UNIT,'') ELSE '0 BAG' END AS NO_OF_CHECK_CARTON_BAG,
				I.NO_OF_PREPACK_CHECK AS NO_OF_CHECK_PRE_PACK,
				
				CONVERT(VARCHAR(11), I.GPT_COMM_APPROVAL_DATE,106) AS FI_COMM_APPR_DATE,
				ISNULL(I.GPT_COMM_APPROVED_BY,'') AS FI_COMM_APPROVED_BY,
				ISNULL(I.COMM_APPROVAL_DOC,'') AS COMM_APPROVAL_DOCUMENTS,
				I.DEBIT_AMOUNT,
				I.AMT_TRAVELLING,
				ISNULL(I.ADMIN_REMARK,'') AS ADMIN_REMARK,

				ISNULL(I.REMARK_COMMENT,'') AS REMARKS_DETAILS,
				ISNULL(I.NOTE,'') AS NOTE ,

				CASE  WHEN ISNULL(A.INSPECTOR_EMP_CODE,'') <> '' AND ISNULL(INSP.EMP_NAME,'') <> '' THEN INSP.EMP_NAME + ' [ ' + A.INSPECTOR_EMP_CODE + ' ]' ELSE '-' END AS NAME_OF_THE_VMM_QA,
				INSP.STAMP_NO,
				INSP.SIGN,
				I.NAME_OF_FACTORY_REPRESENTATIVE,

				CASE  WHEN ISNULL(ADMN.EMP_NAME,'') <> '' THEN ADMN.EMP_NAME + ' [ ' + ADMN.EMP_CODE + ' ]' ELSE '---' END AS NAME_OF_QA_ADMIN,
				ADMN.STAMP_NO AS QAADMIN_STAMP_NO,
				ADMN.SIGN AS QAADMIN_SIGN,
				

				I.TEST_REPORT_ATTACHMENT,
				I.GEN_ATTACHMENT_FIRST,
				
				I.IS_COMPLETE,
				I.IS_EDIT_BY_ADMIN,

				I.ABORTIVE_REASON_IDS,
				I.OTHER_ABORTIVE_REASON,

				B.APPARELS AS APPS_NON_APPS,
				E.CONTACT_PERSON AS CONTACT_NAME,
				E.MOBILE_NUMBERS AS CONTACT_NUMBER,
				
				I.INSPECT_ID,
				A.INSP_ID,
				A.POID,
				CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS INSPECTION_DATE,
				A.INSPECTION_TYPE_ID,
				I.LAST_UPDATE_DATE_BY_ADMIN

			FROM INSPECTIONS I

			INNER JOIN INSPECTION_REQUESTS A
				ON I.INSPECTION_ID= A.INSP_ID
			
			INNER JOIN PODETAIL_CTE PD ON A.POID = PD.POID 
				
			LEFT JOIN MASTER_REGION RM 
				ON A.REGION_ID = RM.REGION_ID

			LEFT JOIN POHEADER B 
				ON A.POID = B.POID

			LEFT JOIN VENDOR_ADDRESS E
				ON A.ADDRESS_ID = E.ADDRESS_ID

			LEFT JOIN MASTER_PASSFAIL P
				ON I.INSPECTION_RESULT = P.PASSFAIL_ID

			LEFT JOIN USER_MASTER INSP
				ON A.INSPECTOR_EMP_CODE = INSP.EMP_CODE

			LEFT JOIN USER_MASTER ADMN
				ON I.MODIFIED_BY = ADMN.ID AND I.IS_EDIT_BY_ADMIN=1  AND (ADMN.ROLE_ID=1008 OR ADMN.ROLE_ID=1007)

			LEFT JOIN MASTER_INSPECTION_TYPE IT
				ON A.INSPECTION_TYPE_ID = IT.INSPECTION_TYPE_ID

			LEFT JOIN MASTER_FAIL_REASON MFR
				ON I.RESEAN_FOR_FAIL = MFR.FAIL_REASON_ID

			LEFT JOIN MASTER_COLOR_CODE CC
				ON I.COLOR_CODE = CC.COLOR_CODE_ID

			LEFT JOIN MASTER_UNIT UNOB
				ON I.NO_OF_BAGS_CARTONS_UNIT = UNOB.UNIT_ID

			LEFT JOIN MASTER_UNIT UCOB
				ON I.NO_OF_CHECK_UNIT = UCOB.UNIT_ID

			LEFT JOIN MASTER_PASSFAIL MPF
				ON I.MEASUREMENT_SAMPLE_SIZE = MPF.PASSFAIL_ID

			LEFT JOIN MASTER_YESNO PSYN
				ON I.PACKING_STATUS = PSYN.YESNO_ID

			LEFT JOIN MASTER_YESNO PLYN
				ON I.PACKING_LIST = PLYN.YESNO_ID

			LEFT JOIN MASTER_YESNO IDYN
				ON I.INLINE_DONE = IDYN.YESNO_ID

			LEFT JOIN MASTER_PASSFAIL GSPF
				ON I.GPT_STATUS = GSPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL ESPF
				ON I.GPT_ELASTIC_STATUS = ESPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL ZSPF
				ON I.ZIPPER_STATUS = ZSPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL SSPF
				ON I.CONFORMITY_SIZE_STATUS = SSPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL EMPF
				ON I.EMBROIDERY_PF = EMPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL ACPF
				ON I.ACCESSORIES_PF = ACPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL BAPF
				ON I.BARCODE_PF = BAPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL NPPF
				ON I.NO_PLASTIC_PF = NPPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL BOPF
				ON I.BOGO_PF = BOPF.PASSFAIL_ID

			LEFT JOIN MASTER_YESNO PPRYN
				ON I.CONFORMITY_PREPACK_STATUS = PPRYN.YESNO_ID

			LEFT JOIN MASTER_YESNO THYN
				ON I.THREAD_YN = THYN.YESNO_ID

			LEFT JOIN MASTER_YESNO BUYN
				ON I.BUTTON_YN = BUYN.YESNO_ID

			LEFT JOIN MASTER_YESNO ZIYN
				ON I.ZIPPER_YN = ZIYN.YESNO_ID

			LEFT JOIN MASTER_YESNO INYN
				ON I.INTERLINING_YN = INYN.YESNO_ID

			LEFT JOIN MASTER_YESNO ELYN
				ON I.ELASTIC_YN = ELYN.YESNO_ID

			LEFT JOIN MASTER_AQL MAQL
				ON I.OFFERED_QTY BETWEEN MAQL.BATCH_SIZE_MIN AND MAQL.BATCH_SIZE_MAX

			WHERE I.INSPECT_ID = @ID


			--DEFECTS--
			SELECT D.DEFECTS_ID,  D.DEFECTS,MAJOR, MINOR 
			FROM INSPECTION_DEFECTS D
			INNER JOIN INSPECTION_REQUESTS IR on D.INSPECTION_ID=IR.INSP_ID
			INNER JOIN INSPECTIONS I ON IR.INSP_ID = I.INSPECTION_ID
			WHERE I.INSPECT_ID = @ID

			--ABORTIVE REASONS--
			SELECT AR_ID,REASON FROM MASTER_ABORTIVE_REASON MAR
			
		END

	--INSERT INTO [dbo].[TESTDESHBOARDLIST]([START_TIME],[INSP_IDS],[OUTPUT_TIME],[EXECUTION_TIME_IN_MS])
	--VALUES (@SDATE,'CMD : '+ @CMD +', STRFIELD : '+@STRFIELD+', | ID : '+ CAST(@ID as VARCHAR) ,GETDATE(),DATEDIFF(MILLISECOND, @SDATE, GETDATE()))
END
GO

/* STEP 3: check that every routine of this step now has the expected code */
DECLARE @missing NVARCHAR(MAX) = N'';
SELECT @missing += v.name + N' '
  FROM (VALUES
    (N'dbo.SP_UPDATE_POHEADER', 0x020AB50831D363F336072A45863EDD65BE0F288EC59272F7AE5969508BC419C6),
    (N'dbo.SP_SAVE_PO', 0x00952C712F658888A86A6B225E59723A59FA544E3C235E4238882039F0218B44),
    (N'dbo.SP_SAVE_INSPECTION', 0x7346A216A1F0BD3E221CFCB97EDF3BAF877E1DF2980B698A08F12A330F38192E),
    (N'dbo.PRO_INSPECTION_DETAIL', 0xEA4787916BC78C80E0DB70DEECAF55FF67F9503C8AFB5B8EAF0EFB4FA56C349A)
  ) v(name, expected)
 WHERE OBJECT_ID(v.name) IS NULL OR ISNULL(HASHBYTES('SHA2_256', REPLACE(REPLACE(REPLACE(REPLACE(OBJECT_DEFINITION(OBJECT_ID(v.name)), CHAR(13), ''), CHAR(10), ''), CHAR(9), ''), ' ', '')), 0x00) <> v.expected;
IF COL_LENGTH(N'dbo.INSPECTIONS', N'PO_TOTAL_QTY_AT_COMPLETION') IS NULL OR COL_LENGTH(N'dbo.INSPECTIONS', N'PO_FABRIC_AT_COMPLETION') IS NULL
   OR COL_LENGTH(N'dbo.INSPECTIONS', N'PO_COLOR_AT_COMPLETION') IS NULL OR COL_LENGTH(N'dbo.INSPECTIONS', N'PO_MRP_AT_COMPLETION') IS NULL
    SET @missing += N'dbo.INSPECTIONS snapshot columns ';
ELSE
BEGIN
    DECLARE @notFilled INT = 0;   -- dynamic SQL: the column is new, naming it directly would fail the batch if it were missing
    EXEC sys.sp_executesql N'SELECT @n = COUNT(*) FROM dbo.INSPECTIONS I JOIN dbo.INSPECTION_REQUESTS R ON R.INSP_ID = I.INSPECTION_ID
        JOIN dbo.POHEADER P ON P.POID = R.POID WHERE I.IS_COMPLETE = 1 AND I.PO_TOTAL_QTY_AT_COMPLETION IS NULL', N'@n INT OUTPUT', @n = @notFilled OUTPUT;
    IF @notFilled > 0 SET @missing += N'snapshot back-fill of completed reports ';
END
IF OBJECTPROPERTY(OBJECT_ID(N'dbo.TRG_INSPECTION_AUDIT_TRAIL'), N'ExecIsTriggerDisabled') = 1
    SET @missing += N'dbo.TRG_INSPECTION_AUDIT_TRAIL is disabled ';
IF @missing <> N''
BEGIN
    RAISERROR(N'STEP 3 FAILED. Not as expected: %s. Nothing after this point runs. Fix the error shown above and run the whole script again (it is safe to re-run).', 16, 1, @missing);
    SET NOEXEC ON;
END
ELSE
BEGIN
    PRINT N'STEP 3 done (4 routines checked).';
    EXEC sys.sp_set_session_context @key = N'qps_update_step', @value = 3;
END
GO

IF ISNULL(CAST(SESSION_CONTEXT(N'qps_update_step') AS INT), -1) <> 3
BEGIN
    RAISERROR(N'STEP 4 not started: STEP 3 did not finish (see the error above). Nothing from here on runs. Fix the cause and run the whole script again.', 16, 1);
    SET NOEXEC ON;
END
PRINT N'';
PRINT N'=== STEP 4 of 5: Bug fixes from the full review: 25 routines (23 procedures, 1 function, 1 trigger)';
PRINT CONCAT(N'    started ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
PRINT N'    (Database/migrations/2026-11-30-review-bug-fixes.sql)';
GO

/*
    2026-11-30 - bug fixes found in the full-project review (stored procedures, function, trigger).
    Run once on each existing QPS database (new databases get the same objects from Database/qps.sql);
    re-running it is harmless:
        sqlcmd -S <server> -d VMM_QPS -b -i Database/migrations/2026-11-30-review-bug-fixes.sql

    Quantity / status rules
      SP_CHANGE_OFFERED_QTY_BY_INSPECTOR  PO rule fixed (counted cancelled/abortive requests, 10% of the remainder) + per-PO lock
      SP_DOI_ASSIGNED_BY_QA               quantity checked with the PO rule; NULL quantity keeps the stored one; closed requests stay closed
      SP_ASSIGNED_INSPECTOR               closed requests stay closed; no inspection number used up without an inspector
      SP_SAVE_PO                          completed / cancelled / abortive requests can no longer be cancelled or edited
      SP_PO_OFFEREDQTY_UPDATE_DURING_INSPECTION  errors are raised instead of silently swallowed
      asn.POIR_ASN_Request_CRUD           CREATE: ship quantity from the inspection, balance checked under a lock,
                                          PO_NET_VALUE stored; UPDATE_GRC keeps PO_NET_VALUE when not sent; user code 60 chars;
                                          GET_BY_ID / GET_BY_INSPECTION column names match the C# model
    Factory audit
      SP_FACTORY_AUDIT_REQUEST_SAVE       temp vendor code read from the right counter; reject on a wrong status now fails;
                                          an APPROVED request can no longer be edited by sending DRAFT / SUBMITTED
      SP_FACTORY_AUDIT_CODE_GENERATE      next code after the highest one (deleted audits included) - no duplicate codes
    Sign-in
      auth.PRO_LOGIN_* / PRO_PASSWORD_RESET_TOKEN_*  user code NVARCHAR(60) (was cut to 10 characters)
      auth.PRO_LOGIN_LOOKUP               vendors no longer receive the modules / menus of an employee with the same code
      PRO_USER_LOGIN                      "no active role" check is for the user signing in
    Reports and lists
      SP_SEARCH_INSPECTIONS               minor defects compared with the MINOR allowance; requests without region / line 100 not dropped
      PRO_INSPECTION_DETAIL               PDF works for POs without a line 100/200/...; non-numeric line items tolerated
      PRO_QA_DASHBOARD                    non-numeric line items no longer break the QA mail list
    Other
      PRO_GET_BSR_FILTER_VALUES           @SEASON passed as a parameter (was pasted into dynamic SQL)
      PRO_INSERT_UPDATE_MENU_MASTER       changing a menu's parent works
      SP_MASTER_HIERARCHY_CRUD            no self / circular reporting; hierarchy query cannot loop
      PRO_INSERT_NEW_VENDOR_ADDRESS       clear error for an unknown vendor code
      GetCurrentWeek                      keeps its default when APPS_BSR is empty
      TRG_USER_MASTER_REGION_HISTORY      joins on ID, so region changes are logged even when EMP_CODE changes
*/

SET NOCOUNT ON;
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER FUNCTION [dbo].[GetCurrentWeek]()
returns varchar(10)
as
begin
DECLARE @RetValue as varchar(10)='202529'

Select @RetValue=ISNULL(Max(CALENDAR_WEEK), @RetValue) From APPS_BSR(NOLOCK)   -- keep the default when the table is empty

return @RetValue
end
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[PRO_GET_BSR_FILTER_VALUES]
    @USERID   INT = 0,
	@SEASON VARCHAR(10)='ALL',
	@WHERECLAUSE NVARCHAR(MAX) = '',
	@REQUIREDCOLNAMES VARCHAR(500) = 'ALL'

AS
BEGIN
    SET NOCOUNT ON;

    DECLARE 
        @BRAND_TYPE VARCHAR(MAX) = 'ALL',
        @DIV        VARCHAR(MAX) = 'ALL',
        @MC         VARCHAR(MAX) = 'ALL';

    -- GET USER-SPECIFIC FILTER VALUES
    SELECT 
        @BRAND_TYPE = ISNULL(BRAND_TYPE, 'ALL'),
        @DIV        = ISNULL(DIV, 'ALL'),
        @MC         = ISNULL(MC, 'ALL')
    FROM USER_MASTER
    WHERE ID = @USERID;

    DECLARE @SQL NVARCHAR(MAX) = '';

	 -- ADD SEASONS JSON FIELD
    SET @SQL += '
        (SELECT SEASON AS VALUE FROM ( SELECT DISTINCT SEASON  
         FROM BSR_SEASON_CALENDAR_WEEK WITH (NOLOCK)) A
         ORDER BY RIGHT(SEASON, 2) DESC,LEFT(SEASON, 2) DESC
         FOR JSON PATH) AS [SEASON|SEASON|1],';

    -- ADD WEEKS JSON FIELD
    SET @SQL += '
        (SELECT WEEK_DESC AS VALUE FROM ( SELECT DISTINCT 
            CALENDAR_WEEK,
            CALENDAR_WEEK + '' ~ '' + RIGHT(CALENDAR_WEEK, 2) + 
            '' ('' + CONVERT(VARCHAR, WOS, 3) + '' To '' + CONVERT(VARCHAR, WOE, 3) + '')'' AS WEEK_DESC
         FROM BSR_SEASON_CALENDAR_WEEK WITH (NOLOCK) WHERE CASE WHEN @SEASON = ''ALL'' THEN ''ALL'' ELSE SEASON END IN (SELECT VALUE FROM DBO.FN_SPLIT(@SEASON, '',''))) A
         ORDER BY CALENDAR_WEEK DESC
         FOR JSON PATH) AS [CALENDAR_WEEK|WEEK|1],';

    -- BUILD DYNAMIC FILTER JSON FIELDS
    SELECT 
        @SQL += '
        (SELECT DISTINCT ' + COLUMN_VALUE + ' AS VALUE
         FROM BSR_FILTER_DATA WITH (NOLOCK)
         WHERE 
             CASE WHEN @BRAND_TYPE = ''ALL'' THEN ''ALL'' ELSE BRAND_TYPE END IN (SELECT VALUE FROM DBO.FN_SPLIT(@BRAND_TYPE, '',''))
             AND CASE WHEN @DIV        = ''ALL'' THEN ''ALL'' ELSE DIV        END IN (SELECT VALUE FROM DBO.FN_SPLIT(@DIV, '',''))
             AND CASE WHEN @MC         = ''ALL'' THEN ''ALL'' ELSE MC         END IN (SELECT VALUE FROM DBO.FN_SPLIT(@MC, '',''))
             AND [' + COLUMN_NAME + '] IS NOT NULL
             AND LTRIM(RTRIM([' + COLUMN_NAME + '])) <> ''''' +
			 CASE WHEN LEN(@WHERECLAUSE) > 0 THEN ' AND ' + @WHERECLAUSE ELSE '' END + '
         FOR JSON PATH
        ) AS [' + COLUMN_NAME + '|' + COLUMN_TEXT + '|' + CAST(ISNULL(COL_SM_PER_ROW,1) AS VARCHAR) + '],'
    FROM BSR_FILTER_CONFIG  
    WHERE ACTIVE_STATUS = 1 AND CASE WHEN ISNULL(@REQUIREDCOLNAMES,'ALL')='ALL' THEN 'ALL' ELSE COLUMN_NAME END IN (SELECT VALUE FROM DBO.FN_SPLIT(@REQUIREDCOLNAMES, ','))
    ORDER BY SORTING_ORDER;

   

    -- REMOVE LAST COMMA
    SET @SQL = 'SELECT ' + LEFT(@SQL, LEN(@SQL) - 1) + ';';

    -- DEBUG PRINT
    PRINT @SQL;

    -- EXECUTE DYNAMIC SQL
    EXEC SP_EXECUTESQL 
        @SQL, 
        N'@BRAND_TYPE VARCHAR(MAX), @DIV VARCHAR(MAX), @MC VARCHAR(MAX), @SEASON VARCHAR(10)',
        @BRAND_TYPE = @BRAND_TYPE,
        @DIV        = @DIV,
        @MC         = @MC,
        @SEASON     = @SEASON;   -- passed as a parameter, not pasted into the SQL text
END

-- PRO_GET_BSR_FILTER_VALUES 3,'SS25','MRP IN (199.0000)','DIV,MC,PRICE_BAND_CATEGORY,BRAND_TYPE,COLOR,VENDOR'
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_FACTORY_AUDIT_REQUEST_SAVE]
(
    /* ── Identity ─────────────────────────────────────────────────────── */
    @AUDIT_REQ_ID           BIGINT          OUTPUT,     -- 0 = INSERT, >0 = UPDATE
    @USER_ID                INT,                        -- created / updated by

    /* ── Header fields ─────────────────────────────────────────────────── */
    @TEMP_VENDOR_CODE       VARCHAR(20)     = NULL,
    @BUSINESS_HEAD          INT,
    @AUDIT_DATE             DATE,
    @GST_NUMBER             VARCHAR(15),
    @VENDOR_NAME            VARCHAR(250),
    @REGISTERED_ADDRESS     VARCHAR(1000),
    @FACTORY_LOCATION       VARCHAR(1000),
    @CONTACT_NAME           VARCHAR(150),
    @CONTACT_NUMBER         VARCHAR(50),
    @CATEGORY               VARCHAR(500),
    @REQUESTED_BUYER_CODE   VARCHAR(150),
    @PRODUCT_CATEGORY       VARCHAR(500),
    @FACTORY_LICENCE_NUMBER VARCHAR(50),
    @FACTORY_AREA_SQFT      DECIMAL(10,3)   = NULL,
    @NUMBER_OF_EMPLOYEES    INT             = NULL,
    @GEN_ATTACHMENT_FIRST   VARCHAR(MAX)    = NULL,
    @GST_API_RAW_RESPONSE   NVARCHAR(MAX)   = NULL,
    @IS_COMPLETE            BIT             = 0,

    /* ── Workflow fields (UPDATE only) ─────────────────────────────────── */
    @REQ_STATUS             VARCHAR(20)     = NULL,     -- pass only to change status
    @REJECTION_REASON       VARCHAR(500)    = NULL,
    @APPROVED_BY            INT             = NULL,

    /* ── Promote to master (UPDATE only) ───────────────────────────────── */
    @PROMOTE_TO_MASTER      BIT             = 0,
    @VENDOR_MASTER_ID       INT             = NULL,

    /* ── Checklist detail rows (TVP) ───────────────────────────────────── */
    @Checklist              [dbo].[TVP_ChecklistUpsert]  READONLY,

    /* ── Output ────────────────────────────────────────────────────────── */
    @RECORD_ID              BIGINT          = 0  OUTPUT,
    @ERROR_CODE             INT             = 0  OUTPUT,
    @ERROR_MESSAGE          VARCHAR(500)    = 'Success' OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
    SET @REQ_STATUS = NULLIF(LTRIM(RTRIM(@REQ_STATUS)), '');   -- blank = no status change

    /* ── Working variables ─────────────────────────────────────────────── */
    DECLARE @Now            DATETIME = GETDATE(),
            @CurrentStatus  VARCHAR(20),
            @IsActive       BIT;

    BEGIN TRY

        /* ── Reset outputs ─────────────────────────────────────────────── */
        SET @ERROR_CODE    = 0;
        SET @ERROR_MESSAGE = 'Success';
        SET @RECORD_ID     = 0;


        /* A1. Mandatory header fields */
        IF LTRIM(RTRIM(ISNULL(@GST_NUMBER, ''))) = ''
            BEGIN
                RAISERROR('GST_NUMBER is required.', 16, 1);
                RETURN;
            END

        IF LTRIM(RTRIM(ISNULL(@VENDOR_NAME, ''))) = ''
            BEGIN
                RAISERROR('VENDOR_NAME is required.', 16, 1);
                RETURN;
            END

        /* A2. On UPDATE – verify record exists and is active */
        IF @AUDIT_REQ_ID > 0
            BEGIN
                SELECT  @CurrentStatus = [REQ_STATUS], @IsActive = [IS_ACTIVE] 
				FROM    [dbo].[FACTORY_AUDIT_REQUESTS]
                WHERE   [AUDIT_REQ_ID] = @AUDIT_REQ_ID;

                IF @CurrentStatus IS NULL
                    BEGIN
                        RAISERROR('Record not found. AUDIT_REQ_ID = %I64d.', 16, 1, @AUDIT_REQ_ID);
                        RETURN;
                    END

                IF @IsActive = 0
                    BEGIN
                        RAISERROR('Record is inactive and cannot be modified. AUDIT_REQ_ID = %I64d.', 16, 1, @AUDIT_REQ_ID);
                        RETURN;
                    END

                /* A3. Editing only allowed in DRAFT or REJECTED */
                IF @CurrentStatus NOT IN ('DRAFT', 'REJECTED') AND @REQ_STATUS IS NULL         -- pure field edit (not a workflow action)
                    BEGIN
                        RAISERROR('Record can only be edited in DRAFT or REJECTED status. Current status: %s.',16, 1, @CurrentStatus);
                        RETURN;
                    END
                IF @REQ_STATUS IN ('DRAFT', 'SUBMITTED') AND @CurrentStatus NOT IN ('DRAFT', 'REJECTED', 'SUBMITTED')
                    BEGIN
                        RAISERROR('Record can only be edited in DRAFT or REJECTED status. Current status: %s.',16, 1, @CurrentStatus);
                        RETURN;
                    END
            END

        /* A4. Approve/Reject workflow rules */
        IF @REQ_STATUS = 'APPROVED'
            BEGIN
                IF @CurrentStatus <> 'SUBMITTED'
                    BEGIN
                        RAISERROR('Only SUBMITTED requests can be approved. Current status: %s.',16, 1, @CurrentStatus);
                        RETURN;
                    END

                IF @APPROVED_BY IS NULL
                    BEGIN
                        RAISERROR('APPROVED_BY is required when approving a request.', 16, 1);
                        RETURN;
                    END
            END

        IF @REQ_STATUS = 'REJECTED'
            BEGIN
                IF @CurrentStatus <> 'SUBMITTED'
                    BEGIN
                        RAISERROR('Only SUBMITTED requests can be rejected. Current status: %s.', 16, 1, @CurrentStatus);
                        RETURN;
                    END

                IF LTRIM(RTRIM(ISNULL(@REJECTION_REASON, ''))) = ''
                    BEGIN
                        RAISERROR('REJECTION_REASON is required when rejecting a request.', 16, 1);
                        RETURN;
                    END
            END

        /* A5. Promote-to-master rules */
        IF @PROMOTE_TO_MASTER = 1
            BEGIN
                IF @CurrentStatus <> 'APPROVED'
                    BEGIN
                        RAISERROR('Only APPROVED requests can be promoted to master. Current status: %s.',16, 1, @CurrentStatus);
                        RETURN;
                    END

                IF @VENDOR_MASTER_ID IS NULL
                    BEGIN
                        RAISERROR('VENDOR_MASTER_ID is required when promoting to master.', 16, 1);
                        RETURN;
                    END

                IF EXISTS (SELECT 1 FROM [dbo].[FACTORY_AUDIT_REQUESTS]WHERE  [AUDIT_REQ_ID] = @AUDIT_REQ_ID AND [PROMOTED_TO_MASTER] = 1)
                    BEGIN
                        RAISERROR('Record has already been promoted to master.', 16, 1);
                        RETURN;
                    END
            END

        /* ==============================================================
           SECTION B – DML  (inside transaction)
           ============================================================== */

        BEGIN TRANSACTION;

        /* ──────────────────────────────────────────────────────────────
           B1.  INSERT header  (@AUDIT_REQ_ID = 0)
           ────────────────────────────────────────────────────────────── */
        IF @AUDIT_REQ_ID = 0
            BEGIN
				DECLARE @InspIdStr VARCHAR(20), @YearMonth CHAR(6) = FORMAT(GETDATE(), 'yyyyMM'), @NextNo INT;
				IF EXISTS (SELECT 1 FROM dbo.VENDOR_TEMP_CODE_TRACKER WHERE YEARMONTH = @YearMonth)
					BEGIN
						UPDATE dbo.VENDOR_TEMP_CODE_TRACKER	SET LASTNO = LASTNO + 1	WHERE YEARMONTH = @YearMonth;
						SELECT @NextNo = LASTNO	FROM dbo.VENDOR_TEMP_CODE_TRACKER WHERE YEARMONTH = @YearMonth;
					END
				ELSE
					BEGIN
						INSERT INTO dbo.VENDOR_TEMP_CODE_TRACKER (YEARMONTH, LASTNO) VALUES (@YearMonth, 1);
						SET @NextNo = 1;
					END

				SET @TEMP_VENDOR_CODE =  'TVC' +@YearMonth + RIGHT('0000' + CAST(@NextNo AS VARCHAR), 4); 

                INSERT INTO [dbo].[FACTORY_AUDIT_REQUESTS]
                (
                    [TEMP_VENDOR_CODE], [BUSINESS_HEAD],   [AUDIT_DATE],
                    [GST_NUMBER],       [VENDOR_NAME],      [REGISTERED_ADDRESS],
                    [FACTORY_LOCATION], [CONTACT_NAME],     [CONTACT_NUMBER],
                    [CATEGORY],         [REQUESTED_BUYER_CODE], [PRODUCT_CATEGORY],
                    [FACTORY_LICENCE_NUMBER], [FACTORY_AREA_SQFT], [NUMBER_OF_EMPLOYEES],
                    [GEN_ATTACHMENT_FIRST],   [GST_API_RAW_RESPONSE],
                    [PROMOTED_TO_MASTER], [REQ_STATUS], [IS_COMPLETE], [IS_ACTIVE],
                    [CREATED_BY], [CREATED_ON]
                )
                VALUES
                (
                    @TEMP_VENDOR_CODE,  @BUSINESS_HEAD,     @AUDIT_DATE,
                    @GST_NUMBER,        @VENDOR_NAME,       @REGISTERED_ADDRESS,
                    @FACTORY_LOCATION,  @CONTACT_NAME,      @CONTACT_NUMBER,
                    @CATEGORY,          @REQUESTED_BUYER_CODE, @PRODUCT_CATEGORY,
                    @FACTORY_LICENCE_NUMBER, @FACTORY_AREA_SQFT, @NUMBER_OF_EMPLOYEES,
                    @GEN_ATTACHMENT_FIRST,   @GST_API_RAW_RESPONSE,
                    0, 'DRAFT', @IS_COMPLETE, 1,
                    @USER_ID, @Now
                );

                SET @AUDIT_REQ_ID = SCOPE_IDENTITY();
            END

        /* ──────────────────────────────────────────────────────────────
           B2.  UPDATE header  (@AUDIT_REQ_ID > 0)
           ────────────────────────────────────────────────────────────── */
        ELSE
            BEGIN
                UPDATE [dbo].[FACTORY_AUDIT_REQUESTS]
                SET
                    [BUSINESS_HEAD]          = ISNULL(@BUSINESS_HEAD,           [BUSINESS_HEAD]),
                    [AUDIT_DATE]             = ISNULL(@AUDIT_DATE,              [AUDIT_DATE]),
                    [GST_NUMBER]             = ISNULL(@GST_NUMBER,              [GST_NUMBER]),
                    [VENDOR_NAME]            = ISNULL(@VENDOR_NAME,             [VENDOR_NAME]),
                    [REGISTERED_ADDRESS]     = ISNULL(@REGISTERED_ADDRESS,      [REGISTERED_ADDRESS]),
                    [FACTORY_LOCATION]       = ISNULL(@FACTORY_LOCATION,        [FACTORY_LOCATION]),
                    [CONTACT_NAME]           = ISNULL(@CONTACT_NAME,            [CONTACT_NAME]),
                    [CONTACT_NUMBER]         = ISNULL(@CONTACT_NUMBER,          [CONTACT_NUMBER]),
                    [CATEGORY]               = ISNULL(@CATEGORY,                [CATEGORY]),
                    [REQUESTED_BUYER_CODE]   = ISNULL(@REQUESTED_BUYER_CODE,    [REQUESTED_BUYER_CODE]),
                    [PRODUCT_CATEGORY]       = ISNULL(@PRODUCT_CATEGORY,        [PRODUCT_CATEGORY]),
                    [FACTORY_LICENCE_NUMBER] = ISNULL(@FACTORY_LICENCE_NUMBER,  [FACTORY_LICENCE_NUMBER]),
                    [FACTORY_AREA_SQFT]      = ISNULL(@FACTORY_AREA_SQFT,       [FACTORY_AREA_SQFT]),
                    [NUMBER_OF_EMPLOYEES]    = ISNULL(@NUMBER_OF_EMPLOYEES,      [NUMBER_OF_EMPLOYEES]),
                    [GEN_ATTACHMENT_FIRST]   = ISNULL(@GEN_ATTACHMENT_FIRST,    [GEN_ATTACHMENT_FIRST]),
                    [GST_API_RAW_RESPONSE]   = ISNULL(@GST_API_RAW_RESPONSE,    [GST_API_RAW_RESPONSE]),
                    [IS_COMPLETE]            = ISNULL(@IS_COMPLETE,             [IS_COMPLETE]),
                    -- Workflow status change
                    [REQ_STATUS]             = ISNULL(@REQ_STATUS,              [REQ_STATUS]),
                    [REJECTION_REASON]       = CASE
                                                   WHEN @REQ_STATUS = 'APPROVED' THEN NULL          -- clear on approval
                                                   WHEN @REQ_STATUS = 'REJECTED' THEN @REJECTION_REASON
                                                   ELSE [REJECTION_REASON]
                                               END,
                    [APPROVED_BY]            = CASE WHEN @REQ_STATUS = 'APPROVED' THEN @APPROVED_BY  ELSE [APPROVED_BY]  END,
                    [APPROVED_ON]            = CASE WHEN @REQ_STATUS = 'APPROVED' THEN @Now           ELSE [APPROVED_ON]  END,
                    -- Promote to master
                    [PROMOTED_TO_MASTER]     = CASE WHEN @PROMOTE_TO_MASTER = 1 THEN 1               ELSE [PROMOTED_TO_MASTER] END,
                    [VENDOR_MASTER_ID]       = CASE WHEN @PROMOTE_TO_MASTER = 1 THEN @VENDOR_MASTER_ID ELSE [VENDOR_MASTER_ID] END,
                    [PROMOTED_BY]            = CASE WHEN @PROMOTE_TO_MASTER = 1 THEN @USER_ID         ELSE [PROMOTED_BY]    END,
                    [PROMOTED_ON]            = CASE WHEN @PROMOTE_TO_MASTER = 1 THEN @Now             ELSE [PROMOTED_ON]    END,
                    -- Audit
                    [UPDATED_BY]             = @USER_ID,
                    [UPDATED_ON]             = @Now
                WHERE [AUDIT_REQ_ID] = @AUDIT_REQ_ID;
            END

        /* ──────────────────────────────────────────────────────────────
           B3.  MERGE checklist detail  (TVP = desired state)
                • TVP row CHECKLIST_ID IS NULL  → INSERT
                • TVP row CHECKLIST_ID > 0      → UPDATE matched DB row
                • DB row not present in TVP     → DELETE
                Skipped entirely when TVP is empty.
           ────────────────────────────────────────────────────────────── */
        IF EXISTS (SELECT 1 FROM @Checklist)
            BEGIN
                MERGE [dbo].[FACTORY_AUDIT_REQUEST_CHECKLIST] AS Target
                USING
                (
                    SELECT
                        [CHECKLIST_ID],
                        [CHECKLIST_MST_ID],
                        [STATUS],
                        [VALIDITY_DATE],
                        [REMARKS],
						[ATTACHMENTS]
                    FROM @Checklist
                ) AS Source
                ON  Target.[CHECKLIST_ID]  = Source.[CHECKLIST_ID]
                AND Target.[AUDIT_REQ_ID]  = @AUDIT_REQ_ID

                /* ── UPDATE existing checklist row ── */
                WHEN MATCHED THEN
                    UPDATE SET
                        [CHECKLIST_MST_ID] = Source.[CHECKLIST_MST_ID],
                        [STATUS]           = Source.[STATUS],
                        [VALIDITY_DATE]    = Source.[VALIDITY_DATE],
                        [REMARKS]          = Source.[REMARKS],
						[ATTACHMENTS]	   = Source.[ATTACHMENTS],
                        [UPDATED_BY]       = @USER_ID,
                        [UPDATED_ON]       = @Now

                /* ── INSERT new checklist row (CHECKLIST_ID IS NULL in TVP) ── */
                WHEN NOT MATCHED BY TARGET THEN
                    INSERT
                    (
                        [AUDIT_REQ_ID], [CHECKLIST_MST_ID], [STATUS],
                        [VALIDITY_DATE], [REMARKS],[ATTACHMENTS],
                        [CREATED_BY],   [CREATED_ON]
                    )
                    VALUES
                    (
                        @AUDIT_REQ_ID,  Source.[CHECKLIST_MST_ID], Source.[STATUS],
                        Source.[VALIDITY_DATE], Source.[REMARKS],Source.[ATTACHMENTS],
                        @USER_ID, @Now
                    )

                /* ── DELETE checklist rows removed by the caller ── */
                WHEN NOT MATCHED BY SOURCE AND Target.[AUDIT_REQ_ID] = @AUDIT_REQ_ID THEN
                    DELETE;
            END

        /* ──────────────────────────────────────────────────────────────
           B4.  Set output and commit
           ────────────────────────────────────────────────────────────── */
        SET @RECORD_ID = @AUDIT_REQ_ID;

        COMMIT TRANSACTION;

    END TRY

    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        SET @ERROR_CODE    = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH

END;
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_FACTORY_AUDIT_CODE_GENERATE]
    @AUDIT_CODE VARCHAR(30) OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @YEAR   VARCHAR(4) = CAST(YEAR(GETDATE()) AS VARCHAR(4));
    DECLARE @COUNT  INT;
    -- next number after the highest code of this year, deleted audits included (AUDIT_CODE is unique for all rows)
    SELECT  @COUNT = ISNULL(MAX(TRY_CAST(RIGHT(AUDIT_CODE, 5) AS INT)), 0) + 1
    FROM    AUDIT_REPORT WITH (UPDLOCK, HOLDLOCK)
    WHERE   AUDIT_CODE LIKE 'VMM-' + @YEAR + '-%';

    SET @AUDIT_CODE = 'VMM-' + @YEAR + '-' + RIGHT('00000' + CAST(@COUNT AS VARCHAR), 5);
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_CHANGE_OFFERED_QTY_BY_INSPECTOR]
(
    @USER_ID INT,                        -- created/updated by
	@INSP_ID BIGINT = NULL,
	@OFFERED_QTY DECIMAL(18,3) = NULL,
	@ERROR_CODE INT = 0 OUTPUT,             
    @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
	DECLARE @STATUS_CODE int,
	@TOTAL_QTY DECIMAL(18,3),
	@AvailableQty DECIMAL(18,3),
	@POID INT;
    BEGIN TRY
		SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Success';
		DECLARE @InspIdStr VARCHAR(20);
		SET @InspIdStr = CONVERT(VARCHAR(20), @INSP_ID);
        BEGIN TRANSACTION;

		SELECT @POID = POID FROM INSPECTION_REQUESTS WHERE INSP_ID = @INSP_ID;
		IF @POID IS NULL RAISERROR('Inspection request %s was not found.', 16, 1, @InspIdStr);
		-- one quantity change per PO at a time (same lock as SP_SAVE_PO / SP_SAVE_INSPECTION)
		DECLARE @LOCK_RESOURCE NVARCHAR(255) = CONCAT(N'QPS_PO_QTY_', @POID), @LOCK_RESULT INT;
		EXEC @LOCK_RESULT = sp_getapplock @Resource = @LOCK_RESOURCE, @LockMode = 'Exclusive', @LockOwner = 'Transaction', @LockTimeout = 10000;
		IF @LOCK_RESULT < 0 RAISERROR('Another save for this PO is in progress. Please try again in a moment.', 16, 1);
		SELECT @TOTAL_QTY = TOTAL_QTY FROM POHEADER WHERE POID = @POID;
		DECLARE @OPEN_QTY DECIMAL(18,3), @PASSED_QTY DECIMAL(18,3), @AVL_TEXT VARCHAR(20);
		SELECT @OPEN_QTY = ISNULL(SUM(OFFERED_QTY), 0) FROM INSPECTION_REQUESTS
		 WHERE POID = @POID AND STATUS_CODE NOT IN (7, 9, 10) AND INSP_ID <> @INSP_ID;
		SELECT @PASSED_QTY = ISNULL(SUM(B.OFFERED_QTY), 0) FROM INSPECTION_REQUESTS A
		  JOIN INSPECTIONS B ON A.INSP_ID = B.INSPECTION_ID
		 WHERE A.POID = @POID AND A.STATUS_CODE = 7 AND B.INSPECTION_RESULT = 1 AND A.INSP_ID <> @INSP_ID;
		SET @AvailableQty = CEILING(@TOTAL_QTY * 1.10) - (@OPEN_QTY + @PASSED_QTY);
		IF (@OFFERED_QTY > @AvailableQty)
		BEGIN
			SET @AVL_TEXT = FORMAT(IIF(@AvailableQty < 0, 0, @AvailableQty), '0.###');
			RAISERROR('Offered quantity is more than the available quantity (%s) for this PO.', 16, 1, @AVL_TEXT);
		END
        IF(@OFFERED_QTY >0)
        BEGIN
				UPDATE INSPECTION_REQUESTS
				SET 
					OFFERED_QTY=@OFFERED_QTY,
					LAST_UPDATED_ON = GETDATE(),
					UPDATED_BY = @USER_ID
				WHERE INSP_ID = @INSP_ID;
        END
		
        COMMIT TRANSACTION;
    END TRY

    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE =  ERROR_MESSAGE();
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_DOI_ASSIGNED_BY_QA]
(
    @USER_ID INT,                       
	@INSP_ID BIGINT ,
    @QA_ASSIGNED_DOI DATETIME = NULL,
	@OFFERED_QTY DECIMAL(18,3) = NULL,
	@ERROR_CODE INT = 0 OUTPUT,             
    @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
	DECLARE  @STATUS_CODE int, @POID INT, @TOTAL_QTY DECIMAL(18,3), @AvailableQty DECIMAL(18,3);
   

    BEGIN TRY
		SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Success';
		DECLARE @InspIdStr VARCHAR(20);
		SET @InspIdStr = CONVERT(VARCHAR(20), @INSP_ID);
        BEGIN TRANSACTION;
    -----------------------------------------
    -- 1. UPSERT DOI by QA
    -----------------------------------------
		SELECT @STATUS_CODE =
            CASE
                WHEN ISNULL(IS_DATE_ASSIGNED_BY_QA , 0) = 0 THEN 3 ELSE 4
            END
        FROM INSPECTION_REQUESTS WITH (NOLOCK)
        WHERE INSP_ID = @INSP_ID AND STATUS_CODE NOT IN (7, 9, 10);   -- completed / cancelled / abortive requests stay closed
		
		
		IF @STATUS_CODE IS NULL
			BEGIN
				RAISERROR (
					'Inspection request not found or already closed (INSP_ID = %s).',
					16,
					1,
				   @InspIdStr
				);
			END
		IF (@OFFERED_QTY IS NOT NULL)
		BEGIN
		SELECT @POID = POID FROM INSPECTION_REQUESTS WHERE INSP_ID = @INSP_ID;
		DECLARE @LOCK_RESOURCE NVARCHAR(255) = CONCAT(N'QPS_PO_QTY_', @POID), @LOCK_RESULT INT;
		EXEC @LOCK_RESULT = sp_getapplock @Resource = @LOCK_RESOURCE, @LockMode = 'Exclusive', @LockOwner = 'Transaction', @LockTimeout = 10000;
		IF @LOCK_RESULT < 0 RAISERROR('Another save for this PO is in progress. Please try again in a moment.', 16, 1);
		SELECT @TOTAL_QTY = TOTAL_QTY FROM POHEADER WHERE POID = @POID;
		DECLARE @OPEN_QTY DECIMAL(18,3), @PASSED_QTY DECIMAL(18,3), @AVL_TEXT VARCHAR(20);
		SELECT @OPEN_QTY = ISNULL(SUM(OFFERED_QTY), 0) FROM INSPECTION_REQUESTS
		 WHERE POID = @POID AND STATUS_CODE NOT IN (7, 9, 10) AND INSP_ID <> @INSP_ID;
		SELECT @PASSED_QTY = ISNULL(SUM(B.OFFERED_QTY), 0) FROM INSPECTION_REQUESTS A
		  JOIN INSPECTIONS B ON A.INSP_ID = B.INSPECTION_ID
		 WHERE A.POID = @POID AND A.STATUS_CODE = 7 AND B.INSPECTION_RESULT = 1 AND A.INSP_ID <> @INSP_ID;
		SET @AvailableQty = CEILING(@TOTAL_QTY * 1.10) - (@OPEN_QTY + @PASSED_QTY);
		IF (@OFFERED_QTY > @AvailableQty)
		BEGIN
			SET @AVL_TEXT = FORMAT(IIF(@AvailableQty < 0, 0, @AvailableQty), '0.###');
			RAISERROR('Offered quantity is more than the available quantity (%s) for this PO.', 16, 1, @AVL_TEXT);
		END
		END

		
        IF(@QA_ASSIGNED_DOI IS NOT NULL)
			BEGIN
					UPDATE INSPECTION_REQUESTS
					SET 
						QA_ASSIGNED_DOI =  @QA_ASSIGNED_DOI,
						IS_DATE_ASSIGNED_BY_QA =1,
						OFFERED_QTY=ISNULL(@OFFERED_QTY, OFFERED_QTY),
						STATUS_CODE=@STATUS_CODE,
						LAST_UPDATED_ON = GETDATE(),
						UPDATED_BY = @USER_ID
					WHERE INSP_ID = @INSP_ID;
			END

		
        COMMIT TRANSACTION;
    END TRY

    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_PO_OFFEREDQTY_UPDATE_DURING_INSPECTION]
(
	@INSP_ID BIGINT ,
    @OFFERED_QTY DECIMAL(18,3) 
)
AS
BEGIN
    SET NOCOUNT ON;
	DECLARE @AvailableQty int, @avlqty Varchar(20), @PO_NUMBER varchar(100),@POID int, @TOTAL_QTY int, @IROFFEREDQTY INT, @QAOFFEREDQTY INT, @AVAILABLE_QTY INT;
	
    BEGIN TRY
        BEGIN TRANSACTION;
		IF(@OFFERED_QTY > 0)
			BEGIN
			SELECT @POID=POID, @PO_NUMBER= PO_NUMBER , @TOTAL_QTY= TOTAL_QTY FROM POHEADER WHERE POID=(SELECT POID FROM INSPECTION_REQUESTS WHERE INSP_ID=@INSP_ID)
			IF (@OFFERED_QTY > CEILING(@TOTAL_QTY * 1.10))
				BEGIN
					RAISERROR (
						'Offered quantity exceeds the allowed 10 percent additional limit of the total quantity.',
						16,
						1,
						 ''
					);
				END
		
			-----------------------------------------
			-- Validation Logic
			-- 1. Fetch all inspection requests for the same PO where inspection is not completed (STATUS_CODE <> 7), excluding the current inspection request.
			-- 2. Fetch only completed inspection requests (STATUS_CODE = 7) where the inspection result is PASS (INSPECTION_RESULT = 1).
			-- 3. Calculate Available Quantity = Total PO Quantity – Sum of Offered Quantities.
			-- 4. Validate that the current Offered Quantity does not exceed 110% of the Available Quantity.
			-----------------------------------------
			-- 1. Fetch all inspection requests for the same PO where inspection is not completed (STATUS_CODE <> 7), excluding the current inspection request.
			SELECT @IROFFEREDQTY= ISNULL(SUM(A.OFFERED_QTY),0) FROM INSPECTION_REQUESTS A 
			INNER JOIN POHEADER C on A.POID=C.POID 
			WHERE C.POID=@POID AND STATUS_CODE NOT IN (7,9,10) AND A.INSP_ID !=@INSP_ID

			-- 2. Fetch only completed inspection requests (STATUS_CODE = 7) where the inspection result is PASS (INSPECTION_RESULT = 1).
			-- 3. Calculate Available Quantity = Total PO Quantity – Sum of Offered Quantities.
			SELECT @AVAILABLE_QTY =
				(
					(CEILING(@TOTAL_QTY * 1.10)) - (@IROFFEREDQTY+ISNULL(SUM(B.OFFERED_QTY),0))
				)
			FROM INSPECTION_REQUESTS A 
			INNER JOIN INSPECTIONS B on A.INSP_ID=B.INSPECTION_ID 
			INNER JOIN POHEADER C on A.POID=C.POID 
			WHERE C.POID=@POID AND STATUS_CODE=7  AND B.INSPECTION_RESULT=1 AND A.INSP_ID !=@INSP_ID
	
			-- 4. Validate that the current Offered Quantity does not exceed 110% of the Available Quantity.
	   
			SET @avlqty= CAST(@AVAILABLE_QTY as VARCHAR(20))
			IF(@AVAILABLE_QTY >0 )
				BEGIN
					IF(@OFFERED_QTY > @AVAILABLE_QTY) -- Check the 10% logic here
						BEGIN
							RAISERROR (
								'Offered quantity exceeds the permitted 10 percent tolerance above the total quantity. Available quantity: %s.',
								16,
								1,
								@avlqty 
							);
						END
				END
			ELSE
				BEGIN
					RAISERROR (
								'Available quantity is insufficient. Current available quantity: %s.',
								16,
								1,
								@avlqty 
							);
				END
	   
			
			INSERT INTO [dbo].[IROFRQTYLOGICCHECK]([PONumber],[IRId],[OfferedQty],[TotalQty],[FirstCheck],[IROfferedQty],[QAOfferedQty],[AvailableQty],[AvgQty],[SecondCheck])
			VALUES (@PO_NUMBER, @INSP_ID, @OFFERED_QTY , @TOTAL_QTY, (IIF(@OFFERED_QTY > CEILING(@TOTAL_QTY * 1.10), 1, 0)) ,@IROFFEREDQTY, @QAOFFEREDQTY, @AVAILABLE_QTY, @avlqty,(IIF(@OFFERED_QTY > CEILING(@AVAILABLE_QTY * 1.10), 1, 0)));

			UPDATE INSPECTION_REQUESTS
			SET 
				OFFERED_QTY = @OFFERED_QTY
			WHERE INSP_ID = @INSP_ID;
				
		END
        COMMIT TRANSACTION;
		
    END TRY

    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        THROW;   -- report the validation error instead of returning as if it had worked
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_SAVE_PO]
(
    @POID INT OUTPUT,                    -- if 0 -> INSERT, else UPDATE
    @PO_NUMBER VARCHAR(30),
    @VENDOR_CODE VARCHAR(30),
    @VENDOR_NAME VARCHAR(100),
    @FABRIC VARCHAR(255),
    @COLOR VARCHAR(100),
    @TOTAL_QTY DECIMAL(18,3),
	@APPARELS VARCHAR(50)= NULL,
	@CATEGORY VARCHAR(50)= NULL,
	@BUYER_NAME VARCHAR(50)= NULL,
	@MC VARCHAR(50)= NULL,
	@MC_TEXT VARCHAR(250)= NULL,
	@MRP DECIMAL(18,3)=NULL,
	@BUYER_ID VARCHAR(20)= NULL,
	@BRAND_ID VARCHAR(250)= NULL,
	@BRAND_ID2 VARCHAR(250)= NULL,
	@FIT VARCHAR(250)= NULL,
    @USER_ID INT,                        -- created/updated by
    @IS_CANCELLED BIT = 0,  
    -- Inspection Request (optional)
	@INSP_ID BIGINT = NULL,
    @INSPECTION_DATE DATETIME = NULL,
    @OFFERED_QTY DECIMAL(18,3) = NULL,
    @ADDRESS_ID INT = NULL,
	@REGION_ID INT= NULL,

	@INSPECTION_TYPE_ID INT= NULL,
	
	@IS_QC_AT_DC BIT = 0,
    -- TABLE TYPE
    @DETAILS TVP_PODETAIL READONLY,
	@RECORD_ID INT OUTPUT,  
	@ERROR_CODE INT = 0 OUTPUT,             
    @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
	DECLARE @AvailableQty int,
	@avlqty Varchar(20),
    @Now DATETIME,
    @MinAllowedDT DATETIME,
	@InitialTarget DATETIME,
    @SundayCount INT;
	
    BEGIN TRY
		SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Success';
		SET @RECORD_ID = 0;
        BEGIN TRANSACTION;

		IF(@IS_CANCELLED=1)
		BEGIN
			UPDATE INSPECTION_REQUESTS						
			SET 							
				LAST_UPDATED_ON = GETDATE(),
				UPDATED_BY = @USER_ID,
				STATUS_CODE= case when @IS_CANCELLED = 1 then 9 else 2 end
			WHERE INSP_ID = @INSP_ID AND STATUS_CODE NOT IN (7, 9, 10);
			IF @@ROWCOUNT = 0
				RAISERROR('This inspection request is already completed, cancelled or abortive and cannot be cancelled.', 16, 1);
			SET @RECORD_ID = @INSP_ID;
		END
		ELSE
		BEGIN

		-- FIX 1: NULL means "new". Treat NULL as 0 so every "= 0" and "!= @INSP_ID" check below works
		-- (with NULL, "!=" is never true, so the quantity sums ignored every row and the checks were skipped).
		SET @INSP_ID = ISNULL(@INSP_ID, 0);
		SET @POID    = ISNULL(@POID, 0);

		-- N11: one quantity-changing save per PO at a time (same lock as SP_SAVE_INSPECTION). The transaction is
		-- already open, so the quantity validation below runs under the lock. A PO that is new to QPS is locked
		-- by its number, so two vendors cannot create it twice at the same moment.
		DECLARE @LOCK_RESOURCE NVARCHAR(255) =
			IIF(@POID > 0, CONCAT(N'QPS_PO_QTY_', @POID), CONCAT(N'QPS_PO_NEW_', LTRIM(RTRIM(@PO_NUMBER)))),
			@LOCK_RESULT INT;
		EXEC @LOCK_RESULT = sp_getapplock @Resource = @LOCK_RESOURCE, @LockMode = 'Exclusive', @LockOwner = 'Transaction', @LockTimeout = 10000;
		IF (@LOCK_RESULT < 0)
			RAISERROR('Another request for PO %s is being saved. Please try again in a moment.', 16, 1, @PO_NUMBER);

		-- CHANGE 1: existing PO -> validate against the quantity stored in QPS (last SAP sync),
		-- never the value sent by the screen (E5, N10).
		IF (@POID > 0)
		BEGIN
			SELECT @TOTAL_QTY = TOTAL_QTY FROM POHEADER WHERE POID = @POID;

			-- FIX 4: an unknown POID must not fall back to the screen's quantity.
			IF (@@ROWCOUNT = 0)
			BEGIN
				RAISERROR('PO %s (POID %d) was not found in QPS. Refresh the PO from SAP and try again.', 16, 1, @PO_NUMBER, @POID);
			END
		END

		IF(@INSP_ID=0)
		BEGIN
			IF EXISTS (SELECT 1 FROM INSPECTION_REQUESTS WHERE POID = @POID AND STATUS_CODE NOT IN (7,9,10))
			BEGIN
				-- FIX 2: no RETURN after RAISERROR (severity 16 inside TRY jumps straight to CATCH).
				RAISERROR('Last Inspection request is under process. PO: %s', 16, 1,@PO_NUMBER);
		   
			END
		END
		
		IF(@IS_QC_AT_DC=0)
			BEGIN
				IF(@INSP_ID=0)
					BEGIN
						SET @Now  = GETDATE();
					END
				ELSE
					BEGIN
						SELECT @Now = CREATED_ON FROM INSPECTION_REQUESTS WHERE INSP_ID = @INSP_ID;
					END
					-- Initial 48-hour target
				SET @InitialTarget  = DATEADD(HOUR, 48, @Now);

				-- Count number of Sundays crossed
				SET @SundayCount =
				(
					SELECT COUNT(*)
					FROM
					(
						SELECT TOP (DATEDIFF(DAY, @Now, @InitialTarget) + 1)
								DATEADD(DAY, ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1, CAST(@Now AS DATE)) AS D
						FROM master..spt_values
					) X
					WHERE DATENAME(WEEKDAY, D) = 'Sunday'
				);

				SET @MinAllowedDT = DATEADD(HOUR, 48 + (@SundayCount * 24), @Now);

				DECLARE @InspIdStr VARCHAR(500);
				SET @InspIdStr ='MINIMUM ALLOWD : '+ CONVERT(VARCHAR(50), @MinAllowedDT)+ ',  INSERTED : ' + CONVERT(VARCHAR(50), @INSPECTION_DATE);
				IF @INSPECTION_DATE IS NOT NULL   AND @INSPECTION_DATE < @MinAllowedDT
					BEGIN
						RAISERROR (
							'Please select a Date of Inspection that is at least 48 working hours  later (Sundays excluded).  %s.',
							16,
							1,
							 @InspIdStr
						);
					END
			END
		IF(@IS_QC_AT_DC=1)
			BEGIN
				SET @REGION_ID=1;-- All QC AT DC Request will go to Ram Prakash Soni Ji.
			END
		-----------------------------------------
		-- 1. INSERT or UPDATE POHEADER
		-----------------------------------------

		 -- Change here to apply 10% exceed logic 
	  
			IF (@OFFERED_QTY > CEILING(@TOTAL_QTY * 1.10)) --(@TOTAL_QTY<@OFFERED_QTY)
				BEGIN
					RAISERROR (
						'Offered quantity exceeds the allowed 10 percent additional limit of the total quantity.',
						16,
						1,
						 ''
					);
				END
		
			IF(@POID = 0)
			BEGIN
			   IF EXISTS (SELECT 1 FROM POHEADER WHERE PO_NUMBER = @PO_NUMBER)
                 BEGIN
                     -- FIX 2: no RETURN after RAISERROR.
                     RAISERROR('PO_NUMBER %s already exists.', 16, 1, @PO_NUMBER);
							
                 END
				INSERT INTO POHEADER
				(
					PO_NUMBER, VENDOR_CODE, VENDOR_NAME, FABRIC, COLOR,TOTAL_QTY, APPARELS,CATEGORY,BUYER_NAME,BUYER_ID,MC,MC_TEXT,MRP,BRAND_ID,BRAND_ID2,FIT, CREATED_ON, CREATED_BY
				)
				VALUES
				(
					@PO_NUMBER, @VENDOR_CODE, @VENDOR_NAME, @FABRIC, @COLOR, @TOTAL_QTY, @APPARELS, @CATEGORY, @BUYER_NAME, @BUYER_ID,@MC,@MC_TEXT,@MRP, @BRAND_ID,@BRAND_ID2,@FIT,GETDATE(), @USER_ID
				);

				SET @POID = SCOPE_IDENTITY();

					-----------------------------------------
					-- 2. UPSERT PODETAIL using MERGE
					-----------------------------------------
					MERGE PODETAIL AS Target
					USING (
						SELECT 
							PO_DETAILS_ID,
							LINE_ITEM, ARTICLE, ARTICLE_DESC, 
							PREPACK_QTY, PURCHASE_TOT_QTY,
							PREPACK_QTY_EACHES, EACHES,MRP,ATTYP,
							CREATED_BY, UPDATED_BY
						FROM @DETAILS
					) AS Source
					ON Target.PO_DETAILS_ID = Source.PO_DETAILS_ID  AND Target.POID = @POID

					WHEN MATCHED THEN 
						UPDATE SET
							LINE_ITEM = Source.LINE_ITEM,
							ARTICLE = Source.ARTICLE,
							ARTICLE_DESC = Source.ARTICLE_DESC,
							PREPACK_QTY = Source.PREPACK_QTY,
							PURCHASE_TOT_QTY = Source.PURCHASE_TOT_QTY,
							PREPACK_QTY_EACHES = Source.PREPACK_QTY_EACHES,
							EACHES = Source.EACHES,
							MRP = Source.MRP,
							ATTYP = Source.ATTYP,
							LAST_UPDATED_ON = GETDATE(),
							UPDATED_BY = Source.UPDATED_BY

					WHEN NOT MATCHED BY TARGET THEN
						INSERT 
						(
							POID, LINE_ITEM, ARTICLE, ARTICLE_DESC,
							PREPACK_QTY, PURCHASE_TOT_QTY, 
							PREPACK_QTY_EACHES, EACHES,MRP,ATTYP,
							CREATED_ON, CREATED_BY
						)
						VALUES
						(
							@POID, Source.LINE_ITEM, Source.ARTICLE, Source.ARTICLE_DESC,
							Source.PREPACK_QTY, Source.PURCHASE_TOT_QTY,
							Source.PREPACK_QTY_EACHES, Source.EACHES,Source.MRP,Source.ATTYP,
							GETDATE(), Source.CREATED_BY
						)

					WHEN NOT MATCHED BY SOURCE AND Target.POID = @POID THEN
						DELETE;     -- remove deleted rows
				-----------------------------------------

			END
			-----------------------------------------
			--Offered quantity exceeds the allowed 10% additional limit of the total quantity.
			-- 3. UPSERT INSPECTION REQUEST
			-- Validation Logic
			-- 1. Fetch all inspection requests for the same PO where inspection is not completed (STATUS_CODE <> 7), excluding the current inspection request.
			-- 2. Fetch only completed inspection requests (STATUS_CODE = 7) where the inspection result is PASS (INSPECTION_RESULT = 1).
			-- 3. Calculate Available Quantity = Total PO Quantity – Sum of Offered Quantities.
			-- 4. Validate that the current Offered Quantity does not exceed 110% of the Available Quantity.
			-----------------------------------------
			-- FIX 3: same type as the quantities (DECIMAL(18,3)), so 10.5 is no longer cut to 10.
			DECLARE @IROFFEREDQTY DECIMAL(18,3), @QAOFFEREDQTY DECIMAL(18,3), @AVAILABLE_QTY DECIMAL(18,3)
			-- 1. Fetch all inspection requests for the same PO where inspection is not completed (STATUS_CODE <> 7), excluding the current inspection request.
			SELECT @IROFFEREDQTY= ISNULL(SUM(A.OFFERED_QTY),0) FROM INSPECTION_REQUESTS A 
			LEFT JOIN POHEADER C on A.POID=C.POID 
			WHERE C.POID=@POID AND STATUS_CODE NOT IN (7,9,10) AND A.INSP_ID !=@INSP_ID

			-- 2. Fetch only completed inspection requests (STATUS_CODE = 7) where the inspection result is PASS (INSPECTION_RESULT = 1).
			-- 3. Calculate Available Quantity = Total PO Quantity – Sum of Offered Quantities.
			SELECT @AVAILABLE_QTY =
				(
				(CEILING(@TOTAL_QTY * 1.10)) - (@IROFFEREDQTY+ISNULL(SUM(B.OFFERED_QTY),0))
				)
			FROM INSPECTION_REQUESTS A 
			LEFT JOIN INSPECTIONS B on A.INSP_ID=B.INSPECTION_ID 
			LEFT JOIN POHEADER C on A.POID=C.POID 
			WHERE C.POID=@POID AND STATUS_CODE=7  AND B.INSPECTION_RESULT=1 AND A.INSP_ID !=@INSP_ID
	
			-- 4. Validate that the current Offered Quantity does not exceed 110% of the Available Quantity.
	   
			-- FIX 3: show 120 or 10.5, not 120.000 or 10.500.
			SET @avlqty = FORMAT(@AVAILABLE_QTY, '0.###')
			IF(@AVAILABLE_QTY >0 )
				BEGIN
					IF(@OFFERED_QTY > @AVAILABLE_QTY) -- Check the 10% logic here
						BEGIN
							RAISERROR (
								'Offered quantity exceeds the permitted 10 percent tolerance above the total quantity. Available quantity: %s.',
								16,
								1,
								@avlqty 
							);
						END
				END
			ELSE
				BEGIN
					-- CHANGE 2 (E3): no confusing negative "available" figure.
					SET @avlqty = FORMAT(IIF(@AVAILABLE_QTY < 0, 0, ISNULL(@AVAILABLE_QTY, 0)), '0.###');
					RAISERROR (
						'PO %s quantity is fully consumed (available quantity: %s). No further inspection request can be raised.',
						16,
						1,
						@PO_NUMBER,
						@avlqty
					);
				END
	   
	   
			INSERT INTO [dbo].[IROFRQTYLOGICCHECK]([PONumber],[IRId],[OfferedQty],[TotalQty],[FirstCheck],[IROfferedQty],[QAOfferedQty],[AvailableQty],[AvgQty],[SecondCheck])
			VALUES (@PO_NUMBER, @INSP_ID, @OFFERED_QTY , @TOTAL_QTY, (IIF(@OFFERED_QTY > CEILING(@TOTAL_QTY * 1.10), 1, 0)) ,@IROFFEREDQTY, @QAOFFEREDQTY, @AVAILABLE_QTY, @avlqty,(IIF(@OFFERED_QTY > CEILING(@AVAILABLE_QTY * 1.10), 1, 0)));

			IF(@INSPECTION_DATE IS NOT NULL AND @OFFERED_QTY > 0 AND @ADDRESS_ID IS NOT NULL)
				BEGIN
					IF(@INSP_ID = 0)
						BEGIN
							INSERT INTO INSPECTION_REQUESTS
							(
								POID, OFFERED_QTY, DATE_OF_INSPECTION, ADDRESS_ID, REGION_ID,STATUS_CODE, 
								INSPECTION_TYPE_ID, IS_QC_AT_DC, CREATED_ON, CREATED_BY, LAST_UPDATED_ON, UPDATED_BY
							)
							VALUES
							(
								@POID, @OFFERED_QTY, @INSPECTION_DATE, @ADDRESS_ID, @REGION_ID,1, 
								@INSPECTION_TYPE_ID, @IS_QC_AT_DC, GETDATE(), @USER_ID, GETDATE(), @USER_ID
							);
							SET @RECORD_ID = SCOPE_IDENTITY();
						END
					ELSE
						BEGIN
							UPDATE INSPECTION_REQUESTS
							SET 
								OFFERED_QTY = @OFFERED_QTY,
								DATE_OF_INSPECTION = @INSPECTION_DATE,
								ADDRESS_ID = @ADDRESS_ID,
								REGION_ID = @REGION_ID,
								INSPECTION_TYPE_ID = @INSPECTION_TYPE_ID, 
								IS_QC_AT_DC=@IS_QC_AT_DC,
								LAST_UPDATED_ON = GETDATE(),
								UPDATED_BY = @USER_ID,
								STATUS_CODE= case when @IS_CANCELLED = 1 then 9 else 2 end
							WHERE INSP_ID = @INSP_ID AND STATUS_CODE NOT IN (7, 9, 10);
							IF @@ROWCOUNT = 0
								RAISERROR('This inspection request is already completed, cancelled or abortive and cannot be changed.', 16, 1);
							SET @RECORD_ID = @INSP_ID;
						END
			END
			ELSE
				BEGIN
					RAISERROR (
						'Date of Inspection & Offered Qty and Address field is required.',
						16,
						1,
						 ''
					);
				END
		END
        COMMIT TRANSACTION;
		
    END TRY

    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_LOGIN_LOOKUP]
	@ACCOUNT_TYPE           VARCHAR(20), 
	@USER_CODE           NVARCHAR(60)  
AS
BEGIN
    SET NOCOUNT ON;

		--insert into ProcParaTest values('AccountType: '+@ACCOUNT_TYPE +' | UserCode: '+@USER_CODE+' | InsertedAt: '+ Convert(varchar, GETDATE(),9));
		--INSERT INTO auth.UserSecurity (UserId, AccountType, PasswordHash, SecurityStamp, FailedLoginCount, LockoutEndUtc)
  --      SELECT um.EMP_CODE, 'Employee','', CONVERT(NVARCHAR(64), NEWID()), 0, NULL
  --      FROM USER_MASTER um
  --      WHERE NOT EXISTS (SELECT 1 FROM auth.UserSecurity s
  --                        WHERE s.UserId = um.EMP_CODE AND s.AccountType = 'Employee');
        
  --      INSERT INTO auth.UserSecurity (UserId, AccountType, PasswordHash, SecurityStamp, FailedLoginCount, LockoutEndUtc)
  --      SELECT um.VENDOR_CODE, 'Vendor', PASSWORD, CONVERT(NVARCHAR(64), NEWID()), 0, NULL
  --      FROM VENDORS_MASTER um
  --      WHERE NOT EXISTS (SELECT 1 FROM auth.UserSecurity s
  --                WHERE s.UserId = um.VENDOR_CODE AND s.AccountType = 'Vendor');  REGION_IDS, GST_NO 



			
		SELECT u.ID,u.USERCODE, u.USERNAME,u.MOBILENUMBER, u.EMAIL, u.DISPLAYNAME, 
			   s.PasswordHash AS PASSWORDHASH, s.SecurityStamp AS SECURITYSTAMP, u.ISACTIVE, s.FailedLoginCount AS FAILEDLOGINCOUNT, 
			   s.LockoutEndUtc AS LOCKOUTENDUTC, u.ROLEID, ISNULL( REGION_IDS,'') REGION_IDS , ISNULL( GST_NO,'') GST_NO , s.MustChangePassword AS MUSTCHANGEPASSWORD,  
			   u.ACCOUNTTYPE
		FROM  auth.vw_AuthUser u
					LEFT JOIN auth.UserSecurity s ON s.UserId = u.USERCODE AND s.AccountType=u.AccountType
		WHERE u.USERCODE = @USER_CODE AND u.AccountType=@ACCOUNT_TYPE;

		SELECT MENU,CMS,MEDIA,USER_MANAGEMENT FROM USER_MASTER A INNER JOIN ROLE_MASTER B ON A.ROLE_ID=B.ID WHERE EMP_CODE=@USER_CODE AND EMP_STATUS=1 AND ACTIVE_STATUS=1 AND @ACCOUNT_TYPE = 'Employee'
		SELECT C.ID,C.LABEL, C.URL,PARENT_ID,PAGE_TITLE,PAGE_DESCRIPTION,PAGE_KEYWORDS,PERMISSION FROM USER_ROLE_DETAILS A INNER JOIN USER_MASTER B ON A.USER_ID=B.ID INNER JOIN MENU_MASTER C ON A.MENU_ID=C.ID WHERE B.EMP_CODE=@USER_CODE AND C.ACTIVE_STATUS=1 AND @ACCOUNT_TYPE = 'Employee'  ORDER BY C.[ORDER]

END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_LOGIN_RECORD_FAILED_COUNT]
    @ACCOUNT_TYPE  VARCHAR(20),
    @USER_CODE     NVARCHAR(60),
    @NOW_UTC       DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Result TABLE (FAILED_LOGIN_COUNT INT);

    BEGIN TRY
        BEGIN TRANSACTION;

        -- UPDLOCK + HOLDLOCK: two simultaneous wrong-password attempts can't both
        -- miss the row and insert twice, and increments are never lost.
        UPDATE s WITH (UPDLOCK, HOLDLOCK)
           SET s.FailedLoginCount = ISNULL(s.FailedLoginCount, 0) + 1,
               s.UpdatedUtc       = @NOW_UTC
        OUTPUT inserted.FailedLoginCount INTO @Result (FAILED_LOGIN_COUNT)
          FROM auth.UserSecurity AS s
         WHERE s.UserId      = @USER_CODE
           AND s.AccountType = @ACCOUNT_TYPE;

        IF @@ROWCOUNT = 0
        BEGIN
            INSERT INTO auth.UserSecurity (UserId, AccountType, SecurityStamp, FailedLoginCount, UpdatedUtc)
            OUTPUT inserted.FailedLoginCount INTO @Result (FAILED_LOGIN_COUNT)
            VALUES (@USER_CODE, @ACCOUNT_TYPE, CONVERT(NVARCHAR(64), NEWID()), 1, @NOW_UTC);   -- SecurityStamp is NOT NULL
        END

        COMMIT TRANSACTION;

        SELECT FAILED_LOGIN_COUNT FROM @Result;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_LOGIN_LOCKOUT]
    @ACCOUNT_TYPE     VARCHAR(20),
    @USER_CODE        NVARCHAR(60),
    @LOCKOUT_END_UTC  DATETIMEOFFSET,
    @NOW_UTC          DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- Lock the row (or the key range if it doesn't exist yet) so a concurrent
        -- failed-login call can't insert a duplicate between the UPDATE and INSERT.
        UPDATE s WITH (UPDLOCK, HOLDLOCK)
           SET s.FailedLoginCount = 0,          -- fresh attempts once the lockout expires
               s.LockoutEndUtc    = @LOCKOUT_END_UTC,
               s.UpdatedUtc       = @NOW_UTC
          FROM auth.UserSecurity AS s
         WHERE s.UserId      = @USER_CODE
           AND s.AccountType = @ACCOUNT_TYPE;

        -- Replaces EnsureSecurityRow: create the row already locked out.
        IF @@ROWCOUNT = 0
        BEGIN
            INSERT INTO auth.UserSecurity (UserId, AccountType, SecurityStamp, FailedLoginCount, LockoutEndUtc, UpdatedUtc)
            VALUES (@USER_CODE, @ACCOUNT_TYPE, CONVERT(NVARCHAR(64), NEWID()), 0, @LOCKOUT_END_UTC, @NOW_UTC);   -- SecurityStamp is NOT NULL
        END

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_LOGIN_CLEAR_LOCKOUT]
    @ACCOUNT_TYPE  VARCHAR(20),
    @USER_CODE     NVARCHAR(60),
    @NOW_UTC       DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;

    UPDATE auth.UserSecurity
       SET FailedLoginCount = 0,
           LockoutEndUtc    = NULL,
           UpdatedUtc       = @NOW_UTC
     WHERE UserId      = @USER_CODE
       AND AccountType = @ACCOUNT_TYPE
       AND (FailedLoginCount <> 0 OR LockoutEndUtc IS NOT NULL);   -- skip the write when already clear
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_LOGIN_SET_PASSWORD]
    @ACCOUNT_TYPE         VARCHAR(20),
    @USER_CODE            NVARCHAR(60),
    @PASSWORD_HASH        NVARCHAR(500),
    @ROTATE_STAMP         BIT,
    @NEW_SECURITY_STAMP   NVARCHAR(100),
    @NOW_UTC              DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        UPDATE s WITH (UPDLOCK, HOLDLOCK)
           SET s.PasswordHash       = @PASSWORD_HASH,
               s.SecurityStamp      = CASE WHEN @ROTATE_STAMP = 1 THEN @NEW_SECURITY_STAMP ELSE s.SecurityStamp END,
               s.MustChangePassword = 0,
               s.PasswordChangedUtc = @NOW_UTC,
               s.UpdatedUtc         = @NOW_UTC
          FROM auth.UserSecurity AS s
         WHERE s.UserId      = @USER_CODE
           AND s.AccountType = @ACCOUNT_TYPE;

        -- Replaces EnsureSecurityRow: first password for this user.
        IF @@ROWCOUNT = 0
        BEGIN
            INSERT INTO auth.UserSecurity
                (UserId, AccountType, PasswordHash, SecurityStamp, MustChangePassword,
                 FailedLoginCount, LockoutEndUtc, PasswordChangedUtc, UpdatedUtc)
            VALUES
                (@USER_CODE, @ACCOUNT_TYPE, @PASSWORD_HASH, @NEW_SECURITY_STAMP, 0,
                 0, NULL, @NOW_UTC, @NOW_UTC);
        END

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_PASSWORD_RESET_TOKEN_ISSUE]
    @ACCOUNT_TYPE  VARCHAR(20),
    @USER_CODE     NVARCHAR(60),
    @TOKEN_HASH    VARCHAR(128),        -- match your column: e.g. NVARCHAR(128) if you store hex/Base64
    @EXPIRES_UTC   DATETIMEOFFSET,
    @NOW_UTC       DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        -- Only one live token per user: issuing a new one invalidates the previous link.
        -- UPDLOCK + HOLDLOCK keeps two simultaneous "forgot password" clicks from
        -- both inserting and leaving two valid links.
        DELETE t
          FROM auth.PasswordResetToken AS t WITH (UPDLOCK, HOLDLOCK)
         WHERE t.UserId      = @USER_CODE
           AND t.AccountType = @ACCOUNT_TYPE;

        INSERT INTO auth.PasswordResetToken (TokenHash, UserId, AccountType, ExpiresUtc, CreatedUtc)
        VALUES (@TOKEN_HASH, @USER_CODE, @ACCOUNT_TYPE, @EXPIRES_UTC, @NOW_UTC);

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH

    -- Housekeeping outside the transaction: expired tokens of ALL users.
    -- Kept separate so it never holds locks on other users' rows during the issue.
    DELETE FROM auth.PasswordResetToken
     WHERE ExpiresUtc <= @NOW_UTC;
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [auth].[PRO_PASSWORD_RESET_TOKEN_REDEEM]
    @TOKEN_HASH  VARCHAR(128),        -- same type as ISSUE / FIND
    @NOW_UTC     DATETIMEOFFSET
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Deleted TABLE
    (
        USER_CODE     NVARCHAR(60),
        ACCOUNT_TYPE  VARCHAR(20),
        EXPIRES_UTC   DATETIMEOFFSET
    );
    -- Atomic: two requests racing with the same link can't both get a row back.
    -- Expired tokens are deleted too, but return no user.
    DELETE FROM auth.PasswordResetToken
    OUTPUT deleted.UserId, deleted.AccountType, deleted.ExpiresUtc
      INTO @Deleted (USER_CODE, ACCOUNT_TYPE, EXPIRES_UTC)
     WHERE TokenHash = @TOKEN_HASH;

    SELECT TOP (1) USER_CODE, ACCOUNT_TYPE
      FROM @Deleted
     WHERE EXPIRES_UTC > @NOW_UTC;
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_SEARCH_INSPECTIONS]
(
    @CMD            VARCHAR(100),
    @STRFIELD       VARCHAR(50),
    @RequestType    VARCHAR(20)    = 'VIEW',
	@SubType    VARCHAR(20)    = 'ALL',
	@IS_QC_AT_DC BIT = 0,
    @VendorIds      VARCHAR(MAX)   = NULL,
    @BuyerIds       VARCHAR(MAX)   = NULL,
    @CategoryIds    VARCHAR(MAX)   = NULL,
    @ProductIds     VARCHAR(MAX)   = NULL,
    @InspectorIds   VARCHAR(MAX)   = NULL,
    @Mrp            DECIMAL(10,2)  = NULL,
    @PONumber       VARCHAR(20)    = NULL,
    @InspectionNumber VARCHAR(20)  = NULL,
    @FromDate       DATE           = NULL,
    @ToDate         DATE           = NULL,
    @PageNumber     INT            = 1,
    @PageSize       INT            = 20,
    @TotalCount     INT OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
	DECLARE @ROLEID INT;
	DECLARE @IdCsv NVARCHAR(MAX), @SDATE DATETIME=GETDATE();
	SELECT @ROLEID=ROLE_ID FROM USER_MASTER WHERE EMP_CODE = @STRFIELD;

	INSERT INTO TestCases_SP_SEARCH_INSPECTIONS (TestDescription, CMD, STRFIELD, RequestType, SubType, VendorIds, BuyerIds, CategoryIds, ProductIds, InspectorIds, Mrp, PONumber, InspectionNumber, FromDate, ToDate,IsQcAtDc)
	VALUES ('Test Cases', ISNULL(@CMD, ''), @STRFIELD, @RequestType, @SubType, @VendorIds, @BuyerIds, @CategoryIds, @ProductIds, @InspectorIds, @Mrp, @PONumber, @InspectionNumber, @FromDate, @ToDate,@IS_QC_AT_DC)
   
	IF (@CMD IN ('GET_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS', 'GET_BUYER_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS', 'GET_VENDOR_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS','GET_QA_WISE_INSPECTIONS_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS'))
    BEGIN
		
		IF OBJECT_ID('tempdb..#REGION_SCOPE_LIST')  IS NOT NULL DROP TABLE #REGION_SCOPE_LIST;
		IF OBJECT_ID('tempdb..#EMP_LIST')      IS NOT NULL DROP TABLE #EMP_LIST;
		IF OBJECT_ID('tempdb..#IR_LIST')                IS NOT NULL DROP TABLE #IR_LIST;
		IF OBJECT_ID('tempdb..#POD_LIST')               IS NOT NULL DROP TABLE #POD_LIST;
		IF OBJECT_ID('tempdb..#IRF_LIST')			   IS NOT NULL DROP TABLE #IRF_LIST;

		CREATE TABLE #IRF_LIST (POID INT,INSP_ID INT,DATE_OF_INSPECTION DATETIME,CREATED_ON DATETIME);
		CREATE UNIQUE CLUSTERED INDEX IX_IRF_INSP  ON #IRF_LIST (INSP_ID);
		CREATE NONCLUSTERED INDEX IX_IRF_POID      ON #IRF_LIST (POID);
		CREATE NONCLUSTERED INDEX IX_IRF_DATEOFINS ON #IRF_LIST (DATE_OF_INSPECTION);
		CREATE NONCLUSTERED INDEX IX_IRF_CREATED_ON ON #IRF_LIST (CREATED_ON);

		CREATE TABLE #REGION_SCOPE_LIST (REGION_ID INT);
		CREATE TABLE #EMP_LIST(EMP_CODE VARCHAR(50), EMP_NAME VARCHAR(100), EMAIL_ID VARCHAR(100), MOBILE_NO VARCHAR(100),ROLE_ID INT, ROLE_NAME VARCHAR(100), REPORTING_EMP_ID VARCHAR(100), REPORTING_MANAGER VARCHAR(50),IS_ACTIVE BIT, HIERARCHY_LEVEL INT);

        IF (@CMD = 'GET_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS' AND @RoleId = 1007)
			BEGIN
			    INSERT INTO #REGION_SCOPE_LIST (REGION_ID)
			    SELECT TRY_CAST(VALUE AS INT)
			    FROM STRING_SPLIT((SELECT REGION_IDS FROM USER_MASTER WHERE EMP_CODE = @STRFIELD), ',');
			END
		IF (@CMD = 'GET_BUYER_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS')
			BEGIN
			    INSERT INTO #EMP_LIST
			    EXEC [dbo].[SP_MASTER_HIERARCHY_CRUD] @ACTION = 'GET_ALONG_WITH_CHILD', @EMP_CODE = @STRFIELD;
			END
        ----------------------------------------------------------------
        -- MATERIALIZE IR ONCE 
        ----------------------------------------------------------------
        SELECT A.POID,A.INSP_ID, A.QA_ASSIGNED_DOI,A.CREATED_ON
        INTO #IR_LIST
        FROM INSPECTION_REQUESTS A
        INNER JOIN POHEADER B ON A.POID = B.POID
		WHERE A.STATUS_CODE NOT IN (7,9,10) 
			AND 
			(
					(@IS_QC_AT_DC = 1 AND ISNULL(A.IS_QC_AT_DC, 0) = 1)
					OR ISNULL(@IS_QC_AT_DC, 0) = 0
			)
            AND
            (
                   (@CMD = 'GET_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS'
						AND (
								ISNULL(@RoleId, 0) <> 1007
								OR EXISTS (SELECT 1 FROM #REGION_SCOPE_LIST R WHERE R.REGION_ID = A.REGION_ID)
							)
						)
				OR (@CMD = 'GET_QA_WISE_INSPECTIONS_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS'
                    AND A.INSPECTOR_EMP_CODE = @STRFIELD)
                OR (@CMD = 'GET_BUYER_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS'
                        AND EXISTS (SELECT 1 FROM #EMP_LIST E WHERE B.BUYER_ID LIKE '%'+E.EMP_CODE))
                OR (@CMD = 'GET_VENDOR_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS'
                        AND B.VENDOR_CODE = @STRFIELD)
            )
            AND (@VendorIds        IS NULL OR B.VENDOR_CODE        IN (SELECT value FROM STRING_SPLIT(@VendorIds,',')))
            AND (@BuyerIds         IS NULL OR B.BUYER_ID           IN (SELECT value FROM STRING_SPLIT(@BuyerIds,',')))
            AND (@CategoryIds      IS NULL OR B.CATEGORY           IN (SELECT value FROM STRING_SPLIT(@CategoryIds,',')))
            AND (@ProductIds       IS NULL OR B.MC                 IN (SELECT value FROM STRING_SPLIT(@ProductIds,',')))
            AND (@InspectorIds     IS NULL OR A.INSPECTOR_EMP_CODE IN (SELECT value FROM STRING_SPLIT(@InspectorIds,',')))
            AND (@Mrp              IS NULL OR B.MRP BETWEEN @Mrp-10 AND @Mrp+10)
            AND (@PONumber         IS NULL OR B.PO_NUMBER LIKE '%'+@PONumber OR B.LINK_PO_NUMBER LIKE '%'+@PONumber)
            AND (@InspectionNumber IS NULL OR A.INSPECTION_NO LIKE '%'+@InspectionNumber)
			AND
			(
				(@SubType = 'ALL'
				AND (@FromDate         IS NULL OR A.DATE_OF_INSPECTION >= @FromDate)
				AND (@ToDate           IS NULL OR A.DATE_OF_INSPECTION <  DATEADD(DAY, 1, @ToDate))
				)
                OR (@SubType = 'RECEIVED' AND CAST(CASE WHEN A.IS_DATE_ASSIGNED_BY_QA is null THEN   A.DATE_OF_INSPECTION ELSE A.QA_ASSIGNED_DOI END AS DATE)  > CAST(GETDATE() AS DATE))
				OR (@SubType = 'PENDING'  
				AND (@FromDate         IS NULL OR CAST(CASE WHEN A.IS_DATE_ASSIGNED_BY_QA is null THEN   A.DATE_OF_INSPECTION ELSE A.QA_ASSIGNED_DOI END AS DATE) >= @FromDate)
				AND CAST(CASE WHEN A.IS_DATE_ASSIGNED_BY_QA is null THEN   A.DATE_OF_INSPECTION ELSE A.QA_ASSIGNED_DOI END AS DATE)  < CAST(GETDATE() AS DATE)
				)
				OR (@SubType = 'ONGOING'  AND CAST(CASE WHEN A.IS_DATE_ASSIGNED_BY_QA is null THEN   A.DATE_OF_INSPECTION ELSE A.QA_ASSIGNED_DOI END AS DATE)  >= CAST(GETDATE() AS DATE)
										  AND CAST(CASE WHEN A.IS_DATE_ASSIGNED_BY_QA is null THEN   A.DATE_OF_INSPECTION ELSE A.QA_ASSIGNED_DOI END AS DATE)  < DATEADD(DAY, 1, CAST(GETDATE() AS DATE)))
			);


			CREATE NONCLUSTERED INDEX IX_IR_LIST_DATEOFINSPECTION ON #IR_LIST (QA_ASSIGNED_DOI);
			CREATE NONCLUSTERED INDEX IX_IR_LIST_CREATED_ON ON #IR_LIST (CREATED_ON);

			SELECT @TotalCount = COUNT(1) FROM #IR_LIST;

			 IF (@RequestType = 'REPORT')
			   INSERT INTO #IRF_LIST (POID,INSP_ID,DATE_OF_INSPECTION,CREATED_ON) 
			   SELECT POID,INSP_ID, QA_ASSIGNED_DOI, CREATED_ON FROM #IR_LIST ORDER BY QA_ASSIGNED_DOI DESC;

			IF (@RequestType = 'VIEW')
			    INSERT INTO #IRF_LIST (POID,INSP_ID,DATE_OF_INSPECTION,CREATED_ON)  
				SELECT POID,INSP_ID, QA_ASSIGNED_DOI, CREATED_ON
			    FROM #IR_LIST
			    ORDER BY CREATED_ON DESC
			    OFFSET (@PageNumber - 1) * @PageSize ROWS
			    FETCH NEXT @PageSize ROWS ONLY;

			----------------------------------------------------------------
			-- POD 
			----------------------------------------------------------------
			SELECT P.POID, STRING_AGG(ARTICLE + '~' + CAST(MRP AS VARCHAR(50)) + '/-', ' | ') WITHIN GROUP (ORDER BY ARTICLE) AS ARTICLE_NO
			INTO #POD_LIST
			FROM PODETAIL P
			WHERE EXISTS (SELECT 1 FROM #IRF_LIST IR WHERE IR.POID = P.POID)
			AND TRY_CAST(LINE_ITEM AS DECIMAL(18,2)) % 100 = 0
			GROUP BY P.POID; 
			----------------------------------------------------------------
			-- MAIN QUERY 
			----------------------------------------------------------------
			SELECT
			CASE
                WHEN ISNULL(B.BUYER_NAME,'') <> '' AND ISNULL(B.BUYER_ID,'') <> ''
                THEN B.BUYER_NAME + ' [ ' + B.BUYER_ID + ' ]'
                ELSE '-'
            END AS BUYER_NAME,
            B.PO_NUMBER,
            CONCAT
            (
                B.PO_NUMBER,
                CASE WHEN ISNULL(B.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + B.LINK_PO_NUMBER ELSE '' END
            ) AS PO_NUMBER_WITH_LINK_PO_NUMBER,
            B.LINK_PO_NUMBER,
			B.VENDOR_NAME + ' [ ' + B.VENDOR_CODE + ' ]' AS VENDOR,
            B.MC_TEXT AS DESCRIPTION,
            B.MRP,
            CASE
                WHEN ISNULL(B.BRAND_ID2,'') <> '' AND ISNULL(B.BRAND_ID,'') <> ''
                THEN B.BRAND_ID2 + ' [ ' + B.BRAND_ID + ' ]'
                ELSE '-'
            END AS BRAND_LABEL,
            B.COLOR,
            B.FIT,
            B.CATEGORY,
            CAST(B.TOTAL_QTY AS FLOAT) AS PO_QTY,
            B.APPARELS AS APPS_NON_APPS,
            B.FABRIC,
            B.MC,
            A.INSP_ID,
            A.POID,
            CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS INSPECTION_DATE,
            IT.INSPECTION_TYPE AS TYPE_OF_INSPECTION,
            ISNULL(A.INSPECTION_NO,'NA') AS INSPECTION_REPORT_NO,
			CASE WHEN @CMD = 'GET_VENDOR_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS' THEN '----' ELSE
				 CASE
					WHEN ISNULL(A.INSPECTOR_EMP_CODE,'') <> '' AND ISNULL(INSP.EMP_NAME,'') <> ''
					THEN INSP.EMP_NAME + ' [ ' + A.INSPECTOR_EMP_CODE + ' ]'
					ELSE '-'
				 END 
			END AS INSPECTOR,
            ISNULL(PD.ARTICLE_NO,'---') AS ARTICLE_NO,
            CAST(A.OFFERED_QTY AS FLOAT) AS OFFERED_QTY,
            RM.REGION AS LOCATION,
            E.ADDRESS_LINE1 + ', ' + E.CITY + ', ' + E.REGION_DESCRIPTION + ', ' + E.PINCODE AS ADDRESS,
            E.CONTACT_PERSON AS CONTACT_NAME,
            E.MOBILE_NUMBERS AS CONTACT_NUMBER,
            CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS DATE_OF_INSPECTION,
            A.ADDRESS_ID,
            A.CREATED_ON,
            A.LAST_UPDATED_ON,
            A.REGION_ID,
            CONVERT(VARCHAR(11), A.QA_ASSIGNED_DOI, 106) AS QA_ASSIGNED_DOI,
            A.INSPECTION_TYPE_ID,
            A.IS_DATE_ASSIGNED_BY_QA,
            A.IS_INSPECTOR_ASSIGNED,
            ISNULL(S.INSP_STATUS,'Created') AS INSP_REQ_STATUS,
            A.STATUS_CODE,
			A.DATE_OF_INSPECTION  AS DoI_Vendor ,
			A.QA_ASSIGNED_DOI AS DoI_For_QA,
			A.INSPECTOR_EMP_CODE,
			A.IS_QC_AT_DC
        FROM #IRF_LIST IR
		INNER JOIN INSPECTION_REQUESTS A ON IR.INSP_ID=A.INSP_ID
        INNER JOIN POHEADER B ON IR.POID = B.POID
        LEFT JOIN MASTER_REGION RM ON A.REGION_ID = RM.REGION_ID   -- requests without a region were missing
        INNER JOIN DBO.INSPECTION_REQUEST_STATUS S ON A.STATUS_CODE = S.INSP_STATUS_ID
        LEFT JOIN VENDOR_ADDRESS E ON A.ADDRESS_ID = E.ADDRESS_ID
        LEFT JOIN #POD_LIST PD ON A.POID = PD.POID
        LEFT JOIN USER_MASTER INSP ON A.INSPECTOR_EMP_CODE = INSP.EMP_CODE
        LEFT JOIN MASTER_INSPECTION_TYPE IT ON A.INSPECTION_TYPE_ID = IT.INSPECTION_TYPE_ID;

		--INSERT INTO [dbo].[TESTDESHBOARDLIST]([START_TIME],[INSP_IDS],[OUTPUT_TIME],[EXECUTION_TIME_IN_MS])
		--VALUES (@SDATE,@RequestType+' : LIST | Rows : '+ CAST(@TotalCount as VARCHAR) ,GETDATE(),DATEDIFF(MILLISECOND, @SDATE, GETDATE()))
		
		--Select * from TESTDESHBOARDLIST

    END
   

   IF (@CMD IN ('GET_REPORT_INSPECTIONS', 'GET_REPORT_INSPECTIONS_INSPECTOR_WISE', 'GET_REPORT_INSPECTIONS_BUYER_WISE', 'GET_REPORT_INSPECTIONS_VENDOR_WISE', 'GET_INSPECTOR_WISE_FAILED_INSPECTIONS_REPORT'))
    BEGIN
		IF OBJECT_ID('tempdb..#REGION_SCOPE_RPT')  IS NOT NULL DROP TABLE #REGION_SCOPE_RPT;
		IF OBJECT_ID('tempdb..#EMP_LIST_RPT')      IS NOT NULL DROP TABLE #EMP_LIST_RPT;
		IF OBJECT_ID('tempdb..#IR')                IS NOT NULL DROP TABLE #IR;
		IF OBJECT_ID('tempdb..#POD')               IS NOT NULL DROP TABLE #POD;
		IF OBJECT_ID('tempdb..#DEFECTS')           IS NOT NULL DROP TABLE #DEFECTS;
		IF OBJECT_ID('tempdb..#ABORTIVE')          IS NOT NULL DROP TABLE #ABORTIVE;
		IF OBJECT_ID('tempdb..#IRF')			   IS NOT NULL DROP TABLE #IRF;

		CREATE TABLE #IRF (POID INT,INSP_ID INT,INSPECT_ID INT,DATE_OF_COMPLETION DATETIME);
		CREATE UNIQUE CLUSTERED INDEX IX_IRF_INSP  ON #IRF (INSP_ID);
		CREATE NONCLUSTERED INDEX IX_IRF_POID      ON #IRF (POID);
		CREATE NONCLUSTERED INDEX IX_IRF_ISPECT_ID ON #IRF (INSPECT_ID);
		CREATE NONCLUSTERED INDEX IX_IRF_DATEOFCOMPLETION ON #IRF (DATE_OF_COMPLETION);

		CREATE TABLE #REGION_SCOPE_RPT (REGION_ID INT);
		CREATE TABLE #EMP_LIST_RPT
		(
		    EMP_CODE VARCHAR(50), EMP_NAME VARCHAR(100), EMAIL_ID VARCHAR(100), MOBILE_NO VARCHAR(100),
		    ROLE_ID INT, ROLE_NAME VARCHAR(100), REPORTING_EMP_ID VARCHAR(100), REPORTING_MANAGER VARCHAR(50),
		    IS_ACTIVE BIT, HIERARCHY_LEVEL INT
		);

        IF (@CMD = 'GET_REPORT_INSPECTIONS' AND @RoleId = 1007)
			BEGIN
			    INSERT INTO #REGION_SCOPE_RPT (REGION_ID)
			    SELECT TRY_CAST(VALUE AS INT)
			    FROM STRING_SPLIT((SELECT REGION_IDS FROM USER_MASTER WHERE EMP_CODE = @STRFIELD), ',');
			END
		Else IF (@CMD = 'GET_INSPECTOR_WISE_FAILED_INSPECTIONS_REPORT' AND @RoleId = 1006)
			BEGIN
			    INSERT INTO #REGION_SCOPE_RPT (REGION_ID)
			    SELECT TRY_CAST(VALUE AS INT)
			    FROM STRING_SPLIT((SELECT REGION_IDS FROM USER_MASTER WHERE EMP_CODE = @STRFIELD), ',');
			END
		IF (@CMD = 'GET_REPORT_INSPECTIONS_BUYER_WISE')
			BEGIN
			    INSERT INTO #EMP_LIST_RPT
			    EXEC [dbo].[SP_MASTER_HIERARCHY_CRUD] @ACTION = 'GET_ALONG_WITH_CHILD', @EMP_CODE = @STRFIELD;
			END
        ----------------------------------------------------------------
        -- MATERIALIZE IR ONCE 
        ----------------------------------------------------------------
        SELECT A.POID,A.INSP_ID, I.INSPECT_ID,I.DATE_OF_COMPLETION
        INTO #IR
        FROM INSPECTION_REQUESTS A
        INNER JOIN POHEADER B ON A.POID = B.POID
		INNER join INSPECTIONS I ON I.INSPECTION_ID=A.INSP_ID
        WHERE A.STATUS_CODE IN (7,10) AND I.IS_COMPLETE=1
        AND
        (
               (@CMD = 'GET_REPORT_INSPECTIONS'
                    AND ( ISNULL(@RoleId, 0) <> 1007 OR EXISTS (SELECT 1 FROM #REGION_SCOPE_RPT R WHERE R.REGION_ID = A.REGION_ID) ))
            OR (@CMD = 'GET_REPORT_INSPECTIONS_INSPECTOR_WISE'
                    AND A.INSPECTOR_EMP_CODE = @STRFIELD)
            OR (@CMD = 'GET_REPORT_INSPECTIONS_BUYER_WISE'
                    AND EXISTS (SELECT 1 FROM #EMP_LIST_RPT E WHERE B.BUYER_ID LIKE '%'+E.EMP_CODE))
            OR (@CMD = 'GET_REPORT_INSPECTIONS_VENDOR_WISE'
                    AND B.VENDOR_CODE = @STRFIELD)
            OR (@CMD = 'GET_INSPECTOR_WISE_FAILED_INSPECTIONS_REPORT' 
					AND EXISTS (SELECT 1 FROM #REGION_SCOPE_RPT R WHERE R.REGION_ID = A.REGION_ID) AND A.STATUS_CODE = 7 AND I.INSPECTION_RESULT = 2)
        )
        AND (@VendorIds        IS NULL OR B.VENDOR_CODE        IN (SELECT value FROM STRING_SPLIT(@VendorIds,',')))
        AND (@BuyerIds         IS NULL OR B.BUYER_ID           IN (SELECT value FROM STRING_SPLIT(@BuyerIds,',')))
        AND (@CategoryIds      IS NULL OR B.CATEGORY           IN (SELECT value FROM STRING_SPLIT(@CategoryIds,',')))
        AND (@ProductIds       IS NULL OR B.MC                 IN (SELECT value FROM STRING_SPLIT(@ProductIds,',')))
        AND (@InspectorIds     IS NULL OR A.INSPECTOR_EMP_CODE IN (SELECT value FROM STRING_SPLIT(@InspectorIds,',')))
        AND (@Mrp              IS NULL OR B.MRP BETWEEN @Mrp-10 AND @Mrp+10)
        AND (@PONumber         IS NULL OR B.PO_NUMBER LIKE '%'+@PONumber OR B.LINK_PO_NUMBER LIKE '%'+@PONumber)
        AND (@InspectionNumber IS NULL OR A.INSPECTION_NO LIKE '%'+@InspectionNumber)
        AND (@FromDate         IS NULL OR I.DATE_OF_COMPLETION >= @FromDate)
        AND (@ToDate           IS NULL OR I.DATE_OF_COMPLETION <  DATEADD(DAY, 1, @ToDate));
       
	    CREATE NONCLUSTERED INDEX IX_IR_DATEOFCOMPLETION ON #IR (DATE_OF_COMPLETION);

	    SELECT @TotalCount = COUNT(1) FROM #IR;

		 IF (@RequestType = 'REPORT')
           INSERT INTO #IRF (POID,INSP_ID,INSPECT_ID,DATE_OF_COMPLETION) 
		   SELECT POID,INSP_ID, INSPECT_ID,DATE_OF_COMPLETION FROM #IR ORDER BY DATE_OF_COMPLETION DESC;

        IF (@RequestType = 'VIEW')
            INSERT INTO #IRF (POID,INSP_ID,INSPECT_ID,DATE_OF_COMPLETION) 
			SELECT POID,INSP_ID, INSPECT_ID,DATE_OF_COMPLETION
            FROM #IR
            ORDER BY DATE_OF_COMPLETION DESC
            OFFSET (@PageNumber - 1) * @PageSize ROWS
            FETCH NEXT @PageSize ROWS ONLY;


        ----------------------------------------------------------------
        -- POD 
        ----------------------------------------------------------------
		SELECT P.POID, STRING_AGG(ARTICLE + '~' + CAST(MRP AS VARCHAR(50)) + '/-', ' | ') WITHIN GROUP (ORDER BY ARTICLE) AS ARTICLE_NO
		INTO #POD
		FROM PODETAIL P
		WHERE EXISTS (SELECT 1 FROM #IRF IR WHERE IR.POID = P.POID)
		AND TRY_CAST(LINE_ITEM AS DECIMAL(18,2)) % 100 = 0
		GROUP BY P.POID;
		
		----------------------------------------------------------------
        -- DEFECTS
        ----------------------------------------------------------------
        SELECT
            INSPECTION_ID,
            STRING_AGG
            (
                DEFECTS + ' [MJ=' +
                CAST(MAJOR AS VARCHAR(10)) +
                ', MN=' +
                CAST(MINOR AS VARCHAR(10)) + ']',
                ', '
            ) AS DEFECT_DETAILS,
            SUM(ISNULL(MAJOR,0)) AS TOTAL_MAJOR,
            SUM(ISNULL(MINOR,0)) AS TOTAL_MINOR
        INTO #DEFECTS
        FROM INSPECTION_DEFECTS D
        INNER JOIN (SELECT INSP_ID FROM #IRF) IRL ON IRL.INSP_ID = D.INSPECTION_ID
        GROUP BY INSPECTION_ID;

		
		----------------------------------------------------------------
        -- ABORTIVE 
        ----------------------------------------------------------------
        SELECT I.INSPECT_ID, STRING_AGG(MAR.REASON, ', ') AS ABORTIVE_REASON
        INTO #ABORTIVE
        FROM INSPECTIONS I
        CROSS APPLY STRING_SPLIT(I.ABORTIVE_REASON_IDS, ',') SS
        INNER JOIN MASTER_ABORTIVE_REASON MAR
            ON TRY_CAST(SS.VALUE AS INT) = MAR.AR_ID
        WHERE I.INSPECT_ID IN (SELECT INSPECT_ID FROM #IRF)
        GROUP BY I.INSPECT_ID;

		
        ----------------------------------------------------------------
        -- Final projection — INSPECTIONS join keeps your new conditional  234MS
        -- INSPECTION_RESULT = 2 filter for the failed-inspections branch
        ----------------------------------------------------------------
        SELECT
            A.INSP_ID,
            A.POID,
            CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS INSPECTION_DATE,
            IT.INSPECTION_TYPE AS TYPE_OF_INSPECTION,
            ISNULL(A.INSPECTION_NO,'NA') AS INSPECTION_REPORT_NO,
            CASE
                WHEN ISNULL(A.INSPECTOR_EMP_CODE,'') <> '' AND ISNULL(INSP.EMP_NAME,'') <> ''
                THEN INSP.EMP_NAME + ' [ ' + A.INSPECTOR_EMP_CODE + ' ]'
                ELSE '-'
            END AS INSPECTOR,

            CASE
                WHEN ISNULL(B.BUYER_NAME,'') <> '' AND ISNULL(B.BUYER_ID,'') <> ''
                THEN B.BUYER_NAME + ' [ ' + B.BUYER_ID + ' ]'
                ELSE '-'
            END AS BUYER_NAME,
            B.PO_NUMBER,
            CONCAT
            (
                B.PO_NUMBER,
                CASE WHEN ISNULL(B.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + B.LINK_PO_NUMBER ELSE '' END
            ) AS PO_NUMBER_WITH_LINK_PO_NUMBER,
            B.LINK_PO_NUMBER,

            
            ISNULL(PD.ARTICLE_NO,'---') AS ARTICLE_NO,
            
            B.VENDOR_NAME + ' [ ' + B.VENDOR_CODE + ' ]' AS VENDOR,
			B.MC_TEXT AS DESCRIPTION,
 
            CASE
                WHEN ISNULL(B.BRAND_ID2,'') <> '' AND ISNULL(B.BRAND_ID,'') <> ''
                THEN B.BRAND_ID2 + ' [ ' + B.BRAND_ID + ' ]'
                ELSE '-'
            END AS BRAND_LABEL,
            B.MRP,
            B.COLOR,
            B.FIT,
            B.MC,
            B.FABRIC,
            B.CATEGORY,
            CAST(B.TOTAL_QTY AS FLOAT) AS PO_QTY,
            CAST(A.OFFERED_QTY AS FLOAT) AS OFFERED_QTY,
            B.APPARELS AS APPS_NON_APPS,
            RM.REGION AS LOCATION,
            E.ADDRESS_LINE1 + ', ' + E.CITY + ', ' + E.REGION_DESCRIPTION + ', ' + E.PINCODE AS ADDRESS,
            E.CONTACT_PERSON AS CONTACT_NAME,
            E.MOBILE_NUMBERS AS CONTACT_NUMBER,
            CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS DATE_OF_INSPECTION,
            P.PASSFAIL AS INSP_RESULT,
            FORMAT(I.DATE_OF_COMPLETION, 'dd MMM, yyyy hh:mm:ss tt') AS DATE_OF_COMPLETION,

            CAST(I.OFFERED_QTY AS FLOAT) AS SHIP_QTY,
            MAQL.SAMPLE_SIZE,
            ISNULL(MFR.FAIL_REASON,'') AS FAIL_REASON,
            ISNULL(AB.ABORTIVE_REASON,'')
            +
            CASE
                WHEN EXISTS
                (
                    SELECT 1
                    FROM STRING_SPLIT(I.ABORTIVE_REASON_IDS, ',')
                    WHERE TRY_CAST(VALUE AS INT) = 8
                )
                THEN ' : ' + ISNULL(I.OTHER_ABORTIVE_REASON,'')
                ELSE ''
            END AS ABORTIVE_REASON,

            DF.DEFECT_DETAILS AS DEFECTS,
            DF.TOTAL_MAJOR AS MAJOR,
            DF.TOTAL_MINOR AS MINOR,
            MAQL.AQL_2_5_MAJOR AS ALLOWED,

            CASE
                WHEN
                    ISNULL(DF.TOTAL_MAJOR,0) > ISNULL(MAQL.AQL_2_5_MAJOR,0)
                    OR
                    ISNULL(DF.TOTAL_MINOR,0) > ISNULL(MAQL.AQL_2_5_MINOR,0)
                THEN 'FAIL'
                ELSE 'PASS'
            END AS STATUS,

            I.REMARK_COMMENT AS REMARKS_DETAILS,
            I.NOTE,
            I.FIBER_CONTENT_ON_TEST_REPORT,
            I.FIBER_CONTENT_ON_WC AS FIBER_CONTENT_ON_LABEL,
            I.FIBER_CONTENT_ON_PO,
            I.GSM_ON_PO,
            I.GSM_ON_TEST_REPORT,
            I.GSM_ON_BULK,

            CASE
                WHEN I.NO_OF_BAGS_CARTONS_QTY > 0
                THEN CAST(I.NO_OF_BAGS_CARTONS_QTY AS VARCHAR)
                     + ' ' + ISNULL(UNOB.UNIT,'')
                ELSE ''
            END AS NO_OF_BAGS_CARTON,

            I.SELECTED_BAG_CARTONS_NO AS SELECTED_BAGS_CARTON_NO,

            CASE
                WHEN I.NO_OF_CHECK > 0
                THEN CAST(I.NO_OF_CHECK AS VARCHAR)
                     + ' ' + ISNULL(UCOB.UNIT,'')
                ELSE ''
            END AS NO_OF_CHECK_CARTON_BAG,

            I.NO_OF_PREPACK_CHECK AS NO_OF_CHECK_PRE_PACK,
            I.MEASUREMENT_SAMPLE_QTY AS MESUREMENT_SAMPLE_SIZE,

            CASE
                WHEN I.MEASUREMENT_SAMPLE_SIZE > 0
                THEN MPF.PASSFAIL
                ELSE ''
            END AS MEASUREMENT_PASS_FAIL,

            CASE WHEN I.PACKING_STATUS > 0 THEN PSYN.YESNO ELSE '' END AS PACKING_STATUS,
            CASE WHEN I.PACKING_LIST > 0 THEN PLYN.YESNO ELSE '' END AS PACKING_LIST,
            CASE WHEN I.INLINE_DONE > 0 THEN IDYN.YESNO ELSE '' END AS INLINE_DONE,

            CONVERT(VARCHAR(11), I.PPS_RELEASE_DATE, 106) AS PPS_RELEASE_DATE,
            CONVERT(VARCHAR(11), I.PPS_EXPIRY_DATE, 106) AS PPS_EXPIRY_DATE,
            CONVERT(VARCHAR(11), I.MFG_DATE, 106) AS MFG_DATE,

            I.SEASON,
            CC.COLOR_CODE,
            I.GPT_NO AS GPT_REPORT_NO,

            CASE WHEN I.GPT_STATUS > 0 THEN GSPF.PASSFAIL ELSE '' END AS TEST_REPORT_STATUS,
            I.AREA_OF_FAIL_GPTR AS AREA_OF_FAILURE_IN_GPT_TEST,
            I.GPT_APPROVED_DATE AS APPROVED_DATE,
            I.GPT_APPROVED_BY AS APPROVED_BY_IF_GPT_FAILS,
            I.GPT_ELASTIC_NO,

            CASE WHEN I.GPT_ELASTIC_STATUS > 0 THEN ESPF.PASSFAIL ELSE '' END AS ELASTIC_TEST_REPORT_STATUS,
            I.GPT_ELASTIC_APPROVED_DATE,
            I.GPT_ELASTIC_APPROVED_BY,
            I.ZIPPER_RPT_NO AS ZIPPER_REPORT_NO,

            CASE WHEN I.ZIPPER_STATUS > 0 THEN ZSPF.PASSFAIL ELSE '' END AS ZIPPER_REPORT_STATUS,
            I.ZIPPER_APPROVED_DATE,
            I.ZIPPER_APPROVED_BY AS IF_FAIL_ZIPPER_APPROVED_BY,

            I.CONFORMITY_SIZE +
            CASE
                WHEN I.CONFORMITY_SIZE_STATUS > 0
                THEN ' : ' + SSPF.PASSFAIL
                ELSE ''
            END AS SIZE,

            CASE WHEN I.EMBROIDERY_PF > 0 THEN EMPF.PASSFAIL ELSE '' END AS EMBRIODERY_PRINT_SHOULD_BE_AS_PER_PPS,
            CASE WHEN I.ACCESSORIES_PF > 0 THEN ACPF.PASSFAIL ELSE '' END AS ACCESSORIES_SHOULD_BE_AS_PER_PPS,
            CASE WHEN I.BARCODE_PF > 0 THEN BAPF.PASSFAIL ELSE '' END AS BARCODE_COMPLIANCES,
            CASE WHEN I.NO_PLASTIC_PF > 0 THEN NPPF.PASSFAIL ELSE '' END AS NO_PLASTIC_TAG_KIMBLE_TAG,
            CASE WHEN I.BOGO_PF > 0 THEN BOPF.PASSFAIL ELSE '' END AS BOGO_DISCOUNT_TAG,

            I.CONFORMITY_PREPACK +
            CASE
                WHEN I.CONFORMITY_PREPACK_STATUS > 0
                THEN ' : ' + PPRYN.YESNO
                ELSE ''
            END AS PRE_PACK_RATIO,

            CASE WHEN I.THREAD_YN > 0 THEN THYN.YESNO ELSE '' END AS THREAD_FROM_NOMINATED_Y_N,
            CASE WHEN I.BUTTON_YN > 0 THEN BUYN.YESNO ELSE '' END AS BUTTON_FROM_NOMINATED_Y_N,
            CASE WHEN I.ZIPPER_YN > 0 THEN ZIYN.YESNO ELSE '' END AS ZIPPER_FROM_NOMINATED_Y_N,
            CASE WHEN I.INTERLINING_YN > 0 THEN INYN.YESNO ELSE '' END AS INTERLINING_FROM_NOMINATED_VENDOR_Y_N,
            CASE WHEN I.ELASTIC_YN > 0 THEN ELYN.YESNO ELSE '' END AS ELASTIC_FROM_NOMINATED_Y_N,

            CONVERT(VARCHAR(11), I.GPT_COMM_APPROVAL_DATE,106) AS FI_COMM_APPR_DATE,
            I.GPT_COMM_APPROVED_BY AS FI_COMM_APPROVED_BY,
            I.COMM_APPROVAL_DOC AS COMM_APPROVAL_DOCUMENTS,
            I.DEBIT_AMOUNT,
            I.AMT_TRAVELLING AS AMOUNT_OF_TRAVELLING_AND_OTHER_EXPENCES,
            I.ADMIN_REMARK,

            I.INSPECT_ID,
            I.INSPECTION_RESULT,
            A.INSPECTOR_EMP_CODE,
            A.ADDRESS_ID,
            A.CREATED_ON,
            A.LAST_UPDATED_ON,
            A.REGION_ID,
            CONVERT(VARCHAR(11), A.QA_ASSIGNED_DOI, 106) AS QA_ASSIGNED_DOI,
            A.INSPECTION_TYPE_ID,
            A.IS_DATE_ASSIGNED_BY_QA,
            A.IS_INSPECTOR_ASSIGNED,
            ISNULL(S.INSP_STATUS,'Created') AS INSP_REQ_STATUS,
            A.STATUS_CODE
        
        FROM #IRF IR
			INNER JOIN INSPECTION_REQUESTS A 
				ON IR.INSP_ID=A.INSP_ID
			INNER JOIN POHEADER B 
				ON IR.POID=B.POID
            INNER JOIN INSPECTIONS I
                ON IR.INSPECT_ID=I.INSPECT_ID
            INNER JOIN MASTER_PASSFAIL P
                ON I.INSPECTION_RESULT = P.PASSFAIL_ID
            LEFT JOIN MASTER_REGION RM
                ON A.REGION_ID = RM.REGION_ID
            LEFT JOIN DBO.INSPECTION_REQUEST_STATUS S
                ON A.STATUS_CODE = S.INSP_STATUS_ID
            LEFT JOIN VENDOR_ADDRESS E
                ON A.ADDRESS_ID = E.ADDRESS_ID
            LEFT JOIN #POD PD
                ON IR.POID = PD.POID   -- POs without a line 100/200/... were missing
            LEFT JOIN USER_MASTER INSP
                ON A.INSPECTOR_EMP_CODE = INSP.EMP_CODE
            LEFT JOIN MASTER_INSPECTION_TYPE IT
                ON A.INSPECTION_TYPE_ID = IT.INSPECTION_TYPE_ID
            LEFT JOIN #DEFECTS DF
                ON A.INSP_ID = DF.INSPECTION_ID
            LEFT JOIN #ABORTIVE AB
                ON IR.INSPECT_ID = AB.INSPECT_ID
            LEFT JOIN MASTER_FAIL_REASON MFR
                ON I.RESEAN_FOR_FAIL = MFR.FAIL_REASON_ID
            LEFT JOIN MASTER_COLOR_CODE CC
                ON I.COLOR_CODE = CC.COLOR_CODE_ID
            LEFT JOIN MASTER_UNIT UNOB
                ON I.NO_OF_BAGS_CARTONS_UNIT = UNOB.UNIT_ID
            LEFT JOIN MASTER_UNIT UCOB
                ON I.NO_OF_CHECK_UNIT = UCOB.UNIT_ID
            LEFT JOIN MASTER_PASSFAIL MPF
                ON I.MEASUREMENT_SAMPLE_SIZE = MPF.PASSFAIL_ID
            LEFT JOIN MASTER_YESNO PSYN
                ON I.PACKING_STATUS = PSYN.YESNO_ID
            LEFT JOIN MASTER_YESNO PLYN
                ON I.PACKING_LIST = PLYN.YESNO_ID
            LEFT JOIN MASTER_YESNO IDYN
                ON I.INLINE_DONE = IDYN.YESNO_ID
            LEFT JOIN MASTER_PASSFAIL GSPF
                ON I.GPT_STATUS = GSPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL ESPF
                ON I.GPT_ELASTIC_STATUS = ESPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL ZSPF
                ON I.ZIPPER_STATUS = ZSPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL SSPF
                ON I.CONFORMITY_SIZE_STATUS = SSPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL EMPF
                ON I.EMBROIDERY_PF = EMPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL ACPF
                ON I.ACCESSORIES_PF = ACPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL BAPF
                ON I.BARCODE_PF = BAPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL NPPF
                ON I.NO_PLASTIC_PF = NPPF.PASSFAIL_ID
            LEFT JOIN MASTER_PASSFAIL BOPF
                ON I.BOGO_PF = BOPF.PASSFAIL_ID
            LEFT JOIN MASTER_YESNO PPRYN
                ON I.CONFORMITY_PREPACK_STATUS = PPRYN.YESNO_ID
            LEFT JOIN MASTER_YESNO THYN
                ON I.THREAD_YN = THYN.YESNO_ID
            LEFT JOIN MASTER_YESNO BUYN
                ON I.BUTTON_YN = BUYN.YESNO_ID
            LEFT JOIN MASTER_YESNO ZIYN
                ON I.ZIPPER_YN = ZIYN.YESNO_ID
            LEFT JOIN MASTER_YESNO INYN
                ON I.INTERLINING_YN = INYN.YESNO_ID
            LEFT JOIN MASTER_YESNO ELYN
                ON I.ELASTIC_YN = ELYN.YESNO_ID
            LEFT JOIN MASTER_AQL MAQL
                ON I.OFFERED_QTY BETWEEN MAQL.BATCH_SIZE_MIN AND MAQL.BATCH_SIZE_MAX;

		
		INSERT INTO [dbo].[TESTDESHBOARDLIST]([START_TIME],[INSP_IDS],[OUTPUT_TIME],[EXECUTION_TIME_IN_MS])
		VALUES (@SDATE,@RequestType+' : REPORT | Rows : '+ CAST(@TotalCount as VARCHAR) ,GETDATE(),DATEDIFF(MILLISECOND, @SDATE, GETDATE()))
		
		--Select * from TESTDESHBOARDLIST
    END
	

	IF (@CMD IN ('GET_ALL_CANCEL_INSPECTIONS', 'GET_BUYER_WISE_CANCEL_INSPECTIONS', 'GET_VENDOR_WISE_CANCEL_INSPECTIONS'))
    BEGIN
		IF OBJECT_ID('tempdb..#REGION_SCOPE_LIST_CANCEL')  IS NOT NULL DROP TABLE #REGION_SCOPE_LIST_CANCEL;
		IF OBJECT_ID('tempdb..#EMP_LIST_CANCEL')      IS NOT NULL DROP TABLE #EMP_LIST_CANCEL;
		IF OBJECT_ID('tempdb..#IRF_LIST_CANCEL')			   IS NOT NULL DROP TABLE #IRF_LIST_CANCEL;
		IF OBJECT_ID('tempdb..#IR_LIST_CANCEL')                IS NOT NULL DROP TABLE #IR_LIST_CANCEL;
		IF OBJECT_ID('tempdb..#POD_LIST_CANCEL')               IS NOT NULL DROP TABLE #POD_LIST_CANCEL;
		

		CREATE TABLE #IRF_LIST_CANCEL (POID INT,INSP_ID INT,DATE_OF_INSPECTION DATETIME,CREATED_ON DATETIME);
		CREATE UNIQUE CLUSTERED INDEX IX_IRF_INSP_CANCEL  ON #IRF_LIST_CANCEL (INSP_ID);
		CREATE NONCLUSTERED INDEX IX_IRF_POID_CANCEL      ON #IRF_LIST_CANCEL (POID);
		CREATE NONCLUSTERED INDEX IX_IRF_DATEOFINS_CANCEL ON #IRF_LIST_CANCEL (DATE_OF_INSPECTION);
		CREATE NONCLUSTERED INDEX IX_IRF_CREATED_ON_CANCEL ON #IRF_LIST_CANCEL (CREATED_ON);

		CREATE TABLE #REGION_SCOPE_LIST_CANCEL (REGION_ID INT);
		CREATE TABLE #EMP_LIST_CANCEL(EMP_CODE VARCHAR(50), EMP_NAME VARCHAR(100), EMAIL_ID VARCHAR(100), MOBILE_NO VARCHAR(100),ROLE_ID INT, ROLE_NAME VARCHAR(100), REPORTING_EMP_ID VARCHAR(100), REPORTING_MANAGER VARCHAR(50),IS_ACTIVE BIT, HIERARCHY_LEVEL INT);

        IF (@CMD = 'GET_ALL_CANCEL_INSPECTIONS' AND @RoleId = 1007)
			BEGIN
			    INSERT INTO #REGION_SCOPE_LIST_CANCEL (REGION_ID)
			    SELECT TRY_CAST(VALUE AS INT)
			    FROM STRING_SPLIT((SELECT REGION_IDS FROM USER_MASTER WHERE EMP_CODE = @STRFIELD), ',');
			END
		IF (@CMD = 'GET_BUYER_WISE_CANCEL_INSPECTIONS')
			BEGIN
			    INSERT INTO #EMP_LIST_CANCEL
			    EXEC [dbo].[SP_MASTER_HIERARCHY_CRUD] @ACTION = 'GET_ALONG_WITH_CHILD', @EMP_CODE = @STRFIELD;
			END
        ----------------------------------------------------------------
        -- MATERIALIZE IR ONCE 
        ----------------------------------------------------------------
        SELECT A.POID,A.INSP_ID, A.QA_ASSIGNED_DOI,A.CREATED_ON
        INTO #IR_LIST_CANCEL
        FROM INSPECTION_REQUESTS A
        INNER JOIN POHEADER B ON A.POID = B.POID
		WHERE A.STATUS_CODE = 9
            AND
            (
                   (@CMD = 'GET_ALL_CANCEL_INSPECTIONS'
						AND (
								ISNULL(@RoleId, 0) <> 1007
								OR EXISTS (SELECT 1 FROM #REGION_SCOPE_LIST_CANCEL R WHERE R.REGION_ID = A.REGION_ID)
							)
						)
                OR (@CMD = 'GET_BUYER_WISE_CANCEL_INSPECTIONS'
                        AND EXISTS (SELECT 1 FROM #EMP_LIST_CANCEL E WHERE B.BUYER_ID LIKE '%'+E.EMP_CODE))
                OR (@CMD = 'GET_VENDOR_WISE_CANCEL_INSPECTIONS'
                        AND B.VENDOR_CODE = @STRFIELD)
            )
            AND (@VendorIds        IS NULL OR B.VENDOR_CODE        IN (SELECT value FROM STRING_SPLIT(@VendorIds,',')))
            AND (@BuyerIds         IS NULL OR B.BUYER_ID           IN (SELECT value FROM STRING_SPLIT(@BuyerIds,',')))
            AND (@CategoryIds      IS NULL OR B.CATEGORY           IN (SELECT value FROM STRING_SPLIT(@CategoryIds,',')))
            AND (@ProductIds       IS NULL OR B.MC                 IN (SELECT value FROM STRING_SPLIT(@ProductIds,',')))
            AND (@InspectorIds     IS NULL OR A.INSPECTOR_EMP_CODE IN (SELECT value FROM STRING_SPLIT(@InspectorIds,',')))
            AND (@Mrp              IS NULL OR B.MRP BETWEEN @Mrp-10 AND @Mrp+10)
            AND (@PONumber         IS NULL OR B.PO_NUMBER LIKE '%'+@PONumber OR B.LINK_PO_NUMBER LIKE '%'+@PONumber)
            AND (@InspectionNumber IS NULL OR A.INSPECTION_NO LIKE '%'+@InspectionNumber)
			AND (@FromDate         IS NULL OR A.DATE_OF_INSPECTION >= @FromDate)
            AND (@ToDate           IS NULL OR A.DATE_OF_INSPECTION <  DATEADD(DAY, 1, @ToDate));


			CREATE NONCLUSTERED INDEX IX_IR_LIST_DATEOFINSPECTION_CANCEL ON #IR_LIST_CANCEL (QA_ASSIGNED_DOI);
			CREATE NONCLUSTERED INDEX IX_IR_LIST_CREATED_ON_CANCEL ON #IR_LIST_CANCEL (CREATED_ON);

			SELECT @TotalCount = COUNT(1) FROM #IR_LIST_CANCEL;

			 IF (@RequestType = 'REPORT')
			   INSERT INTO #IRF_LIST_CANCEL (POID,INSP_ID,DATE_OF_INSPECTION,CREATED_ON) 
			   SELECT POID,INSP_ID, QA_ASSIGNED_DOI, CREATED_ON FROM #IR_LIST_CANCEL ORDER BY QA_ASSIGNED_DOI DESC;

			IF (@RequestType = 'VIEW')
			    INSERT INTO #IRF_LIST_CANCEL (POID,INSP_ID,DATE_OF_INSPECTION,CREATED_ON)  
				SELECT POID,INSP_ID, QA_ASSIGNED_DOI, CREATED_ON
			    FROM #IR_LIST_CANCEL
			    ORDER BY CREATED_ON DESC
			    OFFSET (@PageNumber - 1) * @PageSize ROWS
			    FETCH NEXT @PageSize ROWS ONLY;

			----------------------------------------------------------------
			-- POD 
			----------------------------------------------------------------
			SELECT P.POID, STRING_AGG(ARTICLE + '~' + CAST(MRP AS VARCHAR(50)) + '/-', ' | ') WITHIN GROUP (ORDER BY ARTICLE) AS ARTICLE_NO
			INTO #POD_LIST_CANCEL
			FROM PODETAIL P
			WHERE EXISTS (SELECT 1 FROM #IRF_LIST_CANCEL IR WHERE IR.POID = P.POID)
			AND TRY_CAST(LINE_ITEM AS DECIMAL(18,2)) % 100 = 0
			GROUP BY P.POID; 
			----------------------------------------------------------------
			-- MAIN QUERY 
			----------------------------------------------------------------
			SELECT
			CASE
                WHEN ISNULL(B.BUYER_NAME,'') <> '' AND ISNULL(B.BUYER_ID,'') <> ''
                THEN B.BUYER_NAME + ' [ ' + B.BUYER_ID + ' ]'
                ELSE '-'
            END AS BUYER_NAME,
            B.PO_NUMBER,
            CONCAT
            (
                B.PO_NUMBER,
                CASE WHEN ISNULL(B.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + B.LINK_PO_NUMBER ELSE '' END
            ) AS PO_NUMBER_WITH_LINK_PO_NUMBER,
            B.LINK_PO_NUMBER,
			B.VENDOR_NAME + ' [ ' + B.VENDOR_CODE + ' ]' AS VENDOR,
            B.MC_TEXT AS DESCRIPTION,
            B.MRP,
            CASE
                WHEN ISNULL(B.BRAND_ID2,'') <> '' AND ISNULL(B.BRAND_ID,'') <> ''
                THEN B.BRAND_ID2 + ' [ ' + B.BRAND_ID + ' ]'
                ELSE '-'
            END AS BRAND_LABEL,
            B.COLOR,
            B.FIT,
            B.CATEGORY,
            CAST(B.TOTAL_QTY AS FLOAT) AS PO_QTY,
            B.APPARELS AS APPS_NON_APPS,
            B.FABRIC,
            B.MC,
            A.INSP_ID,
            A.POID,
            CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS INSPECTION_DATE,
            IT.INSPECTION_TYPE AS TYPE_OF_INSPECTION,
            ISNULL(A.INSPECTION_NO,'NA') AS INSPECTION_REPORT_NO,
			CASE WHEN @CMD = 'GET_VENDOR_WISE_ALL_RECEIVED_PENDING_ONGOING_INSPECTIONS' THEN '----' ELSE
				 CASE
					WHEN ISNULL(A.INSPECTOR_EMP_CODE,'') <> '' AND ISNULL(INSP.EMP_NAME,'') <> ''
					THEN INSP.EMP_NAME + ' [ ' + A.INSPECTOR_EMP_CODE + ' ]'
					ELSE '-'
				 END 
			END AS INSPECTOR,
            ISNULL(PD.ARTICLE_NO,'---') AS ARTICLE_NO,
            CAST(A.OFFERED_QTY AS FLOAT) AS OFFERED_QTY,
            RM.REGION AS LOCATION,
            E.ADDRESS_LINE1 + ', ' + E.CITY + ', ' + E.REGION_DESCRIPTION + ', ' + E.PINCODE AS ADDRESS,
            E.CONTACT_PERSON AS CONTACT_NAME,
            E.MOBILE_NUMBERS AS CONTACT_NUMBER,
            CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS DATE_OF_INSPECTION,
            A.ADDRESS_ID,
            A.CREATED_ON,
            A.LAST_UPDATED_ON,
            A.REGION_ID,
            CONVERT(VARCHAR(11), A.QA_ASSIGNED_DOI, 106) AS QA_ASSIGNED_DOI,
            A.INSPECTION_TYPE_ID,
            A.IS_DATE_ASSIGNED_BY_QA,
            A.IS_INSPECTOR_ASSIGNED,
            ISNULL(S.INSP_STATUS,'Created') AS INSP_REQ_STATUS,
            A.STATUS_CODE,
			A.DATE_OF_INSPECTION  AS DoI_Vendor ,
			A.QA_ASSIGNED_DOI AS DoI_For_QA,
			A.INSPECTOR_EMP_CODE
        FROM #IRF_LIST_CANCEL IR
		INNER JOIN INSPECTION_REQUESTS A ON IR.INSP_ID=A.INSP_ID
        INNER JOIN POHEADER B ON IR.POID = B.POID
        LEFT JOIN MASTER_REGION RM ON A.REGION_ID = RM.REGION_ID   -- requests without a region were missing
        INNER JOIN DBO.INSPECTION_REQUEST_STATUS S ON A.STATUS_CODE = S.INSP_STATUS_ID
        LEFT JOIN VENDOR_ADDRESS E ON A.ADDRESS_ID = E.ADDRESS_ID
        LEFT JOIN #POD_LIST_CANCEL PD ON A.POID = PD.POID
        LEFT JOIN USER_MASTER INSP ON A.INSPECTOR_EMP_CODE = INSP.EMP_CODE
        LEFT JOIN MASTER_INSPECTION_TYPE IT ON A.INSPECTION_TYPE_ID = IT.INSPECTION_TYPE_ID;

		--INSERT INTO [dbo].[TESTDESHBOARDLIST]([START_TIME],[INSP_IDS],[OUTPUT_TIME],[EXECUTION_TIME_IN_MS])
		--VALUES (@SDATE,@RequestType+' : CANCEL | Rows : '+ CAST(@TotalCount as VARCHAR) ,GETDATE(),DATEDIFF(MILLISECOND, @SDATE, GETDATE()))
		
		--Select * from TESTDESHBOARDLIST
    END
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_ASSIGNED_INSPECTOR]
(
    @USER_ID INT,                        -- created/updated by
	@INSP_ID BIGINT = NULL,
	@OFFERED_QTY DECIMAL(18,3) = NULL,
    @INSPECTOR_EMP_CODE VARCHAR(20) = NULL,
	@ERROR_CODE INT = 0 OUTPUT,             
    @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
	DECLARE @STATUS_CODE int,
	@TOTAL_QTY DECIMAL(18,3),
	@AvailableQty DECIMAL(18,3),
	@POID INT;
		SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Success';
    BEGIN TRY
		
		DECLARE @InspIdStr VARCHAR(20),@RunningNumber VARCHAR(20);
		SET @InspIdStr = CONVERT(VARCHAR(20), @INSP_ID);
		DECLARE @YearMonth CHAR(6) = FORMAT(GETDATE(), 'yyyyMM');
		DECLARE @NextNo INT;

        BEGIN TRANSACTION;

		--SELECT @TOTAL_QTY= TOTAL_QTY, @POID=POID FROM POHEADER WHERE POID = (SELECT POID FROM INSPECTION_REQUESTS WITH (NOLOCK) WHERE INSP_ID = @INSP_ID);
		
		--SELECT @AvailableQty= (@TOTAL_QTY-SUM(OFFERED_QTY)) from INSPECTION_REQUESTS where POID=@POID and INSP_ID != @INSP_ID GROUP BY POID
		--DECLARE  @avlqty VARCHAR(50) = CAST(@AvailableQty as VARCHAR(20));
		--IF(@AvailableQty<@OFFERED_QTY)
		--BEGIN
		--	RAISERROR (
  --              'Offered quantity is morethan available quantity. %s',
  --              16,
  --              1,
  --             @avlqty
  --          );
		--END

		SELECT @STATUS_CODE = case when isnull(IS_INSPECTOR_ASSIGNED,0)=0 then 5 else 6 end   from INSPECTION_REQUESTS WITH (NOLOCK) where INSP_ID=@INSP_ID AND STATUS_CODE NOT IN (7, 9, 10)
		IF (@STATUS_CODE IS NULL)
			RAISERROR('Inspection request %s was not found or is already closed.', 16, 1, @InspIdStr); 
    -----------------------------------------
    -- 1. GET Running Number 
    -----------------------------------------
	if (@STATUS_CODE=5 AND @INSPECTOR_EMP_CODE IS NOT NULL)   -- the next number is used only when an inspector is assigned
		BEGIN
			IF EXISTS (SELECT 1 FROM dbo.DF_NUMBERTRACKER WHERE YEARMONTH = @YearMonth)
				BEGIN
					UPDATE dbo.DF_NUMBERTRACKER	SET LASTNO = LASTNO + 1	WHERE YEARMONTH = @YearMonth;
					SELECT @NextNo = LASTNO	FROM dbo.DF_NUMBERTRACKER WHERE YEARMONTH = @YearMonth;
				END
			ELSE
				BEGIN
					INSERT INTO dbo.DF_NUMBERTRACKER (YEARMONTH, LASTNO) VALUES (@YearMonth, 1);
					SET @NextNo = 1;
				END

		SET @RunningNumber =  @YearMonth + RIGHT('0000' + CAST(@NextNo AS VARCHAR), 4); -- removed @ 6 March 2026 requested by veenu --'DF ' +
		END
    ----------------------------------------
		
	 -- 2. UPDATE QA and Running number in Inspection Request
    -----------------------------------------
		
        IF(@INSPECTOR_EMP_CODE IS NOT NULL)
        BEGIN
			IF (@STATUS_CODE=5)
				BEGIN
					UPDATE INSPECTION_REQUESTS
					SET 
						INSPECTOR_EMP_CODE =  @INSPECTOR_EMP_CODE,
						IS_INSPECTOR_ASSIGNED =1,
						STATUS_CODE=@STATUS_CODE,
						INSPECTION_NO= @RunningNumber,
						LAST_UPDATED_ON = GETDATE(),
						UPDATED_BY = @USER_ID
					WHERE INSP_ID = @INSP_ID;
				END
			ELSE
				BEGIN
					UPDATE INSPECTION_REQUESTS
					SET 
						INSPECTOR_EMP_CODE =  @INSPECTOR_EMP_CODE,
						STATUS_CODE=@STATUS_CODE,
						LAST_UPDATED_ON = GETDATE(),
						UPDATED_BY = @USER_ID
					WHERE INSP_ID = @INSP_ID;
				END
        END
        COMMIT TRANSACTION;
    END TRY

    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE =  ERROR_MESSAGE();
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[PRO_INSPECTION_DETAIL]
	@ID INT,
	@STRFIELD VARCHAR(50),
	@CMD VARCHAR(100)
AS
BEGIN
	SET NOCOUNT ON;
	DECLARE @SDATE DATETIME=GETDATE();
	IF(@CMD='Get_InspRequest_By_Id')
		BEGIN
			SELECT A.INSP_ID, A.POID,B.PO_NUMBER,
			ISNULL(B.LINK_PO_NUMBER,'') as LINK_PO_NUMBER,B.VENDOR_CODE,B.VENDOR_NAME,B.FABRIC,B.COLOR,B.TOTAL_QTY , A.OFFERED_QTY,A.DATE_OF_INSPECTION, 
			E.ADDRESS_LINE1 + E.CITY + E.REGION_DESCRIPTION+ E.PINCODE as LOCATION,A.ADDRESS_ID,
			A.CREATED_ON, C.VENDOR_NAME as CREATED_BY, D.VENDOR_NAME as UPDATED_BY, A.LAST_UPDATED_ON,A.REGION_ID,A.QA_ASSIGNED_DOI,
			CONVERT(int, A.INSPECTOR_EMP_CODE) as INSPECTOR_EMP_CODE, A.IS_DATE_ASSIGNED_BY_QA, A.IS_INSPECTOR_ASSIGNED,
			ISNULL(S.INSP_STATUS,'Created') as INSP_REQ_STATUS,A.INSPECTION_TYPE_ID,B.APPARELS,B.CATEGORY,B.BUYER_NAME,B.BUYER_ID,
			A.INSPECTION_NO, U.EMP_NAME as INSPECTOR,B.MC,B.MC_TEXT, B.MRP, B.BRAND_ID, B.BRAND_ID2,B.FIT,A.STATUS_CODE, A.IS_QC_AT_DC
			FROM [dbo].[INSPECTION_REQUESTS] A 
			left join DBO.POHEADER B on A.POID=B.POID
			left join [dbo].[USER_MASTER] U on A.INSPECTOR_EMP_CODE=U.EMP_CODE
			left join [dbo].[VENDORS_MASTER] C on A.CREATED_BY=C.VENDOR_ID
			left join [dbo].[VENDORS_MASTER] D on A.UPDATED_BY=D.VENDOR_ID
			left join DBO.VENDOR_ADDRESS E on A.ADDRESS_ID=E.ADDRESS_ID
			left join DBO.INSPECTION_REQUEST_STATUS S on A.STATUS_CODE=S.INSP_STATUS_ID
			WHERE  A.INSP_ID =@ID

			SELECT PO_DETAILS_ID, POID,LINE_ITEM,ARTICLE,ARTICLE_DESC,PREPACK_QTY,PREPACK_QTY_EACHES,PURCHASE_TOT_QTY,EACHES,MRP,ATTYP,
			CREATED_ON,
			LAST_UPDATED_ON,
			CREATED_BY,	isnull(UPDATED_BY,0) UPDATED_BY 
			FROM   [DBO].[PODETAIL] A WHERE POID=(SELECT POID FROM  [DBO].[INSPECTION_REQUESTS] WHERE INSP_ID =@ID) 
			
			SELECT ADDRESS_ID, VENDOR_ID,ADDRESS_LINE1,CITY,PINCODE,EMAIL_IDS,MOBILE_NUMBERS,CONTACT_PERSON,REGION_CODE,REGION_DESCRIPTION,IS_DEFAULT,
			CREATED_DATE,
			MODIFIED_DATE,
			CREATED_BY,	isnull(MODIFIED_BY,0) MODIFIED_BY 
			FROM   [DBO].[VENDOR_ADDRESS] A WHERE VENDOR_ID=(SELECT VENDOR_ID FROM  [DBO].[VENDORS_MASTER] WHERE VENDOR_CODE=(SELECT VENDOR_CODE FROM  [DBO].[POHEADER] WHERE POID=(SELECT POID FROM  [DBO].[INSPECTION_REQUESTS] WHERE INSP_ID =@ID) ) ) ORDER BY A.MODIFIED_DATE DESC
	
	   
		
		END
	IF(@CMD='INSPECT_DETAILS_BY_INSPECTION_ID')
		BEGIN
			SELECT I.INSPECT_ID,I.INSPECTION_ID,I.INSPECTOR_CODE, I.OFFERED_QTY,I.GPT_NO,I.GPT_STATUS,I.GPT_APPROVED_BY,I.GPT_APPROVED_DATE,I.NO_OF_BAGS_CARTONS_QTY,I.NO_OF_BAGS_CARTONS_UNIT,
			I.PACKING_STATUS,I.INLINE_DONE,I.PACKING_LIST,I.PPS_RELEASE_DATE,I.PPS_EXPIRY_DATE,I.FIBER_CONTENT_ON_PO, I.FIBER_CONTENT_ON_TEST_REPORT, I.FIBER_CONTENT_ON_WC, I.GSM_ON_PO,I.GSM_ON_TEST_REPORT,
			I.GSM_ON_BULK,I.MEASUREMENT_SAMPLE_SIZE,I.MEASUREMENT_ATTACHMENT, I.NO_OF_CHECK,I.NO_OF_CHECK_UNIT,NO_OF_PREPACK_CHECK,I.WORKMANSHIP,I.DEFECTS_STATUS,
			I.INSPECTION_RESULT,I.REMARK_COMMENT, I.NOTE, I.NAME_OF_FACTORY_REPRESENTATIVE, I.TEST_REPORT_ATTACHMENT,I.GEN_ATTACHMENT_FIRST,I.GEN_ATTACHMENT_SECOND, I.IS_COMPLETE,I.CREATED_BY,I.CREATED_DATE,
			I.MODIFIED_BY, I.MODIFIED_DATE, A.SAMPLE_SIZE as AQL_SAMPLE_SIZE, A.AQL_2_5_MAJOR,A.AQL_2_5_MINOR,
			I.RESEAN_FOR_FAIL,	I.COLOR_CODE,	I.MFG_DATE,	I.GPT_COMM_APPROVAL_DATE,	I.SEASON,	I.AREA_OF_FAIL_GPTR,	I.GPT_COMM_APPROVED_BY,
			GPT_ELASTIC_NO,GPT_ELASTIC_STATUS,GPT_ELASTIC_APPROVED_BY,GPT_ELASTIC_APPROVED_DATE,CONFORMITY_SIZE,CONFORMITY_SIZE_STATUS,CONFORMITY_PREPACK,
			CONFORMITY_PREPACK_STATUS,EMBROIDERY_PF	,ACCESSORIES_PF,BARCODE_PF,NO_PLASTIC_PF,BOGO_PF,THREAD_YN,BUTTON_YN,ZIPPER_YN,INTERLINING_YN,ELASTIC_YN,MEASUREMENT_SAMPLE_QTY,
			I.DATE_OF_COMPLETION,
			ZIPPER_RPT_NO,ZIPPER_STATUS,ZIPPER_APPROVED_BY,ZIPPER_APPROVED_DATE,I.FIT,COMM_APPROVAL_DOC,DEBIT_AMOUNT,ADMIN_REMARK,
			I.ABORTIVE_REASON_IDS,I.OTHER_ABORTIVE_REASON ,I.AMT_TRAVELLING ,I.SELECTED_BAG_CARTONS_NO,I.LAST_UPDATE_DATE_BY_ADMIN 
			FROM INSPECTIONS I 
			LEFT JOIN MASTER_AQL A ON  I.AQL_ID=A.AQL_ID
			WHERE I.INSPECTION_ID=@ID

			SELECT  DEFECTS_ID, INSPECTION_ID, DEFECTS, DIMENSION, MAJOR, MINOR
			FROM INSPECTION_DEFECTS WHERE INSPECTION_ID=@ID

			SELECT BATCH_SIZE_MIN, BATCH_SIZE_MAX, SAMPLE_SIZE,AQL_2_5_MAJOR,AQL_2_5_MINOR  FROM MASTER_AQL ORDER BY AQL_ID
		END
	IF(@CMD='INSPECTION_REPORT_PDF')
		BEGIN
			
			SET NOCOUNT ON;

			;WITH PODETAIL_CTE AS
			(
				SELECT PD.POID, STRING_AGG(CONCAT(PD.Article, '~',CAST( ISNULL(PD.MRP,0) as INT), '/-'), ' | ')  WITHIN GROUP (ORDER BY PD.LINE_ITEM) AS ARTICLES
				FROM PODETAIL PD
				INNER JOIN INSPECTION_REQUESTS ir ON ir.POID = PD.POID
				INNER JOIN INSPECTIONS i ON i.INSPECTION_ID = ir.INSP_ID
				WHERE  TRY_CAST(PD.LINE_ITEM AS INT) % 100 = 0 AND i.INSPECT_ID = @ID
				GROUP BY PD.POID
			)

			SELECT

			    I.DATE_OF_COMPLETION,
				ISNULL(A.INSPECTION_NO,'NA') AS INSPECTION_REPORT_NO,
				IT.INSPECTION_TYPE AS TYPE_OF_INSPECTION,
				P.PASSFAIL AS INSPECTION_RESULT,

				CASE WHEN ISNULL(B.BUYER_NAME,'') <> '' AND ISNULL(B.BUYER_ID,'') <> '' THEN B.BUYER_NAME + '[' + B.BUYER_ID + ']' ELSE '-' END AS BUYER_NAME,
				CONCAT (B.PO_NUMBER, CASE WHEN ISNULL(B.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + B.LINK_PO_NUMBER ELSE '' END ) AS PO_NUMBER,

				B.VENDOR_CODE,
				B.VENDOR_NAME,
				E.ADDRESS_LINE1 +', '+ E.CITY +', '+ E.REGION_DESCRIPTION +', '+ E.PINCODE+ ', '+RM.REGION AS LOCATION,
				E.ADDRESS_LINE1 +', '+ E.CITY +', '+ E.REGION_DESCRIPTION +', '+ E.PINCODE AS ADDRESS,
				CAST(COALESCE(I.PO_TOTAL_QTY_AT_COMPLETION, B.TOTAL_QTY) AS FLOAT) AS PO_QTY,   -- E12: values frozen at completion
				
				B.MC_TEXT AS DESCRIPTION,
				B.FIT AS PO_FIT,
				COALESCE(I.PO_MRP_AT_COMPLETION, B.MRP) AS MRP,

				CAST(A.OFFERED_QTY AS FLOAT) AS OFFERED_QTY,
				CAST(I.OFFERED_QTY AS FLOAT) AS SHIP_QTY,

				B.CATEGORY,
				CASE WHEN ISNULL(B.BRAND_ID2,'') <> '' AND ISNULL(B.BRAND_ID,'') <> '' THEN B.BRAND_ID2 + ' [ ' + B.BRAND_ID + ' ]' ELSE '-' END AS BRAND_LABEL,
				COALESCE(I.PO_COLOR_AT_COMPLETION, B.COLOR) AS COLOR,
				PD.ARTICLES ,
			   
			    I.GPT_NO AS GPT_NO,
				CASE WHEN I.GPT_STATUS > 0 THEN GSPF.PASSFAIL ELSE '' END AS GPT_STATUS,
				I.GPT_APPROVED_BY AS APPROVED_BY_IF_GPT_FAILS,
				I.GPT_APPROVED_DATE AS APPROVED_DATE,
				I.AREA_OF_FAIL_GPTR AS AREA_OF_FAILURE_GPTR	,

				I.GPT_ELASTIC_NO,
				CASE WHEN I.GPT_ELASTIC_STATUS > 0 THEN ESPF.PASSFAIL ELSE '' END AS ELASTIC_STATUS,
				I.GPT_ELASTIC_APPROVED_BY,
				I.GPT_ELASTIC_APPROVED_DATE,

				I.ZIPPER_RPT_NO AS ZIPPER_REPORT_NO,
				CASE WHEN I.ZIPPER_STATUS > 0 THEN ZSPF.PASSFAIL ELSE '' END AS ZIPPER_REPORT_STATUS,
				I.ZIPPER_APPROVED_BY AS IF_FAIL_ZIPPER_APPROVED_BY,
				I.ZIPPER_APPROVED_DATE,
				
				CASE WHEN I.NO_OF_BAGS_CARTONS_QTY > 0 THEN CAST(I.NO_OF_BAGS_CARTONS_QTY AS VARCHAR) + ' ' + ISNULL(UNOB.UNIT,'') ELSE ''
				END AS NO_OF_BAGS_CARTON,
				CASE WHEN I.PACKING_STATUS > 0 THEN PSYN.YESNO ELSE '' END AS PACKING_STATUS,

				CASE WHEN I.INLINE_DONE > 0 THEN IDYN.YESNO ELSE '' END AS INLINE_DONE,
				CASE WHEN I.PACKING_LIST > 0 THEN PLYN.YESNO ELSE '' END AS PACKING_LIST,
				
				CONVERT(VARCHAR(11), I.PPS_RELEASE_DATE, 106) AS PPS_RELEASE_DATE,
				CONVERT(VARCHAR(11), I.PPS_EXPIRY_DATE, 106) AS PPS_EXPIRY_DATE,
				CONVERT(VARCHAR(11), I.MFG_DATE, 106) AS MFG_DATE,

				I.SEASON,
				CC.COLOR_CODE,

				I.FIBER_CONTENT_ON_PO,
				I.FIBER_CONTENT_ON_TEST_REPORT,
				I.FIBER_CONTENT_ON_WC AS FIBER_CONTENT_ON_LABEL,
				
				I.GSM_ON_PO,
				I.GSM_ON_TEST_REPORT,
				I.GSM_ON_BULK,

				I.FIT AS INSPECTION_FIT,
				ISNULL(I.SELECTED_BAG_CARTONS_NO,'') AS SELECTED_BAGS_CARTON_NO,

				ISNULL(MFR.FAIL_REASON,'') AS FAIL_REASON,
				MAQL.SAMPLE_SIZE,
				

				I.CONFORMITY_SIZE,
				CASE WHEN I.CONFORMITY_SIZE_STATUS > 0 THEN  SSPF.PASSFAIL ELSE '' END AS CONFORMITY_SIZE_STATUS,
				CASE WHEN I.EMBROIDERY_PF > 0 THEN EMPF.PASSFAIL ELSE '' END AS EMBRIODERY_PRINT_SHOULD_BE_AS_PER_PPS,
				CASE WHEN I.ACCESSORIES_PF > 0 THEN ACPF.PASSFAIL ELSE '' END AS ACCESSORIES_SHOULD_BE_AS_PER_PPS,
				CASE WHEN I.BARCODE_PF > 0 THEN BAPF.PASSFAIL ELSE '' END AS BARCODE_COMPLIANCES,
				CASE WHEN I.NO_PLASTIC_PF > 0 THEN NPPF.PASSFAIL ELSE '' END AS NO_PLASTIC_TAG_KIMBLE_TAG,
				CASE WHEN I.BOGO_PF > 0 THEN BOPF.PASSFAIL ELSE '' END AS BOGO_DISCOUNT_TAG,

				I.CONFORMITY_PREPACK ,
				CASE WHEN I.CONFORMITY_PREPACK_STATUS > 0 THEN PPRYN.YESNO ELSE '' END AS CONFORMITY_PREPACK_STATUS,
				CASE WHEN I.THREAD_YN > 0 THEN THYN.YESNO ELSE '' END AS THREAD_FROM_NOMINATED_Y_N,
				CASE WHEN I.BUTTON_YN > 0 THEN BUYN.YESNO ELSE '' END AS BUTTON_FROM_NOMINATED_Y_N,
				CASE WHEN I.ZIPPER_YN > 0 THEN ZIYN.YESNO ELSE '' END AS ZIPPER_FROM_NOMINATED_Y_N,
				CASE WHEN I.INTERLINING_YN > 0 THEN INYN.YESNO ELSE '' END AS INTERLINING_FROM_NOMINATED_VENDOR_Y_N,
				CASE WHEN I.ELASTIC_YN > 0 THEN ELYN.YESNO ELSE '' END AS ELASTIC_FROM_NOMINATED_Y_N,

				I.MEASUREMENT_SAMPLE_QTY AS MESUREMENT_SAMPLE_SIZE,
				CASE WHEN I.MEASUREMENT_SAMPLE_SIZE > 0 THEN MPF.PASSFAIL ELSE '' END AS MEASUREMENT_PASS_FAIL,

				MAQL.AQL_2_5_MAJOR AS ALLOWED_MAJOR,
				MAQL.AQL_2_5_MINOR AS ALLOWED_MINOR,

				CASE WHEN I.NO_OF_CHECK > 0 THEN CAST(I.NO_OF_CHECK AS VARCHAR) + ' ' + ISNULL(UCOB.UNIT,'') ELSE '0 BAG' END AS NO_OF_CHECK_CARTON_BAG,
				I.NO_OF_PREPACK_CHECK AS NO_OF_CHECK_PRE_PACK,
				
				CONVERT(VARCHAR(11), I.GPT_COMM_APPROVAL_DATE,106) AS FI_COMM_APPR_DATE,
				ISNULL(I.GPT_COMM_APPROVED_BY,'') AS FI_COMM_APPROVED_BY,
				ISNULL(I.COMM_APPROVAL_DOC,'') AS COMM_APPROVAL_DOCUMENTS,
				I.DEBIT_AMOUNT,
				I.AMT_TRAVELLING,
				ISNULL(I.ADMIN_REMARK,'') AS ADMIN_REMARK,

				ISNULL(I.REMARK_COMMENT,'') AS REMARKS_DETAILS,
				ISNULL(I.NOTE,'') AS NOTE ,

				CASE  WHEN ISNULL(A.INSPECTOR_EMP_CODE,'') <> '' AND ISNULL(INSP.EMP_NAME,'') <> '' THEN INSP.EMP_NAME + ' [ ' + A.INSPECTOR_EMP_CODE + ' ]' ELSE '-' END AS NAME_OF_THE_VMM_QA,
				INSP.STAMP_NO,
				INSP.SIGN,
				I.NAME_OF_FACTORY_REPRESENTATIVE,

				CASE  WHEN ISNULL(ADMN.EMP_NAME,'') <> '' THEN ADMN.EMP_NAME + ' [ ' + ADMN.EMP_CODE + ' ]' ELSE '---' END AS NAME_OF_QA_ADMIN,
				ADMN.STAMP_NO AS QAADMIN_STAMP_NO,
				ADMN.SIGN AS QAADMIN_SIGN,
				

				I.TEST_REPORT_ATTACHMENT,
				I.GEN_ATTACHMENT_FIRST,
				
				I.IS_COMPLETE,
				I.IS_EDIT_BY_ADMIN,

				I.ABORTIVE_REASON_IDS,
				I.OTHER_ABORTIVE_REASON,

				B.APPARELS AS APPS_NON_APPS,
				E.CONTACT_PERSON AS CONTACT_NAME,
				E.MOBILE_NUMBERS AS CONTACT_NUMBER,
				
				I.INSPECT_ID,
				A.INSP_ID,
				A.POID,
				CONVERT(VARCHAR(11), A.DATE_OF_INSPECTION, 106) AS INSPECTION_DATE,
				A.INSPECTION_TYPE_ID,
				I.LAST_UPDATE_DATE_BY_ADMIN

			FROM INSPECTIONS I

			INNER JOIN INSPECTION_REQUESTS A
				ON I.INSPECTION_ID= A.INSP_ID
			
			LEFT JOIN PODETAIL_CTE PD ON A.POID = PD.POID 
				
			LEFT JOIN MASTER_REGION RM 
				ON A.REGION_ID = RM.REGION_ID

			LEFT JOIN POHEADER B 
				ON A.POID = B.POID

			LEFT JOIN VENDOR_ADDRESS E
				ON A.ADDRESS_ID = E.ADDRESS_ID

			LEFT JOIN MASTER_PASSFAIL P
				ON I.INSPECTION_RESULT = P.PASSFAIL_ID

			LEFT JOIN USER_MASTER INSP
				ON A.INSPECTOR_EMP_CODE = INSP.EMP_CODE

			LEFT JOIN USER_MASTER ADMN
				ON I.MODIFIED_BY = ADMN.ID AND I.IS_EDIT_BY_ADMIN=1  AND (ADMN.ROLE_ID=1008 OR ADMN.ROLE_ID=1007)

			LEFT JOIN MASTER_INSPECTION_TYPE IT
				ON A.INSPECTION_TYPE_ID = IT.INSPECTION_TYPE_ID

			LEFT JOIN MASTER_FAIL_REASON MFR
				ON I.RESEAN_FOR_FAIL = MFR.FAIL_REASON_ID

			LEFT JOIN MASTER_COLOR_CODE CC
				ON I.COLOR_CODE = CC.COLOR_CODE_ID

			LEFT JOIN MASTER_UNIT UNOB
				ON I.NO_OF_BAGS_CARTONS_UNIT = UNOB.UNIT_ID

			LEFT JOIN MASTER_UNIT UCOB
				ON I.NO_OF_CHECK_UNIT = UCOB.UNIT_ID

			LEFT JOIN MASTER_PASSFAIL MPF
				ON I.MEASUREMENT_SAMPLE_SIZE = MPF.PASSFAIL_ID

			LEFT JOIN MASTER_YESNO PSYN
				ON I.PACKING_STATUS = PSYN.YESNO_ID

			LEFT JOIN MASTER_YESNO PLYN
				ON I.PACKING_LIST = PLYN.YESNO_ID

			LEFT JOIN MASTER_YESNO IDYN
				ON I.INLINE_DONE = IDYN.YESNO_ID

			LEFT JOIN MASTER_PASSFAIL GSPF
				ON I.GPT_STATUS = GSPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL ESPF
				ON I.GPT_ELASTIC_STATUS = ESPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL ZSPF
				ON I.ZIPPER_STATUS = ZSPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL SSPF
				ON I.CONFORMITY_SIZE_STATUS = SSPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL EMPF
				ON I.EMBROIDERY_PF = EMPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL ACPF
				ON I.ACCESSORIES_PF = ACPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL BAPF
				ON I.BARCODE_PF = BAPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL NPPF
				ON I.NO_PLASTIC_PF = NPPF.PASSFAIL_ID

			LEFT JOIN MASTER_PASSFAIL BOPF
				ON I.BOGO_PF = BOPF.PASSFAIL_ID

			LEFT JOIN MASTER_YESNO PPRYN
				ON I.CONFORMITY_PREPACK_STATUS = PPRYN.YESNO_ID

			LEFT JOIN MASTER_YESNO THYN
				ON I.THREAD_YN = THYN.YESNO_ID

			LEFT JOIN MASTER_YESNO BUYN
				ON I.BUTTON_YN = BUYN.YESNO_ID

			LEFT JOIN MASTER_YESNO ZIYN
				ON I.ZIPPER_YN = ZIYN.YESNO_ID

			LEFT JOIN MASTER_YESNO INYN
				ON I.INTERLINING_YN = INYN.YESNO_ID

			LEFT JOIN MASTER_YESNO ELYN
				ON I.ELASTIC_YN = ELYN.YESNO_ID

			LEFT JOIN MASTER_AQL MAQL
				ON I.OFFERED_QTY BETWEEN MAQL.BATCH_SIZE_MIN AND MAQL.BATCH_SIZE_MAX

			WHERE I.INSPECT_ID = @ID


			--DEFECTS--
			SELECT D.DEFECTS_ID,  D.DEFECTS,MAJOR, MINOR 
			FROM INSPECTION_DEFECTS D
			INNER JOIN INSPECTION_REQUESTS IR on D.INSPECTION_ID=IR.INSP_ID
			INNER JOIN INSPECTIONS I ON IR.INSP_ID = I.INSPECTION_ID
			WHERE I.INSPECT_ID = @ID

			--ABORTIVE REASONS--
			SELECT AR_ID,REASON FROM MASTER_ABORTIVE_REASON MAR
			
		END

	--INSERT INTO [dbo].[TESTDESHBOARDLIST]([START_TIME],[INSP_IDS],[OUTPUT_TIME],[EXECUTION_TIME_IN_MS])
	--VALUES (@SDATE,'CMD : '+ @CMD +', STRFIELD : '+@STRFIELD+', | ID : '+ CAST(@ID as VARCHAR) ,GETDATE(),DATEDIFF(MILLISECOND, @SDATE, GETDATE()))
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[PRO_QA_DASHBOARD]
	@ID INT,
	@STRFIELD VARCHAR(50),
	@CMD VARCHAR(100)
AS
BEGIN
	SET NOCOUNT ON;

	
	IF(@CMD='QA_DASHBOARD')--1
		BEGIN
			SELECT INSP_ID,POID,
			CAST(CASE WHEN IS_DATE_ASSIGNED_BY_QA is null THEN   DATE_OF_INSPECTION ELSE QA_ASSIGNED_DOI END AS DATE) AS  DOI,
			ISNULL(IS_DATE_ASSIGNED_BY_QA,0) IS_DATE_ASSIGNED_BY_QA ,ISNULL(IS_INSPECTOR_ASSIGNED,0) IS_INSPECTOR_ASSIGNED,REGION_ID
			FROM INSPECTION_REQUESTS
			WHERE STATUS_CODE <> 9 AND CAST(CASE WHEN IS_DATE_ASSIGNED_BY_QA is null THEN   DATE_OF_INSPECTION ELSE QA_ASSIGNED_DOI END AS DATE) > GETDATE() AND
			REGION_ID IN (SELECT value FROM STRING_SPLIT((SELECT REGION_IDS  FROM USER_MASTER WHERE EMP_CODE=@STRFIELD), ','))


			SELECT A.INSPECTION_DATE,U.EMP_NAME,U.EMP_CODE, A.CREATED_DATE FROM [dbo].[INSPECTOR_ASSIGNMENTS] A LEFT JOIN USER_MASTER U on A.FINALIZED_BY=U.ID
		END
	IF(@CMD='QA_DASHBOARD_ONGOING')--2
		BEGIN
			SELECT INSP_ID,POID,
			CAST(CASE WHEN IS_DATE_ASSIGNED_BY_QA is null THEN   DATE_OF_INSPECTION ELSE QA_ASSIGNED_DOI END AS DATE) AS  DOI,
			ISNULL(IS_DATE_ASSIGNED_BY_QA,0) IS_DATE_ASSIGNED_BY_QA ,ISNULL(IS_INSPECTOR_ASSIGNED,0) IS_INSPECTOR_ASSIGNED,REGION_ID
			FROM INSPECTION_REQUESTS 
			WHERE STATUS_CODE NOT IN (7,9,10) AND 
			(
			(QA_ASSIGNED_DOI >= CAST(GETDATE() AS DATE)	AND QA_ASSIGNED_DOI < DATEADD(DAY, 1, CAST(GETDATE() AS DATE))) OR
			(DATE_OF_INSPECTION = CAST(GETDATE() AS DATE)	AND QA_ASSIGNED_DOI IS NULL)
			)
			AND  
			REGION_ID IN (SELECT value FROM STRING_SPLIT((SELECT REGION_IDS  FROM USER_MASTER WHERE EMP_CODE=@STRFIELD), ','))

			SELECT A.INSPECTION_DATE,U.EMP_NAME,U.EMP_CODE, A.CREATED_DATE FROM [dbo].[INSPECTOR_ASSIGNMENTS] A LEFT JOIN USER_MASTER U on A.FINALIZED_BY=U.ID
			
		END
	IF(@CMD='QA_DASHBOARD_PENDING')--3
		BEGIN
			SELECT INSP_ID,POID,
			CAST(CASE WHEN IS_DATE_ASSIGNED_BY_QA is null THEN   DATE_OF_INSPECTION ELSE QA_ASSIGNED_DOI END AS DATE) AS  DOI,
			ISNULL(IS_DATE_ASSIGNED_BY_QA,0) IS_DATE_ASSIGNED_BY_QA ,ISNULL(IS_INSPECTOR_ASSIGNED,0) IS_INSPECTOR_ASSIGNED,REGION_ID
			FROM INSPECTION_REQUESTS 
			WHERE  STATUS_CODE not in (7,9,10) 
			AND 
			CAST(CASE WHEN IS_DATE_ASSIGNED_BY_QA is null THEN   DATE_OF_INSPECTION ELSE QA_ASSIGNED_DOI END AS DATE)  < CAST(GETDATE() AS DATE) 
			AND
			REGION_ID IN (SELECT value FROM STRING_SPLIT((SELECT REGION_IDS  FROM USER_MASTER WHERE EMP_CODE=@STRFIELD), ',')) 

			SELECT A.INSPECTION_DATE,U.EMP_NAME,U.EMP_CODE, A.CREATED_DATE FROM [dbo].[INSPECTOR_ASSIGNMENTS] A LEFT JOIN USER_MASTER U on A.FINALIZED_BY=U.ID
		END
	If(@CMD='QALIST_TO_MAIL')--4
		BEGIN
				DECLARE @Today DATE = CAST(dateadd(DAy,0, GETDATE()) AS DATE);
				SELECT
				A.DATE_OF_INSPECTION,T.INSPECTION_TYPE,A.INSPECTION_NO,(select SAMPLE_SIZE from MASTER_AQL where BATCH_SIZE_MIN<=A.OFFERED_QTY AND BATCH_SIZE_MAX>=A.OFFERED_QTY) as SAMPLE_SIZE ,A.INSPECTOR_EMP_CODE ,U.EMP_NAME ,D.ARTICLE,B.PO_NUMBER,D.ARTICLE_DESC,B.VENDOR_CODE,B.VENDOR_NAME,
				B.TOTAL_QTY,A.OFFERED_QTY,B.APPARELS,B.CATEGORY,R.REGION,C.ADDRESS_LINE1,C.CONTACT_PERSON, C.MOBILE_NUMBERS,C.CITY, C.PINCODE, C.EMAIL_IDS,
				B.BUYER_NAME, B.BUYER_ID,
				A.INSP_ID,ISNULL(B.LINK_PO_NUMBER,'') as LINK_PO_NUMBER, A.POID,
				case when ISNULL(A.IS_DATE_ASSIGNED_BY_QA,0)=1 then A.QA_ASSIGNED_DOI else A.DATE_OF_INSPECTION end as QA_ASSIGNED_DOI,
				A.ADDRESS_ID,ISNULL(A.IS_INSPECTOR_ASSIGNED,0) IS_INSPECTOR_ASSIGNED,
				  ISNULL(A.IS_DATE_ASSIGNED_BY_QA,0) IS_DATE_ASSIGNED_BY_QA,
				A.REGION_ID, B.MC,B.MC_TEXT, B.MRP, B.BRAND_ID, B.BRAND_ID2,B.FIT
				FROM INSPECTION_REQUESTS A
				INNER JOIN POHEADER B ON A.POID =B.POID
				LEFT JOIN PODETAIL D on B.POID=D.POID and TRY_CAST(D.LINE_ITEM AS INT) = 100   -- a non-numeric line item no longer stops the mail list
				INNER JOIN VENDOR_ADDRESS C on A.ADDRESS_ID = C.ADDRESS_ID
				LEFT JOIN USER_MASTER U on A.INSPECTOR_EMP_CODE=U.EMP_CODE
				LEFT JOIN MASTER_INSPECTION_TYPE T on A.INSPECTION_TYPE_ID=T.INSPECTION_TYPE_ID
				LEFT JOIN MASTER_REGION R on A.REGION_ID=R.REGION_ID
				WHERE QA_ASSIGNED_DOI is not null AND  CAST(QA_ASSIGNED_DOI AS DATE)  >= @Today  AND CAST(QA_ASSIGNED_DOI AS DATE) < DATEADD(DAY, 1, @Today);

				 --SELECT EMP_CODE,EMP_MAIL_ID,ROLE_ID FROM USER_MASTER WHERE ROLE_ID in (2,1007,1008,1006,1009);
				 SELECT '000000' as EMP_CODE,EMAIL_ID as EMP_MAIL_ID, 0 as ROLE_ID  from EMAIL_LIST  WHERE IS_ACTIVE=1


		END
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [asn].[POIR_ASN_Request_CRUD]
    @CMD                VARCHAR(20),
    @ASN_REQ_ID          BIGINT        = NULL,
    @INSP_ID             BIGINT        = NULL,   -- FK -> INSPECTION_REQUESTS.INSP_ID
    @INSPECT_ID          BIGINT        = NULL,   -- FK -> INSPECTIONS.INSPECT_ID (set once inspection completes)
    @PO_NUMBER           VARCHAR(30)   = NULL,   -- used by GET_SUMMARY_BY_PO
    @SHIP_QTY            INT           = NULL,
    @REQUESTED_QTY       INT           = NULL,
    @ASN_NUMBER          VARCHAR(20)   = NULL,
    @ASN_ATTACHMENT      VARCHAR(1000) = NULL,
    @REMARKS             VARCHAR(500)  = NULL,
    @PO_NET_VALUE        DECIMAL(18,2) = NULL,
    @GRC_QTY             INT           = NULL,
    @GRC_VALUE           DECIMAL(18,2) = NULL,
    @GRC_DATE            DATETIME      = NULL,
    @CREATED_BY          INT           = NULL,
    @UPDATED_BY          INT           = NULL, --
	@USER_TYPE           VARCHAR(20)   = NULL, --
	@USER_CODE           NVARCHAR(60)   = NULL, --
	
	@ERROR_CODE INT = 0 OUTPUT,             
    @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
	   BEGIN TRY
		SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'Success';

    IF @CMD = 'CREATE'
    BEGIN
		
		INSERT INTO [asn].[ASN_CRUD_TestCases] ( CMD,ASN_REQ_ID,INSP_ID,INSPECT_ID ,PO_NUMBER ,SHIP_QTY ,REQUESTED_QTY ,ASN_NUMBER ,ASN_ATTACHMENT ,REMARKS ,PO_NET_VALUE ,GRC_QTY ,GRC_VALUE ,GRC_DATE ,CREATED_BY ,UPDATED_BY)
		VALUES ( @CMD ,@ASN_REQ_ID ,@INSP_ID ,@INSPECT_ID ,@PO_NUMBER ,@SHIP_QTY ,@REQUESTED_QTY ,@ASN_NUMBER ,@ASN_ATTACHMENT ,@REMARKS ,@PO_NET_VALUE,@GRC_QTY ,@GRC_VALUE ,@GRC_DATE ,@CREATED_BY ,@UPDATED_BY );

        -- BFT submits a new ASN request against an inspection request.
        IF @INSP_ID IS NULL OR @SHIP_QTY IS NULL OR @REQUESTED_QTY IS NULL OR @CREATED_BY IS NULL
        BEGIN
            RAISERROR('CREATE requires INSPECION NUMBER, SHIP QTY, REQUESTED QTY, CREATED BY.', 16, 1);
            RETURN;
        END

        IF @REQUESTED_QTY <= 0
        BEGIN
            RAISERROR('ASN REQUESTED QTY must be greater than zero.', 16, 1);
            RETURN;
        END

        IF NOT EXISTS (SELECT 1 FROM [dbo].[INSPECTION_REQUESTS] WHERE INSP_ID = @INSP_ID)
        BEGIN
            RAISERROR('INSP_ID %I64d does not exist in INSPECTION REQUESTS.', 16, 1, @INSP_ID);
            RETURN;
        END

        DECLARE @NextSeq BIGINT, @AlreadyRequested INT, @Balance INT, @RealShipQty INT;
        BEGIN TRANSACTION;
        -- the ship quantity is the completed inspection's, not the value sent by the screen
        SELECT @RealShipQty = I.OFFERED_QTY FROM [dbo].[INSPECTIONS] I WHERE I.INSPECTION_ID = @INSP_ID AND I.IS_COMPLETE = 1;
        IF @RealShipQty IS NULL
        BEGIN
            RAISERROR('The inspection for this request is not completed, so no ASN can be requested.', 16, 1);
            RETURN;
        END
        SET @SHIP_QTY = @RealShipQty;
        -- UPDLOCK + HOLDLOCK: two requests for the same inspection are handled one after the other
        SELECT @NextSeq = ISNULL(MAX(ASN_SEQ_NO), 0) + 1,
               @AlreadyRequested = ISNULL(SUM(REQUESTED_QTY), 0)
        FROM [asn].[POIR_ASN_REQUEST] WITH (UPDLOCK, HOLDLOCK)
        WHERE INSP_ID = @INSP_ID;

        SET @Balance = @SHIP_QTY - (@AlreadyRequested + @REQUESTED_QTY);

        IF @Balance < 0
        BEGIN
            RAISERROR('REQUESTED_QTY (%d) exceeds remaining Ship Qty balance for this inspection request.', 16, 1, @REQUESTED_QTY);
            RETURN;
        END
		
        INSERT INTO [asn].[POIR_ASN_REQUEST]
            (INSP_ID, INSPECT_ID, ASN_SEQ_NO, SHIP_QTY, REQUESTED_QTY, BALANCE_QTY,
             STATUS, REMARKS,  CREATED_BY, PO_NET_VALUE)
        VALUES
            (@INSP_ID, @INSPECT_ID, @NextSeq, @SHIP_QTY, @REQUESTED_QTY, @Balance,
             'Pending', @REMARKS, @CREATED_BY, @PO_NET_VALUE);   -- PO net value was only written to the test log
        COMMIT TRANSACTION;

        SELECT SCOPE_IDENTITY() AS ASN_REQ_ID;
		
    END

    ELSE IF @CMD = 'COMPLETE'
    BEGIN
        -- ASN team assigns ASN_NUMBER and closes the request out.
        IF @ASN_REQ_ID IS NULL OR @ASN_NUMBER IS NULL OR @UPDATED_BY IS NULL
        BEGIN
            RAISERROR('COMPLETE requires ASN REQUEST ID, ASN NUMBER, UPDATED BY.', 16, 1);
            RETURN;
        END

        UPDATE [asn].[POIR_ASN_REQUEST]
        SET ASN_NUMBER      = @ASN_NUMBER,
            ASN_ATTACHMENT  = @ASN_ATTACHMENT,
			ASN_GENERATED_ON = SYSDATETIME(),
            STATUS          = 'Completed',
            ASN_UPDATE_DATE = SYSDATETIME(),
            UPDATED_BY      = @UPDATED_BY
        WHERE ASN_REQ_ID = @ASN_REQ_ID
          AND STATUS = 'Pending';

        IF @@ROWCOUNT = 0
            RAISERROR('No pending ASN request found for ASN_REQ_ID %I64d, or it is already completed.', 16, 1, @ASN_REQ_ID);
    END

    ELSE IF @CMD = 'UPDATE_GRC'
    BEGIN
        -- Backend service posts GRC details after ASN is completed.
        IF @ASN_REQ_ID IS NULL
        BEGIN
            RAISERROR('UPDATE_GRC requires ASN_REQ_ID.', 16, 1);
            RETURN;
        END

        UPDATE [asn].[POIR_ASN_REQUEST]
        SET GRC_QTY    = @GRC_QTY,
			PO_NET_VALUE  = ISNULL(@PO_NET_VALUE, PO_NET_VALUE),
            GRC_VALUE  = @GRC_VALUE,
            GRC_DATE   = @GRC_DATE
        WHERE ASN_REQ_ID = @ASN_REQ_ID
          AND STATUS = 'Completed';

        IF @@ROWCOUNT = 0
            RAISERROR('ASN request %I64d not found or not yet Completed — cannot post GRC.', 16, 1, @ASN_REQ_ID);
    END

    ELSE IF @CMD = 'GET_SUMMARY_BY_PO'
    BEGIN
        IF @PO_NUMBER IS NULL
        BEGIN
            RAISERROR('SUMMARY BY PO requires PO NUMBER.', 16, 1);
            RETURN;
        END

       SELECT
            po.PO_NUMBER		   As PoNumber,
            ir.INSPECTION_NO       AS InspectionNumber,   -- InspectionAsnGroup.InspectionNumber
            r.SHIP_QTY			   AS ShipQty,                                    -- InspectionAsnGroup.ShipQty
            r.ASN_SEQ_NO           AS Sno,                 -- AsnDetailRow.Sno
            r.REQUESTED_QTY		   AS RequestedQty,                               -- AsnDetailRow.RequestedQty
            r.ASN_NUMBER           AS AsnNumber,                                  -- AsnDetailRow.AsnNumber (NULL -> "-" in UI)
			r.ASN_ATTACHMENT          , 
            r.REQ_CREATE_DATE      AS DateOfCreation,      -- AsnDetailRow.DateOfCreation
            r.BALANCE_QTY          AS BalanceQty,                                 -- AsnDetailRow.BalanceQty
            r.STATUS ,                                      -- AsnDetailRow.Status
            r.REMARKS,
			CONCAT
            (
                po.PO_NUMBER,
                CASE WHEN ISNULL(po.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + po.LINK_PO_NUMBER ELSE '' END
            ) AS PoNumberWithLinkPo
        FROM [asn].[POIR_ASN_REQUEST] r
        INNER JOIN [dbo].[INSPECTION_REQUESTS] ir ON ir.INSP_ID = r.INSP_ID
        INNER JOIN [dbo].[POHEADER]            po ON po.POID   = ir.POID
        WHERE po.PO_NUMBER = @PO_NUMBER
        ORDER BY ir.INSPECTION_NO, r.ASN_SEQ_NO;
    END

    ELSE IF @CMD = 'GET_BY_INSPECTION'
    BEGIN
        SELECT ASN_REQ_ID AS AsnReqId, INSP_ID AS InspId, INSPECT_ID AS InspectId, ASN_SEQ_NO AS AsnSeqNo, SHIP_QTY AS ShipQty,
               REQUESTED_QTY AS RequestedQty, BALANCE_QTY AS BalanceQty, ASN_NUMBER AS AsnNumber, ASN_ATTACHMENT AS AsnAttachment,
               STATUS AS Status, REQ_CREATE_DATE AS ReqCreateDate, ASN_UPDATE_DATE AS AsnUpdateDate, PO_NET_VALUE AS PoNetValue,
               GRC_QTY AS GrcQty, GRC_VALUE AS GrcValue, GRC_DATE AS GrcDate, REMARKS AS Remarks, CREATED_BY AS CreatedBy,
               UPDATED_BY AS UpdatedBy, ASN_GENERATED_ON AS AsnGeneratedOn FROM [asn].[POIR_ASN_REQUEST]
        WHERE INSP_ID = @INSP_ID
        ORDER BY ASN_SEQ_NO;
    END

    ELSE IF @CMD = 'GET_PENDING'
    BEGIN
        
		 SELECT
			r.ASN_REQ_ID,
            po.PO_NUMBER as PoNumber,
            ir.INSPECTION_NO       AS InspectionNumber,   -- InspectionAsnGroup.InspectionNumber
            r.SHIP_QTY as ShipQty,                                    -- InspectionAsnGroup.ShipQty
            r.ASN_SEQ_NO           AS Sno,                 -- AsnDetailRow.Sno
            r.REQUESTED_QTY as RequestedQty,                               -- AsnDetailRow.RequestedQty
            r.ASN_NUMBER as AsnNumber,                                  -- AsnDetailRow.AsnNumber (NULL -> "-" in UI)
            r.REQ_CREATE_DATE      AS DateOfCreation,      -- AsnDetailRow.DateOfCreation
            r.BALANCE_QTY as BalanceQty,                                 -- AsnDetailRow.BalanceQty
            r.STATUS ,                                      -- AsnDetailRow.Status
            r.REMARKS,
			r.INSPECT_ID,
			r.INSP_ID,
			CONCAT
            (
                po.PO_NUMBER,
                CASE WHEN ISNULL(po.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + po.LINK_PO_NUMBER ELSE '' END
            ) AS PoNumberWithLinkPo,
			po.VENDOR_CODE,
			po.VENDOR_NAME,
			po.BUYER_NAME,
			po.BUYER_ID,
			po.CATEGORY,
			po.MC_TEXT AS PRODUCT,
			po.COLOR,
			po.MRP

        FROM [asn].[POIR_ASN_REQUEST] r
        INNER JOIN [dbo].[INSPECTION_REQUESTS] ir ON ir.INSP_ID = r.INSP_ID
        INNER JOIN [dbo].[POHEADER]            po ON po.POID   = ir.POID
        WHERE r.STATUS = 'Pending'-- po.PO_NUMBER = @PO_NUMBER
        ORDER BY ir.INSPECTION_NO, r.ASN_SEQ_NO;
   

    END

	ELSE IF @CMD = 'GET_COMPLETED'
    BEGIN
		IF @USER_TYPE = 'VENDOR'
			BEGIN
			    SELECT
			        r.ASN_REQ_ID,
			        po.PO_NUMBER        AS PoNumber,
			        ir.INSPECTION_NO    AS InspectionNumber,
			        r.SHIP_QTY          AS ShipQty,
			        r.ASN_SEQ_NO        AS Sno,
			        r.REQUESTED_QTY     AS RequestedQty,
			        r.ASN_NUMBER        AS AsnNumber,
			        r.REQ_CREATE_DATE   AS DateOfCreation,
			        r.BALANCE_QTY       AS BalanceQty,
			        r.STATUS,
			        r.REMARKS,
			        r.ASN_ATTACHMENT,
			        r.INSPECT_ID,
			        r.INSP_ID,
					po.VENDOR_CODE,
					po.VENDOR_NAME,
					po.BUYER_NAME,
					po.BUYER_ID,
					po.CATEGORY,
					po.MC_TEXT AS PRODUCT,
					po.COLOR,
					po.MRP,
					r.ASN_UPDATE_DATE,
					CONCAT
                    (
                        po.PO_NUMBER,
                        CASE WHEN ISNULL(po.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + po.LINK_PO_NUMBER ELSE '' END
                    ) AS PoNumberWithLinkPo
			    FROM [asn].[POIR_ASN_REQUEST] r
			    INNER JOIN [dbo].[INSPECTION_REQUESTS] ir ON ir.INSP_ID = r.INSP_ID
			    INNER JOIN [dbo].[POHEADER]            po ON po.POID   = ir.POID
			    WHERE r.STATUS = 'Completed' AND po.VENDOR_CODE = @USER_CODE
			    ORDER BY ir.INSPECTION_NO, r.ASN_SEQ_NO;
			END
		ELSE IF @USER_TYPE = 'BUYER'
			BEGIN
			    SELECT
			        r.ASN_REQ_ID,
			        po.PO_NUMBER        AS PoNumber,
			        ir.INSPECTION_NO    AS InspectionNumber,
			        r.SHIP_QTY          AS ShipQty,
			        r.ASN_SEQ_NO        AS Sno,
			        r.REQUESTED_QTY     AS RequestedQty,
			        r.ASN_NUMBER        AS AsnNumber,
			        r.REQ_CREATE_DATE   AS DateOfCreation,
			        r.BALANCE_QTY       AS BalanceQty,
			        r.STATUS,
			        r.REMARKS,
			        r.ASN_ATTACHMENT,
			        r.INSPECT_ID,
			        r.INSP_ID,
					r.ASN_UPDATE_DATE,
					PO.*,
					CONCAT
                    (
                        po.PO_NUMBER,
                        CASE WHEN ISNULL(po.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + po.LINK_PO_NUMBER ELSE '' END
                    ) AS PoNumberWithLinkPo
			    FROM [asn].[POIR_ASN_REQUEST] r
			    INNER JOIN [dbo].[INSPECTION_REQUESTS] ir ON ir.INSP_ID = r.INSP_ID
			    INNER JOIN [dbo].[POHEADER]            po ON po.POID   = ir.POID
			    WHERE r.STATUS = 'Completed' AND po.BUYER_ID LIKE '%'+@USER_CODE
			    ORDER BY ir.INSPECTION_NO, r.ASN_SEQ_NO;
			END
		ELSE -- 'ASN' or any other role with no restriction
			BEGIN
			    SELECT
			        r.ASN_REQ_ID,
			        po.PO_NUMBER        AS PoNumber,
			        ir.INSPECTION_NO    AS InspectionNumber,
			        r.SHIP_QTY          AS ShipQty,
			        r.ASN_SEQ_NO        AS Sno,
			        r.REQUESTED_QTY     AS RequestedQty,
			        r.ASN_NUMBER        AS AsnNumber,
			        r.REQ_CREATE_DATE   AS DateOfCreation,
			        r.BALANCE_QTY       AS BalanceQty,
			        r.STATUS,
			        r.REMARKS,
			        r.ASN_ATTACHMENT,
			        r.INSPECT_ID,
			        r.INSP_ID,
					po.VENDOR_CODE,
					po.VENDOR_NAME,
					po.BUYER_NAME,
					po.BUYER_ID,
					po.CATEGORY,
					po.MC_TEXT AS PRODUCT,
					po.COLOR,
					po.MRP,
					r.ASN_UPDATE_DATE,
					CONCAT
                    (
                        po.PO_NUMBER,
                        CASE WHEN ISNULL(po.LINK_PO_NUMBER,'') <> '' THEN ' ~ ' + po.LINK_PO_NUMBER ELSE '' END
                    ) AS PoNumberWithLinkPo
			    FROM [asn].[POIR_ASN_REQUEST] r
			    INNER JOIN [dbo].[INSPECTION_REQUESTS] ir ON ir.INSP_ID = r.INSP_ID
			    INNER JOIN [dbo].[POHEADER]            po ON po.POID   = ir.POID
			    WHERE r.STATUS = 'Completed'
			    ORDER BY ir.INSPECTION_NO, r.ASN_SEQ_NO;
			END

    END

    ELSE IF @CMD = 'GET_BY_ID'
    BEGIN
        SELECT ASN_REQ_ID AS AsnReqId, INSP_ID AS InspId, INSPECT_ID AS InspectId, ASN_SEQ_NO AS AsnSeqNo, SHIP_QTY AS ShipQty,
               REQUESTED_QTY AS RequestedQty, BALANCE_QTY AS BalanceQty, ASN_NUMBER AS AsnNumber, ASN_ATTACHMENT AS AsnAttachment,
               STATUS AS Status, REQ_CREATE_DATE AS ReqCreateDate, ASN_UPDATE_DATE AS AsnUpdateDate, PO_NET_VALUE AS PoNetValue,
               GRC_QTY AS GrcQty, GRC_VALUE AS GrcValue, GRC_DATE AS GrcDate, REMARKS AS Remarks, CREATED_BY AS CreatedBy,
               UPDATED_BY AS UpdatedBy, ASN_GENERATED_ON AS AsnGeneratedOn FROM [asn].[POIR_ASN_REQUEST]
        WHERE ASN_REQ_ID = @ASN_REQ_ID;
    END

	ELSE IF @CMD = 'GET_PO_WISE_ASN_LIST'
    BEGIN
        SELECT r.ASN_NUMBER
        FROM [asn].[POIR_ASN_REQUEST] r
        INNER JOIN [dbo].[INSPECTION_REQUESTS] ir ON ir.INSP_ID = r.INSP_ID
        INNER JOIN [dbo].[POHEADER]            po ON po.POID   = ir.POID
        WHERE po.PO_NUMBER = @PO_NUMBER AND r.STATUS='Completed'
        ORDER BY ir.INSPECTION_NO, r.ASN_SEQ_NO;
    END

    ELSE
    BEGIN
        RAISERROR('Unknown @CMD value: %s', 16, 1, @CMD);
    END
	END TRY

    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[PRO_USER_LOGIN]
    @ID INT,
    @EMP_CODE VARCHAR(50),
    @EMP_NAME VARCHAR(50),
    @EMP_LOCATION VARCHAR(50),
    @EMP_LOC_CODE VARCHAR(50),
    @EMP_DEPT_NAME VARCHAR(50),
    @EMP_DESIG VARCHAR(50),
    @EMP_CONTACT_NO VARCHAR(50),
    @EMP_MAIL_ID VARCHAR(50),
    @EMP_RPT_MNG VARCHAR(50),
    @IS_RESIGN BIT,
    @EMP_GRADE INT,
    @EMP_GRADE_DESC VARCHAR(50),
    @EMP_STATUS BIT,
    @IP_ADDRESS VARCHAR(50),
    @ROLE_ID INT,
	@INSERTED_UPDATED_BY INT,
    @ERROR_CODE INT OUTPUT,            -- OUTPUT PARAMETER FOR ERROR CODE
    @ERROR_MESSAGE VARCHAR(500) OUTPUT -- OUTPUT PARAMETER FOR ERROR MESSAGE    @ID INT,
AS
BEGIN
BEGIN TRY
        BEGIN TRANSACTION;
		-- SET OUTPUT PARAMETERS FOR SUCCESS
        SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'SUCCESS';

          IF EXISTS(SELECT EMP_CODE FROM USER_MASTER WHERE EMP_CODE=@EMP_CODE) 
		    BEGIN
			  UPDATE USER_MASTER SET EMP_CODE=@EMP_CODE, EMP_NAME=@EMP_NAME, EMP_LOCATION=@EMP_LOCATION, EMP_LOC_CODE=@EMP_LOC_CODE,
			  EMP_DEPT_NAME=@EMP_DEPT_NAME, EMP_DESIG=@EMP_DESIG, EMP_CONTACT_NO=@EMP_CONTACT_NO, EMP_MAIL_ID=@EMP_MAIL_ID, 
			  EMP_RPT_MNG=@EMP_RPT_MNG, IS_RESIGN=@IS_RESIGN, EMP_GRADE=@EMP_GRADE, EMP_GRADE_DESC=@EMP_GRADE_DESC, 
			  EMP_STATUS=@EMP_STATUS, IP_ADDRESS=@IP_ADDRESS,LAST_LOGIN_DATE=CURRENT_LOGIN_DATE,CURRENT_LOGIN_DATE=GETDATE() WHERE EMP_CODE=@EMP_CODE
			  SELECT @ID=ID FROM USER_MASTER WHERE EMP_CODE=@EMP_CODE
		       EXEC PRO_INSERT_LOG_MASTER @ID,'USER_MASTER',@INSERTED_UPDATED_BY,'LOGIN AND UPDATE RECORD IN USER_MASTER'
			   IF NOT EXISTS(SELECT ROLE_ID FROM USER_MASTER WHERE ROLE_ID>0 AND EMP_CODE=@EMP_CODE)
			     BEGIN
				    -- IN CASE OF ROLE NOT DEFINED
				    SET @ERROR_CODE = 1;
                    SET @ERROR_MESSAGE = 'YOU DO NOT HAVE ANY ROLE. PLEASE CONTACT THE ADMINISTRATOR.';
				 END
			END
		  ELSE
		    BEGIN
			-- INSERT NEW USER
			  INSERT INTO USER_MASTER 
			  (EMP_CODE, EMP_NAME, EMP_LOCATION, EMP_LOC_CODE, EMP_DEPT_NAME, EMP_DESIG, EMP_CONTACT_NO, EMP_MAIL_ID, 
			  EMP_RPT_MNG, IS_RESIGN, EMP_GRADE, EMP_GRADE_DESC, EMP_STATUS, IP_ADDRESS, 
			  INSERTED_ON)
			  VALUES 
			  ( @EMP_CODE, @EMP_NAME, @EMP_LOCATION, @EMP_LOC_CODE, @EMP_DEPT_NAME, @EMP_DESIG, @EMP_CONTACT_NO, @EMP_MAIL_ID, 
			  @EMP_RPT_MNG, @IS_RESIGN, @EMP_GRADE, @EMP_GRADE_DESC, @EMP_STATUS, @IP_ADDRESS, 
			  GETDATE());
			  -- GET THE GENERATED IDENTITY VALUE FOR ROLEID
				SET @ID = SCOPE_IDENTITY();
				-- UPDATE INSERTED BY
				UPDATE USER_MASTER SET INSERTED_BY=@ID WHERE ID =@ID
				EXEC PRO_INSERT_LOG_MASTER @ID,'USER_MASTER',@INSERTED_UPDATED_BY,'INSERT RECORD IN USER_MASTER'
			 SET @ERROR_CODE = 1;
             SET @ERROR_MESSAGE = 'YOU DO NOT HAVE ANY ROLE. PLEASE CONTACT THE ADMINISTRATOR.';
			END
			IF NOT EXISTS(SELECT A.ID FROM USER_MASTER A INNER JOIN ROLE_MASTER B ON A.ROLE_ID = B.ID WHERE A.EMP_CODE = @EMP_CODE AND B.ACTIVE_STATUS=1)
			 BEGIN
			   SET @ERROR_CODE = 1;
               SET @ERROR_MESSAGE = 'YOU DO NOT HAVE ANY ROLE. PLEASE CONTACT THE ADMINISTRATOR.';
			 END
			-- SELECT LOGIN USER DATA
			SELECT A.ID,EMP_CODE,EMP_NAME,EMP_LOCATION,EMP_LOC_CODE,EMP_DEPT_NAME,EMP_DESIG,EMP_CONTACT_NO,EMP_MAIL_ID,EMP_RPT_MNG,IS_RESIGN,EMP_GRADE,EMP_GRADE_DESC,EMP_STATUS,ROLE_ID, REGION_IDS FROM USER_MASTER A INNER JOIN ROLE_MASTER B ON A.ROLE_ID=B.ID WHERE EMP_CODE=@EMP_CODE AND EMP_STATUS=1 AND ACTIVE_STATUS=1
			SELECT MENU,CMS,MEDIA,USER_MANAGEMENT FROM USER_MASTER A INNER JOIN ROLE_MASTER B ON A.ROLE_ID=B.ID WHERE EMP_CODE=@EMP_CODE AND EMP_STATUS=1 AND ACTIVE_STATUS=1
			SELECT C.ID,C.LABEL, C.URL,PARENT_ID,PAGE_TITLE,PAGE_DESCRIPTION,PAGE_KEYWORDS,PERMISSION FROM USER_ROLE_DETAILS A INNER JOIN USER_MASTER B ON A.USER_ID=B.ID INNER JOIN MENU_MASTER C ON A.MENU_ID=C.ID WHERE B.EMP_CODE=@EMP_CODE AND C.ACTIVE_STATUS=1  ORDER BY C.[ORDER]

-- COMMIT TRANSACTION IF EVERYTHING SUCCEEDS
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        -- ROLLBACK TRANSACTION IN CASE OF AN ERROR
        ROLLBACK TRANSACTION;
		-- SET ERROR CODE AND ERROR MESSAGE FOR OUTPUT
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH;
END;
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[PRO_INSERT_UPDATE_MENU_MASTER]
    @ID INT,
	@LABEL NVARCHAR(100),
    @URL NVARCHAR(250),
    @ORDER INT,
    @PARENT_ID INT,
    @WEBSITE_VISIBILITY BIT,
    @ACTIVE_STATUS BIT,
	@PAGE_TITLE VARCHAR(200),
	@PAGE_DESCRIPTION VARCHAR(500),
	@PAGE_KEYWORDS VARCHAR(500),
    @INSERTED_UPDATED_BY INT,
	@DEFAULT_MENU_RIGHTS DEFAULT_MENU_RIGHTS READONLY,
	@ERROR_CODE INT OUTPUT,             -- OUTPUT PARAMETER FOR ERROR CODE
    @ERROR_MESSAGE NVARCHAR(500) OUTPUT -- OUTPUT PARAMETER FOR ERROR MESSAGE
AS
BEGIN
  BEGIN TRY
    BEGIN TRANSACTION
	 -- SET OUTPUT PARAMETERS FOR SUCCESS
        SET @ERROR_CODE = 0;
        SET @ERROR_MESSAGE = 'SUCCESS';
		IF (@PARENT_ID=0)
		 BEGIN
		   SET @PARENT_ID = NULL;
		 END
		IF @ID=0
		  BEGIN
		    IF EXISTS(SELECT ID FROM MENU_MASTER WHERE LABEL=@LABEL AND ISNULL(PARENT_ID,0)=ISNULL(@PARENT_ID,0))
			 BEGIN
			     SET @ERROR_CODE = 1;
                 SET @ERROR_MESSAGE = 'ALREADY EXISTS.';
				 COMMIT TRANSACTION;
			     RETURN;
			 END

		      INSERT INTO MENU_MASTER 
			  ([LABEL], [URL], [ORDER], PARENT_ID, WEBSITE_VISIBILITY, ACTIVE_STATUS,PAGE_TITLE,PAGE_DESCRIPTION,PAGE_KEYWORDS, INSERTED_ON, INSERTED_BY)
              VALUES 
			  (@LABEL, @URL, @ORDER, @PARENT_ID, @WEBSITE_VISIBILITY, @ACTIVE_STATUS,@PAGE_TITLE,@PAGE_DESCRIPTION,@PAGE_KEYWORDS, GETDATE(), @INSERTED_UPDATED_BY);

			  -- GET THE GENERATED IDENTITY VALUE FOR ROLEID
				SET @ID = SCOPE_IDENTITY();
				 IF(@ORDER=0)
				  BEGIN
				    UPDATE MENU_MASTER SET [ORDER] = @ID WHERE ID=@ID
				  END
		        EXEC PRO_INSERT_LOG_MASTER @ID,'MENU_MASTER',@INSERTED_UPDATED_BY,'INSERT RECORD IN MENU_MASTER'
			  -- INSERT DEFAULT ROLES 
			  IF EXISTS(SELECT TOP 1 * FROM @DEFAULT_MENU_RIGHTS)
			   BEGIN
			     INSERT INTO USER_ROLE_DETAILS (USER_ID, MENU_ID, [PERMISSION])
				 SELECT U.ID, @ID, DMR.PERMISSION
					FROM USER_MASTER AS U INNER JOIN @DEFAULT_MENU_RIGHTS DMR ON U.ROLE_ID = DMR.ROLE_ID
			   END
		  END
		ELSE
		  BEGIN
		    -- CHECK FOR DUPLICATE RECORD ON UPDATE
		   IF EXISTS(SELECT ID FROM MENU_MASTER WHERE LABEL=@LABEL AND ISNULL(PARENT_ID,0)=ISNULL(@PARENT_ID,0) AND ID!=@ID)
			 BEGIN
			  SET @ERROR_CODE = 1;
			  SET @ERROR_MESSAGE = 'RECORD ALREADY EXISTS.';
			  COMMIT TRANSACTION;
			  RETURN;
			 END
			 -- UPDATE EXISTING RECORD
			 IF(@ACTIVE_STATUS=1)
				BEGIN
				  UPDATE MENU_MASTER SET [LABEL]=@LABEL, [URL]=@URL, [ORDER]=@ORDER, PARENT_ID=@PARENT_ID, WEBSITE_VISIBILITY=@WEBSITE_VISIBILITY, ACTIVE_STATUS=@ACTIVE_STATUS,PAGE_TITLE=@PAGE_TITLE,PAGE_DESCRIPTION=@PAGE_DESCRIPTION,PAGE_KEYWORDS=@PAGE_KEYWORDS, UPDATED_ON= GETDATE(), UPDATED_BY= @INSERTED_UPDATED_BY WHERE ID=@ID
				END
			ELSE
			  BEGIN
				IF((SELECT ACTIVE_STATUS FROM MENU_MASTER WHERE ID = @ID)=0)
				  BEGIN
					UPDATE MENU_MASTER SET [LABEL]=@LABEL, [URL]=@URL, [ORDER]=@ORDER, PARENT_ID=@PARENT_ID, WEBSITE_VISIBILITY=@WEBSITE_VISIBILITY, ACTIVE_STATUS=@ACTIVE_STATUS,PAGE_TITLE=@PAGE_TITLE,PAGE_DESCRIPTION=@PAGE_DESCRIPTION,PAGE_KEYWORDS=@PAGE_KEYWORDS, UPDATED_ON= GETDATE(), UPDATED_BY= @INSERTED_UPDATED_BY WHERE ID=@ID
				  END
				ELSE
				  BEGIN
					UPDATE MENU_MASTER SET [LABEL]=@LABEL, [URL]=@URL, [ORDER]=@ORDER, PARENT_ID=@PARENT_ID, WEBSITE_VISIBILITY=@WEBSITE_VISIBILITY, ACTIVE_STATUS=@ACTIVE_STATUS,PAGE_TITLE=@PAGE_TITLE,PAGE_DESCRIPTION=@PAGE_DESCRIPTION,PAGE_KEYWORDS=@PAGE_KEYWORDS, DELETED_ON= GETDATE(), DELETED_BY= @INSERTED_UPDATED_BY WHERE ID=@ID
				  END
				  
		        EXEC PRO_INSERT_LOG_MASTER @ID,'MENU_MASTER',@INSERTED_UPDATED_BY,'UPDATE RECORD IN MENU_MASTER'
		   END
		  END
	-- COMMIT TRANSACTION IF EVERYTHING SUCCEEDS
        COMMIT TRANSACTION;
  END TRY
  BEGIN CATCH
  -- ROLLBACK TRANSACTION IN CASE OF AN ERROR
        ROLLBACK TRANSACTION;
		-- SET ERROR CODE AND ERROR MESSAGE FOR OUTPUT
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
  END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[SP_MASTER_HIERARCHY_CRUD]
(
      @ACTION               VARCHAR(20),

      @EMP_CODE             VARCHAR(50) = NULL,
      @EMP_NAME             VARCHAR(200)= NULL,
      @EMAIL_ID             VARCHAR(200)= NULL,
      @MOBILE_NO            VARCHAR(20) = NULL,
      @ROLE_ID              INT= NULL ,
      @REPORTING_EMP_ID     VARCHAR(50) = NULL,
      @IS_ACTIVE            BIT = 1,

	  @ERROR_CODE INT = 0 OUTPUT,             
      @ERROR_MESSAGE VARCHAR(500) = 'Success' OUTPUT
)
AS
BEGIN

    SET NOCOUNT ON;
	BEGIN TRY

	
		IF(@ACTION = 'INSERT' OR @ACTION = 'UPDATE')
			BEGIN
			
				IF (ISNULL(@EMP_CODE,'')='' OR ISNULL(@EMP_NAME,'')='' OR ISNULL(@EMAIL_ID,'')='')
					BEGIN
						RAISERROR('EMP CODE / EMP NAME / EMAIL ID is null or blank.', 16, 1);
					END
				IF (NULLIF(@REPORTING_EMP_ID, '') = @EMP_CODE)
					RAISERROR('An employee cannot report to himself or herself.', 16, 1);
				IF (NULLIF(@REPORTING_EMP_ID, '') IS NOT NULL AND @ACTION = 'UPDATE')
				BEGIN
					-- the new manager must not be in this employee's own team (that would make a loop)
					;WITH TEAM AS (
						SELECT EMP_CODE, 0 AS LVL FROM MASTER_HIERARCHY WHERE REPORTING_EMP_ID = @EMP_CODE
						UNION ALL
						SELECT E.EMP_CODE, T.LVL + 1 FROM MASTER_HIERARCHY E JOIN TEAM T ON E.REPORTING_EMP_ID = T.EMP_CODE WHERE T.LVL < 50)
					SELECT 1 FROM TEAM WHERE EMP_CODE = @REPORTING_EMP_ID;
					IF @@ROWCOUNT > 0
						RAISERROR('The selected manager reports to this employee, which would make a loop.', 16, 1);
				END
			
				BEGIN TRANSACTION;
					SET @ERROR_CODE = 0;
					SET @ERROR_MESSAGE = 'Saved Successfully';
				
					IF(@ACTION = 'INSERT')
						BEGIN
							INSERT INTO MASTER_HIERARCHY (EMP_CODE,EMP_NAME,EMAIL_ID, MOBILE_NO, ROLE_ID, REPORTING_EMP_ID,IS_ACTIVE )
							VALUES (@EMP_CODE,@EMP_NAME,@EMAIL_ID,@MOBILE_NO,@ROLE_ID,@REPORTING_EMP_ID,@IS_ACTIVE)
						END
					ELSE IF(@ACTION = 'UPDATE')
						BEGIN
							UPDATE MASTER_HIERARCHY
							SET
								EMP_NAME           = @EMP_NAME,
								EMAIL_ID           = @EMAIL_ID,
								MOBILE_NO          = @MOBILE_NO,
								ROLE_ID            = @ROLE_ID, 
								REPORTING_EMP_ID   = CASE WHEN @REPORTING_EMP_ID='' THEN NULL ELSE @REPORTING_EMP_ID  END,
								IS_ACTIVE          = @IS_ACTIVE,
								UPDATED_ON		   = GETDATE()
							WHERE EMP_CODE = @EMP_CODE
						END
					
				COMMIT TRANSACTION;
			END
		ELSE IF(@ACTION = 'GET' OR @ACTION = 'GET_ALONG_WITH_CHILD')
			BEGIN
				IF (ISNULL(@EMP_CODE,'')='')
					BEGIN
						RAISERROR('EMP CODE is null or blank.', 16, 1);
					END
			
				IF(@ACTION = 'GET')
					BEGIN
						SELECT
							E.EMP_CODE,E.EMP_NAME,E.EMAIL_ID,E.MOBILE_NO,E.ROLE_ID,R.ROLE_NAME,E.REPORTING_EMP_ID,RE.EMP_NAME AS REPORTING_MANAGER,E.IS_ACTIVE,E.CREATED_ON
						FROM MASTER_HIERARCHY E
						INNER JOIN [dbo].[ROLE_MASTER] R
							ON E.ROLE_ID = R.ID
						LEFT JOIN MASTER_HIERARCHY RE
							ON E.REPORTING_EMP_ID = RE.EMP_CODE
						WHERE E.EMP_CODE = @EMP_CODE
					END
				ELSE IF(@ACTION='GET_ALONG_WITH_CHILD')
					BEGIN
						;WITH EMP_HIERARCHY AS
						(
							SELECT
								EMP_CODE,EMP_NAME,EMAIL_ID,MOBILE_NO,ROLE_ID,REPORTING_EMP_ID,CAST('' AS VARCHAR(200)) AS REPORTING_MANAGER,IS_ACTIVE,0 AS HIERARCHY_LEVEL
							FROM MASTER_HIERARCHY
							WHERE EMP_CODE = @EMP_CODE
							UNION ALL
							SELECT
								E.EMP_CODE,E.EMP_NAME,E.EMAIL_ID,E.MOBILE_NO,E.ROLE_ID,E.REPORTING_EMP_ID,EH.EMP_NAME ,E.IS_ACTIVE,EH.HIERARCHY_LEVEL + 1 
							FROM MASTER_HIERARCHY E
							INNER JOIN EMP_HIERARCHY EH
								ON E.REPORTING_EMP_ID = EH.EMP_CODE
								WHERE EH.HIERARCHY_LEVEL < 50 AND E.EMP_CODE <> EH.EMP_CODE   -- stop on bad data instead of failing
						)
		
						SELECT
							EH.EMP_CODE,EH.EMP_NAME,EH.EMAIL_ID,EH.MOBILE_NO,EH.ROLE_ID,R.ROLE_NAME,EH.REPORTING_EMP_ID,EH.REPORTING_MANAGER,EH.IS_ACTIVE,EH.HIERARCHY_LEVEL
						FROM EMP_HIERARCHY EH
						INNER JOIN ROLE_MASTER R
							ON EH.ROLE_ID = R.ID
						ORDER BY EH.HIERARCHY_LEVEL, EH.EMP_NAME
					END
			END
		ELSE IF(@ACTION = 'GETALL')
			BEGIN
				SELECT
					E.EMP_CODE,E.EMP_NAME,E.EMAIL_ID,E.MOBILE_NO,E.ROLE_ID,R.ROLE_NAME,E.REPORTING_EMP_ID,RE.EMP_NAME AS REPORTING_MANAGER,E.IS_ACTIVE,E.CREATED_ON
				FROM MASTER_HIERARCHY E
				INNER JOIN ROLE_MASTER R
					ON E.ROLE_ID = R.ID
				LEFT JOIN MASTER_HIERARCHY RE
					ON E.REPORTING_EMP_ID = RE.EMP_CODE
				ORDER BY E.EMP_NAME
			END
    END TRY
    BEGIN CATCH
		IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH
END
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER PROCEDURE [dbo].[PRO_INSERT_NEW_VENDOR_ADDRESS]
    @VENDOR_CODE VARCHAR(30),
	@ADDRESSES AddressDetails READONLY, -- TABLE-TYPE PARAMETER
	@INSERTED_UPDATED_BY INT,
	@RECORD_ID INT OUTPUT,  
    @ERROR_CODE INT OUTPUT,             -- OUTPUT PARAMETER FOR ERROR CODE
    @ERROR_MESSAGE VARCHAR(500) OUTPUT -- OUTPUT PARAMETER FOR ERROR MESSAGE
AS
BEGIN
	BEGIN TRY
		BEGIN TRANSACTION;
		-- SET OUTPUT PARAMETERS FOR SUCCESS
		SET @ERROR_CODE = 0;
		SET @ERROR_MESSAGE = 'SUCCESS';
		SET @RECORD_ID = 0;
		-- CHECK IF EMP_CODE EXISTS
		IF @VENDOR_CODE is not null
			BEGIN
			Declare @ID int;
			select @ID=VENDOR_ID from VENDORS_MASTER WHERE VENDOR_CODE=@VENDOR_CODE;
			IF @ID IS NULL RAISERROR('Vendor %s was not found.', 16, 1, @VENDOR_CODE);
				
				IF EXISTS (SELECT TOP 1 * FROM @ADDRESSES)
					BEGIN
						MERGE VENDOR_ADDRESS AS TARGET
						USING @ADDRESSES AS SOURCE
						ON TARGET.ADDRESS_ID = SOURCE.ADDRESS_ID and TARGET.VENDOR_ID=@ID

						WHEN MATCHED THEN
							UPDATE SET TARGET.ADDRESS_LINE1 = SOURCE.Address,
									   TARGET.CITY = SOURCE.City,
									   TARGET.PINCODE = SOURCE.PinCode,
									   TARGET.REGION_CODE = SOURCE.Region,
									   TARGET.REGION_DESCRIPTION = SOURCE.Region_Description,
									   TARGET.MOBILE_NUMBERS = SOURCE.Mobile_Numbers,
									   TARGET.EMAIL_IDS = SOURCE.Email_Ids,
									   TARGET.CONTACT_PERSON = SOURCE.Contact_Person,
									   TARGET.IS_DEFAULT = SOURCE.Is_Default,
									   TARGET.MODIFIED_DATE = GetDate(),
									   TARGET.MODIFIED_BY = @INSERTED_UPDATED_BY,
									   TARGET.IS_INSPECTION_LOCATION=1
									 
						WHEN NOT MATCHED BY TARGET THEN
							INSERT (VENDOR_ID, ADDRESS_LINE1, CITY, PINCODE, EMAIL_IDS, MOBILE_NUMBERS, CONTACT_PERSON,  REGION_CODE, REGION_DESCRIPTION, IS_DEFAULT, CREATED_DATE, CREATED_BY,IS_INSPECTION_LOCATION)
							VALUES (@ID, SOURCE.Address, SOURCE.City,SOURCE.PinCode,SOURCE.Email_Ids,SOURCE.Mobile_Numbers, SOURCE.Contact_Person, SOURCE.Region,SOURCE.Region_Description,SOURCE.Is_Default,GetDate(),@INSERTED_UPDATED_BY,1)
							;
					END
			END
		-- COMMIT TRANSACTION IF EVERYTHING SUCCEEDS
		COMMIT TRANSACTION;
		SET @RECORD_ID = SCOPE_IDENTITY();
    END TRY
    BEGIN CATCH
        -- ROLLBACK TRANSACTION IN CASE OF AN ERROR
        ROLLBACK TRANSACTION;
		-- SET ERROR CODE AND ERROR MESSAGE FOR OUTPUT
        SET @ERROR_CODE = ERROR_NUMBER();
        SET @ERROR_MESSAGE = ERROR_MESSAGE();
    END CATCH;
END;
GO
SET ANSI_NULLS ON
GO
SET QUOTED_IDENTIFIER ON
GO
CREATE OR ALTER TRIGGER [dbo].[TRG_USER_MASTER_REGION_HISTORY]
ON [dbo].[USER_MASTER]
AFTER UPDATE
AS
BEGIN

    SET NOCOUNT ON;

    INSERT INTO [dbo].[USER_MASTER_AUDIT_HISTORY]
    (
        EMP_CODE,OLD_REGION_IDS,NEW_REGION_IDS,CHANGED_BY,CHANGED_ON
    )
    SELECT
        D.EMP_CODE,D.REGION_IDS,I.REGION_IDS,I.UPDATED_BY,GETDATE()
    FROM INSERTED I
    INNER JOIN DELETED D
        ON I.ID = D.ID   -- ID never changes; EMP_CODE can
    WHERE
        ISNULL(D.REGION_IDS, '') <> ISNULL(I.REGION_IDS, '');

END
GO

/* STEP 4: check that every routine of this step now has the expected code */
DECLARE @missing NVARCHAR(MAX) = N'';
SELECT @missing += v.name + N' '
  FROM (VALUES
    (N'dbo.GetCurrentWeek', 0xBE2BEAA80D4AB3A62AAE52A84725E3F2DF6FB70002147486C9D4151A423FD1FF),
    (N'dbo.PRO_GET_BSR_FILTER_VALUES', 0x312BCB92A55997D6783180AF2408E530CB0604CC32E22083FDDE12104E53C87F),
    (N'dbo.SP_FACTORY_AUDIT_REQUEST_SAVE', 0x9295419A25358486F0CF9EA6AB8EDE68657625A3DB0AEE8AE5BBC84C15619934),
    (N'dbo.SP_FACTORY_AUDIT_CODE_GENERATE', 0xC99FDB0E2FD2AC5DBE0833000DADE613B448C0913A570F12024930158475869C),
    (N'dbo.SP_CHANGE_OFFERED_QTY_BY_INSPECTOR', 0x27C052312A92495C59080DDD75928DDD33E0BEA988F72AA4590C6680901CAA4D),
    (N'dbo.SP_DOI_ASSIGNED_BY_QA', 0x72E267B49428226C0B7F214B127080F50DABC6B181679EA9B124BC526B244D14),
    (N'dbo.SP_PO_OFFEREDQTY_UPDATE_DURING_INSPECTION', 0xEFA70591E1EC5D20489EAD240F4005FC82BE817CD798643B1B608F71233F81B5),
    (N'dbo.SP_SAVE_PO', 0x11541147569FBB6D6CB0FAD7BE9BBB6FF49E0C87B1D54BA89CD5ED59B310A1CB),
    (N'auth.PRO_LOGIN_LOOKUP', 0x75DB00BAA7953E6D323A7677CC961C974A143C47CD1F010E08930E2ED3DECACE),
    (N'auth.PRO_LOGIN_RECORD_FAILED_COUNT', 0xA43D90E57EDD2B1FFE5E8EB709B6C8DBC1936AC62D71B732C7556598C7C0F38C),
    (N'auth.PRO_LOGIN_LOCKOUT', 0xDBC2F4E09699CD531733AC52E88EA65BAEBE6A4028C538DFACCE3A6DF4E86CF8),
    (N'auth.PRO_LOGIN_CLEAR_LOCKOUT', 0xA469370ACE83C332F6782DE5559B1ACB2EADA2AEDD3808745AF57813D39AB85B),
    (N'auth.PRO_LOGIN_SET_PASSWORD', 0x5F8B169A6701866F29DE8878A63B7BDBDED6E04664DC7A702082DAE8389D8B13),
    (N'auth.PRO_PASSWORD_RESET_TOKEN_ISSUE', 0x3A34722DDE79E744BC255D91A4037EF4D4292E1087494D809702A038C42C4EC2),
    (N'auth.PRO_PASSWORD_RESET_TOKEN_REDEEM', 0xCC4E57468596A6F4E61275526279B7B7737B3AC21B8520C83746A085B9C26CBD),
    (N'dbo.SP_SEARCH_INSPECTIONS', 0xDA9B0F8C2E6B5E20BE3C10537DEE6456CBCBD38B7218534052D63388D7FDE2F4),
    (N'dbo.SP_ASSIGNED_INSPECTOR', 0x5B5CFADF1F704A57A4BC59E1E7D8843C0E29F1C23AC017EFF995F2B8DB976CFC),
    (N'dbo.PRO_INSPECTION_DETAIL', 0x08078587656D1D2D2FE9DFF320EE8E883B63D0E10C16D62E5FF8987113B7A1BE),
    (N'dbo.PRO_QA_DASHBOARD', 0xE54BA3D2CBBB2B32948B3FCCFBC84F20FBD4A911E316E66CAE512684C5E5F8EB),
    (N'asn.POIR_ASN_Request_CRUD', 0xC91021F32363EDB146379AC7C79360FE28DCF2E7BC32CBD79EEF4506B442DC7F),
    (N'dbo.PRO_USER_LOGIN', 0x29F3CDFD9B5C2FAB084F8AABFD3C010C46E5134568A1A27BAD3EEB744D5ED5D0),
    (N'dbo.PRO_INSERT_UPDATE_MENU_MASTER', 0x6B0C18F1873D5635B6487C366421A11EDE1B8E868367B0B923ABEC85C77E0AF5),
    (N'dbo.SP_MASTER_HIERARCHY_CRUD', 0xA901FF893A595A8D1AC4C387550D40D3CE4A112787FF25FFC58040DEF43BC0E9),
    (N'dbo.PRO_INSERT_NEW_VENDOR_ADDRESS', 0x3CFFB9F13A0460DA919FA808C65FD26C88DA67C5B77ECD6D3349B14B55A0A368),
    (N'dbo.TRG_USER_MASTER_REGION_HISTORY', 0x9938E070C09FC7C026223698F4334F955E9C93362DDEFE22938D7BADA5083E39)
  ) v(name, expected)
 WHERE OBJECT_ID(v.name) IS NULL OR ISNULL(HASHBYTES('SHA2_256', REPLACE(REPLACE(REPLACE(REPLACE(OBJECT_DEFINITION(OBJECT_ID(v.name)), CHAR(13), ''), CHAR(10), ''), CHAR(9), ''), ' ', '')), 0x00) <> v.expected;
IF @missing <> N''
BEGIN
    RAISERROR(N'STEP 4 FAILED. Not as expected: %s. Nothing after this point runs. Fix the error shown above and run the whole script again (it is safe to re-run).', 16, 1, @missing);
    SET NOEXEC ON;
END
ELSE
BEGIN
    PRINT N'STEP 4 done (25 routines checked).';
    EXEC sys.sp_set_session_context @key = N'qps_update_step', @value = 4;
END
GO

IF ISNULL(CAST(SESSION_CONTEXT(N'qps_update_step') AS INT), -1) <> 4
BEGIN
    RAISERROR(N'STEP 5 not started: STEP 4 did not finish (see the error above). Nothing from here on runs. Fix the cause and run the whole script again.', 16, 1);
    SET NOEXEC ON;
END
PRINT N'';
PRINT N'=== STEP 5 of 5: final verification (all 28 routines, columns and data)';
PRINT CONCAT(N'    started ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
GO

/* STEP 5: check that every routine of this step now has the expected code */
DECLARE @missing NVARCHAR(MAX) = N'';
SELECT @missing += v.name + N' '
  FROM (VALUES
    (N'auth.PRO_LOGIN_LOCKOUT', 0xDBC2F4E09699CD531733AC52E88EA65BAEBE6A4028C538DFACCE3A6DF4E86CF8),
    (N'auth.PRO_LOGIN_RECORD_FAILED_COUNT', 0xA43D90E57EDD2B1FFE5E8EB709B6C8DBC1936AC62D71B732C7556598C7C0F38C),
    (N'auth.PRO_PASSWORD_RESET_TOKEN_ISSUE', 0x3A34722DDE79E744BC255D91A4037EF4D4292E1087494D809702A038C42C4EC2),
    (N'auth.PRO_PASSWORD_RESET_TOKEN_FIND', 0x87A6291F6E20FAED2A49C7163EA70AB5D5B5EE2CE79BE0A45C92815346176D53),
    (N'auth.PRO_PASSWORD_RESET_TOKEN_REDEEM', 0xCC4E57468596A6F4E61275526279B7B7737B3AC21B8520C83746A085B9C26CBD),
    (N'dbo.SP_UPDATE_POHEADER', 0x020AB50831D363F336072A45863EDD65BE0F288EC59272F7AE5969508BC419C6),
    (N'dbo.SP_SAVE_PO', 0x11541147569FBB6D6CB0FAD7BE9BBB6FF49E0C87B1D54BA89CD5ED59B310A1CB),
    (N'dbo.SP_SAVE_INSPECTION', 0x7346A216A1F0BD3E221CFCB97EDF3BAF877E1DF2980B698A08F12A330F38192E),
    (N'dbo.PRO_INSPECTION_DETAIL', 0x08078587656D1D2D2FE9DFF320EE8E883B63D0E10C16D62E5FF8987113B7A1BE),
    (N'dbo.GetCurrentWeek', 0xBE2BEAA80D4AB3A62AAE52A84725E3F2DF6FB70002147486C9D4151A423FD1FF),
    (N'dbo.PRO_GET_BSR_FILTER_VALUES', 0x312BCB92A55997D6783180AF2408E530CB0604CC32E22083FDDE12104E53C87F),
    (N'dbo.SP_FACTORY_AUDIT_REQUEST_SAVE', 0x9295419A25358486F0CF9EA6AB8EDE68657625A3DB0AEE8AE5BBC84C15619934),
    (N'dbo.SP_FACTORY_AUDIT_CODE_GENERATE', 0xC99FDB0E2FD2AC5DBE0833000DADE613B448C0913A570F12024930158475869C),
    (N'dbo.SP_CHANGE_OFFERED_QTY_BY_INSPECTOR', 0x27C052312A92495C59080DDD75928DDD33E0BEA988F72AA4590C6680901CAA4D),
    (N'dbo.SP_DOI_ASSIGNED_BY_QA', 0x72E267B49428226C0B7F214B127080F50DABC6B181679EA9B124BC526B244D14),
    (N'dbo.SP_PO_OFFEREDQTY_UPDATE_DURING_INSPECTION', 0xEFA70591E1EC5D20489EAD240F4005FC82BE817CD798643B1B608F71233F81B5),
    (N'auth.PRO_LOGIN_LOOKUP', 0x75DB00BAA7953E6D323A7677CC961C974A143C47CD1F010E08930E2ED3DECACE),
    (N'auth.PRO_LOGIN_CLEAR_LOCKOUT', 0xA469370ACE83C332F6782DE5559B1ACB2EADA2AEDD3808745AF57813D39AB85B),
    (N'auth.PRO_LOGIN_SET_PASSWORD', 0x5F8B169A6701866F29DE8878A63B7BDBDED6E04664DC7A702082DAE8389D8B13),
    (N'dbo.SP_SEARCH_INSPECTIONS', 0xDA9B0F8C2E6B5E20BE3C10537DEE6456CBCBD38B7218534052D63388D7FDE2F4),
    (N'dbo.SP_ASSIGNED_INSPECTOR', 0x5B5CFADF1F704A57A4BC59E1E7D8843C0E29F1C23AC017EFF995F2B8DB976CFC),
    (N'dbo.PRO_QA_DASHBOARD', 0xE54BA3D2CBBB2B32948B3FCCFBC84F20FBD4A911E316E66CAE512684C5E5F8EB),
    (N'asn.POIR_ASN_Request_CRUD', 0xC91021F32363EDB146379AC7C79360FE28DCF2E7BC32CBD79EEF4506B442DC7F),
    (N'dbo.PRO_USER_LOGIN', 0x29F3CDFD9B5C2FAB084F8AABFD3C010C46E5134568A1A27BAD3EEB744D5ED5D0),
    (N'dbo.PRO_INSERT_UPDATE_MENU_MASTER', 0x6B0C18F1873D5635B6487C366421A11EDE1B8E868367B0B923ABEC85C77E0AF5),
    (N'dbo.SP_MASTER_HIERARCHY_CRUD', 0xA901FF893A595A8D1AC4C387550D40D3CE4A112787FF25FFC58040DEF43BC0E9),
    (N'dbo.PRO_INSERT_NEW_VENDOR_ADDRESS', 0x3CFFB9F13A0460DA919FA808C65FD26C88DA67C5B77ECD6D3349B14B55A0A368),
    (N'dbo.TRG_USER_MASTER_REGION_HISTORY', 0x9938E070C09FC7C026223698F4334F955E9C93362DDEFE22938D7BADA5083E39)
  ) v(name, expected)
 WHERE OBJECT_ID(v.name) IS NULL OR ISNULL(HASHBYTES('SHA2_256', REPLACE(REPLACE(REPLACE(REPLACE(OBJECT_DEFINITION(OBJECT_ID(v.name)), CHAR(13), ''), CHAR(10), ''), CHAR(9), ''), ' ', '')), 0x00) <> v.expected;
IF COL_LENGTH(N'dbo.INSPECTIONS', N'PO_TOTAL_QTY_AT_COMPLETION') IS NULL OR COL_LENGTH(N'dbo.INSPECTIONS', N'PO_MRP_AT_COMPLETION') IS NULL
   OR COL_LENGTH(N'dbo.INSPECTIONS', N'PO_FABRIC_AT_COMPLETION') IS NULL OR COL_LENGTH(N'dbo.INSPECTIONS', N'PO_COLOR_AT_COMPLETION') IS NULL
    SET @missing += N'dbo.INSPECTIONS snapshot columns ';
IF @missing <> N''
BEGIN
    RAISERROR(N'STEP 5 FAILED. Not as expected: %s. Nothing after this point runs. Fix the error shown above and run the whole script again (it is safe to re-run).', 16, 1, @missing);
    SET NOEXEC ON;
END
ELSE
BEGIN
    PRINT N'STEP 5 done (28 routines checked).';
IF @missing = N'' PRINT N'UPDATE COMPLETE: the database matches Database/qps.sql of 2026-12-01.';
    EXEC sys.sp_set_session_context @key = N'qps_update_step', @value = 5;
END
GO
SET NOEXEC OFF;
GO

/*
    QPS staging database - 02-missing-unused-objects-optional.sql                    (generated 2026-12-01)

    OPTIONAL. Creates the remaining objects of Database/qps.sql that the staging export lacks. None of them is used by
    the application or by any other routine: debug tables and an unused search procedure.
    Run it only if staging must match Database/qps.sql object for object.
      tables      dbo.DOWNLOADTEST, dbo.ProcParaTest (debug log)
      type        dbo.IdListType
      procedure   dbo.usp_Inspection_Search
    Not created: dbo.VENDORS_MASTER1 and dbo.VENDOR_ADDRESS1. In the development database (Database/qps.sql) these are
    the original vendor tables, renamed; their keys and constraint names belong to dbo.VENDORS_MASTER and
    dbo.VENDOR_ADDRESS on staging, which still has the originals. Empty copies would be useless and clash by name.
    Each object is created only if it is not there yet.

        sqlcmd -S <server> -d VMM_QPS -E -b -f 65001 -i 02-missing-unused-objects-optional.sql -o unused.log
*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
GO
DECLARE @db SYSNAME = DB_NAME();
IF DB_NAME() IN (N'master', N'model', N'msdb', N'tempdb') OR OBJECT_ID(N'dbo.INSPECTIONS', N'U') IS NULL
   OR OBJECT_ID(N'dbo.POHEADER', N'U') IS NULL OR SCHEMA_ID(N'auth') IS NULL OR SCHEMA_ID(N'asn') IS NULL
BEGIN
    RAISERROR(N'Database [%s] is not a QPS database. Nothing was changed.', 16, 1, @db);
    SET NOEXEC ON;
END
ELSE PRINT CONCAT(N'Database: ', DB_NAME(), N' on ', @@SERVERNAME);
GO

IF OBJECT_ID(N'dbo.DOWNLOADTEST', N'U') IS NULL
BEGIN
    CREATE TABLE [dbo].[DOWNLOADTEST](
    	[INSPECTID] [int] NULL,
    	[ISDOWNLOAD] [bit] NULL
    ) ON [PRIMARY];
    PRINT N'  created  dbo.DOWNLOADTEST';
END
ELSE PRINT N'  exists   dbo.DOWNLOADTEST';
GO

IF OBJECT_ID(N'dbo.ProcParaTest', N'U') IS NULL
BEGIN
    CREATE TABLE [dbo].[ProcParaTest](
    	[ColumnValues] [varchar](max) NULL
    ) ON [PRIMARY] TEXTIMAGE_ON [PRIMARY];
    PRINT N'  created  dbo.ProcParaTest';
END
ELSE PRINT N'  exists   dbo.ProcParaTest';
GO

IF TYPE_ID(N'dbo.IdListType') IS NULL
BEGIN
    CREATE TYPE [dbo].[IdListType] AS TABLE(
    	[Id] [nvarchar](50) NOT NULL,
    	PRIMARY KEY CLUSTERED 
    (
    	[Id] ASC
    )WITH (IGNORE_DUP_KEY = OFF)
    );
    PRINT N'  created  dbo.IdListType';
END
ELSE PRINT N'  exists   dbo.IdListType';
GO

CREATE OR ALTER PROCEDURE [dbo].[usp_Inspection_Search]
(
	@CMD VARCHAR(100),
	@STRFIELD VARCHAR(50),
    @VendorIds      dbo.IdListType READONLY,
    @BuyerIds       dbo.IdListType READONLY,
    @CategoryIds    dbo.IdListType READONLY,
    @ProductIds     dbo.IdListType READONLY,
    @InspectorIds   dbo.IdListType READONLY,
    @Mrp            NVARCHAR(50)  = NULL,
    @FromDate       DATE          = NULL,
    @ToDate         DATE          = NULL,
    @PageNumber     INT           = 1,
    @PageSize       INT           = 20,
    @TotalCount     INT OUTPUT
)
AS
BEGIN
    SET NOCOUNT ON;
	IF(@CMD='GET_OVER_ALL_INSPECTION_REPORT')
		BEGIN
			SELECT A.INSP_ID, A.POID,B.PO_NUMBER,
			ISNULL(B.LINK_PO_NUMBER,'') as LINK_PO_NUMBER,B.VENDOR_CODE,B.VENDOR_NAME,B.FABRIC,B.COLOR,B.TOTAL_QTY , A.OFFERED_QTY,A.DATE_OF_INSPECTION,
			E.ADDRESS_LINE1 + E.CITY + E.REGION_DESCRIPTION+ E.PINCODE as LOCATION, A.ADDRESS_ID,
			A.CREATED_ON, C.VENDOR_NAME as CREATED_BY, D.VENDOR_NAME as UPDATED_BY, A.LAST_UPDATED_ON
			,A.REGION_ID,A.QA_ASSIGNED_DOI,
			A.INSPECTION_TYPE_ID,B.APPARELS,A.INSPECTION_NO,B.CATEGORY,B.BUYER_NAME,B.BUYER_ID,
			CONVERT(int, A.INSPECTOR_EMP_CODE) as INSPECTOR_EMP_CODE, ISNULL( INSP.EMP_NAME ,'') as INSPECTOR ,  ISNULL(A.INSPECTION_NO,'NA') INSPECTION_NO ,A.IS_DATE_ASSIGNED_BY_QA, A.IS_INSPECTOR_ASSIGNED,
			ISNULL(S.INSP_STATUS,'Created') as INSP_REQ_STATUS, A.STATUS_CODE, case when A.STATUS_CODE=7 then P.PASSFAIL else ''end as INSP_RESULT,B.MC,B.MC_TEXT, B.MRP, B.BRAND_ID, B.BRAND_ID2,
			ZIPPER_RPT_NO,ZIPPER_STATUS,ZIPPER_APPROVED_BY,ZIPPER_APPROVED_DATE,I.FIT,COMM_APPROVAL_DOC,DEBIT_AMOUNT,ADMIN_REMARK,
			I.DATE_OF_COMPLETION,I.ABORTIVE_REASON_IDS,I.OTHER_ABORTIVE_REASON ,I.AMT_TRAVELLING ,I.SELECTED_BAG_CARTONS_NO 
			INTO #Filtered
			FROM [dbo].[INSPECTION_REQUESTS] A 
			left join DBO.POHEADER B on A.POID=B.POID
			left join [dbo].[VENDORS_MASTER] C on A.CREATED_BY=C.VENDOR_ID
			left join [dbo].[VENDORS_MASTER] D on A.UPDATED_BY=D.VENDOR_ID
			left join DBO.VENDOR_ADDRESS E on A.ADDRESS_ID=E.ADDRESS_ID
			left join DBO.INSPECTION_REQUEST_STATUS S on A.STATUS_CODE=S.INSP_STATUS_ID 
			left join INSPECTIONS I on A.INSP_ID=I.INSPECTION_ID
			left join MASTER_PASSFAIL P on I.INSPECTION_RESULT=P.PASSFAIL_ID
			left join USER_MASTER INSP on A.INSPECTOR_EMP_CODE=INSP.EMP_CODE
			WHERE A.STATUS_CODE not in (7,9,10) 
			AND  A.REGION_ID IN (SELECT value FROM STRING_SPLIT((SELECT REGION_IDS  FROM USER_MASTER WHERE EMP_CODE=@STRFIELD), ','))
			AND (NOT EXISTS (SELECT 1 FROM @VendorIds)    OR B.VENDOR_CODE    IN (SELECT Id FROM @VendorIds))
            AND (NOT EXISTS (SELECT 1 FROM @BuyerIds)     OR B.BUYER_ID     IN (SELECT Id FROM @BuyerIds))
            AND (NOT EXISTS (SELECT 1 FROM @CategoryIds)  OR B.CATEGORY  IN (SELECT Id FROM @CategoryIds))
            AND (NOT EXISTS (SELECT 1 FROM @ProductIds)   OR B.MC   IN (SELECT Id FROM @ProductIds))
            AND (NOT EXISTS (SELECT 1 FROM @InspectorIds) OR A.INSPECTOR_EMP_CODE IN (SELECT Id FROM @InspectorIds))
            AND (@Mrp IS NULL OR B.MRP = @Mrp)
            AND (@FromDate IS NULL OR A.DATE_OF_INSPECTION >= @FromDate)
            AND (@ToDate   IS NULL OR A.DATE_OF_INSPECTION <  DATEADD(DAY, 1, @ToDate))

			SELECT @TotalCount = COUNT(*) FROM #Filtered;

			SELECT *
			FROM #Filtered
			ORDER BY DATE_OF_INSPECTION DESC
			OFFSET (@PageNumber - 1) * @PageSize ROWS
			FETCH NEXT @PageSize ROWS ONLY;

			DROP TABLE #Filtered;
		END

END
GO
PRINT N'  created  dbo.usp_Inspection_Search';
GO

DECLARE @missing NVARCHAR(MAX) = N'';
SELECT @missing += v.n + N' ' FROM (VALUES (N'dbo.DOWNLOADTEST'), (N'dbo.ProcParaTest'), (N'dbo.usp_Inspection_Search')) v(n)
 WHERE OBJECT_ID(v.n) IS NULL;
IF TYPE_ID(N'dbo.IdListType') IS NULL SET @missing += N'dbo.IdListType ';
IF @missing = N'' PRINT N'DONE: all 4 optional objects are present.';
ELSE RAISERROR(N'NOT COMPLETE. Still missing: %s', 16, 1, @missing);
GO
SET NOEXEC OFF;
GO

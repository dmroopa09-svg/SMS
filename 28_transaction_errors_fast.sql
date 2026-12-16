/* =====================================================================
   28 - Transaction errors: incremental import + incremental summary
   Database : DBK_Recon (KDCSQL06)   SQL Server 2016 RTM compatible
   Replaces (old objects are NOT changed - rollback = run the old importer again):
     uSP_StoreTransactionError_DataTable   (called per 100K batch, full-table updates + linked server each time)
     uSP_Store_TransactionErrorSummary     (TRUNCATE + full rebuild of the summary every run)

   Why the old path was slow (SQL side)
     - Update/NOT EXISTS join on DbkId, but DbkId is only the 2nd key of IDX_Recon_Transaction_ID
       (ErrorID, DbkId) -> every batch scanned Recon_Transaction.
     - Every batch ran full-table updates on Recon_Transaction_NegativePay through the linked server.
     - The summary re-read the whole Recon_Transaction table and kdcsql03 on every run.

   New path
     1. Importer bulk-copies rows into dbo.TxnErr_Stage (no table-valued parameter).
     2. uSP_TxnErr_ApplyStage : one row per DbkId, client from a local cache of kdcsql03
        (only runs not cached yet are fetched), sub type, then UPDATE existing / INSERT new
        in 50K batches through the new DbkId index. Remembers which DataRunIDs changed.
     3. uSP_TxnErr_Finish     : 30-day purge once a day, NegativePay table fixes once per run,
        summary rebuilt ONLY for the DataRunIDs that changed.
   Same business rules as the old procedures (including the NegativePay condition, see note N1).

   Deploy:  run this script OFF-HOURS (section 2 builds an index on a large table),
            then  EXEC dbo.uSP_TxnErr_Finish @FullRebuild = 1;  once, then switch the importer.
   ===================================================================== */
USE DBK_Recon;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------- 1. Support tables ---------- */
IF OBJECT_ID('dbo.TxnErr_ImportState', 'U') IS NULL
    CREATE TABLE dbo.TxnErr_ImportState
    (
        Id             INT          NOT NULL CONSTRAINT PK_TxnErr_ImportState PRIMARY KEY CONSTRAINT CK_TxnErr_ImportState_One CHECK (Id = 1),
        LastUpDtUtc    DATETIME2(3) NULL,     -- error_store.UpDt imported up to (watermark)
        LastRunStarted DATETIME2(0) NULL,
        LastRunEnded   DATETIME2(0) NULL,
        LastRunRows    BIGINT       NULL,
        LastPurgeDate  DATE         NULL
    );
IF NOT EXISTS (SELECT 1 FROM dbo.TxnErr_ImportState) INSERT INTO dbo.TxnErr_ImportState (Id) VALUES (1);
GO
IF OBJECT_ID('dbo.TxnErr_RunLog', 'U') IS NULL
    CREATE TABLE dbo.TxnErr_RunLog
    (
        LogId    BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_TxnErr_RunLog PRIMARY KEY,
        LoggedAt DATETIME2(0)   NOT NULL CONSTRAINT DF_TxnErr_RunLog_At DEFAULT (SYSDATETIME()),
        Step     VARCHAR(100)   NOT NULL,
        Rows_    BIGINT         NULL,
        Seconds  DECIMAL(10,1)  NULL,
        Note     NVARCHAR(400)  NULL
    );
GO
IF OBJECT_ID('dbo.TxnErr_RunClientMap', 'U') IS NULL
    CREATE TABLE dbo.TxnErr_RunClientMap      -- local cache of kdcsql03 DataImportRun -> Interface -> Client
    (
        DataRunID     NVARCHAR(100) NOT NULL CONSTRAINT PK_TxnErr_RunClientMap PRIMARY KEY,
        InterfaceID   INT           NULL,
        ClientID      NVARCHAR(100) NULL,
        ClientName    NVARCHAR(255) NULL,
        ImportRunDate DATETIME      NULL,
        LoadedAt      DATETIME2(0)  NOT NULL CONSTRAINT DF_TxnErr_Map_At DEFAULT (SYSDATETIME())
    );
GO
IF OBJECT_ID('dbo.TxnErr_DirtyRuns', 'U') IS NULL
    CREATE TABLE dbo.TxnErr_DirtyRuns (DataRunID NVARCHAR(100) NOT NULL CONSTRAINT PK_TxnErr_DirtyRuns PRIMARY KEY);
GO
IF OBJECT_ID('dbo.TxnErr_Stage', 'U') IS NULL
    CREATE TABLE dbo.TxnErr_Stage   -- heap: parallel bulk loads (TABLOCK) are allowed
    (
        StageId          BIGINT IDENTITY(1,1) NOT NULL,
        TransSrcID       VARCHAR(25)    NULL,
        SystemID         NVARCHAR(100)  NULL,
        ClientID         NVARCHAR(100)  NULL,
        DataRunID        NVARCHAR(100)  NULL,
        AccountNumber    NVARCHAR(100)  NULL,
        TransType        NVARCHAR(100)  NULL,
        TransAmount      DECIMAL(18,2)  NULL,
        TransDate        NVARCHAR(100)  NULL,
        TransStatus      NVARCHAR(100)  NULL,
        ErrorID          NVARCHAR(100)  NULL,
        ErrorCat         NVARCHAR(100)  NULL,
        ErrorType        NVARCHAR(100)  NULL,
        ErrorReason      VARCHAR(MAX)   NULL,
        ErrorStatus      NVARCHAR(100)  NULL,
        RowInsertDate    DATETIME       NULL,
        RowUpdateDate    DATETIME       NULL,
        ModifiedBy       NVARCHAR(100)  NULL,
        ClientName       NVARCHAR(100)  NULL,
        TransSubType     NVARCHAR(100)  NULL,
        TransDescription NVARCHAR(MAX)  NULL,
        SeqNumber        NVARCHAR(100)  NULL,
        ClientCode       NVARCHAR(MAX)  NULL,
        AppId            NVARCHAR(10)   NULL,
        DbkId            NVARCHAR(100)  NULL
    ) ON TR1;
GO

/* ---------- 2. The missing index: lookups by DbkId (OFF-HOURS, large table) ----------
   Enterprise edition: add ONLINE = ON to keep the table usable while it builds. */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID('dbo.Recon_Transaction') AND name = 'IX_Recon_Transaction_DbkId')
    CREATE NONCLUSTERED INDEX IX_Recon_Transaction_DbkId ON dbo.Recon_Transaction (DbkId)
    WITH (SORT_IN_TEMPDB = ON) ON TR1;
GO

/* ---------- 3. Client cache refresh (only runs not cached yet; 500 ids per remote call) ---------- */
IF OBJECT_ID('dbo.uSP_TxnErr_RefreshRunMap', 'P') IS NULL EXEC('CREATE PROCEDURE dbo.uSP_TxnErr_RefreshRunMap AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_TxnErr_RefreshRunMap
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @t0 DATETIME2 = SYSDATETIME();

    DROP TABLE IF EXISTS #Need;
    CREATE TABLE #Need (Rn INT IDENTITY(1,1) PRIMARY KEY, DataRunID NVARCHAR(100) NOT NULL, RunInt INT NOT NULL);

    ;WITH ids AS (
        SELECT DataRunID FROM dbo.TxnErr_Stage
        UNION SELECT DataRunID FROM dbo.TxnErr_DirtyRuns
        UNION SELECT DataRunID FROM dbo.Recon_Transaction_NegativePay WITH (NOLOCK)
              WHERE ClientID IS NULL OR ClientID IN ('', '0') OR ClientName IS NULL
    )
    INSERT INTO #Need (DataRunID, RunInt)
    SELECT i.DataRunID, TRY_CONVERT(INT, i.DataRunID)
    FROM ids i
    WHERE TRY_CONVERT(INT, i.DataRunID) IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dbo.TxnErr_RunClientMap m WHERE m.DataRunID = i.DataRunID)
    ORDER BY TRY_CONVERT(INT, i.DataRunID);

    IF NOT EXISTS (SELECT 1 FROM #Need) RETURN;

    DROP TABLE IF EXISTS #Remote;
    CREATE TABLE #Remote (DataRunID INT NOT NULL PRIMARY KEY, InterfaceID INT NULL, ClientID NVARCHAR(100) NULL,
                          ClientName NVARCHAR(255) NULL, ImportRunDate DATETIME NULL);

    DECLARE @from INT = 1, @max INT = (SELECT MAX(Rn) FROM #Need), @ids NVARCHAR(MAX), @sql NVARCHAR(MAX);
    WHILE @from <= @max
    BEGIN
        SELECT @ids = STUFF((SELECT N',' + CAST(RunInt AS NVARCHAR(20)) FROM #Need
                             WHERE Rn BETWEEN @from AND @from + 499 ORDER BY Rn FOR XML PATH('')), 1, 1, N'');
        SET @sql = N'INSERT INTO #Remote (DataRunID, InterfaceID, ClientID, ClientName, ImportRunDate)
SELECT DataRunID, InterfaceID, ClientID, ClientName, ImportRunDate FROM OPENQUERY([kdcsql03], ''SELECT d.DataRunID, d.InterfaceID, CONVERT(NVARCHAR(100), it.ClientID) AS ClientID, CONVERT(NVARCHAR(255), cl.ClientName) AS ClientName, ISNULL(d.TimeEnded, d.TimeStarted) AS ImportRunDate FROM DBK_System.dbo.DataImportRun d LEFT JOIN DBK_System.dbo.Interface it ON it.InterfaceID = d.InterfaceID LEFT JOIN DBK_System.dbo.Client cl ON cl.ClientID = it.ClientID WHERE d.DataRunID IN (' + @ids + N')'');';
        EXEC (@sql);
        SET @from += 500;
    END

    INSERT INTO dbo.TxnErr_RunClientMap (DataRunID, InterfaceID, ClientID, ClientName, ImportRunDate)
    SELECT n.DataRunID, r.InterfaceID, r.ClientID, r.ClientName, r.ImportRunDate
    FROM #Need n JOIN #Remote r ON r.DataRunID = n.RunInt
    WHERE NOT EXISTS (SELECT 1 FROM dbo.TxnErr_RunClientMap m WHERE m.DataRunID = n.DataRunID);

    INSERT INTO dbo.TxnErr_RunLog (Step, Rows_, Seconds)
    VALUES ('map: runs fetched from kdcsql03', @@ROWCOUNT, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0);
END
GO

/* ---------- 4. Stage -> Recon_Transaction ---------- */
IF OBJECT_ID('dbo.uSP_TxnErr_ApplyStage', 'P') IS NULL EXEC('CREATE PROCEDURE dbo.uSP_TxnErr_ApplyStage AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_TxnErr_ApplyStage
    @BatchSize INT = 50000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @t0 DATETIME2 = SYSDATETIME(), @rows BIGINT, @upd BIGINT = 0, @ins BIGINT = 0;

    EXEC dbo.uSP_TxnErr_RefreshRunMap;

    /* one row per DbkId (latest), numbered for batching */
    DROP TABLE IF EXISTS #S;
    SELECT ROW_NUMBER() OVER (ORDER BY x.DbkId) AS Rn,
           x.TransSrcID, x.SystemID, x.ClientID, x.DataRunID, x.AccountNumber, x.TransType, x.TransAmount, x.TransDate,
           x.TransStatus, x.ErrorID, x.ErrorCat, x.ErrorType, x.ErrorReason, x.ErrorStatus, x.RowInsertDate, x.RowUpdateDate,
           x.ModifiedBy, x.ClientName, x.TransSubType, x.TransDescription, x.SeqNumber, x.ClientCode, x.AppId, x.DbkId
    INTO #S
    FROM (
        SELECT s.*, ROW_NUMBER() OVER (PARTITION BY s.DbkId ORDER BY s.RowUpdateDate DESC, s.StageId DESC) AS DupRn
        FROM dbo.TxnErr_Stage s
        WHERE ISNULL(s.DbkId, '') <> ''
    ) x
    WHERE x.DupRn = 1;
    SET @rows = @@ROWCOUNT;
    TRUNCATE TABLE dbo.TxnErr_Stage;
    IF @rows = 0 RETURN;
    CREATE UNIQUE CLUSTERED INDEX CX_S ON #S (Rn);

    /* trim every text column to the real size of the Recon_Transaction column (avoids 'String or binary data would be truncated') */
    DECLARE @trim NVARCHAR(MAX) = N'';
    SELECT @trim += N', ' + QUOTENAME(c.name) + N' = LEFT(' + QUOTENAME(c.name) + N', '
                  + CAST(CASE WHEN t.name IN ('nchar', 'nvarchar') THEN c.max_length / 2 ELSE c.max_length END AS NVARCHAR(10)) + N')'
    FROM sys.columns c
    JOIN sys.types t ON t.user_type_id = c.user_type_id
    WHERE c.object_id = OBJECT_ID('dbo.Recon_Transaction') AND c.is_computed = 0 AND c.max_length > 0
      AND t.name IN ('varchar', 'nvarchar', 'char', 'nchar')
      AND c.name IN (SELECT name FROM tempdb.sys.columns WHERE object_id = OBJECT_ID('tempdb..#S'));
    IF @trim <> N''
    BEGIN
        SET @trim = N'UPDATE #S SET ' + STUFF(@trim, 1, 2, N'') + N';';
        EXEC (@trim);
    END

    /* client (was: linked-server update of the whole table in both old procedures) */
    UPDATE s SET s.ClientID = m.ClientID, s.ClientName = LEFT(m.ClientName, 100)
    FROM #S s JOIN dbo.TxnErr_RunClientMap m ON m.DataRunID = s.DataRunID
    WHERE m.ClientID IS NOT NULL;

    /* sub type (same rules as uSP_Store_TransactionErrorSummary, now only for these rows) */
    UPDATE s SET s.TransSubType = tc.SubTransactionType
    FROM #S s
    JOIN dbo.CollectionSystem cs WITH (NOLOCK) ON cs.SystemID = s.SystemID
    CROSS APPLY (SELECT TOP (1) c.SubTransactionType FROM dbo.Recon_TransactionCode c WITH (NOLOCK)
                 WHERE c.TransactionCode = s.TransType AND c.DbId = cs.DBID
                   AND ISNULL(c.SubTransactionType, '') <> '' AND c.DbId <> 'ARTR') tc
    WHERE cs.SystemID <> 1 AND s.SystemID <> '1' AND ISNULL(s.TransSubType, '') = '';

    UPDATE s SET s.TransSubType = tc.TransactionType
    FROM #S s
    JOIN dbo.CollectionSystem cs WITH (NOLOCK) ON cs.SystemID = s.SystemID
    CROSS APPLY (SELECT TOP (1) c.TransactionType FROM dbo.Recon_TransactionCode c WITH (NOLOCK)
                 WHERE c.TransactionCode = s.TransType AND c.DbId = cs.DBID
                   AND ISNULL(c.SubTransactionType, '') <> '' AND c.DbId = 'ARTR') tc
    WHERE cs.SystemID = 1 AND s.SystemID = '1' AND ISNULL(s.TransSubType, '') = '';

    DROP TABLE IF EXISTS #Touched;
    CREATE TABLE #Touched (ID INT NOT NULL, OldRun NVARCHAR(100) NULL, NewRun NVARCHAR(100) NULL);

    DECLARE @from BIGINT = 1, @to BIGINT;
    WHILE @from <= @rows
    BEGIN
        SET @to = @from + @BatchSize - 1;
        BEGIN TRAN;
            UPDATE rt SET
                rt.TransSrcID = s.TransSrcID, rt.SystemID = s.SystemID, rt.ClientID = s.ClientID, rt.DataRunID = s.DataRunID,
                rt.AccountNumber = s.AccountNumber, rt.TransType = s.TransType, rt.TransAmount = s.TransAmount, rt.TransDate = s.TransDate,
                rt.ErrorID     = CASE WHEN ISNULL(s.ErrorID, '')     <> '' THEN s.ErrorID     ELSE rt.ErrorID     END,
                rt.ErrorCat    = CASE WHEN ISNULL(s.ErrorCat, '')    <> '' THEN s.ErrorCat    ELSE rt.ErrorCat    END,
                rt.ErrorType   = CASE WHEN ISNULL(s.ErrorType, '')   <> '' THEN s.ErrorType   ELSE rt.ErrorType   END,
                rt.ErrorReason = CASE WHEN ISNULL(s.ErrorReason, '') <> '' THEN s.ErrorReason ELSE rt.ErrorReason END,
                rt.TransStatus = s.TransStatus, rt.ErrorStatus = s.ErrorStatus,
                rt.RowInsertDate = s.RowInsertDate, rt.RowUpdateDate = s.RowUpdateDate,
                rt.AppId = s.AppId, rt.ClientName = s.ClientName, rt.TransSubType = s.TransSubType,
                rt.TransDescription = s.TransDescription, rt.SeqNumber = s.SeqNumber, rt.ClientCode = s.ClientCode, rt.DbkId = s.DbkId
            OUTPUT inserted.ID, deleted.DataRunID, inserted.DataRunID INTO #Touched (ID, OldRun, NewRun)
            FROM dbo.Recon_Transaction rt
            JOIN #S s ON s.DbkId = rt.DbkId
            WHERE s.Rn BETWEEN @from AND @to;
            SET @upd += @@ROWCOUNT;

            INSERT INTO dbo.Recon_Transaction
                (TransSrcID, SystemID, ClientID, DataRunID, AccountNumber, TransType, TransAmount, TransDate, TransStatus,
                 ErrorID, ErrorCat, ErrorType, ErrorReason, ErrorStatus, RowInsertDate, RowUpdateDate, ModifiedBy,
                 ClientName, TransSubType, TransDescription, SeqNumber, ClientCode, AppId, DbkId)
            OUTPUT inserted.ID, NULL, inserted.DataRunID INTO #Touched (ID, OldRun, NewRun)
            SELECT s.TransSrcID, s.SystemID, s.ClientID, s.DataRunID, s.AccountNumber, s.TransType, s.TransAmount, s.TransDate, s.TransStatus,
                   s.ErrorID, s.ErrorCat, s.ErrorType, s.ErrorReason, s.ErrorStatus, s.RowInsertDate, s.RowUpdateDate, s.ModifiedBy,
                   s.ClientName, s.TransSubType, s.TransDescription, s.SeqNumber, s.ClientCode, s.AppId, s.DbkId
            FROM #S s
            WHERE s.Rn BETWEEN @from AND @to
              AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Transaction t WHERE t.DbkId = s.DbkId);
            SET @ins += @@ROWCOUNT;
        COMMIT;
        SET @from = @to + 1;
    END

    /* N1: NegativePay rule exactly as the old procedure wrote it. Note SQL precedence:
           ErrorCat IS NULL  OR  (ErrorCat = '' AND TransStatus = 15)
       (probably meant (NULL OR '') AND 15 - kept as is; change both procedures together if confirmed) */
    UPDATE rt SET rt.ErrorCat = 'NegativePayRejection', rt.ErrorReason = 'Negative Pay Rejection'
    FROM dbo.Recon_Transaction rt
    JOIN (SELECT DISTINCT ID FROM #Touched) t ON t.ID = rt.ID
    WHERE rt.ErrorCat IS NULL OR rt.ErrorCat = '' AND rt.TransStatus = 15;

    /* runs whose summary must be rebuilt */
    INSERT INTO dbo.TxnErr_DirtyRuns (DataRunID)
    SELECT DISTINCT r.DataRunID
    FROM (SELECT OldRun AS DataRunID FROM #Touched UNION SELECT NewRun FROM #Touched) r
    WHERE r.DataRunID IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM dbo.TxnErr_DirtyRuns d WHERE d.DataRunID = r.DataRunID);

    INSERT INTO dbo.TxnErr_RunLog (Step, Rows_, Seconds, Note)
    VALUES ('apply stage', @rows, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0,
            CONCAT(N'updated ', @upd, N', inserted ', @ins));
END
GO

/* ---------- 5. End of run: purge (daily), NegativePay table, incremental summary ---------- */
IF OBJECT_ID('dbo.uSP_TxnErr_Finish', 'P') IS NULL EXEC('CREATE PROCEDURE dbo.uSP_TxnErr_Finish AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_TxnErr_Finish
    @FullRebuild BIT = 0       -- 1 = rebuild the whole summary (first deploy, or after a backfill)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @t0 DATETIME2 = SYSDATETIME(), @n BIGINT;

    /* A. 30-day purge, once a day (same rule as the old summary procedure) */
    IF ISNULL((SELECT LastPurgeDate FROM dbo.TxnErr_ImportState WHERE Id = 1), '19000101') < CAST(GETDATE() AS DATE)
    BEGIN
        DECLARE @cut DATETIME = DATEADD(DAY, -29, CAST(CAST(GETDATE() AS DATE) AS DATETIME));   -- RowInsertDate date <= today-30
        DROP TABLE IF EXISTS #P;
        SELECT ID, DataRunID INTO #P FROM dbo.Recon_Transaction WITH (NOLOCK)
        WHERE (ErrorStatus = 1 OR TransStatus = 1) AND RowInsertDate < @cut;
        CREATE CLUSTERED INDEX CX_P ON #P (ID);

        INSERT INTO dbo.TxnErr_DirtyRuns (DataRunID)
        SELECT DISTINCT p.DataRunID FROM #P p
        WHERE p.DataRunID IS NOT NULL AND NOT EXISTS (SELECT 1 FROM dbo.TxnErr_DirtyRuns d WHERE d.DataRunID = p.DataRunID);

        DECLARE @d INT = 1; SET @n = 0;
        WHILE @d > 0
        BEGIN
            DELETE TOP (50000) rt FROM dbo.Recon_Transaction rt
            WHERE rt.ID IN (SELECT TOP (50000) ID FROM #P ORDER BY ID);
            SET @d = @@ROWCOUNT; SET @n += @d;
            DELETE TOP (50000) FROM #P WHERE ID IN (SELECT TOP (50000) ID FROM #P ORDER BY ID);
        END
        UPDATE dbo.TxnErr_ImportState SET LastPurgeDate = CAST(GETDATE() AS DATE) WHERE Id = 1;
        INSERT INTO dbo.TxnErr_RunLog (Step, Rows_, Seconds) VALUES ('purge 30 days', @n, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0);
        SET @t0 = SYSDATETIME();
    END

    /* B. Recon_Transaction_NegativePay: same steps as the old import procedure, once per run, local cache */
    DELETE FROM dbo.Recon_Transaction_NegativePay WHERE ErrorCat LIKE '%duplicate%' OR ErrorCat LIKE '%unknown%';
    UPDATE dbo.Recon_Transaction_NegativePay SET ErrorCat = 'NegativePayRejection', ErrorReason = 'Negative Pay Rejection'
    WHERE ErrorCat IS NULL OR ErrorCat = '' AND TransStatus = 15;      -- N1, as written in the old procedure

    IF @FullRebuild = 1
        INSERT INTO dbo.TxnErr_DirtyRuns (DataRunID)
        SELECT DISTINCT rt.DataRunID FROM dbo.Recon_Transaction rt WITH (NOLOCK)
        WHERE rt.DataRunID IS NOT NULL AND rt.ErrorStatus = 1 AND rt.TransStatus = 1
          AND NOT EXISTS (SELECT 1 FROM dbo.TxnErr_DirtyRuns d WHERE d.DataRunID = rt.DataRunID);

    EXEC dbo.uSP_TxnErr_RefreshRunMap;     -- NegativePay runs without client + dirty runs not cached

    UPDATE np SET np.ClientID = m.ClientID, np.ClientName = LEFT(m.ClientName, 100)
    FROM dbo.Recon_Transaction_NegativePay np
    JOIN dbo.TxnErr_RunClientMap m ON m.DataRunID = np.DataRunID
    WHERE m.ClientID IS NOT NULL
      AND (ISNULL(np.ClientID, '') <> m.ClientID OR ISNULL(np.ClientName, '') <> ISNULL(LEFT(m.ClientName, 100), ''));

    UPDATE t SET t.ClientID = s.ClientID
    FROM dbo.Recon_Transaction_NegativePay t
    JOIN (SELECT DISTINCT SystemID, ClientName, ClientID FROM dbo.Recon_Transaction_NegativePay WHERE ClientID <> '0') s
      ON t.SystemID = s.SystemID AND t.ClientName = s.ClientName
    WHERE t.ClientID = '0';

    /* C. Summary only for changed runs (same aggregation as uSP_Store_TransactionErrorSummary) */
    DROP TABLE IF EXISTS #D;
    SELECT DataRunID INTO #D FROM dbo.TxnErr_DirtyRuns;
    CREATE UNIQUE CLUSTERED INDEX CX_D ON #D (DataRunID);

    DROP TABLE IF EXISTS #MergedData;
    SELECT RT.ClientName,
           SUM(CASE WHEN RT.TransSubType = 'P' THEN ABS(RT.TransAmount) ELSE 0 END) AS Payments,
           SUM(CASE WHEN RT.TransSubType = 'A' THEN ABS(RT.TransAmount) ELSE 0 END) AS Adjustments,
           SUM(CASE WHEN RT.TransSubType NOT IN ('P', 'A') THEN ABS(RT.TransAmount) ELSE 0 END) AS Unknown,
           SUM(CASE WHEN RT.TransSubType = 'P' THEN 1 ELSE 0 END) AS PaymentsCount,
           SUM(CASE WHEN RT.TransSubType = 'A' THEN 1 ELSE 0 END) AS AdjustmentsCount,
           SUM(CASE WHEN RT.TransSubType NOT IN ('P', 'A') THEN 1 ELSE 0 END) AS UnknownCount,
           COUNT(RT.ID) AS Total_Transactions,
           RT.ErrorCat, RT.ErrorReason, RT.ClientID, RT.SystemID, RT.DataRunID AS ImportRunID,
           CONVERT(DATE, RT.RowUpdateDate) AS RowUpdateDate
    INTO #MergedData
    FROM dbo.Recon_Transaction RT WITH (NOLOCK)
    JOIN #D d ON d.DataRunID = RT.DataRunID
    WHERE RT.ErrorStatus = 1 AND RT.TransStatus = 1 AND RT.SystemID <> 1
    GROUP BY RT.ClientName, RT.ErrorCat, RT.ErrorReason, RT.ClientID, RT.SystemID, RT.DataRunID, CONVERT(DATE, RT.RowUpdateDate)
    UNION ALL
    SELECT RT.ClientName,
           SUM(CASE WHEN UPPER(tc.DbId) = 'ARTR' AND UPPER(tc.TransactionType) IN ('PAYMENT', 'P') THEN ABS(RT.TransAmount) ELSE 0 END),
           SUM(CASE WHEN UPPER(tc.DbId) = 'ARTR' AND UPPER(tc.TransactionType) IN ('ADJUSTMENT', 'PAYMENT REVERSAL', 'A') THEN ABS(RT.TransAmount) ELSE 0 END),
           SUM(CASE WHEN UPPER(tc.DbId) = 'ARTR' AND UPPER(tc.TransactionType) NOT IN ('PAYMENT', 'ADJUSTMENT', 'PAYMENT REVERSAL', 'P', 'A') THEN ABS(RT.TransAmount) ELSE 0 END),
           SUM(CASE WHEN UPPER(tc.DbId) = 'ARTR' AND UPPER(tc.TransactionType) IN ('PAYMENT', 'P') THEN 1 ELSE 0 END),
           SUM(CASE WHEN UPPER(tc.DbId) = 'ARTR' AND UPPER(tc.TransactionType) IN ('ADJUSTMENT', 'PAYMENT REVERSAL', 'A') THEN 1 ELSE 0 END),
           SUM(CASE WHEN UPPER(tc.DbId) = 'ARTR' AND UPPER(tc.TransactionType) NOT IN ('PAYMENT', 'ADJUSTMENT', 'PAYMENT REVERSAL', 'P', 'A') THEN 1 ELSE 0 END),
           COUNT(RT.ID),
           RT.ErrorCat, RT.ErrorReason, RT.ClientID, RT.SystemID, RT.DataRunID,
           CONVERT(DATE, RT.RowUpdateDate)
    FROM dbo.Recon_Transaction RT WITH (NOLOCK)
    JOIN #D d ON d.DataRunID = RT.DataRunID
    JOIN dbo.Recon_TransactionCode tc WITH (NOLOCK) ON tc.TransactionCode = RT.TransType
    WHERE RT.ErrorStatus = 1 AND RT.TransStatus = 1 AND tc.DbId = 'ARTR' AND RT.SystemID = 1
    GROUP BY RT.ClientName, RT.ErrorCat, RT.ErrorReason, RT.ClientID, RT.SystemID, RT.DataRunID, CONVERT(DATE, RT.RowUpdateDate);

    BEGIN TRAN;
        IF @FullRebuild = 1
            TRUNCATE TABLE dbo.TransactionErrorSummary;
        ELSE
            DELETE s FROM dbo.TransactionErrorSummary s JOIN #D d ON d.DataRunID = s.ImportRunID;

        INSERT INTO dbo.TransactionErrorSummary
            (ClientName, Payments, Adjustments, Unknown, PaymentsCount, AdjustmentsCount, UnknownCount, Total_Transactions,
             ErrorCat, ErrorReason, ClientID, SystemID, ImportRunID, RowInsertDate, ImportRunDate, RowUpdateDate)
        SELECT COALESCE(m.ClientName, src.ClientName), src.Payments, src.Adjustments, src.Unknown, src.PaymentsCount,
               src.AdjustmentsCount, src.UnknownCount, src.Total_Transactions, src.ErrorCat, src.ErrorReason,
               COALESCE(m.ClientID, src.ClientID), src.SystemID, src.ImportRunID, GETDATE(), m.ImportRunDate, src.RowUpdateDate
        FROM #MergedData src
        LEFT JOIN dbo.TxnErr_RunClientMap m ON m.DataRunID = src.ImportRunID;
        SET @n = @@ROWCOUNT;

        DELETE dr FROM dbo.TxnErr_DirtyRuns dr JOIN #D d ON d.DataRunID = dr.DataRunID;
    COMMIT;

    INSERT INTO dbo.TxnErr_RunLog (Step, Rows_, Seconds, Note)
    VALUES ('summary', @n, DATEDIFF(MILLISECOND, @t0, SYSDATETIME()) / 1000.0,
            CONCAT((SELECT COUNT(*) FROM #D), N' runs', CASE WHEN @FullRebuild = 1 THEN N' (full rebuild)' ELSE N'' END));
END
GO

/* ---------- After deploy (once, off-hours) ----------
-- Option A (2 months once, recommended if the table is incomplete):
--   DBK_ErrorImporter.exe backfill 60     -- day by day, rebuilds the summary at the end, sets the watermark
-- Option B (the old importer already loaded the 2 months): rebuild the summary once and start from 12 hours ago
EXEC dbo.uSP_TxnErr_Finish @FullRebuild = 1;
UPDATE dbo.TxnErr_ImportState SET LastUpDtUtc = DATEADD(HOUR, -12, SYSUTCDATETIME()) WHERE Id = 1;
-- Then schedule DBK_ErrorImporter.exe (no arguments) every 15-60 minutes: it imports only what changed since the last run.

-- Health
SELECT TOP 50 * FROM dbo.TxnErr_RunLog ORDER BY LogId DESC;
SELECT * FROM dbo.TxnErr_ImportState;
*/

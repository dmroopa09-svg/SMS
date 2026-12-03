/* =====================================================================
   04b - TIMED copy of v2, to find which step is slow
   Database : DBK_Recon
   Identical to Usp_UpsertReconSummary_Pivot_v2, plus a row in
   Recon_StepTiming after each step (and a message in the Messages tab
   as each step finishes).
   Run in its OWN tab, nothing else in that tab:
       EXEC dbo.Usp_UpsertReconSummary_Pivot_v2_timed;
   Then the query at the bottom shows seconds per step.
   ===================================================================== */
USE DBK_Recon;
GO

IF OBJECT_ID('dbo.Recon_StepTiming', 'U') IS NULL
    CREATE TABLE dbo.Recon_StepTiming
    (
        Id        INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_Recon_StepTiming PRIMARY KEY,
        RunTime   DATETIME2(3) NOT NULL CONSTRAINT DF_Recon_StepTiming_Time DEFAULT (SYSDATETIME()),
        StepNo    INT          NOT NULL,
        StepName  VARCHAR(50)  NOT NULL,
        RowsCount BIGINT       NULL
    );
GO

IF OBJECT_ID('dbo.Usp_UpsertReconSummary_Pivot_v2_timed', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.Usp_UpsertReconSummary_Pivot_v2_timed AS RETURN;');
GO
ALTER PROCEDURE dbo.Usp_UpsertReconSummary_Pivot_v2_timed
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (0, 'Start');
    RAISERROR('0. Start done', 0, 1) WITH NOWAIT;

    DROP TABLE IF EXISTS #ReconResults;
    DROP TABLE IF EXISTS #ReconSysRecord;
    DROP TABLE IF EXISTS #ReconStore;
    DROP TABLE IF EXISTS #Clients;
    DROP TABLE IF EXISTS #summary_Pivot;
    DROP TABLE IF EXISTS #FileCounts;

    /* 1. Open results (same filter as before) */
    SELECT rr.ID, rr.ReconTypeId, rr.VarianceAmt, rr.RSYSID, rr.RSID, rr.ReconFileId
    INTO   #ReconResults
    FROM   dbo.Recon_Results rr WITH (NOLOCK)
    WHERE  rr.RStatusID NOT IN (1, 6, 7, 8, 9)
      AND  NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID);

    CREATE INDEX IX_RR_RSYSID ON #ReconResults (RSYSID);
    CREATE INDEX IX_RR_RSID   ON #ReconResults (RSID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (1, 'Open results read');
    RAISERROR('1. Open results read done', 0, 1) WITH NOWAIT;
    UPDATE dbo.Recon_StepTiming SET RowsCount = (SELECT COUNT(*) FROM #ReconResults) WHERE Id = SCOPE_IDENTITY();

    /* 2. Only the system and store rows those results point to */
    SELECT sy.ID, sy.ClientId, sy.Balance, sy.SystemID
    INTO   #ReconSysRecord
    FROM   dbo.Recon_SysRecord sy WITH (NOLOCK)
    WHERE  EXISTS (SELECT 1 FROM #ReconResults r WHERE r.RSYSID = sy.ID);

    CREATE UNIQUE CLUSTERED INDEX CX_RSYS ON #ReconSysRecord (ID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (2, 'SysRecord rows read');
    RAISERROR('2. SysRecord rows read done', 0, 1) WITH NOWAIT;

    SELECT st.ID, st.Client, st.Balance, st.SystemID
    INTO   #ReconStore
    FROM   dbo.Recon_Store st WITH (NOLOCK)
    WHERE  EXISTS (SELECT 1 FROM #ReconResults r WHERE r.RSID = st.ID);

    CREATE UNIQUE CLUSTERED INDEX CX_RST ON #ReconStore (ID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (3, 'Store rows read');
    RAISERROR('3. Store rows read done', 0, 1) WITH NOWAIT;

    /* 3. Client list, de-duplicated once (replaces DISTINCT over every result) */
    SELECT DISTINCT ClientID, SystemID, ClientName
    INTO   #Clients
    FROM   dbo.Recon_Clients WITH (NOLOCK);

    CREATE CLUSTERED INDEX CX_Clients ON #Clients (ClientID, SystemID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (4, 'Clients read');
    RAISERROR('4. Clients read done', 0, 1) WITH NOWAIT;

    /* 4. Aggregate straight into the pivot (same sums as before) */
    SELECT
        c.SystemID,
        c.ClientName,
        x.DataRunID,
        SUM(CASE WHEN x.ReconTypeId = 1 THEN x.System_Balance ELSE 0 END) AS InitialActiveInSystemBalance,
        SUM(CASE WHEN x.ReconTypeId = 2 THEN x.VarianceAmt    ELSE 0 END) AS InitialOutOfBalance,
        SUM(CASE WHEN x.ReconTypeId = 3 THEN x.StoreBalance   ELSE 0 END) AS InitialNotActiveInSystemBalance,
        SUM(CASE WHEN x.ReconTypeId = 4 THEN x.StoreBalance   ELSE 0 END) AS InitialInSystemBalanced,
        SUM(CASE WHEN x.ReconTypeId = 5 THEN x.StoreBalance   ELSE 0 END) AS InitialNotInSystemBalance,
        SUM(CASE WHEN x.ReconTypeId = 1 THEN 1 ELSE 0 END)                AS InitialActiveInSystemCount,
        SUM(CASE WHEN x.ReconTypeId = 2 THEN 1 ELSE 0 END)                AS InitialOutOfBalanceCount,
        SUM(CASE WHEN x.ReconTypeId = 3 THEN 1 ELSE 0 END)                AS InitialNotActiveInSystemCount,
        SUM(CASE WHEN x.ReconTypeId = 4 THEN 1 ELSE 0 END)                AS InitialInSystemBalancedCount,
        SUM(CASE WHEN x.ReconTypeId = 5 THEN 1 ELSE 0 END)                AS InitialNotInSystemCount,
        SUM(CASE WHEN x.ReconTypeId IN (2, 3, 4, 5) THEN 1 ELSE 0 END)    AS InitialTotalCount,
        SUM(CASE WHEN x.ReconTypeId = 4 THEN x.StoreBalance ELSE 0 END)
      + SUM(CASE WHEN x.ReconTypeId = 2 THEN x.VarianceAmt  ELSE 0 END)
      + SUM(CASE WHEN x.ReconTypeId = 3 THEN x.StoreBalance ELSE 0 END)
      + SUM(CASE WHEN x.ReconTypeId = 5 THEN x.StoreBalance ELSE 0 END)   AS InitialTotalBalance,
        x.TotalRecords,
        x.TimeEnded,
        x.ClientID
    INTO #summary_Pivot
    FROM (
        SELECT
            rr.ReconTypeId,
            rr.VarianceAmt,
            rs.Balance                               AS StoreBalance,
            sy.Balance                               AS System_Balance,
            dir.DataRunID,
            dir.TotalRecords,
            CONVERT(DATE, dir.TimeEnded)             AS TimeEnded,
            CASE WHEN ISNULL(sy.ClientId, '') = '' THEN rs.Client ELSE sy.ClientId END AS ClientID,
            COALESCE(sy.SystemID, rs.SystemID)       AS ResultSystemID
        FROM #ReconResults rr
        LEFT JOIN #ReconSysRecord sy ON sy.ID = rr.RSYSID
        LEFT JOIN #ReconStore     rs ON rs.ID = rr.RSID
        JOIN dbo.DataImportRun dir WITH (NOLOCK) ON dir.DataRunID = rr.ReconFileId
    ) x
    JOIN #Clients c ON c.ClientID = x.ClientID AND c.SystemID = x.ResultSystemID
    GROUP BY c.ClientName, c.SystemID, x.DataRunID, x.TotalRecords, x.TimeEnded, x.ClientID;

    CREATE CLUSTERED INDEX CX_SP ON #summary_Pivot (DataRunID, ClientID, SystemID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (5, 'Aggregation');
    RAISERROR('5. Aggregation done', 0, 1) WITH NOWAIT;

    /* 5. Recon_Store row count per file: ONE pass instead of 4 per row */
    SELECT st.ReconFileId AS DataRunID, COUNT(st.ID) AS AccountsCount
    INTO   #FileCounts
    FROM   dbo.Recon_Store st WITH (NOLOCK)
    WHERE  st.ReconFileId IN (SELECT DISTINCT DataRunID FROM #summary_Pivot)
    GROUP BY st.ReconFileId;

    CREATE UNIQUE CLUSTERED INDEX CX_FC ON #FileCounts (DataRunID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (6, 'File counts');
    RAISERROR('6. File counts done', 0, 1) WITH NOWAIT;

    DROP TABLE IF EXISTS #ReconResults;
    DROP TABLE IF EXISTS #ReconSysRecord;
    DROP TABLE IF EXISTS #ReconStore;

    /* 6. All writes together, in one short transaction */
    BEGIN TRANSACTION;

        DELETE T
        FROM dbo.ReconSummary_Pivot T
        WHERE NOT EXISTS (SELECT 1 FROM #summary_Pivot S WHERE S.DataRunID = T.FileRefID);

        UPDATE T SET
            T.ProcessedCount                  = S.TotalRecords,
            T.AccountsCount                   = ISNULL(FC.AccountsCount, 0),
            T.ErroredCount                    = S.TotalRecords - (ISNULL(FC.AccountsCount, 0) + 1),
            T.CurrentNotInSystemBalance       = S.InitialNotInSystemBalance,
            T.CurrentNotInSystemCount         = S.InitialNotInSystemCount,
            T.CurrentInSystemBalanced         = S.InitialInSystemBalanced,
            T.CurrentInSystemBalancedCount    = S.InitialInSystemBalancedCount,
            T.CurrentActiveInSystemBalance    = S.InitialActiveInSystemBalance,
            T.CurrentOutOfBalance             = S.InitialOutOfBalance,
            T.CurrentNotActiveInSystemBalance = S.InitialNotActiveInSystemBalance,
            T.CurrentActiveInSystemCount      = S.InitialActiveInSystemCount,
            T.CurrentOutOfBalanceCount        = S.InitialOutOfBalanceCount,
            T.CurrentNotActiveInSystemCount   = S.InitialNotActiveInSystemCount,
            T.CurrentTotalBalance             = S.InitialTotalBalance,
            T.CurrentTotalCount               = S.InitialTotalCount,
            T.InitialNotInSystemBalance       = CASE WHEN T.InitialNotInSystemBalance = 0       THEN S.InitialNotInSystemBalance       ELSE T.InitialNotInSystemBalance END,
            T.InitialNotInSystemCount         = CASE WHEN T.InitialNotInSystemCount = 0         THEN S.InitialNotInSystemCount         ELSE T.InitialNotInSystemCount END,
            T.InitialInSystemBalanced         = CASE WHEN T.InitialInSystemBalanced = 0         THEN S.InitialInSystemBalanced         ELSE T.InitialInSystemBalanced END,
            T.InitialInSystemBalancedCount    = CASE WHEN T.InitialInSystemBalancedCount = 0    THEN S.InitialInSystemBalancedCount    ELSE T.InitialInSystemBalancedCount END,
            T.InitialActiveInSystemBalance    = CASE WHEN T.InitialActiveInSystemBalance = 0    THEN S.InitialActiveInSystemBalance    ELSE T.InitialActiveInSystemBalance END,
            T.InitialOutOfBalance             = CASE WHEN T.InitialOutOfBalance = 0             THEN S.InitialOutOfBalance             ELSE T.InitialOutOfBalance END,
            T.InitialNotActiveInSystemBalance = CASE WHEN T.InitialNotActiveInSystemBalance = 0 THEN S.InitialNotActiveInSystemBalance ELSE T.InitialNotActiveInSystemBalance END,
            T.InitialActiveInSystemCount      = CASE WHEN T.InitialActiveInSystemCount = 0      THEN S.InitialActiveInSystemCount      ELSE T.InitialActiveInSystemCount END,
            T.InitialOutOfBalanceCount        = CASE WHEN T.InitialOutOfBalanceCount = 0        THEN S.InitialOutOfBalanceCount        ELSE T.InitialOutOfBalanceCount END,
            T.InitialNotActiveInSystemCount   = CASE WHEN T.InitialNotActiveInSystemCount = 0   THEN S.InitialNotActiveInSystemCount   ELSE T.InitialNotActiveInSystemCount END,
            T.InitialTotalBalance             = CASE WHEN T.InitialTotalBalance = 0             THEN S.InitialTotalBalance             ELSE T.InitialTotalBalance END,
            T.InitialTotalCount               = CASE WHEN T.InitialTotalCount = 0               THEN S.InitialTotalCount               ELSE T.InitialTotalCount END,
            T.ReconRunDate                    = S.TimeEnded,
            T.FileRefID                       = S.DataRunID,
            T.RowUpdateDate                   = GETDATE()
        FROM dbo.ReconSummary_Pivot T
        JOIN #summary_Pivot S
          ON  T.SystemID   = S.SystemID
          AND T.ClientName = S.ClientName
          AND T.FileRefID  = S.DataRunID
          AND T.ClientID   = S.ClientID
        LEFT JOIN #FileCounts FC ON FC.DataRunID = S.DataRunID;

        INSERT INTO dbo.ReconSummary_Pivot (
            SystemID, ClientName, ClientID, FileRefID,
            ProcessedCount, AccountsCount, ErroredCount,
            InitialNotInSystemBalance, InitialNotInSystemCount,
            InitialInSystemBalanced, InitialInSystemBalancedCount,
            InitialActiveInSystemBalance, InitialOutOfBalance, InitialNotActiveInSystemBalance,
            InitialActiveInSystemCount, InitialOutOfBalanceCount, InitialNotActiveInSystemCount,
            CurrentNotInSystemBalance, CurrentNotInSystemCount,
            CurrentInSystemBalanced, CurrentInSystemBalancedCount,
            CurrentActiveInSystemBalance, CurrentOutOfBalance, CurrentNotActiveInSystemBalance,
            CurrentActiveInSystemCount, CurrentOutOfBalanceCount, CurrentNotActiveInSystemCount,
            InitialTotalBalance, InitialTotalCount, CurrentTotalBalance, CurrentTotalCount,
            ReconRunDate, RowUpdateDate)
        SELECT
            S.SystemID, S.ClientName, S.ClientID, S.DataRunID,
            S.TotalRecords,
            ISNULL(FC.AccountsCount, 0),
            S.TotalRecords - (ISNULL(FC.AccountsCount, 0) + 1),
            S.InitialNotInSystemBalance, S.InitialNotInSystemCount,
            S.InitialInSystemBalanced, S.InitialInSystemBalancedCount,
            S.InitialActiveInSystemBalance, S.InitialOutOfBalance, S.InitialNotActiveInSystemBalance,
            S.InitialActiveInSystemCount, S.InitialOutOfBalanceCount, S.InitialNotActiveInSystemCount,
            S.InitialNotInSystemBalance, S.InitialNotInSystemCount,
            S.InitialInSystemBalanced, S.InitialInSystemBalancedCount,
            S.InitialActiveInSystemBalance, S.InitialOutOfBalance, S.InitialNotActiveInSystemBalance,
            S.InitialActiveInSystemCount, S.InitialOutOfBalanceCount, S.InitialNotActiveInSystemCount,
            S.InitialTotalBalance, S.InitialTotalCount, S.InitialTotalBalance, S.InitialTotalCount,
            S.TimeEnded, GETDATE()
        FROM #summary_Pivot S
        LEFT JOIN #FileCounts FC ON FC.DataRunID = S.DataRunID
        WHERE NOT EXISTS (
            SELECT 1 FROM dbo.ReconSummary_Pivot T
            WHERE T.SystemID   = S.SystemID
              AND T.ClientName = S.ClientName
              AND T.FileRefID  = S.DataRunID
              AND T.ClientID   = S.ClientID);

        /* Placeholder row for every client with no summary yet (same as before) */
        MERGE dbo.ReconSummary_Pivot AS target
        USING #Clients AS source
           ON  target.ClientID   = source.ClientID
           AND target.ClientName = source.ClientName
           AND target.SystemID   = source.SystemID
        WHEN NOT MATCHED BY TARGET THEN
            INSERT (SystemID, ClientName, ClientID, FileRefID,
                    ProcessedCount, AccountsCount, ErroredCount,
                    InitialNotInSystemBalance, InitialNotInSystemCount,
                    InitialInSystemBalanced, InitialInSystemBalancedCount,
                    InitialActiveInSystemBalance, InitialOutOfBalance, InitialNotActiveInSystemBalance,
                    InitialActiveInSystemCount, InitialOutOfBalanceCount, InitialNotActiveInSystemCount,
                    CurrentNotInSystemBalance, CurrentNotInSystemCount,
                    CurrentInSystemBalanced, CurrentInSystemBalancedCount,
                    CurrentActiveInSystemBalance, CurrentOutOfBalance, CurrentNotActiveInSystemBalance,
                    CurrentActiveInSystemCount, CurrentOutOfBalanceCount, CurrentNotActiveInSystemCount,
                    InitialTotalBalance, InitialTotalCount, CurrentTotalBalance, CurrentTotalCount,
                    ReconRunDate, RowUpdateDate)
            VALUES (source.SystemID, source.ClientName, source.ClientID, 0,
                    0, 0, 0,
                    0, 0,
                    0, 0,
                    0, 0, 0,
                    0, 0, 0,
                    0, 0,
                    0, 0,
                    0, 0, 0,
                    0, 0, 0,
                    0, 0, 0, 0,
                    NULL, NULL);

    COMMIT TRANSACTION;

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (7, 'Writes committed');
    RAISERROR('7. Writes committed done', 0, 1) WITH NOWAIT;

    DROP TABLE IF EXISTS #summary_Pivot;
    DROP TABLE IF EXISTS #FileCounts;
    DROP TABLE IF EXISTS #Clients;
END
GO

/* ---------- Seconds per step for the latest run ---------- */
-- WITH r AS (
--     SELECT *, LAG(RunTime) OVER (ORDER BY Id) AS PrevTime
--     FROM dbo.Recon_StepTiming
--     WHERE Id >= (SELECT MAX(Id) FROM dbo.Recon_StepTiming WHERE StepNo = 0)
-- )
-- SELECT StepNo, StepName, RowsCount, RunTime,
--        DATEDIFF(SECOND, PrevTime, RunTime) AS seconds_for_step
-- FROM r ORDER BY Id;

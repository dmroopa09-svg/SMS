/* =====================================================================
   08 - Usp_UpsertReconSummary_Pivot_v3  (updated 2026-12-04: step 1 split, MAXDOP 1)
   Previous header:
   08 - Usp_UpsertReconSummary_Pivot_v3  (same output as v2, built for
        12M open results)
   Database : DBK_Recon  (SQL Server 2016 RTM compatible)
   Safe to run anytime: only CREATES the procedure. Nothing calls it
   until 09.

   Why v2 was slow (measured on 2026-12-03):
     12,053,830 open results. Reading the matching Recon_SysRecord rows
     took 70 min and Recon_Store 27 min, because each of millions of rows
     was looked up one at a time (random disk reads), then the final
     aggregation joined 12M x 7M x 7M rows on a single thread.

   What v3 does instead:
     1. Open results into #RR, sorted by RSYSID.
     2. ONE ordered pass over Recon_SysRecord (it is stored in ID order)
        merged with #RR: sequential reads, no lookups.          (MERGE JOIN)
     3. Same for Recon_Store, merged on RSID.                    (MERGE JOIN)
     4. Totals per file + client + system computed on the 12M rows FIRST
        (result: a few thousand rows), and only then joined to
        DataImportRun and Recon_Clients.
     5. Writes to ReconSummary_Pivot: identical to v2, one short transaction.
   Progress: each step prints a message (Messages tab) and adds a row to
   Recon_StepTiming.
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

IF OBJECT_ID('dbo.Usp_UpsertReconSummary_Pivot_v3', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.Usp_UpsertReconSummary_Pivot_v3 AS RETURN;');
GO
ALTER PROCEDURE dbo.Usp_UpsertReconSummary_Pivot_v3
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @rows BIGINT;

    DROP TABLE IF EXISTS #RR;
    DROP TABLE IF EXISTS #RR2;
    DROP TABLE IF EXISTS #RR3;
    DROP TABLE IF EXISTS #PreAgg;
    DROP TABLE IF EXISTS #Clients;
    DROP TABLE IF EXISTS #summary_Pivot;
    DROP TABLE IF EXISTS #FileCounts;

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (0, 'v3 start');

    /* ---------- 1. Open results (same filter as before), sorted by RSYSID ----------
       Split in two simple statements (same output): one straight read of
       Recon_Results, then remove results that have a Recon_Task.
       MAXDOP 1: the parallel plan was stalling on CXPACKET waits. */
    SELECT rr.ID, rr.ReconTypeId, rr.VarianceAmt, rr.RSYSID, rr.RSID, rr.ReconFileId
    INTO   #RR
    FROM   dbo.Recon_Results rr WITH (NOLOCK)
    WHERE  rr.RStatusID NOT IN (1, 6, 7, 8, 9)
    OPTION (MAXDOP 1);
    SET @rows = @@ROWCOUNT;

    RAISERROR('1a. Recon_Results read', 0, 1) WITH NOWAIT;

    DELETE r FROM #RR r
    WHERE EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = r.ID);
    SET @rows = @rows - @@ROWCOUNT;

    CREATE CLUSTERED INDEX CX_RR ON #RR (RSYSID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName, RowsCount) VALUES (1, 'Open results read', @rows);
    RAISERROR('1. Open results read', 0, 1) WITH NOWAIT;

    /* ---------- 2. System side: one ordered pass over Recon_SysRecord ---------- */
    SELECT r.ID, r.ReconTypeId, r.VarianceAmt, r.RSID, r.ReconFileId,
           sy.ClientId AS SysClientId, sy.SystemID AS SysSystemID, sy.Balance AS SysBalance
    INTO   #RR2
    FROM   #RR r
    LEFT JOIN dbo.Recon_SysRecord sy WITH (NOLOCK) ON sy.ID = r.RSYSID
    OPTION (MERGE JOIN);
    SET @rows = @@ROWCOUNT;

    DROP TABLE #RR;
    CREATE CLUSTERED INDEX CX_RR2 ON #RR2 (RSID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName, RowsCount) VALUES (2, 'SysRecord merged', @rows);
    RAISERROR('2. Recon_SysRecord merged', 0, 1) WITH NOWAIT;

    /* ---------- 3. Store side: one ordered pass over Recon_Store ---------- */
    SELECT r.ReconTypeId, r.VarianceAmt, r.ReconFileId,
           r.SysClientId, r.SysSystemID, r.SysBalance,
           rs.Client AS StoreClient, rs.SystemID AS StoreSystemID, rs.Balance AS StoreBalance
    INTO   #RR3
    FROM   #RR2 r
    LEFT JOIN dbo.Recon_Store rs WITH (NOLOCK) ON rs.ID = r.RSID
    OPTION (MERGE JOIN);
    SET @rows = @@ROWCOUNT;

    DROP TABLE #RR2;

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName, RowsCount) VALUES (3, 'Store merged', @rows);
    RAISERROR('3. Recon_Store merged', 0, 1) WITH NOWAIT;

    /* ---------- 4. Totals per file + client + system (12M rows -> a few thousand) ---------- */
    SELECT
        x.ReconFileId,
        x.ClientID,
        x.ResultSystemID,
        SUM(CASE WHEN x.ReconTypeId = 1 THEN x.SysBalance   ELSE 0 END) AS ActiveInSystemBalance,
        SUM(CASE WHEN x.ReconTypeId = 2 THEN x.VarianceAmt  ELSE 0 END) AS OutOfBalance,
        SUM(CASE WHEN x.ReconTypeId = 3 THEN x.StoreBalance ELSE 0 END) AS NotActiveInSystemBalance,
        SUM(CASE WHEN x.ReconTypeId = 4 THEN x.StoreBalance ELSE 0 END) AS InSystemBalanced,
        SUM(CASE WHEN x.ReconTypeId = 5 THEN x.StoreBalance ELSE 0 END) AS NotInSystemBalance,
        SUM(CASE WHEN x.ReconTypeId = 1 THEN 1 ELSE 0 END)              AS ActiveInSystemCount,
        SUM(CASE WHEN x.ReconTypeId = 2 THEN 1 ELSE 0 END)              AS OutOfBalanceCount,
        SUM(CASE WHEN x.ReconTypeId = 3 THEN 1 ELSE 0 END)              AS NotActiveInSystemCount,
        SUM(CASE WHEN x.ReconTypeId = 4 THEN 1 ELSE 0 END)              AS InSystemBalancedCount,
        SUM(CASE WHEN x.ReconTypeId = 5 THEN 1 ELSE 0 END)              AS NotInSystemCount,
        SUM(CASE WHEN x.ReconTypeId IN (2, 3, 4, 5) THEN 1 ELSE 0 END)  AS TotalCount
    INTO #PreAgg
    FROM (
        SELECT r.ReconTypeId, r.VarianceAmt, r.ReconFileId, r.SysBalance, r.StoreBalance,
               CASE WHEN ISNULL(r.SysClientId, '') = '' THEN r.StoreClient ELSE r.SysClientId END AS ClientID,
               COALESCE(r.SysSystemID, r.StoreSystemID) AS ResultSystemID
        FROM #RR3 r
    ) x
    GROUP BY x.ReconFileId, x.ClientID, x.ResultSystemID;
    SET @rows = @@ROWCOUNT;

    DROP TABLE #RR3;

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName, RowsCount) VALUES (4, 'Totals per file', @rows);
    RAISERROR('4. Totals per file computed', 0, 1) WITH NOWAIT;

    /* ---------- 5. Join the small totals to files and clients (same rules as v2) ---------- */
    SELECT DISTINCT ClientID, SystemID, ClientName
    INTO   #Clients
    FROM   dbo.Recon_Clients WITH (NOLOCK);

    SELECT
        c.SystemID,
        c.ClientName,
        dir.DataRunID,
        SUM(p.ActiveInSystemBalance)    AS InitialActiveInSystemBalance,
        SUM(p.OutOfBalance)             AS InitialOutOfBalance,
        SUM(p.NotActiveInSystemBalance) AS InitialNotActiveInSystemBalance,
        SUM(p.InSystemBalanced)         AS InitialInSystemBalanced,
        SUM(p.NotInSystemBalance)       AS InitialNotInSystemBalance,
        SUM(p.ActiveInSystemCount)      AS InitialActiveInSystemCount,
        SUM(p.OutOfBalanceCount)        AS InitialOutOfBalanceCount,
        SUM(p.NotActiveInSystemCount)   AS InitialNotActiveInSystemCount,
        SUM(p.InSystemBalancedCount)    AS InitialInSystemBalancedCount,
        SUM(p.NotInSystemCount)         AS InitialNotInSystemCount,
        SUM(p.TotalCount)               AS InitialTotalCount,
        SUM(p.InSystemBalanced) + SUM(p.OutOfBalance)
      + SUM(p.NotActiveInSystemBalance) + SUM(p.NotInSystemBalance) AS InitialTotalBalance,
        dir.TotalRecords,
        CONVERT(DATE, dir.TimeEnded)    AS TimeEnded,
        p.ClientID
    INTO #summary_Pivot
    FROM #PreAgg p
    JOIN dbo.DataImportRun dir WITH (NOLOCK) ON dir.DataRunID = p.ReconFileId
    JOIN #Clients c ON c.ClientID = p.ClientID AND c.SystemID = p.ResultSystemID
    GROUP BY c.ClientName, c.SystemID, dir.DataRunID, dir.TotalRecords, CONVERT(DATE, dir.TimeEnded), p.ClientID;

    CREATE CLUSTERED INDEX CX_SP ON #summary_Pivot (DataRunID, ClientID, SystemID);

    /* Recon_Store row count per file: one grouped pass */
    SELECT st.ReconFileId AS DataRunID, COUNT(st.ID) AS AccountsCount
    INTO   #FileCounts
    FROM   dbo.Recon_Store st WITH (NOLOCK)
    WHERE  st.ReconFileId IN (SELECT DataRunID FROM #summary_Pivot)
    GROUP BY st.ReconFileId;

    CREATE UNIQUE CLUSTERED INDEX CX_FC ON #FileCounts (DataRunID);

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (5, 'Summary rows built');
    RAISERROR('5. Summary rows built', 0, 1) WITH NOWAIT;

    /* ---------- 6. All writes together, in one short transaction (identical to v2) ---------- */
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
                    0, 0, 0,  0, 0,  0, 0,  0, 0, 0,  0, 0, 0,
                    0, 0,  0, 0,  0, 0, 0,  0, 0, 0,  0, 0, 0, 0,
                    NULL, NULL);

    COMMIT TRANSACTION;

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (6, 'Writes committed');
    RAISERROR('6. Writes committed. Done.', 0, 1) WITH NOWAIT;

    DROP TABLE IF EXISTS #PreAgg;
    DROP TABLE IF EXISTS #summary_Pivot;
    DROP TABLE IF EXISTS #FileCounts;
    DROP TABLE IF EXISTS #Clients;
END
GO

/* ---------- How to test (job paused, nothing else running it) ----------
   In a NEW empty tab:
       EXEC dbo.Usp_UpsertReconSummary_Pivot_v3;
   Watch the Messages tab. Afterwards, seconds per step:

   WITH r AS (
       SELECT *, LAG(RunTime) OVER (ORDER BY Id) AS PrevTime
       FROM dbo.Recon_StepTiming
       WHERE Id >= (SELECT MAX(Id) FROM dbo.Recon_StepTiming WHERE StepNo = 0)
   )
   SELECT StepNo, StepName, RowsCount, DATEDIFF(SECOND, PrevTime, RunTime) AS seconds_for_step
   FROM r ORDER BY Id;
*/

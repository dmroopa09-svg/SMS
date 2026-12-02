/* =====================================================================
   04 - Usp_UpsertReconSummary_Pivot_v2  (same output, faster)
   Database : DBK_Recon

   What changed (logic is unchanged):
   1. Recon_Store counts per file computed ONCE (one grouped query),
      instead of a COUNT over Recon_Store repeated 4 times per summary row.
   2. Recon_Clients joined on the derived ClientID + SystemID with
      equality, instead of OR conditions + SELECT DISTINCT over every
      open result. Aggregation happens directly, no #summary detail table.
   3. Temp tables get indexes on the join keys.
   4. NOT IN (subquery) replaced with NOT EXISTS.
   5. Heavy reads happen first; the writes to ReconSummary_Pivot
      (delete / update / insert / merge) run together in ONE short
      transaction, so the dashboard never shows a half-updated summary.
   6. NOLOCK removed from the UPDATE target (it is ignored there anyway).

   Assumptions to confirm (true in the current recon logic):
   - A result's store row and system row share the same SystemID
     (matching is always on ClientId + SystemId + AccountNumber).
   - Recon_Task.RBID has no NULLs. (With a NULL, the old NOT IN version
     would return no rows at all.)

   Deploy as _v2 first, test with section C below, then swap the call in
   uSP_RULES (or rename) once the comparison shows no differences.
   ===================================================================== */
USE DBK_Recon;
GO

/* ---------- A. Supporting indexes (skip any that already exist) ---------- */
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_Recon_Store_ReconFileId' AND object_id = OBJECT_ID('dbo.Recon_Store'))
    CREATE INDEX IX_Recon_Store_ReconFileId ON dbo.Recon_Store (ReconFileId);

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_Recon_Results_Status' AND object_id = OBJECT_ID('dbo.Recon_Results'))
    CREATE INDEX IX_Recon_Results_Status
        ON dbo.Recon_Results (RStatusID)
        INCLUDE (ReconTypeId, VarianceAmt, RSYSID, RSID, ReconFileId);

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_Recon_Task_RBID' AND object_id = OBJECT_ID('dbo.Recon_Task'))
    CREATE INDEX IX_Recon_Task_RBID ON dbo.Recon_Task (RBID);

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_ReconSummary_Pivot_Key' AND object_id = OBJECT_ID('dbo.ReconSummary_Pivot'))
    CREATE INDEX IX_ReconSummary_Pivot_Key
        ON dbo.ReconSummary_Pivot (FileRefID, ClientID, SystemID, ClientName);
GO

/* ---------- B. The procedure ---------- */
CREATE OR ALTER PROCEDURE dbo.Usp_UpsertReconSummary_Pivot_v2
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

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

    /* 2. Only the system and store rows those results point to */
    SELECT sy.ID, sy.ClientId, sy.Balance, sy.SystemID
    INTO   #ReconSysRecord
    FROM   dbo.Recon_SysRecord sy WITH (NOLOCK)
    WHERE  EXISTS (SELECT 1 FROM #ReconResults r WHERE r.RSYSID = sy.ID);

    CREATE UNIQUE CLUSTERED INDEX CX_RSYS ON #ReconSysRecord (ID);

    SELECT st.ID, st.Client, st.Balance, st.SystemID
    INTO   #ReconStore
    FROM   dbo.Recon_Store st WITH (NOLOCK)
    WHERE  EXISTS (SELECT 1 FROM #ReconResults r WHERE r.RSID = st.ID);

    CREATE UNIQUE CLUSTERED INDEX CX_RST ON #ReconStore (ID);

    /* 3. Client list, de-duplicated once (replaces DISTINCT over every result) */
    SELECT DISTINCT ClientID, SystemID, ClientName
    INTO   #Clients
    FROM   dbo.Recon_Clients WITH (NOLOCK);

    CREATE CLUSTERED INDEX CX_Clients ON #Clients (ClientID, SystemID);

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

    /* 5. Recon_Store row count per file: ONE pass instead of 4 per row */
    SELECT st.ReconFileId AS DataRunID, COUNT(st.ID) AS AccountsCount
    INTO   #FileCounts
    FROM   dbo.Recon_Store st WITH (NOLOCK)
    WHERE  st.ReconFileId IN (SELECT DISTINCT DataRunID FROM #summary_Pivot)
    GROUP BY st.ReconFileId;

    CREATE UNIQUE CLUSTERED INDEX CX_FC ON #FileCounts (DataRunID);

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

    DROP TABLE IF EXISTS #summary_Pivot;
    DROP TABLE IF EXISTS #FileCounts;
    DROP TABLE IF EXISTS #Clients;
END
GO

/* ---------- C. Prove v2 matches the old procedure (run in a quiet window,
                 with the recon job paused so data does not change between runs) ---------- */
-- 1. Run the old one and keep its output
-- EXEC dbo.Usp_UpsertReconSummary_Pivot;
-- DROP TABLE IF EXISTS dbo.ReconSummary_Pivot_OldOut;
-- SELECT * INTO dbo.ReconSummary_Pivot_OldOut FROM dbo.ReconSummary_Pivot;
--
-- 2. Run v2 (note the time it takes)
-- DECLARE @t DATETIME2 = SYSDATETIME();
-- EXEC dbo.Usp_UpsertReconSummary_Pivot_v2;
-- SELECT DATEDIFF(SECOND, @t, SYSDATETIME()) AS v2_seconds;
--
-- 3. Compare business columns both ways: both queries must return 0 rows
-- SELECT SystemID, ClientName, ClientID, FileRefID, ProcessedCount, AccountsCount, ErroredCount,
--        CurrentNotInSystemBalance, CurrentNotInSystemCount, CurrentInSystemBalanced, CurrentInSystemBalancedCount,
--        CurrentActiveInSystemBalance, CurrentOutOfBalance, CurrentNotActiveInSystemBalance,
--        CurrentActiveInSystemCount, CurrentOutOfBalanceCount, CurrentNotActiveInSystemCount,
--        CurrentTotalBalance, CurrentTotalCount, InitialTotalBalance, InitialTotalCount, ReconRunDate
-- FROM dbo.ReconSummary_Pivot_OldOut
-- EXCEPT
-- SELECT SystemID, ClientName, ClientID, FileRefID, ProcessedCount, AccountsCount, ErroredCount,
--        CurrentNotInSystemBalance, CurrentNotInSystemCount, CurrentInSystemBalanced, CurrentInSystemBalancedCount,
--        CurrentActiveInSystemBalance, CurrentOutOfBalance, CurrentNotActiveInSystemBalance,
--        CurrentActiveInSystemCount, CurrentOutOfBalanceCount, CurrentNotActiveInSystemCount,
--        CurrentTotalBalance, CurrentTotalCount, InitialTotalBalance, InitialTotalCount, ReconRunDate
-- FROM dbo.ReconSummary_Pivot;
--
-- (then the same query with the two tables swapped)
--
-- 4. If both return 0 rows, point uSP_RULES at the v2 procedure:
--    EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.Usp_UpsertReconSummary_Pivot_v2';

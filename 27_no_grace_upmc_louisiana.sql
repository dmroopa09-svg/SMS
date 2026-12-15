/* =====================================================================
   27 - No grace period for UPMC and Louisiana (Priya, 15 Dec 2026)
   Database : DBK_Recon (KDCSQL06)   SQL Server 2016 RTM compatible
   The daily procedure uSP_Recreate_Indexes_StoreSysResult (script 16) hides new
   Not in System items for 5 days (RStatusID 9 = GracePeriod). Clients listed in
   dbo.Recon_NoGraceClients are now skipped, like SSM / MCMCHB already are, and
   their hidden items are shown again.
   Only the grace-period block (1e) changes; the rest of the procedure is script 16.
   Undo: DELETE FROM dbo.Recon_NoGraceClients;   (grace period applies again from the next daily run)
   ===================================================================== */
USE DBK_Recon;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* 1. Clients without grace period */
IF OBJECT_ID('dbo.Recon_NoGraceClients', 'U') IS NULL
    CREATE TABLE dbo.Recon_NoGraceClients
    (
        ClientId     VARCHAR(20)   NOT NULL,
        SystemId     INT           NOT NULL,
        Notes        NVARCHAR(200) NULL,
        ModifiedDate DATETIME2(0)  NOT NULL CONSTRAINT DF_NoGrace_Mod DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_Recon_NoGraceClients PRIMARY KEY (ClientId, SystemId)
    );
GO

/* Check the list first: UPMC (all codes) and Louisiana */
SELECT ClientName, ClientID, SystemID FROM dbo.Recon_Clients WITH (NOLOCK)
WHERE ClientName LIKE 'UPMC%' OR ClientName LIKE 'Lousiana%' OR ClientName LIKE 'Louisiana%'
ORDER BY ClientName, ClientID;

INSERT INTO dbo.Recon_NoGraceClients (ClientId, SystemId, Notes)
SELECT DISTINCT rc.ClientID, rc.SystemID, N'Priya 15 Dec 2026: no grace period for ' + rc.ClientName
FROM dbo.Recon_Clients rc WITH (NOLOCK)
WHERE (rc.ClientName LIKE 'UPMC%' OR rc.ClientName LIKE 'Lousiana%' OR rc.ClientName LIKE 'Louisiana%')
  AND rc.ClientID IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.Recon_NoGraceClients ng WHERE ng.ClientId = rc.ClientID AND ng.SystemId = rc.SystemID);

/* UPMC fallback codes of the export processors (not always in Recon_Clients under a UPMC name) */
INSERT INTO dbo.Recon_NoGraceClients (ClientId, SystemId, Notes)
SELECT DISTINCT st.Client, st.SystemID, N'UPMC processor fallback code'
FROM dbo.Recon_Store st WITH (NOLOCK)
WHERE st.Client IN ('UPMC', 'UPMCAR', 'UPMCOF')
  AND NOT EXISTS (SELECT 1 FROM dbo.Recon_NoGraceClients ng WHERE ng.ClientId = st.Client AND ng.SystemId = st.SystemID);

SELECT * FROM dbo.Recon_NoGraceClients ORDER BY ClientId;
GO

/* 2. Daily procedure with the exclusion */
ALTER PROC [dbo].[uSP_Recreate_Indexes_StoreSysResult]
AS
BEGIN
    SET NOCOUNT ON;

    /* Never overlap with the refresh. Wait up to 30 minutes for a running
       refresh to finish; otherwise skip tonight and log it. */
    DECLARE @LockResult INT;
    EXEC @LockResult = sp_getapplock
         @Resource = 'Recon_uSP_RULES', @LockMode = 'Exclusive',
         @LockOwner = 'Session', @LockTimeout = 1800000;

    IF @LockResult < 0
    BEGIN
        IF OBJECT_ID('dbo.Recon_JobLog', 'U') IS NOT NULL
            INSERT INTO dbo.Recon_JobLog (RunId, StepName, Status, EndTime, ErrorMessage)
            VALUES (NEWID(), 'uSP_Recreate_Indexes_StoreSysResult', 'Skipped', SYSDATETIME(), 'Refresh still running after 30 min');
        RETURN;
    END

    BEGIN TRY
        /* ================= 1. Data cleanup (same rules as before) ================= */

        DROP TABLE IF EXISTS #FileIds;
        CREATE TABLE #FileIds (ReconFileId INT NOT NULL PRIMARY KEY);
        INSERT INTO #FileIds (ReconFileId)
        SELECT DISTINCT DataRunID FROM dbo.DataImportRun WITH (NOLOCK) WHERE DataRunID IS NOT NULL;

        -- 1a. Store rows of files no longer in DataImportRun (not today's rows)
        DECLARE @Count INT = 0, @n INT = 1;
        WHILE @n > 0
        BEGIN
            DELETE TOP (50000) st
            FROM dbo.Recon_Store st
            WHERE NOT EXISTS (SELECT 1 FROM #FileIds f WHERE f.ReconFileId = st.ReconFileId)
              AND CONVERT(DATE, st.RowInsertDate) <> CONVERT(DATE, GETDATE());
            SET @n = @@ROWCOUNT;
            SET @Count += 1;
            IF @n > 0 RAISERROR('Store batch %d deleted (%d rows)', 0, 1, @Count, @n) WITH NOWAIT;
        END

        -- Files dropped from the schedule (read once from KDCSQL03)
        DROP TABLE IF EXISTS #OldFiles;
        SELECT DISTINCT dir.DATARUNID AS DataRunID
        INTO   #OldFiles
        FROM   [KDCSQL03].DBK_System.dbo.DataImportRun dir
        WHERE  dir.DATANAME NOT IN (SELECT FILENAME FROM dbo.Recon_FileSchedule WHERE FILENAME IS NOT NULL)
          AND  dir.STATUS = 'TransformCompleted'
          AND  dir.InterfaceID IN (SELECT InterfaceID FROM [KDCSQL03].[DBK_System].[dbo].Interface WHERE DataType = 1016);
        CREATE CLUSTERED INDEX CX_OF ON #OldFiles (DataRunID);

        -- 1b. Store rows of unworked results of those files
        DELETE st
        FROM dbo.Recon_Store st
        WHERE EXISTS (SELECT 1 FROM dbo.Recon_Results rr WITH (NOLOCK)
                      JOIN #OldFiles o ON o.DataRunID = rr.ReconFileId
                      WHERE rr.RSID = st.ID AND rr.RStatusID = 0
                        AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID));

        -- 1c. Their results (unprocessed, closed, inactive; never ones with a task)
        DELETE rr
        FROM dbo.Recon_Results rr
        JOIN #OldFiles o ON o.DataRunID = rr.ReconFileId
        WHERE rr.RStatusID IN (0, 6, 7)
          AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID);

        -- 1d. Their summary rows
        DELETE sp
        FROM dbo.ReconSummary_Pivot sp
        JOIN #OldFiles o ON o.DataRunID = sp.FileRefID;

        -- 1e. Grace period for Not in System (unchanged)
        UPDATE RR SET RStatusID = 9
        FROM dbo.Recon_Results RR JOIN dbo.Recon_Store RS ON RS.ID = RR.RSID
        WHERE RR.ReconTypeId = 5 AND RR.RStatusID = 0
          AND RR.ReconFileId IN (SELECT DataRunID FROM dbo.DataImportRun WHERE TimeStarted >= GETDATE() - 5)
          AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WHERE t.RBID = RR.ID)
          AND RS.Client NOT IN (SELECT ClientID FROM dbo.Recon_Clients WHERE IntervalOnNewFileArrival <= 2 AND ClientID IS NOT NULL)
          AND RS.Client NOT IN ('MCMCHB', 'MCMCPB')
          AND RS.Client NOT IN (SELECT ClientID FROM dbo.Recon_Clients WHERE ClientName LIKE 'SSM%' AND ClientID IS NOT NULL)
          AND NOT EXISTS (SELECT 1 FROM dbo.Recon_NoGraceClients ng WHERE ng.ClientId = RS.Client AND ng.SystemId = RS.SystemID);   -- script 27

        UPDATE RR SET RStatusID = 0
        FROM dbo.Recon_Results RR JOIN dbo.Recon_Store RS ON RS.ID = RR.RSID
        WHERE RR.ReconTypeId = 5 AND RR.RStatusID = 9
          AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WHERE t.RBID = RR.ID)
          AND (   RS.Client IN (SELECT ClientID FROM dbo.Recon_Clients WHERE IntervalOnNewFileArrival <= 2)
               OR RS.Client IN ('MCMCHB', 'MCMCPB')
               OR RS.Client IN (SELECT ClientID FROM dbo.Recon_Clients WHERE ClientName LIKE 'SSM%')
               OR EXISTS (SELECT 1 FROM dbo.Recon_NoGraceClients ng WHERE ng.ClientId = RS.Client AND ng.SystemId = RS.SystemID));   -- script 27

        UPDATE dbo.Recon_Results SET RStatusID = 0
        WHERE ReconTypeId = 5 AND RStatusID = 9
          AND ReconFileId IN (SELECT DataRunID FROM dbo.DataImportRun WHERE TimeStarted < GETDATE() - 5)
          AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WHERE t.RBID = Recon_Results.ID);

        /* ================= 2. Indexes: agreed definitions (created only if missing/different) ================= */
        -- Recon_SysRecord
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_SysRecord', 'IDX_1', 'SystemId,ClientId,AccountNumber', 'Balance,LastTransactionDate,RecId,SEQ1Status,Status';
        -- Recon_Store
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Store', 'IDX_2', 'SystemID,Client,RowStatus', 'AccountNumber,Balance,ReconDataID,ReconFileId,RowInsertDate,RowUpdateDate';
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Store', 'IDX_3', 'SystemID,Client,AccountNumber,RowStatus', 'Balance,ReconFileId,RowInsertDate';
        -- Recon_Results
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Results', 'IDX_5', 'RStatusID', 'ReconFileId,ReconTypeId,RSID,RSYSID,VarianceAmt';
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Results', 'IX_Recon_Results_RSYSID_Type', 'RSYSID,ReconTypeId', 'RCount,ReconFileId,RSID,RStatusID,VarianceAmt';
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Results', 'IX_Recon_Results_RSID_Type', 'RSID,ReconTypeId', 'ReconFileId,RStatusID,RSYSID';
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Results', 'IDX_ReconResults_ReconFileId', 'ReconTypeId,RStatusID', 'ReconFileId,RSID,RSYSID';
        EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Results', 'IX_Recon_Results_JoinConditions', 'ReconFileId,ReconTypeId,RStatusID,ModifiedBy,RSID,RSYSID', '';
        -- ReconSummary_Pivot
        EXEC dbo.uSP_Recon_EnsureIndex 'ReconSummary_Pivot', 'IX_ReconSummary_Pivot_Key', 'FileRefID,ClientID,SystemID,ClientName', '';
        /* Not re-created any more (they only repeat the primary key or IDX_1/IDX_2,
           and cost time on every insert): IX_Recon_SysRecord_JoinConditions,
           IDX_SysRecord_SysID, IX_Recon_Store_JoinConditions, IDX_Recon_Store_SystemID,
           IDX_Recon_Results_RSID_RSYSID. They stay as they are; drop later if unused. */

        /* ================= 3. Maintain only fragmented indexes ================= */
        DROP TABLE IF EXISTS #Frag;
        SELECT OBJECT_NAME(ps.object_id) AS tbl, i.name AS idx, ps.avg_fragmentation_in_percent AS frag, ps.page_count
        INTO   #Frag
        FROM   sys.dm_db_index_physical_stats(DB_ID(), NULL, NULL, NULL, 'LIMITED') ps
        JOIN   sys.indexes i ON i.object_id = ps.object_id AND i.index_id = ps.index_id
        WHERE  ps.object_id IN (OBJECT_ID('dbo.Recon_SysRecord'), OBJECT_ID('dbo.Recon_Store'),
                                OBJECT_ID('dbo.Recon_Results'), OBJECT_ID('dbo.ReconSummary_Pivot'))
          AND  i.name IS NOT NULL
          AND  ps.page_count > 1000
          AND  ps.avg_fragmentation_in_percent > 10;

        DECLARE @tbl SYSNAME, @idx SYSNAME, @frag FLOAT, @sql NVARCHAR(MAX);
        DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT tbl, idx, frag FROM #Frag;
        OPEN c;
        FETCH NEXT FROM c INTO @tbl, @idx, @frag;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            SET @sql = N'ALTER INDEX ' + QUOTENAME(@idx) + N' ON dbo.' + QUOTENAME(@tbl)
                     + CASE WHEN @frag > 30 THEN N' REBUILD WITH (SORT_IN_TEMPDB = ON);' ELSE N' REORGANIZE;' END;
            RAISERROR('%s', 0, 1, @sql) WITH NOWAIT;
            EXEC sys.sp_executesql @sql;
            FETCH NEXT FROM c INTO @tbl, @idx, @frag;
        END
        CLOSE c; DEALLOCATE c;

        -- Statistics after the day's deletes
        UPDATE STATISTICS dbo.Recon_Results;
        UPDATE STATISTICS dbo.Recon_Store;
        UPDATE STATISTICS dbo.Recon_SysRecord;
        UPDATE STATISTICS dbo.ReconSummary_Pivot;
    END TRY
    BEGIN CATCH
        EXEC sp_releaseapplock @Resource = 'Recon_uSP_RULES', @LockOwner = 'Session';
        THROW;
    END CATCH

    EXEC sp_releaseapplock @Resource = 'Recon_uSP_RULES', @LockOwner = 'Session';
END
GO

/* 3. Show the items that are hidden right now (no wait for tonight's run) */
SELECT ng.ClientId, COUNT(*) AS HiddenNotInSystem
FROM dbo.Recon_Results rr WITH (NOLOCK)
JOIN dbo.Recon_Store rs WITH (NOLOCK) ON rs.ID = rr.RSID
JOIN dbo.Recon_NoGraceClients ng ON ng.ClientId = rs.Client AND ng.SystemId = rs.SystemID
WHERE rr.ReconTypeId = 5 AND rr.RStatusID = 9
GROUP BY ng.ClientId ORDER BY ng.ClientId;

UPDATE rr SET rr.RStatusID = 0, rr.ModifiedDate = GETDATE()
FROM dbo.Recon_Results rr
JOIN dbo.Recon_Store rs ON rs.ID = rr.RSID
JOIN dbo.Recon_NoGraceClients ng ON ng.ClientId = rs.Client AND ng.SystemId = rs.SystemID
WHERE rr.ReconTypeId = 5 AND rr.RStatusID = 9
  AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID);
PRINT CONCAT(@@ROWCOUNT, ' Not in System items released from the grace period.');
GO

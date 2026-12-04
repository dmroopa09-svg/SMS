/* =====================================================================
   16 - uSP_Recreate_Indexes_StoreSysResult (fixed)
   Database : DBK_Recon  (SQL Server 2016 RTM compatible)

   DEPLOY BEFORE TONIGHT'S RUN. The current version DROPS and re-CREATES
   IDX_1, IDX_2, IDX_3 and IDX_5 with their OLD definitions every day, so
   it would undo the new Recon_SysRecord IDX_1 (AccountNumber in the key)
   built today, and rebuild every index offline each night.

   What changed:
   1. Data cleanup (store / results / summary / grace period): SAME rules.
      Only: NOT IN -> NOT EXISTS, and store deletes in 50,000-row batches
      instead of 500,000 (shorter locks).
   2. Takes the recon job's lock first, so the refresh (uSP_RULES) and this
      never run at the same time (the refresh simply skips while it runs).
   3. Indexes are no longer dropped and re-created every day:
      - uSP_Recon_EnsureIndex creates an index ONLY if it is missing or
        its columns differ from the agreed definition (one place to change).
      - Then only fragmented indexes are maintained: REBUILD above 30%,
        REORGANIZE between 10% and 30% (pages > 1000), then statistics.
   4. IDX_2 keeps ALL its included columns. (Script 02 had reduced them
      to ReconFileId only; this puts them back.)
   ===================================================================== */
USE DBK_Recon;
GO

/* ---------------------------------------------------------------------
   Helper: create / fix one index only when it differs from the definition.
   @Keys     = key columns in order, comma separated, no spaces
   @Includes = included columns, ALPHABETICAL, comma separated, no spaces ('' = none)
   --------------------------------------------------------------------- */
IF OBJECT_ID('dbo.uSP_Recon_EnsureIndex', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_Recon_EnsureIndex AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_Recon_EnsureIndex
    @Table    SYSNAME,
    @Index    SYSNAME,
    @Keys     NVARCHAR(1000),
    @Includes NVARCHAR(1000) = N''
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @obj INT = OBJECT_ID(N'dbo.' + @Table), @idx INT,
            @curKeys NVARCHAR(1000), @curInc NVARCHAR(1000), @sql NVARCHAR(MAX);

    SELECT @idx = index_id FROM sys.indexes WHERE object_id = @obj AND name = @Index;

    IF @idx IS NOT NULL
    BEGIN
        SELECT @curKeys = STUFF((SELECT ',' + c.name
                                 FROM sys.index_columns ic
                                 JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                                 WHERE ic.object_id = @obj AND ic.index_id = @idx AND ic.is_included_column = 0
                                 ORDER BY ic.key_ordinal FOR XML PATH('')), 1, 1, ''),
               @curInc  = ISNULL(STUFF((SELECT ',' + c.name
                                 FROM sys.index_columns ic
                                 JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
                                 WHERE ic.object_id = @obj AND ic.index_id = @idx AND ic.is_included_column = 1
                                 ORDER BY c.name FOR XML PATH('')), 1, 1, ''), '');

        IF UPPER(@curKeys) = UPPER(@Keys) AND UPPER(@curInc) = UPPER(@Includes)
            RETURN;   -- already correct: nothing to do
    END

    SET @sql = N'CREATE NONCLUSTERED INDEX ' + QUOTENAME(@Index) + N' ON dbo.' + QUOTENAME(@Table)
             + N' (' + @Keys + N')'
             + CASE WHEN @Includes = N'' THEN N'' ELSE N' INCLUDE (' + @Includes + N')' END
             + N' WITH (SORT_IN_TEMPDB = ON'
             + CASE WHEN @idx IS NOT NULL THEN N', DROP_EXISTING = ON' ELSE N'' END + N');';

    RAISERROR('Index %s.%s: creating / fixing definition', 0, 1, @Table, @Index) WITH NOWAIT;
    EXEC sys.sp_executesql @sql;
END
GO

/* ---------------------------------------------------------------------
   The daily procedure
   --------------------------------------------------------------------- */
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
          AND RS.Client NOT IN (SELECT ClientID FROM dbo.Recon_Clients WHERE ClientName LIKE 'SSM%' AND ClientID IS NOT NULL);

        UPDATE RR SET RStatusID = 0
        FROM dbo.Recon_Results RR JOIN dbo.Recon_Store RS ON RS.ID = RR.RSID
        WHERE RR.ReconTypeId = 5 AND RR.RStatusID = 9
          AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WHERE t.RBID = RR.ID)
          AND (   RS.Client IN (SELECT ClientID FROM dbo.Recon_Clients WHERE IntervalOnNewFileArrival <= 2)
               OR RS.Client IN ('MCMCHB', 'MCMCPB')
               OR RS.Client IN (SELECT ClientID FROM dbo.Recon_Clients WHERE ClientName LIKE 'SSM%'));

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

/* ---------- Run once NOW to put IDX_2's included columns back ---------- */
-- EXEC dbo.uSP_Recon_EnsureIndex 'Recon_Store', 'IDX_2', 'SystemID,Client,RowStatus', 'AccountNumber,Balance,ReconDataID,ReconFileId,RowInsertDate,RowUpdateDate';

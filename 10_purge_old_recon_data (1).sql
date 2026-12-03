/* =====================================================================
   10 - Purge old recon data (Recon_Results + Recon_Store)
   Database : DBK_Recon  (SQL Server 2016 RTM compatible)

   DEFAULT = DRY RUN: builds the lists and shows counts. Deletes nothing.

   What is purged:
   - Files (DataImportRun) that ended before @Cutoff, EXCEPT any file that
     is still the latest file of some client (Client + SystemID) in
     Recon_Store. Every client keeps its latest file, whatever its date.
   - Results of those files, EXCEPT results that have a Recon_Task.
   - Store rows of those files, EXCEPT rows a kept result still points to.
   - Optional (@IncludeOrphanResults = 1): results whose ReconFileId has no
     DataImportRun row AND whose client row (RSID) no longer exists
     (about 4M on 2026-12-03). The dashboard already ignores them.
     Orphans that still point to a live Recon_Store row are KEPT.
   NOT touched: Recon_SysRecord, Recon_Task, ReconSummary_Pivot (the next
   summary run drops rows of purged files by itself).

   To actually delete:
   1. Get approval (Madan) and check the data-retention rule for client
      recon files.
   2. DBA takes a full COPY_ONLY backup, and confirms transaction log
      backups will run during the purge (FULL recovery: millions of
      deleted rows = many GB of log).
   3. Run off-hours. Set @DryRun = 0 and @BackupConfirmed = 1.
   The purge takes the recon job's lock, so scheduled runs skip while it
   works. It deletes 4,000 rows per transaction (below lock escalation),
   so the app keeps working, and it is safe to stop at any time: just run
   it again later, it rebuilds the lists from what is left.
   ===================================================================== */
USE DBK_Recon;
GO

SET NOCOUNT ON;

DECLARE @Cutoff               DATE = '2026-11-01';  -- keep files from this date on
DECLARE @DryRun               BIT  = 1;             -- 1 = counts only
DECLARE @BackupConfirmed      BIT  = 0;             -- 1 = DBA confirmed a fresh full backup
DECLARE @IncludeOrphanResults BIT  = 0;             -- 1 = also delete results with no file
DECLARE @BatchSize            INT  = 4000;

/* ---------- 1. Files to purge ---------- */
RAISERROR('1. Finding latest file per client...', 0, 1) WITH NOWAIT;

DROP TABLE IF EXISTS #LatestFile;
SELECT Client, SystemID, MAX(ReconFileId) AS LatestFileId
INTO   #LatestFile
FROM   dbo.Recon_Store WITH (NOLOCK)
WHERE  ReconFileId IS NOT NULL
GROUP BY Client, SystemID;

DROP TABLE IF EXISTS #PurgeFiles;
SELECT dir.DataRunID AS FileId, dir.TimeEnded
INTO   #PurgeFiles
FROM   dbo.DataImportRun dir WITH (NOLOCK)
WHERE  dir.TimeEnded < @Cutoff
  AND  NOT EXISTS (SELECT 1 FROM #LatestFile lf WHERE lf.LatestFileId = dir.DataRunID);

CREATE CLUSTERED INDEX CX_PF ON #PurgeFiles (FileId);

/* ---------- 2. Results to delete ---------- */
RAISERROR('2. Listing results to delete...', 0, 1) WITH NOWAIT;

DROP TABLE IF EXISTS #DelResults;
CREATE TABLE #DelResults (ID NUMERIC(18,0) NOT NULL PRIMARY KEY, Reason TINYINT NOT NULL);  -- 1 old file, 2 no file

INSERT INTO #DelResults (ID, Reason)
SELECT rr.ID, 1
FROM   dbo.Recon_Results rr WITH (NOLOCK)
JOIN   #PurgeFiles pf ON pf.FileId = rr.ReconFileId
WHERE  NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID);

IF @IncludeOrphanResults = 1
    INSERT INTO #DelResults (ID, Reason)
    SELECT rr.ID, 2
    FROM   dbo.Recon_Results rr WITH (NOLOCK)
    WHERE  NOT EXISTS (SELECT 1 FROM dbo.DataImportRun dir WITH (NOLOCK) WHERE dir.DataRunID = rr.ReconFileId)
      AND  NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID)
      AND  NOT EXISTS (SELECT 1 FROM #DelResults d WHERE d.ID = rr.ID)
      -- keep orphans that still point to a live client row (about 183K on 2026-12-03)
      AND  (rr.RSID IS NULL
            OR NOT EXISTS (SELECT 1 FROM dbo.Recon_Store st WITH (NOLOCK) WHERE st.ID = rr.RSID));

/* ---------- 3. Store rows to delete (no kept result may point to them) ---------- */
RAISERROR('3. Listing store rows to delete...', 0, 1) WITH NOWAIT;

DROP TABLE IF EXISTS #DelStore;
CREATE TABLE #DelStore (ID NUMERIC(18,0) NOT NULL PRIMARY KEY);

INSERT INTO #DelStore (ID)
SELECT st.ID
FROM   dbo.Recon_Store st WITH (NOLOCK)
JOIN   #PurgeFiles pf ON pf.FileId = st.ReconFileId
WHERE  NOT EXISTS (SELECT 1
                   FROM dbo.Recon_Results rr WITH (NOLOCK)
                   WHERE rr.RSID = st.ID
                     AND NOT EXISTS (SELECT 1 FROM #DelResults d WHERE d.ID = rr.ID));

/* ---------- 4. Report (always shown) ---------- */
SELECT 'Files to purge' AS item, COUNT(*) AS files, MIN(TimeEnded) AS oldest_file, MAX(TimeEnded) AS newest_file
FROM #PurgeFiles;

SELECT (SELECT COUNT(*) FROM #DelResults)            AS results_to_delete,
       (SELECT COUNT(*) FROM dbo.Recon_Results WITH (NOLOCK)) AS results_total,
       (SELECT COUNT(*) FROM #DelStore)              AS store_rows_to_delete,
       (SELECT COUNT(*) FROM dbo.Recon_Store WITH (NOLOCK))   AS store_rows_total;

SELECT d.Reason, rr.ReconTypeId, rr.RStatusID, COUNT(*) AS results
FROM #DelResults d
JOIN dbo.Recon_Results rr WITH (NOLOCK) ON rr.ID = d.ID
GROUP BY d.Reason, rr.ReconTypeId, rr.RStatusID
ORDER BY d.Reason, rr.ReconTypeId, rr.RStatusID;

SELECT COUNT(*) AS results_kept_because_of_tasks
FROM dbo.Recon_Results rr WITH (NOLOCK)
JOIN #PurgeFiles pf ON pf.FileId = rr.ReconFileId
WHERE EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID);

SELECT COUNT(*) AS clients_whose_latest_file_is_before_cutoff_kept
FROM #LatestFile lf
JOIN dbo.DataImportRun dir WITH (NOLOCK) ON dir.DataRunID = lf.LatestFileId
WHERE dir.TimeEnded < @Cutoff;

/* Anything else that points at these tables? Review before deleting. */
SELECT 'Foreign key' AS kind, fk.name, OBJECT_NAME(fk.parent_object_id) AS other_table, OBJECT_NAME(fk.referenced_object_id) AS recon_table
FROM sys.foreign_keys fk
WHERE fk.referenced_object_id IN (OBJECT_ID('dbo.Recon_Results'), OBJECT_ID('dbo.Recon_Store'))
UNION ALL
SELECT 'Column that may reference results/store', c.name, t.name, NULL
FROM sys.columns c
JOIN sys.tables t ON t.object_id = c.object_id
WHERE c.name IN ('RBID', 'RSID', 'R_ID', 'ReconResultId', 'ReconResultsId', 'ResultId')
  AND t.name NOT IN ('Recon_Results', 'Recon_Task');

/* Triggers on these tables: a DELETE trigger would write one extra row
   (e.g. into Recon_Results_Logs, 228M rows) for every row purged. */
SELECT OBJECT_NAME(tr.parent_id) AS on_table, tr.name AS trigger_name, tr.is_disabled,
       te.type_desc AS fires_on
FROM sys.triggers tr
JOIN sys.trigger_events te ON te.object_id = tr.object_id
WHERE tr.parent_id IN (OBJECT_ID('dbo.Recon_Results'), OBJECT_ID('dbo.Recon_Store'));

IF @DryRun = 1
BEGIN
    RAISERROR('DRY RUN: nothing was deleted. Review the numbers above.', 0, 1) WITH NOWAIT;
    RETURN;
END

IF @BackupConfirmed = 0
BEGIN
    RAISERROR('Set @BackupConfirmed = 1 only after the DBA confirms a fresh full backup. Nothing was deleted.', 16, 1);
    RETURN;
END

/* ---------- 5. Delete in batches ---------- */
DECLARE @LockResult INT;
EXEC @LockResult = sp_getapplock
     @Resource = 'Recon_uSP_RULES', @LockMode = 'Exclusive',
     @LockOwner = 'Session', @LockTimeout = 0;

IF @LockResult < 0
BEGIN
    RAISERROR('The recon job is running. Wait for it to finish (or stop it), then run again. Nothing was deleted.', 16, 1);
    RETURN;
END

SET DEADLOCK_PRIORITY LOW;

DECLARE @last NUMERIC(18,0), @n INT, @done BIGINT, @msg NVARCHAR(300);

DROP TABLE IF EXISTS #b;
CREATE TABLE #b (ID NUMERIC(18,0) NOT NULL PRIMARY KEY);

BEGIN TRY
    /* 5a. Results first */
    SELECT @last = 0, @done = 0;
    WHILE 1 = 1
    BEGIN
        TRUNCATE TABLE #b;
        INSERT INTO #b (ID) SELECT TOP (@BatchSize) ID FROM #DelResults WHERE ID > @last ORDER BY ID;
        SET @n = @@ROWCOUNT;
        IF @n = 0 BREAK;
        SELECT @last = MAX(ID) FROM #b;

        DELETE r
        FROM dbo.Recon_Results r
        JOIN #b ON #b.ID = r.ID
        WHERE NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WHERE t.RBID = r.ID);   -- task added meanwhile
        SET @done += @@ROWCOUNT;

        IF @done % 200000 < @BatchSize
        BEGIN
            SET @msg = CONCAT('Recon_Results deleted so far: ', @done, '  at ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END
        WAITFOR DELAY '00:00:00.200';
    END
    SET @msg = CONCAT('Recon_Results done: ', @done, ' rows deleted.');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;

    /* 5b. Then store rows */
    SELECT @last = 0, @done = 0;
    WHILE 1 = 1
    BEGIN
        TRUNCATE TABLE #b;
        INSERT INTO #b (ID) SELECT TOP (@BatchSize) ID FROM #DelStore WHERE ID > @last ORDER BY ID;
        SET @n = @@ROWCOUNT;
        IF @n = 0 BREAK;
        SELECT @last = MAX(ID) FROM #b;

        DELETE s
        FROM dbo.Recon_Store s
        JOIN #b ON #b.ID = s.ID;
        SET @done += @@ROWCOUNT;

        IF @done % 200000 < @BatchSize
        BEGIN
            SET @msg = CONCAT('Recon_Store deleted so far: ', @done, '  at ', CONVERT(VARCHAR(19), SYSDATETIME(), 120));
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END
        WAITFOR DELAY '00:00:00.200';
    END
    SET @msg = CONCAT('Recon_Store done: ', @done, ' rows deleted.');
    RAISERROR(@msg, 0, 1) WITH NOWAIT;

    /* 5c. Fresh statistics so the next runs plan for the smaller tables */
    RAISERROR('Updating statistics...', 0, 1) WITH NOWAIT;
    UPDATE STATISTICS dbo.Recon_Results;
    UPDATE STATISTICS dbo.Recon_Store;
END TRY
BEGIN CATCH
    EXEC sp_releaseapplock @Resource = 'Recon_uSP_RULES', @LockOwner = 'Session';
    THROW;
END CATCH

EXEC sp_releaseapplock @Resource = 'Recon_uSP_RULES', @LockOwner = 'Session';
RAISERROR('Purge finished. Run the summary (v3) once to refresh the dashboard.', 0, 1) WITH NOWAIT;

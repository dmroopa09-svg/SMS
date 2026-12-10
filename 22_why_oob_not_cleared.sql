/* =====================================================================
   22 - Why is an Out of Balance item still showing after the account balanced?
   Database : DBK_Recon (KDCSQL06)    READ ONLY - changes nothing.
   Put the account in @Acct. Keep the output in-house (it shows account data).

   An Out of Balance result (ReconTypeId 2) is closed (RStatusID 7) by
   uSP_UpdateStatusClosed_OnResolving_v2 during the rules job when one of these is true:
     A. Recon_Store.Balance = Recon_SysRecord.Balance          (file balance = Artiva balance now)
     B. SysRecord.LastTransactionDate > the file's insert DATE  (a transaction on a LATER day)
     C. Artiva status is closed
   and it is SKIPPED when the result has a row in Recon_Task (someone is working it).
   Artiva changes only count once they reach Recon_SysRecord (refresh / change capture),
   and only after the next rules run.
   ===================================================================== */
USE DBK_Recon;
GO
DECLARE @Acct VARCHAR(50) = 'PUT-ACCOUNT-HERE';

/* 1. The account in the client file(s) and in Artiva (snapshot), and their results */
SELECT r.ID AS ResultId, r.ReconTypeId, r.RStatusID, r.VarianceAmt, r.ModifiedDate AS ResultModified,
       s.Client, s.ReconFileId, s.Balance AS HostBalance, s.RowInsertDate AS FileLoaded,
       sr.Balance AS ArtivaBalanceInSnapshot, sr.ModifiedDate AS SnapshotUpdated,
       sr.Status, sr.SEQ1Status, sr.LastTransactionDate, sr.LastTransactionAmount,
       CASE WHEN EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = r.ID) THEN 'YES - auto-close skipped' ELSE 'no' END AS HasTask,
       CASE WHEN s.Balance = sr.Balance THEN 'A: equal -> should close on next rules run'
            ELSE 'A: still differs by ' + CONVERT(VARCHAR(30), s.Balance - sr.Balance) END AS BalanceRule
FROM dbo.Recon_Results r WITH (NOLOCK)
JOIN dbo.Recon_Store s       WITH (NOLOCK) ON s.ID = r.RSID
LEFT JOIN dbo.Recon_SysRecord sr WITH (NOLOCK) ON sr.ID = r.RSYSID
WHERE s.AccountNumber = @Acct
ORDER BY r.ID DESC;

/* 2. Did a later file arrive for this account? (newest first) */
SELECT TOP 5 s.ID, s.Client, s.ReconFileId, s.Balance AS HostBalance, s.RowInsertDate
FROM dbo.Recon_Store s WITH (NOLOCK)
WHERE s.AccountNumber = @Acct
ORDER BY s.ReconFileId DESC;
GO

/* 3. Is the rules job running and succeeding? (last 10 steps) */
SELECT TOP 10 StartTime, EndTime, DurationSec, StepName, Status, ErrorMessage
FROM dbo.Recon_JobLog WITH (NOLOCK)
ORDER BY Id DESC;

/* 4. When did the Artiva snapshot last change at all? (is the refresh / change capture moving?) */
SELECT MAX(ModifiedDate) AS LastSnapshotChange FROM dbo.Recon_SysRecord WITH (NOLOCK);

/* 5. Refresh package runs today (stuck runs were the problem last time - script 07) */
SELECT TOP 5 e.execution_id, e.start_time, e.end_time,
       CASE e.status WHEN 2 THEN 'Running' WHEN 4 THEN 'Failed' WHEN 7 THEN 'Succeeded' WHEN 3 THEN 'Canceled' ELSE CAST(e.status AS VARCHAR(5)) END AS Status
FROM SSISDB.catalog.executions e
WHERE e.package_name = 'DBK_Recon_Refresh.dtsx'
ORDER BY e.execution_id DESC;

/* 6. How often the rules job is scheduled */
SELECT j.name AS JobName, s.name AS ScheduleName, s.freq_subday_type, s.freq_subday_interval, j.enabled
FROM msdb.dbo.sysjobs j
JOIN msdb.dbo.sysjobschedules js ON js.job_id = j.job_id
JOIN msdb.dbo.sysschedules s ON s.schedule_id = js.schedule_id
WHERE j.name LIKE '%Recon%';
-- freq_subday_type 4 = every N minutes, 8 = every N hours (N = freq_subday_interval)
GO

/* Put the 652 tasks (cancelled again by the previous fix) back to the status they had
   BEFORE they were cancelled, with their original completed date where they were Completed.
   Checks run first; if anything doesn't match, nothing is changed. */
SET XACT_ABORT ON;
DECLARE @FixedBy INT = 2;      -- your UserId

DROP TABLE IF EXISTS #ids, #plan;

-- The 652: in Anif's 11:16 batch and currently Cancelled
SELECT DISTINCT h.TaskId INTO #ids
FROM dbo.TaskHistories h WITH (NOLOCK)
JOIN dbo.Tasks t WITH (NOLOCK) ON t.TaskId = h.TaskId AND t.Status = 'Cancelled'
WHERE h.ChangedByUserId = 151 AND h.Action = 'StatusChanged'
  AND h.OldValue = 'Cancelled' AND h.NewValue = 'Completed'
  AND h.ChangedDate >= '2026-11-30 11:16' AND h.ChangedDate < '2026-11-30 11:17';
CREATE CLUSTERED INDEX IX_ids ON #ids (TaskId);

-- Status before its last cancellation, and (if that was Completed) when it was completed
SELECT i.TaskId,
       lc.OldValue AS NewStatus,
       CASE WHEN lc.OldValue = 'Completed' THEN cp.ChangedDate END AS NewCompletedDate
INTO #plan
FROM #ids i
OUTER APPLY (SELECT TOP 1 h.OldValue, h.ChangedDate
             FROM dbo.TaskHistories h WITH (NOLOCK)
             WHERE h.TaskId = i.TaskId AND h.Action = 'StatusChanged' AND h.NewValue = 'Cancelled'
               AND h.ChangedDate < '2026-11-30 11:16'
             ORDER BY h.ChangedDate DESC) lc
OUTER APPLY (SELECT TOP 1 h.ChangedDate
             FROM dbo.TaskHistories h WITH (NOLOCK)
             WHERE h.TaskId = i.TaskId AND h.Action = 'StatusChanged' AND h.NewValue = 'Completed'
               AND h.ChangedDate < lc.ChangedDate
             ORDER BY h.ChangedDate DESC) cp;

-- Preview + checks (expected: Completed 320, OnHold 256, Pending 74, InProgress 2 = 652)
SELECT NewStatus, COUNT(*) AS Tasks,
       SUM(CASE WHEN NewStatus = 'Completed' AND NewCompletedDate IS NULL THEN 1 ELSE 0 END) AS CompletedWithoutDate
FROM #plan GROUP BY NewStatus;

IF (SELECT COUNT(*) FROM #plan) <> 652
   OR EXISTS (SELECT 1 FROM #plan WHERE NewStatus IS NULL)
   OR EXISTS (SELECT 1 FROM #plan WHERE NewStatus = 'Completed' AND NewCompletedDate IS NULL)
   OR (SELECT COUNT(*) FROM #plan WHERE NewStatus = 'Completed')  <> 320
   OR (SELECT COUNT(*) FROM #plan WHERE NewStatus = 'OnHold')     <> 256
   OR (SELECT COUNT(*) FROM #plan WHERE NewStatus = 'Pending')    <> 74
   OR (SELECT COUNT(*) FROM #plan WHERE NewStatus = 'InProgress') <> 2
    THROW 50000, 'Counts do not match - nothing changed. Send a screenshot of the preview.', 1;

BEGIN TRAN;

SELECT t.* INTO dbo.Tasks_Backup_20261201_Anif_2
FROM dbo.Tasks t JOIN #plan p ON p.TaskId = t.TaskId;

UPDATE t SET t.Status = p.NewStatus, t.CompletedDate = p.NewCompletedDate
FROM dbo.Tasks t JOIN #plan p ON p.TaskId = t.TaskId;

INSERT dbo.TaskHistories (TaskId, Action, OldValue, NewValue, ChangedByUserId, ChangedDate, Comment)
SELECT TaskId, 'StatusChanged', 'Cancelled', NewStatus, @FixedBy, SYSDATETIME(),
       'Restored status from before cancellation, as requested by supervisor (Anif) after bulk change on 2026-11-30 11:16'
FROM #plan;

COMMIT;

SELECT NewStatus, COUNT(*) AS Restored FROM #plan GROUP BY NewStatus;
SELECT @@TRANCOUNT AS OpenTransactions;   -- should be 0

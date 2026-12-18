/* Fix login/logout times in UserDailyAttendance from real activity, for ALL users.

   Problem: until 17 Dec an open browser tab created the day's attendance row at midnight,
   so "Login" showed 00:00 and Logout was often empty.

   Real activity per user / process / work day =
     - every task action they made (TaskHistories.ChangedByUserId: status change, update, ...)
     - breaks they took themselves (start / end), and "Sign-off for the day" (= their real logout)

   What it changes (only days BEFORE today, and only from the day tracking went live):
     1. Login = 00:00-00:04 (the midnight artefact)  -> first real activity that day
     2. Logout empty, or earlier than their last activity -> last activity that day
     3. Day with activity but no attendance row        -> new row with first / last activity
   Days that already look real are left alone.

   Run once with @Apply = 0 (preview only). If the numbers look right, set @Apply = 1 and run again:
   it backs up every row it touches and commits by itself. */
SET XACT_ABORT ON;
SET NOCOUNT ON;
DECLARE @Apply  BIT = 0;
DECLARE @Server SYSNAME = 'Central Standard Time';      -- clock the app server writes Tasks/TaskHistories with

DECLARE @FromDate DATE = (SELECT MIN(WorkDate) FROM dbo.UserDailyAttendance WITH (NOLOCK));
DECLARE @ToDate   DATE = DATEADD(DAY, -1, CAST(SYSDATETIMEOFFSET() AT TIME ZONE @Server AS DATE));  -- up to yesterday
DECLARE @FromServer DATETIME2 = DATEADD(DAY, -1, CAST(@FromDate AS DATETIME2));

SELECT @FromDate AS FromWorkDate, @ToDate AS ToWorkDate;

DROP TABLE IF EXISTS #tz, #ev, #act, #plan;

-- Each process's time zone (default: server zone)
SELECT p.ProcessId, ISNULL(NULLIF(s.TimeZoneId, ''), @Server) AS Tz
INTO #tz
FROM dbo.Processes p WITH (NOLOCK)
LEFT JOIN dbo.ProcessWorkSettings s WITH (NOLOCK) ON s.ProcessId = p.ProcessId;

-- 1) Activity events on the server clock
CREATE TABLE #ev (UserId INT NOT NULL, ProcessId INT NOT NULL, At DATETIME2 NOT NULL);

INSERT #ev (UserId, ProcessId, At)
SELECT h.ChangedByUserId, t.ProcessId, h.ChangedDate
FROM dbo.TaskHistories h WITH (NOLOCK)
JOIN dbo.Tasks t WITH (NOLOCK) ON t.TaskId = h.TaskId
WHERE h.ChangedDate >= @FromServer AND h.ChangedByUserId IS NOT NULL;

INSERT #ev (UserId, ProcessId, At)            -- break start (any reason they picked; not auto-started idle rows)
SELECT b.UserId, b.ProcessId, b.StartTime
FROM dbo.UserBreakLogs b WITH (NOLOCK)
JOIN dbo.ReasonMaster r WITH (NOLOCK) ON r.ReasonId = b.ReasonId
WHERE b.StartTime >= @FromServer AND r.ReasonType = 1;

INSERT #ev (UserId, ProcessId, At)            -- break end = back at work (not sign-off: that ends next day)
SELECT b.UserId, b.ProcessId, b.EndTime
FROM dbo.UserBreakLogs b WITH (NOLOCK)
JOIN dbo.ReasonMaster r WITH (NOLOCK) ON r.ReasonId = b.ReasonId
WHERE b.EndTime >= @FromServer AND r.ReasonType = 1 AND LOWER(ISNULL(r.ReasonCode, '')) <> 'signoff';

-- 2) Per user / process / work day, in the process time zone (like UserDailyAttendance)
SELECT e.UserId, e.ProcessId,
       CAST(x.LocalAt AS DATE) AS WorkDate,
       MIN(x.LocalAt) AS FirstAct,
       MAX(x.LocalAt) AS LastAct
INTO #act
FROM #ev e
JOIN #tz z ON z.ProcessId = e.ProcessId
CROSS APPLY (SELECT CAST((e.At AT TIME ZONE @Server) AT TIME ZONE z.Tz AS DATETIME2) AS LocalAt) x
GROUP BY e.UserId, e.ProcessId, CAST(x.LocalAt AS DATE);

DELETE FROM #act WHERE WorkDate < @FromDate OR WorkDate > @ToDate;
CREATE CLUSTERED INDEX IX_act ON #act (UserId, ProcessId, WorkDate);

-- 3) Plan
SELECT a.Id AS AttendanceId, x.UserId, x.ProcessId, x.WorkDate,
       a.FirstLoginAt AS OldLogin, a.LastLogoutAt AS OldLogout,
       CASE WHEN a.Id IS NULL THEN x.FirstAct
            WHEN CAST(a.FirstLoginAt AS TIME) < '00:05' AND x.FirstAct > a.FirstLoginAt THEN x.FirstAct
            ELSE a.FirstLoginAt END AS NewLogin,
       CASE WHEN a.Id IS NULL THEN x.LastAct
            WHEN a.LastLogoutAt IS NULL OR a.LastLogoutAt < x.LastAct THEN x.LastAct
            ELSE a.LastLogoutAt END AS NewLogout
INTO #plan
FROM #act x
LEFT JOIN dbo.UserDailyAttendance a WITH (NOLOCK)
       ON a.UserId = x.UserId AND a.ProcessId = x.ProcessId AND a.WorkDate = x.WorkDate;

DELETE FROM #plan
WHERE AttendanceId IS NOT NULL
  AND NewLogin = OldLogin
  AND ISNULL(NewLogout, '1900-01-01') = ISNULL(OldLogout, '1900-01-01');

-- PREVIEW
SELECT CASE WHEN AttendanceId IS NULL THEN 'New row' 
            WHEN NewLogin <> OldLogin THEN 'Login fixed'
            ELSE 'Logout fixed only' END AS Change,
       COUNT(*) AS Days, COUNT(DISTINCT UserId) AS Users
FROM #plan
GROUP BY CASE WHEN AttendanceId IS NULL THEN 'New row' 
              WHEN NewLogin <> OldLogin THEN 'Login fixed'
              ELSE 'Logout fixed only' END;

SELECT TOP 200 u.Username, p.WorkDate, p.ProcessId,
       CONVERT(VARCHAR(5), p.OldLogin, 108)  AS OldLogin,  CONVERT(VARCHAR(5), p.NewLogin, 108)  AS NewLogin,
       CONVERT(VARCHAR(5), p.OldLogout, 108) AS OldLogout, CONVERT(VARCHAR(5), p.NewLogout, 108) AS NewLogout
FROM #plan p LEFT JOIN dbo.Users u WITH (NOLOCK) ON u.UserId = p.UserId
ORDER BY u.Username, p.WorkDate;

IF @Apply = 1
BEGIN
    BEGIN TRAN;

    DECLARE @bk NVARCHAR(200) = N'dbo.UserDailyAttendance_Backup_' + FORMAT(SYSDATETIME(), 'yyyyMMdd_HHmm');
    IF OBJECT_ID(@bk) IS NULL
        EXEC (N'SELECT a.* INTO ' + @bk + N' FROM dbo.UserDailyAttendance a
                WHERE a.Id IN (SELECT AttendanceId FROM #plan WHERE AttendanceId IS NOT NULL)');

    UPDATE a SET a.FirstLoginAt = p.NewLogin, a.LastLogoutAt = p.NewLogout
    FROM dbo.UserDailyAttendance a JOIN #plan p ON p.AttendanceId = a.Id;

    INSERT dbo.UserDailyAttendance (UserId, ProcessId, WorkDate, FirstLoginAt, LastLogoutAt)
    SELECT p.UserId, p.ProcessId, p.WorkDate, p.NewLogin, p.NewLogout
    FROM #plan p
    WHERE p.AttendanceId IS NULL
      AND NOT EXISTS (SELECT 1 FROM dbo.UserDailyAttendance a
                      WHERE a.UserId = p.UserId AND a.ProcessId = p.ProcessId AND a.WorkDate = p.WorkDate);

    COMMIT;
    SELECT 'Applied' AS Result, (SELECT COUNT(*) FROM #plan) AS DaysChanged, @bk AS BackupTable;
END
ELSE
    SELECT 'Preview only - set @Apply = 1 to save' AS Result;

SELECT @@TRANCOUNT AS OpenTransactions;   -- 0

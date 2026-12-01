/* =====================================================================================
   PROCESS UTILIZATION - who is assigned vs. who is actually working, per process
   Read-only (NOLOCK, temp tables only). Safe to run any time.

   "Assigned" = active users in UserProcessPermissions for the process (agents only,
                i.e. not superadmin / manager / supervisor roles)
   "Logged in" = had a UserDailyAttendance row that day (only exists since presence went live)
   "Working"   = completed at least 1 task that day in that process
   ===================================================================================== */
SET NOCOUNT ON;

DECLARE @From      DATE = '2026-11-01';   -- first day
DECLARE @To        DATE = '2026-11-30';   -- last day (inclusive)
DECLARE @ProcessId INT  = NULL;           -- NULL = all processes, or a single ProcessId
DECLARE @SkipWeekends BIT = 1;            -- 1 = leave Sat/Sun out of daily averages

DROP TABLE IF EXISTS #proc, #assigned, #days, #completed, #loggedIn, #daily;

-- Processes in scope
SELECT p.ProcessId, p.ProcessName
INTO #proc
FROM dbo.Processes p WITH (NOLOCK)
WHERE @ProcessId IS NULL OR p.ProcessId = @ProcessId;

-- Agents assigned to each process (active users, excluding admin/manager/supervisor roles)
SELECT DISTINCT upp.ProcessId, u.UserId, u.Username,
       LTRIM(RTRIM(ISNULL(u.FirstName, '') + ' ' + ISNULL(u.LastName, ''))) AS FullName
INTO #assigned
FROM dbo.UserProcessPermissions upp WITH (NOLOCK)
JOIN dbo.Users u WITH (NOLOCK) ON u.UserId = upp.UserId
JOIN #proc p ON p.ProcessId = upp.ProcessId
WHERE u.Status = 'Active'
  AND u.RoleId NOT IN (1, 2, 6);          -- 1 = superadmin, 2 = manager, 6 = supervisor (adjust if needed)

-- Calendar
;WITH d AS (
    SELECT @From AS WorkDate
    UNION ALL SELECT DATEADD(DAY, 1, WorkDate) FROM d WHERE WorkDate < @To
)
SELECT WorkDate,
       CASE WHEN DATENAME(WEEKDAY, WorkDate) IN ('Saturday', 'Sunday') THEN 1 ELSE 0 END AS IsWeekend
INTO #days FROM d
OPTION (MAXRECURSION 400);

-- Tasks completed per user per day per process
SELECT t.ProcessId, t.AssignedUserId AS UserId, CAST(t.CompletedDate AS date) AS WorkDate, COUNT(*) AS Completed
INTO #completed
FROM dbo.Tasks t WITH (NOLOCK)
JOIN #proc p ON p.ProcessId = t.ProcessId
WHERE t.Status = 'Completed'
  AND t.CompletedDate >= @From AND t.CompletedDate < DATEADD(DAY, 1, @To)
  AND t.AssignedUserId IS NOT NULL
GROUP BY t.ProcessId, t.AssignedUserId, CAST(t.CompletedDate AS date);

-- Logged in per user per day per process (from presence tracking)
SELECT a.ProcessId, a.UserId, a.WorkDate
INTO #loggedIn
FROM dbo.UserDailyAttendance a WITH (NOLOCK)
JOIN #proc p ON p.ProcessId = a.ProcessId
WHERE a.WorkDate BETWEEN @From AND @To;

-- Per process per day
SELECT p.ProcessId, p.ProcessName, d.WorkDate, d.IsWeekend,
       (SELECT COUNT(*) FROM #assigned a WHERE a.ProcessId = p.ProcessId) AS AssignedAgents,
       (SELECT COUNT(DISTINCT l.UserId) FROM #loggedIn l
         WHERE l.ProcessId = p.ProcessId AND l.WorkDate = d.WorkDate) AS LoggedIn,
       (SELECT COUNT(DISTINCT c.UserId) FROM #completed c
         WHERE c.ProcessId = p.ProcessId AND c.WorkDate = d.WorkDate) AS Working,
       (SELECT ISNULL(SUM(c.Completed), 0) FROM #completed c
         WHERE c.ProcessId = p.ProcessId AND c.WorkDate = d.WorkDate) AS TasksCompleted
INTO #daily
FROM #proc p CROSS JOIN #days d;


/* -------------------------------------------------------------------------------------
   1. SUMMARY PER PROCESS - lowest utilization first (these are the ones to question)
   ------------------------------------------------------------------------------------- */
SELECT x.ProcessName,
       x.AssignedAgents,
       x.AvgWorkingPerDay,
       CAST(CASE WHEN x.AssignedAgents = 0 THEN 0
                 ELSE 100.0 * x.AvgWorkingPerDay / x.AssignedAgents END AS DECIMAL(5,1)) AS [Utilization %],
       x.AgentsWhoWorkedAtLeastOnce,
       x.AssignedAgents - x.AgentsWhoWorkedAtLeastOnce AS AgentsWhoNeverWorked,
       x.TasksCompleted,
       CAST(CASE WHEN x.PersonDays = 0 THEN 0 ELSE 1.0 * x.TasksCompleted / x.PersonDays END AS DECIMAL(8,1)) AS TasksPerAgentDay,
       x.DaysWithAnyWork,
       ISNULL(STUFF((SELECT ', ' + u.Username
                     FROM dbo.UserProcessPermissions upp WITH (NOLOCK)
                     JOIN dbo.Users u WITH (NOLOCK) ON u.UserId = upp.UserId
                     WHERE upp.ProcessId = x.ProcessId AND u.Status = 'Active' AND u.RoleId IN (2, 6)
                     FOR XML PATH('')), 1, 2, ''), '(none)') AS ManagersSupervisors
FROM (
    SELECT dd.ProcessId, dd.ProcessName,
           MAX(dd.AssignedAgents) AS AssignedAgents,
           CAST(AVG(1.0 * dd.Working) AS DECIMAL(6,1)) AS AvgWorkingPerDay,
           SUM(dd.TasksCompleted) AS TasksCompleted,
           SUM(dd.Working) AS PersonDays,
           SUM(CASE WHEN dd.Working > 0 THEN 1 ELSE 0 END) AS DaysWithAnyWork,
           (SELECT COUNT(DISTINCT c.UserId) FROM #completed c
             JOIN #assigned a ON a.ProcessId = c.ProcessId AND a.UserId = c.UserId
             WHERE c.ProcessId = dd.ProcessId) AS AgentsWhoWorkedAtLeastOnce
    FROM #daily dd
    WHERE @SkipWeekends = 0 OR dd.IsWeekend = 0
    GROUP BY dd.ProcessId, dd.ProcessName
) x
WHERE x.AssignedAgents > 0
ORDER BY [Utilization %], x.AssignedAgents DESC;


/* -------------------------------------------------------------------------------------
   2. DATE-WISE PER PROCESS - assigned vs logged in vs working, every day
   ------------------------------------------------------------------------------------- */
SELECT ProcessName, WorkDate, DATENAME(WEEKDAY, WorkDate) AS [Day],
       AssignedAgents, LoggedIn, Working, TasksCompleted,
       CAST(CASE WHEN AssignedAgents = 0 THEN 0 ELSE 100.0 * Working / AssignedAgents END AS DECIMAL(5,1)) AS [Utilization %]
FROM #daily
WHERE AssignedAgents > 0
  AND (@SkipWeekends = 0 OR IsWeekend = 0)
ORDER BY ProcessName, WorkDate;


/* -------------------------------------------------------------------------------------
   3. ASSIGNED AGENTS WITH NO / LOW WORK IN THE RANGE - names to discuss with supervisors
   ------------------------------------------------------------------------------------- */
SELECT p.ProcessName, a.Username, a.FullName,
       ISNULL(c.DaysWorked, 0) AS DaysWorked,
       ISNULL(c.TasksCompleted, 0) AS TasksCompleted,
       c.LastWorkedOn,
       ISNULL(l.DaysLoggedIn, 0) AS DaysLoggedIn,
       CASE WHEN ISNULL(c.DaysWorked, 0) = 0 THEN 'No work in range'
            WHEN c.DaysWorked <= 3 THEN 'Worked 3 days or fewer'
            ELSE 'Low' END AS Flag
FROM #assigned a
JOIN #proc p ON p.ProcessId = a.ProcessId
LEFT JOIN (SELECT ProcessId, UserId, COUNT(DISTINCT WorkDate) AS DaysWorked,
                  SUM(Completed) AS TasksCompleted, MAX(WorkDate) AS LastWorkedOn
           FROM #completed GROUP BY ProcessId, UserId) c
       ON c.ProcessId = a.ProcessId AND c.UserId = a.UserId
LEFT JOIN (SELECT ProcessId, UserId, COUNT(DISTINCT WorkDate) AS DaysLoggedIn
           FROM #loggedIn GROUP BY ProcessId, UserId) l
       ON l.ProcessId = a.ProcessId AND l.UserId = a.UserId
WHERE ISNULL(c.DaysWorked, 0) <= 3
ORDER BY p.ProcessName, ISNULL(c.DaysWorked, 0), a.Username;


/* -------------------------------------------------------------------------------------
   4. AGENTS WORKING IN A PROCESS THEY ARE NOT ASSIGNED TO (permissions out of date?)
   ------------------------------------------------------------------------------------- */
SELECT p.ProcessName, u.Username, SUM(c.Completed) AS TasksCompleted,
       COUNT(DISTINCT c.WorkDate) AS DaysWorked, MAX(c.WorkDate) AS LastWorkedOn
FROM #completed c
JOIN #proc p ON p.ProcessId = c.ProcessId
JOIN dbo.Users u WITH (NOLOCK) ON u.UserId = c.UserId
WHERE NOT EXISTS (SELECT 1 FROM #assigned a WHERE a.ProcessId = c.ProcessId AND a.UserId = c.UserId)
  AND u.RoleId NOT IN (1, 2, 6)
GROUP BY p.ProcessName, u.Username
ORDER BY p.ProcessName, TasksCompleted DESC;

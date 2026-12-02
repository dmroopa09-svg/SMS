/* =====================================================================================
   Shift 2:00 PM - 7:00 AM IST for all processes owned by Anif (UserId 151)

   Stored in US Central time, because the app's work day is the Central day:
     2:00 PM IST = 02:30 AM Central   |   7:00 AM IST = 07:30 PM Central   (US winter, CST)
   so the whole shift falls on ONE Central work date (no midnight crossing).

   US daylight saving starts 14 Mar 2027 -> the same IST hours become 03:30 - 20:30 Central.
   Re-run this script then with @StartCentral = '03:30', @EndCentral = '20:30'
   (only if the team keeps fixed IST hours; if they follow US hours, change nothing).
   ===================================================================================== */
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @OwnerUserId   INT     = 151;       -- Anif
DECLARE @StartCentral  TIME(0) = '02:30';   -- 2:00 PM IST
DECLARE @EndCentral    TIME(0) = '19:30';   -- 7:00 AM IST
DECLARE @ModifiedBy    INT     = 2;         -- your UserId

-- 1. PREVIEW: Anif's processes and their current settings (check this list first)
SELECT p.ProcessId, p.ProcessName, p.Status,
       s.TimeZoneId, s.ShiftStartTime, s.ShiftEndTime, s.LoginGraceMin, s.LogoutGraceMin
FROM dbo.Processes p
LEFT JOIN dbo.ProcessWorkSettings s ON s.ProcessId = p.ProcessId
WHERE p.CreatedByUserId = @OwnerUserId
ORDER BY p.ProcessId;

-- 2. APPLY: only shift start/end + time zone change. Grace minutes, approval and idle
--    settings already saved for a process are kept; new rows get the defaults.
MERGE dbo.ProcessWorkSettings AS tgt
USING (SELECT p.ProcessId FROM dbo.Processes p
       WHERE p.CreatedByUserId = @OwnerUserId AND p.Status = 'Active') AS src
   ON tgt.ProcessId = src.ProcessId
WHEN MATCHED THEN
    UPDATE SET TimeZoneId       = 'Central Standard Time',
               ShiftStartTime   = @StartCentral,
               ShiftEndTime     = @EndCentral,
               ModifiedByUserId = @ModifiedBy,
               ModifiedDate     = GETDATE()
WHEN NOT MATCHED THEN
    INSERT (ProcessId, TimeZoneId, ShiftStartTime, ShiftEndTime, ModifiedByUserId)
    VALUES (src.ProcessId, 'Central Standard Time', @StartCentral, @EndCentral, @ModifiedBy);

-- 3. RESULT
SELECT p.ProcessId, p.ProcessName, s.TimeZoneId, s.ShiftStartTime AS StartCentral, s.ShiftEndTime AS EndCentral,
       s.LoginGraceMin, s.LogoutGraceMin, s.ShiftRequiresApproval
FROM dbo.Processes p
JOIN dbo.ProcessWorkSettings s ON s.ProcessId = p.ProcessId
WHERE p.CreatedByUserId = @OwnerUserId
ORDER BY p.ProcessId;

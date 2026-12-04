/* =====================================================================================
   Copy On Base (ProcessId 7) work policy to all of Anif's other active processes.
   Copies: shift & activity settings (ProcessWorkSettings) + every break/inactivity
   reason rule (ProcessReasonPolicy). Runs as one transaction and commits itself.

   !! Shift times: On Base currently has 02:30 PM - 07:30 AM (Central). That is the
      AM/PM swapped: it means 1:00 AM IST -> 7:00 PM IST and crosses midnight.
      2 PM - 7 AM IST is 02:30 AM - 07:30 PM Central. @FixShift = 1 corrects
      On Base AND the copies. Set it to 0 only if Anif really wants what is there now.
   ===================================================================================== */
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @SourceProcessId INT     = 7;      -- On Base
DECLARE @OwnerUserId     INT     = 151;    -- Anif
DECLARE @ModifiedBy      INT     = 2;      -- your UserId
DECLARE @FixShift        BIT     = 1;
DECLARE @StartCentral    TIME(0) = '02:30';   -- 2:00 PM IST
DECLARE @EndCentral      TIME(0) = '19:30';   -- 7:00 AM IST

DECLARE @targets TABLE (ProcessId INT PRIMARY KEY, ProcessName NVARCHAR(200));
INSERT @targets
SELECT ProcessId, ProcessName FROM dbo.Processes
WHERE CreatedByUserId = @OwnerUserId AND Status = 'Active' AND ProcessId <> @SourceProcessId;

-- PREVIEW: where it will be copied, and the source settings
SELECT * FROM @targets ORDER BY ProcessId;
SELECT * FROM dbo.ProcessWorkSettings WHERE ProcessId = @SourceProcessId;
SELECT p.*, r.ReasonLabel FROM dbo.ProcessReasonPolicy p
JOIN dbo.ReasonMaster r ON r.ReasonId = p.ReasonId
WHERE p.ProcessId = @SourceProcessId AND p.IsActive = 1 ORDER BY p.DisplayOrder;

IF NOT EXISTS (SELECT 1 FROM dbo.ProcessWorkSettings WHERE ProcessId = @SourceProcessId)
    THROW 50000, 'On Base has no saved settings - nothing copied.', 1;

BEGIN TRAN;

-- 0. Correct the source shift (optional)
IF @FixShift = 1
    UPDATE dbo.ProcessWorkSettings
    SET ShiftStartTime = @StartCentral, ShiftEndTime = @EndCentral,
        ModifiedByUserId = @ModifiedBy, ModifiedDate = GETDATE()
    WHERE ProcessId = @SourceProcessId;

-- 1. Shift & activity settings
MERGE dbo.ProcessWorkSettings AS t
USING (SELECT tg.ProcessId, s.TimeZoneId, s.ShiftStartTime, s.ShiftEndTime, s.LoginGraceMin, s.LogoutGraceMin,
              s.ShiftRequiresApproval, s.ShiftAutoApprove, s.IdleAfterMinutes, s.OfflineAfterSeconds,
              s.InactivityPromptMinutes
       FROM @targets tg CROSS JOIN dbo.ProcessWorkSettings s
       WHERE s.ProcessId = @SourceProcessId) AS src
   ON t.ProcessId = src.ProcessId
WHEN MATCHED THEN UPDATE SET
    TimeZoneId = src.TimeZoneId, ShiftStartTime = src.ShiftStartTime, ShiftEndTime = src.ShiftEndTime,
    LoginGraceMin = src.LoginGraceMin, LogoutGraceMin = src.LogoutGraceMin,
    ShiftRequiresApproval = src.ShiftRequiresApproval, ShiftAutoApprove = src.ShiftAutoApprove,
    IdleAfterMinutes = src.IdleAfterMinutes, OfflineAfterSeconds = src.OfflineAfterSeconds,
    InactivityPromptMinutes = src.InactivityPromptMinutes,
    ModifiedByUserId = @ModifiedBy, ModifiedDate = GETDATE()
WHEN NOT MATCHED THEN INSERT
    (ProcessId, TimeZoneId, ShiftStartTime, ShiftEndTime, LoginGraceMin, LogoutGraceMin,
     ShiftRequiresApproval, ShiftAutoApprove, IdleAfterMinutes, OfflineAfterSeconds,
     InactivityPromptMinutes, ModifiedByUserId)
VALUES
    (src.ProcessId, src.TimeZoneId, src.ShiftStartTime, src.ShiftEndTime, src.LoginGraceMin, src.LogoutGraceMin,
     src.ShiftRequiresApproval, src.ShiftAutoApprove, src.IdleAfterMinutes, src.OfflineAfterSeconds,
     src.InactivityPromptMinutes, @ModifiedBy);

-- 2. Reason rules (breaks, sign-off, inactivity reasons)
MERGE dbo.ProcessReasonPolicy AS t
USING (SELECT tg.ProcessId, p.ReasonId, p.IsEnabled, p.AllowedDurationMin, p.MaxDurationMin,
              p.AllowedStartTime, p.AllowedEndTime, p.MaxOccurrencesPerDay, p.RequiresApproval,
              p.AutoApprove, p.IsPaidBreak, p.DisplayOrder
       FROM @targets tg CROSS JOIN dbo.ProcessReasonPolicy p
       WHERE p.ProcessId = @SourceProcessId AND p.IsActive = 1) AS src
   ON t.ProcessId = src.ProcessId AND t.ReasonId = src.ReasonId
WHEN MATCHED THEN UPDATE SET
    IsEnabled = src.IsEnabled, AllowedDurationMin = src.AllowedDurationMin, MaxDurationMin = src.MaxDurationMin,
    AllowedStartTime = src.AllowedStartTime, AllowedEndTime = src.AllowedEndTime,
    MaxOccurrencesPerDay = src.MaxOccurrencesPerDay, RequiresApproval = src.RequiresApproval,
    AutoApprove = src.AutoApprove, IsPaidBreak = src.IsPaidBreak, DisplayOrder = src.DisplayOrder,
    IsActive = 1, ModifiedByUserId = @ModifiedBy, ModifiedDate = GETDATE()
WHEN NOT MATCHED THEN INSERT
    (ProcessId, ReasonId, IsEnabled, AllowedDurationMin, MaxDurationMin, AllowedStartTime, AllowedEndTime,
     MaxOccurrencesPerDay, RequiresApproval, AutoApprove, IsPaidBreak, DisplayOrder, IsActive,
     CreatedByUserId, CreatedDate)
VALUES
    (src.ProcessId, src.ReasonId, src.IsEnabled, src.AllowedDurationMin, src.MaxDurationMin,
     src.AllowedStartTime, src.AllowedEndTime, src.MaxOccurrencesPerDay, src.RequiresApproval,
     src.AutoApprove, src.IsPaidBreak, src.DisplayOrder, 1, @ModifiedBy, GETDATE());

COMMIT;

-- RESULT
SELECT p.ProcessId, p.ProcessName, s.ShiftStartTime, s.ShiftEndTime, s.LoginGraceMin, s.LogoutGraceMin,
       s.IdleAfterMinutes, s.OfflineAfterSeconds, s.InactivityPromptMinutes,
       (SELECT COUNT(*) FROM dbo.ProcessReasonPolicy x WHERE x.ProcessId = p.ProcessId AND x.IsActive = 1) AS ReasonRules
FROM dbo.Processes p JOIN dbo.ProcessWorkSettings s ON s.ProcessId = p.ProcessId
WHERE p.ProcessId = @SourceProcessId OR p.ProcessId IN (SELECT ProcessId FROM @targets)
ORDER BY p.ProcessId;
SELECT @@TRANCOUNT AS OpenTransactions;   -- should be 0

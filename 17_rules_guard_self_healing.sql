/* =====================================================================
   17 - uSP_RULES with a self-healing overlap guard
   Database : DBK_Recon  (SQL Server 2016 RTM compatible)

   Problem: the overlap lock belongs to a SESSION. If someone runs a
   recon script in SSMS, cancels it and leaves the tab open, that idle
   tab keeps the lock and every scheduled refresh skips all day.

   Now, when the lock is taken:
   - holder is ACTIVELY RUNNING something      -> genuine run: skip (logged)
   - holder is IDLE (no active request) for
     more than 10 minutes                      -> stale lock: KILL that idle
                                                  session, take the lock, run
   - holder idle for less than 10 minutes      -> skip this time (someone may
                                                  be between two statements)
   Every decision is written to Recon_JobLog with the holder's session,
   host and login, so you can see who held it.

   The job owner / SQL Agent account needs permission to KILL (sysadmin
   or ALTER ANY CONNECTION). Without it, the run still skips and logs the
   holder, exactly as before.
   Steps called are the current ones (cleanup, rules v2, OnResolving v2,
   summary v3). Run off-hours, when no refresh is running.
   ===================================================================== */
USE DBK_Recon;
GO

IF OBJECT_ID('dbo.uSP_RULES', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_RULES AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_RULES
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @RunId UNIQUEIDENTIFIER = NEWID(), @LockResult INT,
            @Holder INT, @HolderActive BIT, @HolderIdleMin INT,
            @HolderInfo NVARCHAR(300), @sql NVARCHAR(50);

    EXEC @LockResult = sp_getapplock
         @Resource = 'Recon_uSP_RULES', @LockMode = 'Exclusive',
         @LockOwner = 'Session', @LockTimeout = 0;

    IF @LockResult < 0
    BEGIN
        SELECT TOP 1
               @Holder        = l.request_session_id,
               @HolderActive  = CASE WHEN EXISTS (SELECT 1 FROM sys.dm_exec_requests r
                                                  WHERE r.session_id = l.request_session_id)
                                     THEN 1 ELSE 0 END,
               @HolderIdleMin = DATEDIFF(MINUTE, s.last_request_end_time, GETDATE()),
               @HolderInfo    = CONCAT('session ', l.request_session_id, ' (', s.host_name, ', ',
                                       s.login_name, ', ', s.program_name, ', ', s.status, ')')
        FROM sys.dm_tran_locks l
        JOIN sys.dm_exec_sessions s ON s.session_id = l.request_session_id
        WHERE l.resource_type = 'APPLICATION'
          AND l.resource_description LIKE '%Recon_uSP_RULES%'
          AND l.request_status = 'GRANT'
          AND l.request_session_id <> @@SPID;

        IF @Holder IS NOT NULL AND @HolderActive = 0 AND @HolderIdleMin >= 10
        BEGIN
            BEGIN TRY
                SET @sql = N'KILL ' + CAST(@Holder AS NVARCHAR(10));
                EXEC (@sql);
                INSERT INTO dbo.Recon_JobLog (RunId, StepName, Status, EndTime, ErrorMessage)
                VALUES (@RunId, 'uSP_RULES', 'StaleLock', SYSDATETIME(),
                        CONCAT('Stale lock cleared: idle ', @HolderIdleMin, ' min, ', @HolderInfo));

                WAITFOR DELAY '00:00:05';
                EXEC @LockResult = sp_getapplock
                     @Resource = 'Recon_uSP_RULES', @LockMode = 'Exclusive',
                     @LockOwner = 'Session', @LockTimeout = 30000;
            END TRY
            BEGIN CATCH
                SET @HolderInfo = CONCAT(@HolderInfo, ' - could not clear: ', ERROR_MESSAGE());
            END CATCH
        END

        IF @LockResult < 0
        BEGIN
            INSERT INTO dbo.Recon_JobLog (RunId, StepName, Status, EndTime, ErrorMessage)
            VALUES (@RunId, 'uSP_RULES', 'Skipped', SYSDATETIME(),
                    CONCAT('Previous run still active - lock held by ', ISNULL(@HolderInfo, 'unknown session'),
                           CASE WHEN @HolderActive = 1 THEN ' (running)'
                                WHEN @HolderIdleMin IS NOT NULL THEN CONCAT(' (idle ', @HolderIdleMin, ' min)')
                                ELSE '' END));
            RETURN;
        END
    END

    BEGIN TRY
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.uSP_ImportClientsTo_ReconClient';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.uSP_StoreImportRun';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.uSP_Recon_CleanupOrphanResults';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.uSP_RULE_AllReconTypes_v2';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.uSP_UpdateStatusClosed_OnResolving_v2';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.uSP_UpdateStatusAssignedToUnprocessed_Jobs';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.Usp_SBH_EPIC_SPECIALCONDITION';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.Usp_UpsertReconSummary_Pivot_v3';
        EXEC dbo.uSP_Recon_RunStep @RunId, N'dbo.uSP_Update_ReconLatestFileData_new';
    END TRY
    BEGIN CATCH
        EXEC sp_releaseapplock @Resource = 'Recon_uSP_RULES', @LockOwner = 'Session';
        THROW;
    END CATCH

    EXEC sp_releaseapplock @Resource = 'Recon_uSP_RULES', @LockOwner = 'Session';
END
GO

/* ---------- Check: who can KILL? (the job runs as the job owner / Agent account) ---------- */
-- SELECT name, SUSER_SNAME(owner_sid) AS job_owner FROM msdb.dbo.sysjobs WHERE name = 'DBK_Recon_Refresh';
-- SELECT IS_SRVROLEMEMBER('sysadmin', '<job owner login>') AS is_sysadmin;

/* =====================================================================================
   sp_GetTasks_Export_User  -  faster version (agent's own export, @UserId) (same output columns, same results)

   What changed (and why exports timed out):
   - BEFORE: it converted EVERY row of the process data table (all history, every field)
             into JSON / normalized rows, and only THEN filtered by date and status.
             For the generic processes (e.g. 17) that is  fields x all rows  string work.
   - NOW:    it first picks the tasks in the date range / status (#Ids, using indexes),
             and only converts those rows. Work grows with the export size, not table size.
   - Dates:  @FromDate = start of that day, @ToDate = whole last day included
             (the old "normalize" lines were on one line after a "--", so they never ran,
             and "CompletedDate <= @ToDate" dropped most of the last day).
   - No dates = yesterday (unchanged). Only this user's tasks when @UserId is given.
   - Process 37 (and any id added to the IST list): dates are India days, date columns shown in IST.
   ===================================================================================== */
-- STEP 1: this creates a SEPARATE copy (_v2) so you can test it next to the current one.
-- STEP 2 (after testing): change the next line to  ALTER PROCEDURE [dbo].[sp_GetTasks_Export_User]  and run again.
IF OBJECT_ID('dbo.sp_GetTasks_Export_User_v2') IS NOT NULL DROP PROCEDURE dbo.sp_GetTasks_Export_User_v2;
GO
CREATE PROCEDURE [dbo].[sp_GetTasks_Export_User_v2]
(
    @ProcessId  INT,
    @FromDate   DATETIME      = NULL,
    @ToDate     DATETIME      = NULL,
    @Status     NVARCHAR(MAX) = NULL,
    @UserId     INT           = NULL
)
AS
BEGIN
    SET NOCOUNT ON;

    ------------------------------------------------------------
    -- 0. Dates. Task times are stored in server time (US Central).
    --    Processes in the IST list get whole IST days instead:
    --    picked dates are India dates, and the date columns are shown in IST.
    ------------------------------------------------------------
    DECLARE @UseIST BIT = CASE WHEN @ProcessId IN (37) THEN 1 ELSE 0 END;   -- add more ids here

    DECLARE @Today DATE = CASE WHEN @UseIST = 1
                               THEN CAST(SYSDATETIMEOFFSET() AT TIME ZONE 'India Standard Time' AS DATE)
                               ELSE CAST(GETDATE() AS DATE) END;

    -- missing date = yesterday (in IST for IST processes)
    IF @FromDate IS NULL SET @FromDate = DATEADD(DAY, -1, @Today);
    IF @ToDate   IS NULL SET @ToDate   = DATEADD(DAY, -1, @Today);
    SET @FromDate = CAST(CAST(@FromDate AS DATE) AS DATETIME);
    SET @ToDate   = DATEADD(DAY, 1, CAST(CAST(@ToDate AS DATE) AS DATETIME));

    -- IST midnight -> the same moment on the server (Central) clock; handles US daylight saving
    IF @UseIST = 1
    BEGIN
        SET @FromDate = CAST(CAST(@FromDate AS DATETIME2) AT TIME ZONE 'India Standard Time'
                             AT TIME ZONE 'Central Standard Time' AS DATETIME);
        SET @ToDate   = CAST(CAST(@ToDate   AS DATETIME2) AT TIME ZONE 'India Standard Time'
                             AT TIME ZONE 'Central Standard Time' AS DATETIME);
    END

    DECLARE @FieldSQL   NVARCHAR(MAX) = N'';
    DECLARE @SQL        NVARCHAR(MAX) = N'';
    DECLARE @TableName  NVARCHAR(200) = NULL;

    SELECT @TableName = TableName
    FROM   dbo.Processes WITH (NOLOCK)
    WHERE  ProcessId = @ProcessId;

    ------------------------------------------------------------
    -- 1. The tasks to export - picked FIRST, so only these rows are converted below
    ------------------------------------------------------------
    IF OBJECT_ID('tempdb..#Status') IS NOT NULL DROP TABLE #Status;
    CREATE TABLE #Status (Status NVARCHAR(50) PRIMARY KEY);
    IF @Status IS NOT NULL
        INSERT INTO #Status (Status)
        SELECT DISTINCT LTRIM(RTRIM(Value)) FROM dbo.SplitString(@Status, ',')
        WHERE LTRIM(RTRIM(Value)) <> '';

    IF OBJECT_ID('tempdb..#Ids') IS NOT NULL DROP TABLE #Ids;
    CREATE TABLE #Ids (TaskId BIGINT NOT NULL PRIMARY KEY, ProcessDataId INT NOT NULL);

    -- Completed tasks: by CompletedDate
    INSERT INTO #Ids (TaskId, ProcessDataId)
    SELECT t.TaskId, t.ProcessDataId
    FROM   dbo.Tasks t WITH (NOLOCK)
    WHERE  t.ProcessId = @ProcessId
      AND  t.Status = 'Completed'
      AND  t.ProcessDataId IS NOT NULL
      AND  (@UserId IS NULL OR t.AssignedUserId = @UserId)
      AND  (@FromDate IS NULL OR t.CompletedDate >= @FromDate)
      AND  (@ToDate   IS NULL OR t.CompletedDate <  @ToDate)
      AND  (@Status IS NULL OR EXISTS (SELECT 1 FROM #Status s WHERE s.Status = t.Status))
    OPTION (RECOMPILE);

    -- All other statuses: by CreatedDate
    INSERT INTO #Ids (TaskId, ProcessDataId)
    SELECT t.TaskId, t.ProcessDataId
    FROM   dbo.Tasks t WITH (NOLOCK)
    WHERE  t.ProcessId = @ProcessId
      AND  t.Status <> 'Completed'
      AND  t.ProcessDataId IS NOT NULL
      AND  (@UserId IS NULL OR t.AssignedUserId = @UserId)
      AND  (@FromDate IS NULL OR t.CreatedDate >= @FromDate)
      AND  (@ToDate   IS NULL OR t.CreatedDate <  @ToDate)
      AND  (@Status IS NULL OR EXISTS (SELECT 1 FROM #Status s WHERE s.Status = t.Status))
    OPTION (RECOMPILE);

    CREATE INDEX IX_Ids_ProcessDataId ON #Ids (ProcessDataId);

    ------------------------------------------------------------
    -- 2. Specialized column layout (ProcessId IN 7,8,9,14,15,16)
    ------------------------------------------------------------
    IF @ProcessId IN (7, 8, 9, 14, 15, 16)
    BEGIN

        IF OBJECT_ID('tempdb..#NormalizedData') IS NOT NULL
            DROP TABLE #NormalizedData;

        CREATE TABLE #NormalizedData
        (
            ProcessDataId        INT,
            RowId                INT,
            ClientName           NVARCHAR(MAX),
            Worklist             NVARCHAR(MAX),
            TicketNumber         NVARCHAR(MAX),
            Balance              NVARCHAR(MAX),
            OnlineCall           NVARCHAR(MAX),
            LastBilledInsurance  NVARCHAR(MAX),
            WorkDate             NVARCHAR(MAX),
            ErrorCodeNew         NVARCHAR(MAX),
            StatusCode           NVARCHAR(MAX),
            TypeOfFollowUp       NVARCHAR(MAX)
        );

    DECLARE @Col_Client     NVARCHAR(100) = 'NULL';
        DECLARE @Col_Worklist   NVARCHAR(100) = 'NULL';
        DECLARE @Col_RawTicket  NVARCHAR(250) = 'NULL';
        DECLARE @Col_Balance    NVARCHAR(100) = 'NULL';
        DECLARE @Col_OnlineCall NVARCHAR(100) = 'NULL';
        DECLARE @Col_Insurance  NVARCHAR(100) = 'NULL';
        DECLARE @Col_WorkDate   NVARCHAR(100) = 'NULL';
        DECLARE @Col_ErrorCode  NVARCHAR(100) = 'NULL';
        DECLARE @Col_StatusCode NVARCHAR(100) = 'NULL';
        DECLARE @Col_FollowUp   NVARCHAR(100) = 'NULL';

        IF @ProcessId = 7
        BEGIN
            SET @Col_Client     = 'p.[Client]';
            SET @Col_Worklist   = 'p.[WL_Description]';
            SET @Col_RawTicket  = 'CASE WHEN ISNULL(p.[Ticket],'''') = '''' OR ISNULL(p.[Ticket],'''') = ''NULL''
                                        THEN ISNULL(p.[RX_No], '''')
                                        ELSE p.[Ticket]
                                   END';
            SET @Col_OnlineCall = 'p.[Online_Or_Call]';
            SET @Col_WorkDate   = 'p.[Date]';
            SET @Col_StatusCode = 'p.[Status_Code]';
            SET @Col_FollowUp   = 'p.[Type_of_Follow_Up]';
        END
        ELSE IF @ProcessId = 8
        BEGIN
            SET @Col_Client     = 'p.[Client]';
            SET @Col_Worklist   = 'p.[WL_Description]';
            SET @Col_RawTicket  = 'p.[Ticket_Number]';
            SET @Col_OnlineCall = 'p.[Online_Or_Call]';
            SET @Col_WorkDate   = 'p.[Hold_Date]';
            SET @Col_StatusCode = 'p.[Status_Code]';
            SET @Col_FollowUp   = 'p.[Type_of_Follow_Up]';
            SET @Col_Insurance  = 'p.[Rerouted_Summary_Insurance_Description]';
        END
        ELSE IF @ProcessId = 9
        BEGIN
            SET @Col_Worklist   = 'p.[WL_Description]';
            SET @Col_RawTicket  = 'p.[Ticket]';
            SET @Col_Balance    = 'p.[Balance]';
            SET @Col_OnlineCall = 'p.[Online_Or_Call]';
            SET @Col_WorkDate   = 'p.[Service_Date]';
            SET @Col_StatusCode = 'p.[Status_Code]';
            SET @Col_FollowUp   = 'p.[Type_of_Follow_Up]';
            SET @Col_Insurance  = 'p.[Summary_Ins]';
        END
        ELSE IF @ProcessId = 14
        BEGIN
            SET @Col_Client     = 'p.[Client]';
            SET @Col_Worklist   = 'p.[WL_Description]';
            SET @Col_RawTicket  = 'p.[Ticket]';
            SET @Col_Balance    = 'p.[Balance]';
            SET @Col_OnlineCall = 'p.[Online_Or_Call]';
            SET @Col_WorkDate   = 'p.[Service_Date]';
            SET @Col_StatusCode = 'p.[Status_Code]';
            SET @Col_FollowUp   = 'p.[Type_of_Follow_Up]';
            SET @Col_Insurance  = 'p.[Summary_Ins]';
        END
        ELSE IF @ProcessId = 15
        BEGIN
            SET @Col_Client     = 'p.[Client]';
            SET @Col_Worklist   = 'p.[WL_Description]';
            SET @Col_RawTicket  = 'p.[Ticket]';
            SET @Col_Balance    = 'p.[Balance]';
            SET @Col_OnlineCall = 'p.[Online_Or_Call]';
            SET @Col_WorkDate   = 'p.[Service_Date]';
            SET @Col_StatusCode = 'p.[Status_Code]';
            SET @Col_FollowUp   = 'p.[Type_of_Follow_Up]';
            SET @Col_Insurance  = 'p.[Last_Billed_Ins]';
            SET @Col_ErrorCode  = 'p.[Error_Code]';
        END
        ELSE IF @ProcessId = 16
        BEGIN
            SET @Col_Worklist   = 'p.[WL_Description]';
            SET @Col_RawTicket  = 'p.[Ticket]';
            SET @Col_Balance    = 'p.[Balance]';
            SET @Col_OnlineCall = 'p.[Online_Or_Call]';
            SET @Col_WorkDate   = 'p.[Service_Date]';
            SET @Col_StatusCode = 'p.[Status_Code]';
            SET @Col_FollowUp   = 'p.[Type_of_Follow_Up]';
            SET @Col_Insurance  = 'p.[Summary_Ins]';
        END

        -- Only the rows being exported (WHERE EXISTS #Ids) are read and converted
        DECLARE @CleanedSource NVARCHAR(MAX) = N'
                ;WITH CleanedSource AS
                (
                    SELECT
                        p.ProcessDataId,
                        CAST(' + @Col_Client     + N' AS NVARCHAR(MAX)) AS ClientName,
                        CAST(' + @Col_Worklist   + N' AS NVARCHAR(MAX)) AS Worklist,
                        CAST(' + @Col_RawTicket  + N' AS NVARCHAR(MAX)) AS RawTicket,
                        CAST(' + @Col_Balance    + N' AS NVARCHAR(MAX)) AS Balance,
                        CAST(' + @Col_OnlineCall + N' AS NVARCHAR(MAX)) AS OnlineCall,
                        CAST(' + @Col_Insurance  + N' AS NVARCHAR(MAX)) AS LastBilledInsurance,
                        CASE
                            WHEN ISDATE(CAST(' + @Col_WorkDate + N' AS NVARCHAR(MAX))) = 1
                                THEN CONVERT(VARCHAR(10), CONVERT(DATETIME, ' + @Col_WorkDate + N'), 121)
                            ELSE CAST(' + @Col_WorkDate + N' AS NVARCHAR(MAX))
                        END AS WorkDate,
                        CAST(' + @Col_ErrorCode  + N' AS NVARCHAR(MAX)) AS ErrorCodeNew,
                        CAST(' + @Col_StatusCode + N' AS NVARCHAR(MAX)) AS StatusCode,
                        CAST(' + @Col_FollowUp   + N' AS NVARCHAR(MAX)) AS TypeOfFollowUp
                    FROM ' + QUOTENAME(@TableName) + N' p WITH (NOLOCK)
                    WHERE EXISTS (SELECT 1 FROM #Ids i WHERE i.ProcessDataId = p.ProcessDataId)
                )';

        IF @ProcessId = 7
        BEGIN
            SET @SQL = @CleanedSource + N'
                INSERT INTO #NormalizedData
                SELECT
                    c.ProcessDataId,
                    ROW_NUMBER() OVER (PARTITION BY c.ProcessDataId ORDER BY (SELECT NULL)) AS RowId,
                    c.ClientName,
                    c.Worklist,
                    LTRIM(RTRIM(s.Value))   AS TicketNumber,
                    c.Balance,
                    c.OnlineCall,
                    c.LastBilledInsurance,
                    c.WorkDate,
                    c.ErrorCodeNew,
                    c.StatusCode,
                    c.TypeOfFollowUp
                FROM CleanedSource c
                CROSS APPLY dbo.SplitString(ISNULL(c.RawTicket, ''''), '','') s
                WHERE LTRIM(RTRIM(s.Value)) <> ''''
                  AND LTRIM(RTRIM(s.Value)) <> ''NULL'';';
        END
        ELSE
        BEGIN
            -- For 8, 9, 14, 15, 16: no comma-split, treat ticket as single value
            SET @SQL = @CleanedSource + N'
                INSERT INTO #NormalizedData
                SELECT
                    c.ProcessDataId,
                    1                         AS RowId,
                    c.ClientName,
                    c.Worklist,
                    LTRIM(RTRIM(c.RawTicket)) AS TicketNumber,
                    c.Balance,
                    c.OnlineCall,
                    c.LastBilledInsurance,
                    c.WorkDate,
                    c.ErrorCodeNew,
                    c.StatusCode,
                    c.TypeOfFollowUp
                FROM CleanedSource c
                WHERE LTRIM(RTRIM(ISNULL(c.RawTicket, ''''))) <> ''''
                  AND LTRIM(RTRIM(ISNULL(c.RawTicket, ''''))) <> ''NULL'';';
        END

        EXEC (@SQL);

    DECLARE @TaskDataSQL  NVARCHAR(MAX) = N'';
        DECLARE @ColSelectSQL NVARCHAR(MAX) = N'';

        -- ----------------------------------------------------------------
        -- Process 7
        -- ----------------------------------------------------------------
        IF @ProcessId = 7
        BEGIN
            SET @TaskDataSQL = N'
                ''{"Client Name":''
                + CASE WHEN nd.ClientName     IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.ClientName,     ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Worklist":''
                + CASE WHEN nd.Worklist       IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Worklist,       ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Ticket#":''
                + CASE WHEN nd.TicketNumber   IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TicketNumber,   ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Online/Call":''
                + CASE WHEN nd.OnlineCall     IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.OnlineCall,     ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Work Date":''
                + CASE WHEN t.CompletedDate IS NULL THEN ''null'' ELSE ''"'' + CONVERT(VARCHAR(10), t.CompletedDate, 121) + ''"'' END
                + '',"Agent Name":''
                + CASE WHEN u.Username        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.Username,        ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"HARP Code":''
                + CASE WHEN u.HARPCode        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.HARPCode,      ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Status Code":''
                + CASE WHEN nd.StatusCode     IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.StatusCode,     ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Type of Follow-up":''
                + CASE WHEN nd.TypeOfFollowUp IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TypeOfFollowUp, ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + ''}''';

            SET @ColSelectSQL = N'
                nd.ClientName     AS [Client Name],
                nd.Worklist       AS [Worklist],
                nd.TicketNumber   AS [Ticket#],
                nd.OnlineCall     AS [Online/Call],
                CONVERT(VARCHAR(10), t.CompletedDate, 121)        AS [Work Date],
                u.Username        AS [Agent Name],
                u.HARPCode        AS [HARP Code],
                nd.StatusCode     AS [Status Code],
                nd.TypeOfFollowUp AS [Type of Follow-up]';
        END

        -- ----------------------------------------------------------------
        -- Process 8
        -- ----------------------------------------------------------------
        ELSE IF @ProcessId = 8
        BEGIN
            SET @TaskDataSQL = N'
                ''{"Client Name":''
                + CASE WHEN nd.ClientName          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.ClientName,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Worklist":''
                + CASE WHEN nd.Worklist            IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Worklist,            ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Ticket#":''
                + CASE WHEN nd.TicketNumber        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TicketNumber,        ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Online/Call":''
                + CASE WHEN nd.OnlineCall          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.OnlineCall,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Last Billed IC or Insurance Name":''
                + CASE WHEN nd.LastBilledInsurance IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.LastBilledInsurance, ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Work Date":''
                + CASE WHEN t.CompletedDate IS NULL THEN ''null'' ELSE ''"'' + CONVERT(VARCHAR(10), t.CompletedDate, 121) + ''"'' END
                + '',"Agent Name":''
                + CASE WHEN u.Username             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.Username,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"HARP Code":''
                + CASE WHEN u.HARPCode IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.HARPCode,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Status Code":''
                + CASE WHEN nd.StatusCode          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.StatusCode,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Type of Follow-up":''
                + CASE WHEN nd.TypeOfFollowUp      IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TypeOfFollowUp,      ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + ''}''';

            SET @ColSelectSQL = N'
                nd.ClientName          AS [Client Name],
                nd.Worklist            AS [Worklist],
                nd.TicketNumber        AS [Ticket#],
                nd.OnlineCall          AS [Online/Call],
                nd.LastBilledInsurance AS [Last Billed IC or Insurance Name],
                CONVERT(VARCHAR(10), t.CompletedDate, 121)             AS [Work Date],
                u.Username             AS [Agent Name],
                u.HARPCode             AS [HARP Code],
                nd.StatusCode          AS [Status Code],
                nd.TypeOfFollowUp      AS [Type of Follow-up]';
        END

        -- ----------------------------------------------------------------
        -- Process 9
        -- ----------------------------------------------------------------
        ELSE IF @ProcessId = 9
        BEGIN
            SET @TaskDataSQL = N'
                ''{"Worklist":''
                + CASE WHEN nd.Worklist            IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Worklist,            ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Ticket#":''
                + CASE WHEN nd.TicketNumber        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TicketNumber,        ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Balance":''
                + CASE WHEN nd.Balance             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Balance,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Online/Call":''
                + CASE WHEN nd.OnlineCall          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.OnlineCall,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Last Billed IC or Insurance Name":''
                + CASE WHEN nd.LastBilledInsurance IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.LastBilledInsurance, ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Work Date":''
                + CASE WHEN t.CompletedDate IS NULL THEN ''null'' ELSE ''"'' + CONVERT(VARCHAR(10), t.CompletedDate, 121) + ''"'' END
                + '',"Agent Name":''
                + CASE WHEN u.Username             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.Username,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"HARP Code":''
                + CASE WHEN u.HARPCode             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.HARPCode,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Status Code":''
                + CASE WHEN nd.StatusCode          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.StatusCode,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Type of Follow-up":''
                + CASE WHEN nd.TypeOfFollowUp      IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TypeOfFollowUp,      ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + ''}''';

            SET @ColSelectSQL = N'
                nd.Worklist            AS [Worklist],
                nd.TicketNumber        AS [Ticket#],
                nd.Balance             AS [Balance],
                nd.OnlineCall          AS [Online/Call],
                nd.LastBilledInsurance AS [Last Billed IC or Insurance Name],
                CONVERT(VARCHAR(10), t.CompletedDate, 121)             AS [Work Date],
                u.Username             AS [Agent Name],
                u.HARPCode             AS [HARP Code],
                nd.StatusCode          AS [Status Code],
                nd.TypeOfFollowUp      AS [Type of Follow-up]';
        END

        -- ----------------------------------------------------------------
        -- Process 14
        -- ----------------------------------------------------------------
        ELSE IF @ProcessId = 14
        BEGIN
            SET @TaskDataSQL = N'
                ''{"Client Name":''
                + CASE WHEN nd.ClientName          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.ClientName,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Worklist":''
                + CASE WHEN nd.Worklist            IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Worklist,            ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Ticket#":''
                + CASE WHEN nd.TicketNumber        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TicketNumber,        ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Balance":''
                + CASE WHEN nd.Balance             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Balance,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Online/Call":''
                + CASE WHEN nd.OnlineCall          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.OnlineCall,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Last Billed IC or Insurance Name":''
                + CASE WHEN nd.LastBilledInsurance IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.LastBilledInsurance, ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Work Date":''
                + CASE WHEN t.CompletedDate IS NULL THEN ''null'' ELSE ''"'' + CONVERT(VARCHAR(10), t.CompletedDate, 121) + ''"'' END
                + '',"Agent Name":''
                + CASE WHEN u.Username             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.Username,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"HARP Code":''
                + CASE WHEN u.HARPCode             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.HARPCode,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Status Code":''
                + CASE WHEN nd.StatusCode          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.StatusCode,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Type of Follow-up":''
                + CASE WHEN nd.TypeOfFollowUp      IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TypeOfFollowUp,      ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + ''}''';

            SET @ColSelectSQL = N'
                nd.ClientName          AS [Client Name],
                nd.Worklist     AS [Worklist],
                nd.TicketNumber        AS [Ticket#],
                nd.Balance             AS [Balance],
                nd.OnlineCall          AS [Online/Call],
                nd.LastBilledInsurance AS [Last Billed IC or Insurance Name],
                CONVERT(VARCHAR(10), t.CompletedDate, 121)             AS [Work Date],
                u.Username             AS [Agent Name],
                u.HARPCode             AS [HARP Code],
                nd.StatusCode          AS [Status Code],
                nd.TypeOfFollowUp      AS [Type of Follow-up]';
        END

        -- ----------------------------------------------------------------
        -- Process 15
        -- ----------------------------------------------------------------
        ELSE IF @ProcessId = 15
        BEGIN
            SET @TaskDataSQL = N'
                ''{"Client Name":''
                + CASE WHEN nd.ClientName          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.ClientName,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Worklist":''
                + CASE WHEN nd.Worklist            IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Worklist,            ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Ticket#":''
                + CASE WHEN nd.TicketNumber        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TicketNumber,        ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Balance":''
                + CASE WHEN nd.Balance             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Balance,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Online/Call":''
                + CASE WHEN nd.OnlineCall          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.OnlineCall,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Last Billed IC or Insurance Name":''
                + CASE WHEN nd.LastBilledInsurance IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.LastBilledInsurance, ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Work Date":''
                + CASE WHEN t.CompletedDate IS NULL THEN ''null'' ELSE ''"'' + CONVERT(VARCHAR(10), t.CompletedDate, 121) + ''"'' END
                + '',"Agent Name":''
                + CASE WHEN u.Username             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.Username,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"HARP Code":''
                + CASE WHEN u.HARPCode             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.HARPCode,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Error Code New":''
                + CASE WHEN nd.ErrorCodeNew        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.ErrorCodeNew,        ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Status Code":''
                + CASE WHEN nd.StatusCode          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.StatusCode,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Type of Follow-up":''
                + CASE WHEN nd.TypeOfFollowUp      IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TypeOfFollowUp,      ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + ''}''';

            SET @ColSelectSQL = N'
                nd.ClientName          AS [Client Name],
                nd.Worklist            AS [Worklist],
                nd.TicketNumber        AS [Ticket#],
                nd.Balance             AS [Balance],
                nd.OnlineCall          AS [Online/Call],
                nd.LastBilledInsurance AS [Last Billed IC or Insurance Name],
                CONVERT(VARCHAR(10), t.CompletedDate, 121)             AS [Work Date],
                u.Username             AS [Agent Name],
                u.HARPCode             AS [HARP Code],
                nd.ErrorCodeNew        AS [Error Code New],
                nd.StatusCode          AS [Status Code],
                nd.TypeOfFollowUp      AS [Type of Follow-up]';
        END

        -- ----------------------------------------------------------------
        -- Process 16
        -- ----------------------------------------------------------------
        ELSE IF @ProcessId = 16
        BEGIN
            SET @TaskDataSQL = N'
                ''{"Worklist":''
                + CASE WHEN nd.Worklist            IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Worklist,            ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Ticket#":''
                + CASE WHEN nd.TicketNumber        IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TicketNumber,        ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Balance":''
                + CASE WHEN nd.Balance             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.Balance,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Online/Call":''
                + CASE WHEN nd.OnlineCall          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.OnlineCall,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Last Billed IC or Insurance Name":''
                + CASE WHEN nd.LastBilledInsurance IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.LastBilledInsurance, ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Work Date":''
                + CASE WHEN t.CompletedDate IS NULL THEN ''null'' ELSE ''"'' + CONVERT(VARCHAR(10), t.CompletedDate, 121) + ''"'' END
                + '',"Agent Name":''
                + CASE WHEN u.Username             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.Username,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"HARP Code":''
                + CASE WHEN u.HARPCode             IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(u.HARPCode,             ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Status Code":''
                + CASE WHEN nd.StatusCode          IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.StatusCode,          ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + '',"Type of Follow-up":''
                + CASE WHEN nd.TypeOfFollowUp      IS NULL THEN ''null'' ELSE ''"'' + REPLACE(REPLACE(nd.TypeOfFollowUp,      ''"'',''\"''),CHAR(13)+CHAR(10),'' '') + ''"'' END
                + ''}''';

            SET @ColSelectSQL = N'
                nd.Worklist            AS [Worklist],
                nd.TicketNumber        AS [Ticket#],
                nd.Balance             AS [Balance],
                nd.OnlineCall          AS [Online/Call],
                nd.LastBilledInsurance AS [Last Billed IC or Insurance Name],
                CONVERT(VARCHAR(10), t.CompletedDate, 121)             AS [Work Date],
                u.Username             AS [Agent Name],
                u.HARPCode             AS [HARP Code],
                nd.StatusCode          AS [Status Code],
                nd.TypeOfFollowUp      AS [Type of Follow-up]';
        END

        -- ----------------------------------------------------------------
        -- Final SELECT - only the picked tasks (#Ids)
        -- ----------------------------------------------------------------
        SET @SQL = N'
            SELECT
                @ProcessId                              AS ProcessId,
                nd.ProcessDataId,
                t.TaskId,
                t.Status,
                t.AssignedUserId,
                u.Username                              AS AssignedUserName,
                CONVERT(DATE, CASE WHEN @UseIST = 1 THEN CAST(CAST(t.AssignedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.AssignedDate END)           AS AssignedDate,
                CONVERT(DATE, CASE WHEN @UseIST = 1 THEN CAST(CAST(t.CompletedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.CompletedDate END)          AS CompletedDate,
                CONVERT(DATE, CASE WHEN @UseIST = 1 THEN CAST(CAST(t.CreatedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.CreatedDate END)            AS CreatedDate,
                CASE WHEN @UseIST = 1 THEN CAST(CAST(t.ModifiedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.ModifiedDate END AS ModifiedDate,
                ' + @TaskDataSQL  + N'                  AS TaskData,
                ' + @ColSelectSQL + N'
            FROM        #NormalizedData nd
            INNER JOIN  #Ids i               ON i.ProcessDataId = nd.ProcessDataId
            INNER JOIN  dbo.Tasks t  WITH (NOLOCK) ON t.TaskId = i.TaskId
            LEFT  JOIN  dbo.Users u  WITH (NOLOCK) ON u.UserId = t.AssignedUserId
            ORDER BY t.CreatedDate DESC;';

    END

    ------------------------------------------------------------
    -- 3. Fallback: dynamic JSON build for all other processes (e.g. 17)
    ------------------------------------------------------------
    ELSE
    BEGIN

        IF OBJECT_ID('tempdb..#JsonParts') IS NOT NULL DROP TABLE #JsonParts;
        IF OBJECT_ID('tempdb..#JsonData')  IS NOT NULL DROP TABLE #JsonData;

        CREATE TABLE #JsonParts
        (
            ProcessDataId  INT,
            RowId          INT           NOT NULL DEFAULT 0,
            JsonProperty   NVARCHAR(MAX),
            DisplayOrder   INT           NOT NULL DEFAULT 0
        );

        CREATE TABLE #JsonData
        (
            ProcessDataId  INT PRIMARY KEY,
            TaskJson       NVARCHAR(MAX)
        );

        -- One INSERT per field, but now only for the rows being exported (#Ids)
        SELECT @FieldSQL = @FieldSQL + N'
            INSERT INTO #JsonParts (ProcessDataId, RowId, JsonProperty, DisplayOrder)
            SELECT
                p.ProcessDataId,
                0,
                ''"' + pf.FieldName + '": "''
                    + REPLACE(
                        REPLACE(
                            ISNULL(
                                CASE
                                    WHEN ''' + pf.FieldName + ''' LIKE ''%Date%''
                                     AND ISDATE(CAST(p.' + QUOTENAME(pf.FieldName) + ' AS NVARCHAR(MAX))) = 1
                                        THEN CONVERT(VARCHAR(10), CONVERT(DATETIME, p.' + QUOTENAME(pf.FieldName) + '), 121)
                                    ELSE CAST(p.' + QUOTENAME(pf.FieldName) + ' AS NVARCHAR(MAX))
                                END,
                            ''''),
                        ''"'', ''"''),
                        CHAR(13) + CHAR(10), '' '')
                    + ''"'',
                ' + CAST(pf.DisplayOrder AS NVARCHAR(10)) + '
            FROM ' + QUOTENAME(@TableName) + ' p WITH (NOLOCK)
            WHERE EXISTS (SELECT 1 FROM #Ids i WHERE i.ProcessDataId = p.ProcessDataId);'
        FROM  dbo.ProcessFields pf
        WHERE pf.ProcessId = @ProcessId
          AND pf.IsDeleted  = 0
        ORDER BY pf.DisplayOrder;

        IF @FieldSQL <> ''
            EXEC (@FieldSQL);

        CREATE CLUSTERED INDEX IX_JsonParts ON #JsonParts (ProcessDataId, RowId, DisplayOrder);

        INSERT INTO #JsonData (ProcessDataId, TaskJson)
        SELECT
            p1.ProcessDataId,
            '{' + STUFF
            (
                (
                    SELECT ',' + p2.JsonProperty
                    FROM   #JsonParts p2
                    WHERE  p2.ProcessDataId = p1.ProcessDataId
                      AND  p2.RowId  = p1.RowId
                    ORDER  BY p2.DisplayOrder ASC
                    FOR XML PATH('')
                ),
                1, 1, ''
            ) + '}'
        FROM  #JsonParts p1
        GROUP BY p1.ProcessDataId, p1.RowId;

        SET @SQL = N'
            SELECT
                @ProcessId                          AS ProcessId,
                jd.ProcessDataId,
                jd.TaskJson                         AS TaskData,
                t.TaskId,
                t.Status,
                t.AssignedUserId,
                u.Username                          AS AssignedUserName,
                CONVERT(DATE, CASE WHEN @UseIST = 1 THEN CAST(CAST(t.AssignedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.AssignedDate END)       AS AssignedDate,
                CONVERT(DATE, CASE WHEN @UseIST = 1 THEN CAST(CAST(t.CompletedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.CompletedDate END)      AS CompletedDate,
                CONVERT(DATE, CASE WHEN @UseIST = 1 THEN CAST(CAST(t.CreatedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.CreatedDate END)        AS CreatedDate,
                CASE WHEN @UseIST = 1 THEN CAST(CAST(t.ModifiedDate AS DATETIME2) AT TIME ZONE ''Central Standard Time'' AT TIME ZONE ''India Standard Time'' AS DATETIME2) ELSE t.ModifiedDate END AS ModifiedDate
            FROM        #JsonData jd
            INNER JOIN  #Ids i               ON i.ProcessDataId = jd.ProcessDataId
            INNER JOIN  dbo.Tasks t  WITH (NOLOCK) ON t.TaskId = i.TaskId
            LEFT  JOIN  dbo.Users u  WITH (NOLOCK) ON u.UserId = t.AssignedUserId
            ORDER BY t.CreatedDate DESC;';

    END

    ------------------------------------------------------------
    -- 4. Execute (date/status filters were already applied in #Ids)
    ------------------------------------------------------------
    EXEC sp_executesql
        @SQL,
        N'@ProcessId INT, @UseIST BIT',
        @ProcessId = @ProcessId,
        @UseIST    = @UseIST;

END
GO

/* =====================================================================================
   TEST (read-only) - same parameters the app sends (dates at midnight):

   SET STATISTICS TIME ON;
   EXEC dbo.sp_GetTasks_Export_User    @ProcessId = 17, @FromDate = NULL, @ToDate = NULL, @Status = NULL, @UserId = <her UserId>;
   EXEC dbo.sp_GetTasks_Export_User_v2 @ProcessId = 17, @FromDate = NULL, @ToDate = NULL, @Status = NULL, @UserId = <her UserId>;

   Compare time and row counts - they should be the same (both default to yesterday).
   Also try a month:  @FromDate = '2026-11-01', @ToDate = '2026-11-30'

   OPTIONAL index (run off-hours) - lets step 1 seek by process + date:
   CREATE NONCLUSTERED INDEX IX_Tasks_Process_Completed ON dbo.Tasks (ProcessId, Status, CompletedDate) INCLUDE (ProcessDataId, CreatedDate) WITH (ONLINE = ON);
   CREATE NONCLUSTERED INDEX IX_Tasks_Process_Created   ON dbo.Tasks (ProcessId, CreatedDate) INCLUDE (Status, ProcessDataId, CompletedDate) WITH (ONLINE = ON);

   Check the process data table has an index on ProcessDataId (it should be the primary key):
   EXEC sp_helpindex '<TableName of process 17 from dbo.Processes>';
   ===================================================================================== */

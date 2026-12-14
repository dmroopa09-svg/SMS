/* =====================================================================
   26 - UPMC Medipac AR / OF: correct buckets (option B, recon side only)
   Database : DBK_Recon (KDCSQL06)   SQL Server 2016 RTM compatible
   Agreed with Priya (11-14 Dec 2026) and checked against her summaries:
     AR (50850, GTX_AR*_INV)  : accounts = 13 digits + "AR"
     OF (50851, GXH*_INV)     : accounts = 13 digits + "OF"
     Status from SEQ 1 (insurance client); IPRECLOSE / PRECLOSE are not worked
     Epic Legacy (UPMCMG, UPMCPAS) excluded from Medipac
     Active in System = open on seq 1, assigned BEFORE the file date,
                        and NOT in the latest file of that interface (matched on account number only)
       -> validated: AR 1,288 vs Priya 1,281
   Fixes:
     A. The export processors file an account under UPMCAR / UPMCOF + "Not in System" when their Artiva
        lookup (ZZENCURLOB = 'OFC' / facility filter) misses it, although the account IS in Artiva
        (OF: 2,283 of 2,383). The fix procedure moves those rows to the account's Artiva client and gives
        them their real bucket (Out of Balance / Balanced / Not Active), like the processor would have.
     B. Active in System for the Medipac clients uses the rule above (rules procedure, new step D5),
        instead of the generic rule (seq 99 status, any file ever, client must match).
     C. Open Active in System items that do not meet the rule (wrong format, e.g. 12/7-digit AR,
        no-suffix migration accounts; assigned after the file; in the file) are closed (RStatusID 7).

   Objects
     dbo.Recon_SuffixFileRules             rules per suffix (on/off switch: IsActive)
     dbo.uSP_Recon_MedipacActive_Build     builds #MedipacActive (used by B and C)
     dbo.uSP_Recon_BuildCandidates_v2      + D5, and Medipac clients leave D1
     dbo.uSP_Recon_UpmcMedipac_Fix         A + C, @DryRun = 1 counts only. Backups first.
     dbo.Recon_Medipac_Bkp                 every changed row (undo at the end)

   Order: 1 run this script -> 2 EXEC fix @DryRun = 1 -> 3 EXEC fix @DryRun = 0
          -> 4 add the job step (section 6) -> 5 after the next scheduled rules run: section 7 (counts).
   Switch off at any time: UPDATE dbo.Recon_SuffixFileRules SET IsActive = 0;  (D1 takes the clients back)
   ===================================================================== */
USE DBK_Recon;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------- 1. Rules per suffix ---------- */
IF OBJECT_ID('dbo.Recon_SuffixFileRules', 'U') IS NULL
    CREATE TABLE dbo.Recon_SuffixFileRules
    (
        Suffix          CHAR(2)       NOT NULL CONSTRAINT PK_Recon_SuffixFileRules PRIMARY KEY,
        InterfaceID     INT           NOT NULL,
        AccountLength   INT           NOT NULL,            -- full length incl. suffix (13 digits + 2 = 15)
        FallbackClient  VARCHAR(20)   NOT NULL,            -- what the processor writes when its lookup misses
        ExcludeClients  VARCHAR(200)  NULL,                -- comma list, not Medipac (Epic Legacy)
        HoldStatuses    VARCHAR(200)  NOT NULL CONSTRAINT DF_SFR_Hold DEFAULT ('IPRECLOSE,PRECLOSE'),
        IsActive        BIT           NOT NULL CONSTRAINT DF_SFR_Active DEFAULT (0),
        Notes           NVARCHAR(200) NULL,
        ModifiedDate    DATETIME2(0)  NOT NULL CONSTRAINT DF_SFR_Mod DEFAULT (SYSDATETIME())
    );
GO
MERGE dbo.Recon_SuffixFileRules AS t
USING (VALUES ('AR', 50850, 15, 'UPMCAR', 'UPMCMG,UPMCPAS', N'UPMC Medipac AR (GTX_AR*_INV)'),
              ('OF', 50851, 15, 'UPMCOF', 'UPMCMG,UPMCPAS', N'UPMC Medipac OF (GXH*_INV)')) AS s (Suffix, InterfaceID, AccountLength, FallbackClient, ExcludeClients, Notes)
ON t.Suffix = s.Suffix
WHEN NOT MATCHED THEN INSERT (Suffix, InterfaceID, AccountLength, FallbackClient, ExcludeClients, IsActive, Notes)
     VALUES (s.Suffix, s.InterfaceID, s.AccountLength, s.FallbackClient, s.ExcludeClients, 0, s.Notes);
GO

IF OBJECT_ID('dbo.Recon_Medipac_Bkp', 'U') IS NULL
    CREATE TABLE dbo.Recon_Medipac_Bkp
    (
        BkpId           BIGINT IDENTITY(1,1) NOT NULL CONSTRAINT PK_Recon_Medipac_Bkp PRIMARY KEY,
        TableName       VARCHAR(20)   NOT NULL,     -- 'Recon_Results' / 'Recon_Store'
        RowId           NUMERIC(18,0) NOT NULL,
        Action          VARCHAR(30)   NOT NULL,
        OldClient       VARCHAR(20)   NULL,
        OldRSYSID       NUMERIC(18,0) NULL,
        OldReconTypeId  TINYINT       NULL,
        OldRStatusID    TINYINT       NULL,
        OldVarianceAmt  MONEY         NULL,
        OldModifiedDate DATETIME      NULL,
        ChangedAt       DATETIME2(0)  NOT NULL CONSTRAINT DF_Medipac_Bkp_At DEFAULT (SYSDATETIME())
    );
GO

/* ---------- 2. Candidate builder (caller creates #MedipacActive (SysID NUMERIC(18,0), ReconFileId INT)) ---------- */
IF OBJECT_ID('dbo.uSP_Recon_MedipacActive_Build', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_Recon_MedipacActive_Build AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_Recon_MedipacActive_Build
AS
BEGIN
    SET NOCOUNT ON;
    IF OBJECT_ID('tempdb..#MedipacActive') IS NULL
    BEGIN
        RAISERROR('Create #MedipacActive (SysID NUMERIC(18,0), ReconFileId INT) before calling.', 16, 1);
        RETURN;
    END

    /* Rules with the latest run of their interface */
    DROP TABLE IF EXISTS #MR;
    SELECT r.Suffix, r.AccountLength, r.ExcludeClients, r.HoldStatuses, lr.DataRunID, lr.FileDate
    INTO #MR
    FROM dbo.Recon_SuffixFileRules r WITH (NOLOCK)
    CROSS APPLY (SELECT TOP (1) d.DataRunID, CAST(d.TimeStarted AS DATE) AS FileDate
                 FROM dbo.DataImportRun d WITH (NOLOCK)
                 WHERE d.InterfaceID = r.InterfaceID AND d.Status IN ('TransformCompleted', 'Completed')
                 ORDER BY d.DataRunID DESC) lr
    WHERE r.IsActive = 1;
    IF NOT EXISTS (SELECT 1 FROM #MR) RETURN;

    /* Accounts in those files (index IX_Recon_Store_ReconFileId) */
    DROP TABLE IF EXISTS #MF;
    SELECT DISTINCT st.SystemID, st.AccountNumber
    INTO #MF
    FROM dbo.Recon_Store st WITH (NOLOCK)
    WHERE st.ReconFileId IN (SELECT DataRunID FROM #MR)
    OPTION (MAXDOP 1);
    CREATE CLUSTERED INDEX CX_MF ON #MF (AccountNumber, SystemID);

    DROP TABLE IF EXISTS #MClosed;
    SELECT SystemId, StatusCode INTO #MClosed FROM dbo.Recon_SysStatusCodes WITH (NOLOCK) WHERE IsClosedStatus = 1;

    INSERT INTO #MedipacActive (SysID, ReconFileId)
    SELECT sr.ID, m.DataRunID
    FROM dbo.Recon_SysRecord sr WITH (NOLOCK)
    JOIN dbo.Recon_ClientRules cr WITH (NOLOCK)
      ON cr.ClientId = sr.ClientId AND cr.SystemId = sr.SystemId AND cr.StatusSource = 'SEQ1' AND cr.IsActive = 1
    JOIN #MR m ON RIGHT(RTRIM(sr.AccountNumber), 2) = m.Suffix
    WHERE LEN(RTRIM(sr.AccountNumber)) = m.AccountLength
      AND CHARINDEX(',' + sr.ClientId + ',', ',' + ISNULL(m.ExcludeClients, '') + ',') = 0
      AND sr.AssingedDate < m.FileDate
      -- no seq 1 account (SEQ1Status empty): use the seq 99 status, like the rest of the recon
      AND CHARINDEX(',' + ISNULL(COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status), '') + ',', ',' + m.HoldStatuses + ',') = 0
      AND NOT EXISTS (SELECT 1 FROM #MClosed c WHERE c.SystemId = sr.SystemId
                        AND c.StatusCode = COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status))
      AND NOT EXISTS (SELECT 1 FROM #MF f WHERE f.AccountNumber = sr.AccountNumber AND f.SystemID = sr.SystemId)
    OPTION (MAXDOP 1);

    DROP TABLE IF EXISTS #MR; DROP TABLE IF EXISTS #MF; DROP TABLE IF EXISTS #MClosed;
END
GO

/* ---------- 3. Rules procedure: Medipac clients get D5 instead of D1 ---------- */
IF OBJECT_ID('dbo.uSP_Recon_BuildCandidates_v2', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_Recon_BuildCandidates_v2 AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_Recon_BuildCandidates_v2
AS
/* ---------------------------------------------------------------------
   Builds the Active in System (type 1) and Not Active / Not in System
   (types 3 and 5) candidate lists for uSP_RULE_AllReconTypes_v2.
   SAME RULES as uSP_RULE_AllReconTypes; only the way they are computed
   changed:
     - Recon_Store is matched to Recon_SysRecord ONCE (#v2_Match), instead
       of six separate full-table joins.
     - "Latest file per client" is computed ONCE.
     - NOT IN over full-table joins became NOT EXISTS over small indexed
       temp tables.
   The caller must already have:
     filled  #ReconSysRecord, #ReconStore   (changed-records temp tables)
     created #RCON_GETIXACTIVE, #RCON_GETIXNOTACTIVE (empty)
   --------------------------------------------------------------------- */
BEGIN
    SET NOCOUNT ON;

    DROP TABLE IF EXISTS #v2_Match;
    DROP TABLE IF EXISTS #v2_MatchedSysIds;
    DROP TABLE IF EXISTS #v2_LatestFile;
    DROP TABLE IF EXISTS #v2_UWMrn;
    DROP TABLE IF EXISTS #v2_UnitedTemp;
    DROP TABLE IF EXISTS #v2_Seq1;

    /* SEQ1 clients (Recon_ClientRules, IsActive = 1). Empty = old behaviour. */
    SELECT ClientId, SystemId INTO #v2_Seq1
    FROM dbo.Recon_ClientRules WITH (NOLOCK)
    WHERE StatusSource = 'SEQ1' AND IsActive = 1;

    /* Medipac clients (script 26): SEQ1 clients covered by an ACTIVE suffix rule, minus its exclusions.
       Their Active in System comes from step D5; they leave D1. No active rule = old behaviour. */
    DROP TABLE IF EXISTS #v2_Medipac;
    SELECT DISTINCT s.ClientId, s.SystemId INTO #v2_Medipac
    FROM #v2_Seq1 s
    WHERE EXISTS (SELECT 1 FROM dbo.Recon_SuffixFileRules r WITH (NOLOCK) WHERE r.IsActive = 1)
      AND NOT EXISTS (SELECT 1 FROM dbo.Recon_SuffixFileRules r WITH (NOLOCK)
                      WHERE r.IsActive = 1 AND CHARINDEX(',' + s.ClientId + ',', ',' + ISNULL(r.ExcludeClients, '') + ',') > 0);

    /* A. Every client-file row matched to its Artiva account, ONCE
          (all files, all row statuses, like the old full-table joins) */
    SELECT RST.ID AS StoreID, RST.ReconFileId, RST.SystemID, RST.Client, RST.AccountNumber,
           RSR.ID AS SysID, RSR.Status AS SysStatus,
           CASE WHEN S1.ClientId IS NULL THEN RSR.Status ELSE RSR.SEQ1Status END AS ClosedCheckStatus
    INTO   #v2_Match
    FROM   dbo.Recon_Store RST WITH (NOLOCK)
    INNER JOIN dbo.Recon_SysRecord RSR WITH (NOLOCK)
       ON  RSR.AccountNumber = RST.AccountNumber
       AND RSR.ClientId      = RST.Client
       AND RSR.SystemId      = RST.SystemID
    LEFT JOIN #v2_Seq1 S1 ON S1.ClientId = RST.Client AND S1.SystemId = RST.SystemID
    OPTION (MAXDOP 1);

    SELECT DISTINCT SysID AS ID INTO #v2_MatchedSysIds FROM #v2_Match
    OPTION (MAXDOP 1);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (111, 'cand: Store x SysRecord match'); RAISERROR('111. cand: Store x SysRecord match', 0, 1) WITH NOWAIT;
    CREATE UNIQUE CLUSTERED INDEX CX_v2_MSI ON #v2_MatchedSysIds (ID);

    /* B. Latest client file per client (= old ROW_NUMBER ... RN = 1) */
    SELECT SystemID, Client, MAX(ReconFileId) AS ReconFileId
    INTO   #v2_LatestFile
    FROM   dbo.Recon_Store WITH (NOLOCK)
    GROUP BY SystemID, Client
    OPTION (MAXDOP 1);
    CREATE CLUSTERED INDEX CX_v2_LF ON #v2_LatestFile (SystemID, Client);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (112, 'cand: latest file per client'); RAISERROR('112. cand: latest file per client', 0, 1) WITH NOWAIT;

    /* C. UnitedWestlabs: Artiva accounts that share an MRN with an account
          matched to a client file (= old #UNITEDTEMP, limited to UW first) */
    SELECT DISTINCT S2.ClientId, S2.MedicalRecord
    INTO   #v2_UWMrn
    FROM   #v2_Match M
    INNER JOIN dbo.Recon_SysRecord S2 WITH (NOLOCK) ON S2.ID = M.SysID
    WHERE  M.Client IN (SELECT ClientID FROM dbo.Recon_Clients WITH (NOLOCK) WHERE ClientName = 'UnitedWestlabs-RM')
    OPTION (MAXDOP 1);

    SELECT RSR.ID
    INTO   #v2_UnitedTemp
    FROM   dbo.Recon_SysRecord RSR WITH (NOLOCK)
    INNER JOIN #v2_UWMrn U ON U.ClientId = RSR.ClientId AND U.MedicalRecord = RSR.MedicalRecord
    WHERE  RSR.ClientId IN (SELECT ClientID FROM dbo.Recon_Clients WITH (NOLOCK) WHERE ClientName = 'UnitedWestlabs-RM')
    OPTION (MAXDOP 1);
    CREATE CLUSTERED INDEX CX_v2_UT ON #v2_UnitedTemp (ID);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (113, 'cand: UnitedWestlabs MRN list'); RAISERROR('113. cand: UnitedWestlabs MRN list', 0, 1) WITH NOWAIT;

    /* D. ACTIVE IN SYSTEM (type 1): active in Artiva, in no client file */
    INSERT INTO #RCON_GETIXACTIVE (ID, ReconFileId, RN, ReconTypeId)
    -- D1. Standard clients (closed = Status)
    SELECT RSR.ID, LF.ReconFileId, 1, 1
    FROM   dbo.Recon_SysRecord RSR WITH (NOLOCK)
    INNER JOIN #v2_LatestFile LF ON LF.SystemID = RSR.SystemId AND LF.Client = RSR.ClientId
    WHERE  NOT EXISTS (SELECT 1 FROM dbo.Recon_SysStatusCodes RSC WITH (NOLOCK)
                       WHERE RSC.IsClosedStatus = 1 AND RSC.SystemId = RSR.SystemId AND RSC.StatusCode = RSR.Status)
      AND  NOT EXISTS (SELECT 1 FROM #v2_MatchedSysIds M WHERE M.ID = RSR.ID)
      AND  RSR.ClientId NOT IN ('AHMEDP','AHCANP','MGMC','NHMC','SJHMC','UPMCMG','UPMCPAS')
      AND  NOT EXISTS (SELECT 1 FROM #v2_Medipac MP WHERE MP.ClientId = RSR.ClientId AND MP.SystemId = RSR.SystemId)   -- script 26
    UNION
    -- D2. UPMC (closed = SEQ1Status, AR accounts only, no pre-close)
    SELECT RSR.ID, LF.ReconFileId, 1, 1
    FROM   dbo.Recon_SysRecord RSR WITH (NOLOCK)
    INNER JOIN #v2_LatestFile LF ON LF.SystemID = RSR.SystemId AND LF.Client = RSR.ClientId
    WHERE  NOT EXISTS (SELECT 1 FROM dbo.Recon_SysStatusCodes RSC WITH (NOLOCK)
                       WHERE RSC.IsClosedStatus = 1 AND RSC.SystemId = RSR.SystemId AND RSC.StatusCode = RSR.SEQ1Status)
      AND  NOT EXISTS (SELECT 1 FROM #v2_MatchedSysIds M WHERE M.ID = RSR.ID)
      AND  RSR.ClientId IN (SELECT ClientID FROM dbo.Recon_Clients WITH (NOLOCK) WHERE ClientId IN ('UPMCMG','UPMCPAS'))
      AND  RSR.AccountNumber LIKE '%AR%'
      AND  RSR.SEQ1Status NOT IN ('IPRECLOSE','PRECLOSE')
    UNION
    -- D3. UnitedWestlabs (closed = SEQ1Status, matched by MRN)
    SELECT RSR.ID, LF.ReconFileId, 1, 1
    FROM   dbo.Recon_SysRecord RSR WITH (NOLOCK)
    INNER JOIN #v2_LatestFile LF ON LF.SystemID = RSR.SystemId AND LF.Client = RSR.ClientId
    WHERE  NOT EXISTS (SELECT 1 FROM dbo.Recon_SysStatusCodes RSC WITH (NOLOCK)
                       WHERE RSC.IsClosedStatus = 1 AND RSC.SystemId = RSR.SystemId AND RSC.StatusCode = RSR.SEQ1Status)
      AND  NOT EXISTS (SELECT 1 FROM #v2_UnitedTemp U WHERE U.ID = RSR.ID)
      AND  RSR.ClientId IN (SELECT ClientID FROM dbo.Recon_Clients WITH (NOLOCK) WHERE ClientName = 'UnitedWestlabs-RM')
    UNION
    -- D4. AHMEDP / AHCANP (unchanged: changed-records temp tables, AR-prefix key)
    SELECT RSR.ID, CLT.ReconFileId, CLT.RN, 1
    FROM   #ReconSysRecord RSR
    LEFT JOIN dbo.Recon_SysStatusCodes RSC WITH (NOLOCK)
           ON RSC.IsClosedStatus = 1 AND RSC.SystemId = RSR.SystemId AND RSR.Status = RSC.StatusCode
    INNER JOIN (
        SELECT RST.ReconFileId, RST.SystemID, RST.Client AS Client,
               ROW_NUMBER() OVER (PARTITION BY RST.Client, RST.SystemID ORDER BY RST.ReconFileId DESC) RN
        FROM (SELECT DISTINCT RST.SystemID, RST.ReconFileId, RST.Client FROM #ReconStore RST) RST
    ) CLT ON CLT.SystemID = RSR.SystemId AND CLT.Client = RSR.ClientId AND CLT.RN = 1
    WHERE  RSC.StatusCode IS NULL
      AND  RSR.ID NOT IN (SELECT RSR2.ID
                          FROM #ReconStore RST2
                          INNER JOIN #ReconSysRecord RSR2
                             ON 'AR' + RSR2.RecId + '-' + RSR2.AccountNumber = RST2.AccountNumber
                            AND RSR2.ClientId = RST2.Client AND RSR2.SystemId = RST2.SystemID)
      AND  RSR.ClientId IN ('AHMEDP','AHCANP')
    OPTION (MAXDOP 1);

    /* D5. UPMC Medipac AR / OF (script 26): seq 1 open, 13 digits + suffix, assigned before the file,
           not in the latest file of that interface (account number only) */
    IF EXISTS (SELECT 1 FROM #v2_Medipac)
    BEGIN
        DROP TABLE IF EXISTS #MedipacActive;
        CREATE TABLE #MedipacActive (SysID NUMERIC(18,0) NOT NULL, ReconFileId INT NULL);
        EXEC dbo.uSP_Recon_MedipacActive_Build;
        INSERT INTO #RCON_GETIXACTIVE (ID, ReconFileId, RN, ReconTypeId)
        SELECT m.SysID, m.ReconFileId, 1, 1 FROM #MedipacActive m
        WHERE NOT EXISTS (SELECT 1 FROM #RCON_GETIXACTIVE a WHERE a.ID = m.SysID);
        INSERT INTO dbo.Recon_StepTiming (StepNo, StepName, RowsCount) VALUES (117, 'cand: Medipac Active in System', @@ROWCOUNT);
        DROP TABLE IF EXISTS #MedipacActive;
    END

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (114, 'cand: Active in System list'); RAISERROR('114. cand: Active in System list', 0, 1) WITH NOWAIT;
    /* E. NOT ACTIVE IN SYSTEM (type 3) and NOT IN SYSTEM (type 5) */
    INSERT INTO #RCON_GETIXNOTACTIVE (SystemId, RSID, RSYSID, ReconFileId, ReconTypeId, RecordOrder, Client, AccountNumber)
    SELECT NAT.SystemId, NAT.RSID, NAT.RSYSID, NAT.ReconFileId, NAT.ReconTypeId, NAT.RecordOrder, NAT.Client, NAT.AccountNumber
    FROM (
        -- E1. Closed in Artiva, present in a client file (all files; was a full Store x SysRecord join)
        SELECT M.SystemID AS SystemId, M.StoreID AS RSID, M.SysID AS RSYSID, M.ReconFileId, 3 AS ReconTypeId,
               ROW_NUMBER() OVER (PARTITION BY M.SystemID, M.Client, M.AccountNumber ORDER BY M.ReconFileId DESC) AS RecordOrder,
               M.Client, M.AccountNumber
        FROM   #v2_Match M
        INNER JOIN dbo.Recon_SysStatusCodes RSC WITH (NOLOCK)
                ON RSC.SystemId = M.SystemID AND M.ClosedCheckStatus = RSC.StatusCode   -- Status, or SEQ1Status for SEQ1 clients
        WHERE  RSC.IsClosedStatus = 1 AND RSC.StatusCode IS NOT NULL AND M.Client NOT IN ('AHMEDP','AHCANP')

        UNION

        -- E2. AHMEDP / AHCANP closed in Artiva (unchanged)
        SELECT RSR.[SystemId], RST.[ID], RSR.[ID], RST.[ReconFileId], 3,
               ROW_NUMBER() OVER (PARTITION BY RSR.[SystemId], RSR.[ClientId], RSR.[AccountNumber] ORDER BY RST.ReconFileId DESC),
               RST.[Client], RST.[AccountNumber]
        FROM   #ReconStore RST
        INNER JOIN #ReconSysRecord RSR
                ON 'AR' + RSR.RecId + '-' + RSR.[AccountNumber] = RST.[AccountNumber] AND RSR.[ClientId] = RST.[Client] AND RSR.[SystemId] = RST.[SystemID]
        INNER JOIN dbo.Recon_SysStatusCodes RSC WITH (NOLOCK)
                ON RSC.[SystemId] = RSR.SystemId AND RSR.[Status] = RSC.[StatusCode]
        WHERE  RST.[RowStatus] = 0 AND RSC.[IsClosedStatus] = 1 AND RSC.[StatusCode] IS NOT NULL AND RST.Client IN ('AHMEDP','AHCANP')

        UNION

        -- E3. Not in Artiva, standard clients (unchanged)
        SELECT RST.[SystemId], RST.[ID], RSR.[ID], RST.[ReconFileId], 5,
               ROW_NUMBER() OVER (PARTITION BY RST.[SystemId], RST.[Client], RST.[AccountNumber] ORDER BY RST.ReconFileId DESC),
               RST.[Client], RST.[AccountNumber]
        FROM   #ReconStore RST
        LEFT JOIN #ReconSysRecord RSR
               ON RSR.[AccountNumber] = RST.[AccountNumber] AND RSR.[ClientId] = RST.[Client] AND RSR.[SystemId] = RST.[SystemID]
        WHERE  RST.[RowStatus] = 0 AND RSR.[SystemId] IS NULL AND RST.Client NOT IN ('AHMEDP','AHCANP')

        UNION

        -- E4. Not in Artiva, AHMEDP / AHCANP (unchanged)
        SELECT RST.[SystemId], RST.[ID], RSR.[ID], RST.[ReconFileId], 5,
               ROW_NUMBER() OVER (PARTITION BY RST.[SystemId], RST.[Client], RST.[AccountNumber] ORDER BY RST.ReconFileId DESC),
               RST.[Client], RST.[AccountNumber]
        FROM   #ReconStore RST
        LEFT JOIN #ReconSysRecord RSR
               ON 'AR' + RSR.RecId + '-' + RSR.[AccountNumber] = RST.[AccountNumber] AND RSR.[ClientId] = RST.[Client] AND RSR.[SystemId] = RST.[SystemID]
        WHERE  RST.[RowStatus] = 0 AND RSR.[SystemId] IS NULL AND RST.Client IN ('AHMEDP','AHCANP')

        UNION

        -- E5. ZOOMCARE not in Artiva (full file; looks up only ZOOMCARE rows now)
        SELECT RST.[SystemID], RST.[ID], CAST(NULL AS NUMERIC(18,0)), RST.[ReconFileId], 5,
               ROW_NUMBER() OVER (PARTITION BY RST.[SystemID], RST.[Client], RST.[AccountNumber] ORDER BY RST.ReconFileId DESC),
               RST.[Client], RST.[AccountNumber]
        FROM   dbo.Recon_Store RST WITH (NOLOCK)
        WHERE  RST.[RowStatus] = 0
          AND  RST.Client IN (SELECT ClientID FROM dbo.Recon_Clients WITH (NOLOCK) WHERE ClientName IN ('ZOOMCARE-RM-RM'))
          AND  NOT EXISTS (SELECT 1 FROM dbo.Recon_SysRecord RSR WITH (NOLOCK)
                           WHERE RSR.[AccountNumber] = RST.[AccountNumber] AND RSR.[ClientId] = RST.[Client] AND RSR.[SystemId] = RST.[SystemID])
    ) NAT
    WHERE NAT.RecordOrder = 1
    OPTION (MAXDOP 1);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (115, 'cand: Not Active / Not in Sys list'); RAISERROR('115. cand: Not Active / Not in Sys list', 0, 1) WITH NOWAIT;

    /* F. Client filters (Recon_ClientReconFilters, IsActive = 1). Empty = old behaviour.
          ZERO_HOST_BALANCE: no Not Active (3) / Not in System (5) result when the client file
          balance (Recon_Store.Balance) is 0. The Artiva balance is not looked at. */
    IF EXISTS (SELECT 1 FROM dbo.Recon_ClientReconFilters WITH (NOLOCK) WHERE IsActive = 1)
    BEGIN
        DELETE N
        FROM   #RCON_GETIXNOTACTIVE N
        INNER JOIN dbo.Recon_Store RST WITH (NOLOCK) ON RST.ID = N.RSID
        INNER JOIN dbo.Recon_ClientReconFilters F WITH (NOLOCK)
                ON F.ClientId = N.Client AND F.SystemId = N.SystemId AND F.ReconTypeId = N.ReconTypeId
               AND F.FilterCode = 'ZERO_HOST_BALANCE' AND F.IsActive = 1
        WHERE  ISNULL(RST.Balance, 0) = 0
        OPTION (MAXDOP 1);
        INSERT INTO dbo.Recon_StepTiming (StepNo, StepName, RowsCount) VALUES (116, 'cand: zero host balance filter', @@ROWCOUNT);
    END

    DROP TABLE IF EXISTS #v2_Match;
    DROP TABLE IF EXISTS #v2_MatchedSysIds;
    DROP TABLE IF EXISTS #v2_LatestFile;
    DROP TABLE IF EXISTS #v2_UWMrn;
    DROP TABLE IF EXISTS #v2_UnitedTemp;
    DROP TABLE IF EXISTS #v2_Seq1;
    DROP TABLE IF EXISTS #v2_Medipac;
END
GO

/* ---------- 4. Fix procedure: A (misfiled rows) + C (wrong Active in System) ---------- */
IF OBJECT_ID('dbo.uSP_Recon_UpmcMedipac_Fix', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_Recon_UpmcMedipac_Fix AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_Recon_UpmcMedipac_Fix
    @DryRun BIT = 1          -- 1 = counts only, 0 = change (backup first)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF NOT EXISTS (SELECT 1 FROM dbo.Recon_SuffixFileRules WITH (NOLOCK) WHERE IsActive = 1)
    BEGIN
        PRINT 'No active rule in dbo.Recon_SuffixFileRules - nothing to do.';
        RETURN;
    END

    /* ===== A. Rows the processor filed under the fallback client, but the account IS in Artiva ===== */
    DROP TABLE IF EXISTS #Runs;
    SELECT r.Suffix, r.FallbackClient, r.HoldStatuses, lr.DataRunID
    INTO #Runs
    FROM dbo.Recon_SuffixFileRules r WITH (NOLOCK)
    CROSS APPLY (SELECT TOP (1) d.DataRunID FROM dbo.DataImportRun d WITH (NOLOCK)
                 WHERE d.InterfaceID = r.InterfaceID AND d.Status IN ('TransformCompleted', 'Completed')
                 ORDER BY d.DataRunID DESC) lr
    WHERE r.IsActive = 1;

    DROP TABLE IF EXISTS #Closed;
    SELECT SystemId, StatusCode INTO #Closed FROM dbo.Recon_SysStatusCodes WITH (NOLOCK) WHERE IsClosedStatus = 1;

    -- the best Artiva account per misfiled row: open on seq 1 first, then the most recently updated
    DROP TABLE IF EXISTS #Move;
    ;WITH c AS (
        SELECT st.ID AS StoreID, st.Client AS OldClient, st.Balance AS FileBalance, ru.HoldStatuses,
               sr.ID AS SysID, sr.ClientId AS NewClient, sr.Balance AS SysBalance,
               COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status) AS SEQ1Status,
               ROW_NUMBER() OVER (PARTITION BY st.ID
                                  ORDER BY CASE WHEN cl.StatusCode IS NULL THEN 0 ELSE 1 END, sr.ModifiedDate DESC, sr.ID DESC) AS rn,
               CASE WHEN cl.StatusCode IS NULL THEN 0 ELSE 1 END AS IsClosed
        FROM #Runs ru
        JOIN dbo.Recon_Store st WITH (NOLOCK) ON st.ReconFileId = ru.DataRunID AND st.Client = ru.FallbackClient
        JOIN dbo.Recon_SysRecord sr WITH (NOLOCK) ON sr.AccountNumber = st.AccountNumber AND sr.SystemId = st.SystemID
        LEFT JOIN #Closed cl ON cl.SystemId = sr.SystemId AND cl.StatusCode = COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status)
    )
    SELECT StoreID, OldClient, NewClient, SysID, FileBalance, SysBalance,
           CASE WHEN IsClosed = 1 THEN 3                                                        -- Not Active in System
                WHEN ISNULL(FileBalance, 0) = ISNULL(SysBalance, 0) THEN 4                      -- Balanced
                WHEN CHARINDEX(',' + ISNULL(SEQ1Status, '') + ',', ',' + HoldStatuses + ',') > 0 THEN 0   -- pre-close: not worked
                ELSE 2 END AS NewType                                                           -- Out of Balance
    INTO #Move
    FROM c WHERE rn = 1
    OPTION (MAXDOP 1);
    CREATE CLUSTERED INDEX CX_Move ON #Move (StoreID);

    SELECT 'A. Misfiled rows found in Artiva' AS Step, m.OldClient AS FiledUnder,
           CASE m.NewType WHEN 2 THEN 'Out of Balance' WHEN 3 THEN 'Not Active in System' WHEN 4 THEN 'Balanced'
                          ELSE 'Pre-close (closed, not worked)' END AS NewBucket,
           COUNT(*) AS Rows_
    FROM #Move m GROUP BY m.OldClient, m.NewType ORDER BY m.OldClient, m.NewType;

    /* ===== C. Open Active in System for Medipac clients that do not meet the rule ===== */
    DROP TABLE IF EXISTS #MedipacActive;
    CREATE TABLE #MedipacActive (SysID NUMERIC(18,0) NOT NULL, ReconFileId INT NULL);
    EXEC dbo.uSP_Recon_MedipacActive_Build;
    CREATE CLUSTERED INDEX CX_MA ON #MedipacActive (SysID);

    DROP TABLE IF EXISTS #Medipac;
    SELECT DISTINCT cr.ClientId, cr.SystemId INTO #Medipac
    FROM dbo.Recon_ClientRules cr WITH (NOLOCK)
    WHERE cr.StatusSource = 'SEQ1' AND cr.IsActive = 1
      AND NOT EXISTS (SELECT 1 FROM dbo.Recon_SuffixFileRules r WITH (NOLOCK)
                      WHERE r.IsActive = 1 AND CHARINDEX(',' + cr.ClientId + ',', ',' + ISNULL(r.ExcludeClients, '') + ',') > 0);

    DROP TABLE IF EXISTS #CloseAiS;
    SELECT rr.ID, rr.RStatusID, rr.ModifiedDate, sr.ClientId,
           CASE WHEN RIGHT(RTRIM(sr.AccountNumber), 2) NOT IN ('AR', 'OF') THEN 'no AR/OF suffix (migration)'
                WHEN LEN(RTRIM(sr.AccountNumber)) <> 15 THEN 'not 13 digits + suffix'
                ELSE 'in the file / assigned after it / closed or pre-close on seq 1' END AS Reason
    INTO #CloseAiS
    FROM dbo.Recon_Results rr WITH (NOLOCK)
    JOIN dbo.Recon_SysRecord sr WITH (NOLOCK) ON sr.ID = rr.RSYSID
    JOIN #Medipac mp ON mp.ClientId = sr.ClientId AND mp.SystemId = sr.SystemId
    WHERE rr.ReconTypeId = 1
      AND rr.RStatusID NOT IN (1, 6, 7, 8, 9)
      AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID)        -- leave items being worked
      AND NOT EXISTS (SELECT 1 FROM #MedipacActive ma WHERE ma.SysID = rr.RSYSID)
    OPTION (MAXDOP 1);

    SELECT 'C. Active in System to close' AS Step, Reason, COUNT(*) AS Items
    FROM #CloseAiS GROUP BY Reason ORDER BY Items DESC;
    SELECT 'C. Valid Active in System (rule)' AS Step, COUNT(*) AS Accounts FROM #MedipacActive;

    IF @DryRun = 1
    BEGIN
        PRINT 'Dry run: nothing changed. Check the counts, then EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 0;';
        RETURN;
    END

    /* ---- A: move the Store rows to the Artiva client (the Store trigger queues them for the rules job:
            remove exactly those queue rows again, so the rules job does not process UPMC twice) ---- */
    DECLARE @MaxQ BIGINT = (SELECT ISNULL(MAX(ID), 0) FROM dbo.Recon_Sys_Store_LatestRecords WITH (NOLOCK));
    DECLARE @n INT = 0;
    BEGIN TRAN;
        INSERT INTO dbo.Recon_Medipac_Bkp (TableName, RowId, Action, OldClient)
        SELECT 'Recon_Store', st.ID, 'A: client from Artiva', st.Client
        FROM dbo.Recon_Store st JOIN #Move m ON m.StoreID = st.ID;

        UPDATE st SET st.Client = m.NewClient
        FROM dbo.Recon_Store st JOIN #Move m ON m.StoreID = st.ID
        WHERE st.Client = m.OldClient;
        SET @n = @@ROWCOUNT;

        DELETE q FROM dbo.Recon_Sys_Store_LatestRecords q
        WHERE q.ID > @MaxQ AND q.R_ID IN (SELECT StoreID FROM #Move);

        INSERT INTO dbo.Recon_Medipac_Bkp (TableName, RowId, Action, OldRSYSID, OldReconTypeId, OldRStatusID, OldVarianceAmt, OldModifiedDate)
        SELECT 'Recon_Results', rr.ID, 'A: real bucket', rr.RSYSID, rr.ReconTypeId, rr.RStatusID, rr.VarianceAmt, rr.ModifiedDate
        FROM dbo.Recon_Results rr JOIN #Move m ON m.StoreID = rr.RSID
        WHERE rr.ReconTypeId = 5;

        UPDATE rr
        SET rr.RSYSID      = m.SysID,
            rr.ReconTypeId = CASE WHEN m.NewType = 0 THEN rr.ReconTypeId ELSE m.NewType END,
            rr.RStatusID   = CASE WHEN m.NewType = 0 THEN 7 ELSE 0 END,
            rr.VarianceAmt = ISNULL(m.FileBalance, 0) - ISNULL(m.SysBalance, 0),
            rr.ModifiedDate = GETDATE(), rr.ModifiedBy = 0
        FROM dbo.Recon_Results rr JOIN #Move m ON m.StoreID = rr.RSID
        WHERE rr.ReconTypeId = 5;
    COMMIT;
    PRINT CONCAT('A: ', @n, ' file rows moved to their Artiva client and given their real bucket.');

    /* ---- C: close wrong Active in System, in batches ---- */
    DECLARE @done INT = 0, @b INT = 1;
    WHILE @b > 0
    BEGIN
        BEGIN TRAN;
            DROP TABLE IF EXISTS #B;
            SELECT TOP (2000) ID, RStatusID, ModifiedDate INTO #B FROM #CloseAiS ORDER BY ID;
            SET @b = @@ROWCOUNT;
            IF @b > 0
            BEGIN
                INSERT INTO dbo.Recon_Medipac_Bkp (TableName, RowId, Action, OldReconTypeId, OldRStatusID, OldModifiedDate)
                SELECT 'Recon_Results', ID, 'C: close Active in System', 1, RStatusID, ModifiedDate FROM #B;
                UPDATE rr SET rr.RStatusID = 7, rr.ModifiedDate = GETDATE()
                FROM dbo.Recon_Results rr JOIN #B b ON b.ID = rr.ID
                WHERE rr.RStatusID NOT IN (1, 6, 7, 8, 9);
                SET @done += @@ROWCOUNT;
                DELETE c FROM #CloseAiS c JOIN #B b ON b.ID = c.ID;
            END
        COMMIT;
    END
    PRINT CONCAT('C: ', @done, ' Active in System items closed (RStatusID 7).');
END
GO

/* ---------- 5. Switch on ---------- */
UPDATE dbo.Recon_SuffixFileRules SET IsActive = 1, ModifiedDate = SYSDATETIME() WHERE IsActive = 0;
GO
/* Then:  EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 1;   -- counts
          EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 0;   -- change                                     */

/* ---------- 6. Job step: run the fix after every rules run ----------
   Find the job and step:   SELECT j.name, s.step_id, s.step_name FROM msdb.dbo.sysjobs j
                            JOIN msdb.dbo.sysjobsteps s ON s.job_id = j.job_id WHERE s.command LIKE '%uSP_RULES%';
   Add it AFTER the rules step (replace <job name> and <rules step id + 1>; set the rules step's
   "on success" to go to the next step):
EXEC msdb.dbo.sp_add_jobstep @job_name = N'<job name>', @step_id = <rules step id + 1>,
     @step_name = N'UPMC Medipac fix (script 26)', @subsystem = N'TSQL', @database_name = N'DBK_Recon',
     @command = N'SET QUOTED_IDENTIFIER ON; EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 0;',
     @on_success_action = 1, @on_fail_action = 2;
*/

/* ---------- 7. Counts to compare with Priya (run after the next scheduled rules run) ----------
DECLARE @AR INT = (SELECT TOP 1 DataRunID FROM dbo.DataImportRun WITH (NOLOCK) WHERE InterfaceID = 50850 ORDER BY DataRunID DESC);
DECLARE @OF INT = (SELECT TOP 1 DataRunID FROM dbo.DataImportRun WITH (NOLOCK) WHERE InterfaceID = 50851 ORDER BY DataRunID DESC);
SELECT x.Suffix, x.Bucket, x.Open_, x.InGrace, p.Priya
FROM (
    SELECT RIGHT(RTRIM(COALESCE(st.AccountNumber, sr.AccountNumber)), 2) AS Suffix,
           CASE rr.ReconTypeId WHEN 1 THEN 'Active in System' WHEN 2 THEN 'Out of Balance'
                               WHEN 3 THEN 'Not Active in System' WHEN 5 THEN 'Not in System' END AS Bucket,
           SUM(CASE WHEN rr.RStatusID NOT IN (1, 6, 7, 8, 9) THEN 1 ELSE 0 END) AS Open_,
           SUM(CASE WHEN rr.RStatusID = 9 THEN 1 ELSE 0 END) AS InGrace
    FROM dbo.Recon_Results rr WITH (NOLOCK)
    LEFT JOIN dbo.Recon_Store st WITH (NOLOCK) ON st.ID = rr.RSID AND rr.RSID <> 0
    LEFT JOIN dbo.Recon_SysRecord sr WITH (NOLOCK) ON sr.ID = rr.RSYSID
    WHERE rr.ReconTypeId IN (1, 2, 3, 5)
      AND (rr.ReconFileId IN (@AR, @OF))
      AND COALESCE(st.Client, sr.ClientId) NOT IN ('UPMCMG', 'UPMCPAS')
    GROUP BY RIGHT(RTRIM(COALESCE(st.AccountNumber, sr.AccountNumber)), 2), rr.ReconTypeId
) x
LEFT JOIN (VALUES ('AR', 'Out of Balance', 1581), ('AR', 'Active in System', 1281), ('AR', 'Not Active in System', 99), ('AR', 'Not in System', 24),
                  ('OF', 'Out of Balance', 1212), ('OF', 'Active in System', 2149), ('OF', 'Not Active in System', 20), ('OF', 'Not in System', 101))
          p (Suffix, Bucket, Priya) ON p.Suffix = x.Suffix AND p.Bucket = x.Bucket
WHERE x.Suffix IN ('AR', 'OF')
ORDER BY x.Suffix, x.Bucket
OPTION (MAXDOP 1);
-- Not in System sits in the 5-day grace period (status 9): compare Open_ + InGrace with Priya.
*/

/* ---------- UNDO ----------
-- UPDATE dbo.Recon_SuffixFileRules SET IsActive = 0;          -- rules go back to D1 for these clients
-- Results:
-- UPDATE rr SET rr.RSYSID = ISNULL(b.OldRSYSID, rr.RSYSID), rr.ReconTypeId = b.OldReconTypeId,
--        rr.RStatusID = b.OldRStatusID, rr.VarianceAmt = ISNULL(b.OldVarianceAmt, rr.VarianceAmt), rr.ModifiedDate = b.OldModifiedDate
-- FROM dbo.Recon_Results rr JOIN dbo.Recon_Medipac_Bkp b ON b.TableName = 'Recon_Results' AND b.RowId = rr.ID;
-- Store (then remove the queue rows the trigger adds, as in step A):
-- UPDATE st SET st.Client = b.OldClient FROM dbo.Recon_Store st JOIN dbo.Recon_Medipac_Bkp b ON b.TableName = 'Recon_Store' AND b.RowId = st.ID;
*/

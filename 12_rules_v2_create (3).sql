/* =====================================================================
   12 - Recon v2 procedures (replaces the earlier 12; safe to re-run)
   Updated 2026-12-04: step 101 builds #ReconSysRecord from IDs first (same rows).
   Updated 2026-12-04: MAXDOP 1 on all candidate-builder statements and the
   big temp-table builds (parallel plans were stalling on CXPACKET).
   Updated 2026-12-04: timing marker after each rules step (Recon_StepTiming,
   steps 100-115). Logic unchanged.
   Database : DBK_Recon  (SQL Server 2016 RTM compatible)
   Safe to run anytime: only CREATES new objects. The job keeps calling
   the current procedures until script 14.

   Creates:
   1. Recon_ClientRules           settings table (first step of the
                                  configurable engine). Seeded with UPMCMG /
                                  UPMCPAS as SEQ1 clients, INACTIVE.
   2. uSP_Recon_BuildCandidates_v2  one Store-to-SysRecord match instead of six.
   3. uSP_RULE_AllReconTypes_v2     same writes as today; SEQ1-aware.
   4. uSP_UpdateStatusClosed_OnResolving_v2  same as today; SEQ1-aware.
   5. uSP_Recon_CleanupOrphanResults  removes results whose file was deleted
                                  from DataImportRun by uSP_StoreImportRun.

   Priya #1 / #4 (closed accounts in Out of Balance; sequence 99 vs 1):
   for clients ACTIVE in Recon_ClientRules with StatusSource = 'SEQ1', every
   open/closed check uses SEQ1Status instead of Status:
     - Out of Balance: only accounts NOT closed on SEQ1Status
     - Not Active in System: accounts closed on SEQ1Status
     - existing results of accounts closed on SEQ1Status -> Inactive
     - OnResolving uses SEQ1Status for these clients (it already did for
       the UPMC interfaces 50849/50850/50851/50951; kept)
   While every row is IsActive = 0, the v2 procedures behave exactly like
   today's. Script 15 previews which accounts move before you switch it on.
   ===================================================================== */
USE DBK_Recon;
GO

IF OBJECT_ID('dbo.Recon_StepTiming', 'U') IS NULL
    CREATE TABLE dbo.Recon_StepTiming
    (
        Id        INT IDENTITY(1,1) NOT NULL CONSTRAINT PK_Recon_StepTiming PRIMARY KEY,
        RunTime   DATETIME2(3) NOT NULL CONSTRAINT DF_Recon_StepTiming_Time DEFAULT (SYSDATETIME()),
        StepNo    INT          NOT NULL,
        StepName  VARCHAR(50)  NOT NULL,
        RowsCount BIGINT       NULL
    );
GO

/* ---------- Rule settings (first step of the configurable engine) ---------- */
IF OBJECT_ID('dbo.Recon_ClientRules', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.Recon_ClientRules
    (
        ClientId     VARCHAR(20)   NOT NULL,
        SystemId     INT           NOT NULL,
        StatusSource VARCHAR(10)   NOT NULL CONSTRAINT CK_Recon_ClientRules_Source CHECK (StatusSource IN ('SEQ1')),
        IsActive     BIT           NOT NULL CONSTRAINT DF_Recon_ClientRules_Active DEFAULT (0),
        Notes        NVARCHAR(200) NULL,
        ModifiedDate DATETIME2(0)  NOT NULL CONSTRAINT DF_Recon_ClientRules_Mod DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_Recon_ClientRules PRIMARY KEY (ClientId, SystemId, StatusSource)
    );
END
GO

/* Seed: the UPMC client IDs the current code already treats as SEQ1 (Active in System rule).
   Inserted INACTIVE. Add other UPMC client IDs after Priya confirms. */
INSERT INTO dbo.Recon_ClientRules (ClientId, SystemId, StatusSource, IsActive, Notes)
SELECT rc.ClientID, rc.SystemID, 'SEQ1', 0, N'Priya #1/#4: closed by SEQ1Status -> Not Active, not Out of Balance'
FROM dbo.Recon_Clients rc WITH (NOLOCK)
WHERE rc.ClientID IN ('UPMCMG', 'UPMCPAS')
  AND NOT EXISTS (SELECT 1 FROM dbo.Recon_ClientRules r
                  WHERE r.ClientId = rc.ClientID AND r.SystemId = rc.SystemID AND r.StatusSource = 'SEQ1');
GO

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

    DROP TABLE IF EXISTS #v2_Match;
    DROP TABLE IF EXISTS #v2_MatchedSysIds;
    DROP TABLE IF EXISTS #v2_LatestFile;
    DROP TABLE IF EXISTS #v2_UWMrn;
    DROP TABLE IF EXISTS #v2_UnitedTemp;
    DROP TABLE IF EXISTS #v2_Seq1;
END
GO


IF OBJECT_ID('dbo.uSP_RULE_AllReconTypes_v2', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_RULE_AllReconTypes_v2 AS RETURN;');
GO
ALTER PROCEDURE [dbo].[uSP_RULE_AllReconTypes_v2]

AS
BEGIN
    -- SET NOCOUNT ON added to prevent extra result sets from interfering with SELECT statements.
    SET NOCOUNT ON;

 SELECT * INTO #TEMPDATAIMPORTRUN FROM DataImportRun WHERE INTERFACEid IN (50849, 50850, 50851)

 --SELECT * INTO #RECON_Clients FROM Recon_Clients(NOLOCK) WHERE ClientName like '%upmc%'
   SELECT * INTO #RECON_Clients FROM Recon_Clients(NOLOCK) WHERE ClientName in ('UPMC-EOS','UPMC_EPIC-EOS','UnitedWestlabs-RM','PBS-EOS-EOS','ZOOMCARE-RM-RM')


 /* v2: clients whose open/closed status comes from SEQ1Status (Recon_ClientRules, IsActive = 1).
    Empty table or IsActive = 0 everywhere = exactly the old behaviour. */
 DROP TABLE IF EXISTS #Seq1Clients;
 SELECT ClientId, SystemId INTO #Seq1Clients
 FROM dbo.Recon_ClientRules WITH (NOLOCK)
 WHERE StatusSource = 'SEQ1' AND IsActive = 1;


 SELECT * INTO #RECON_SYS_TEMP FROM Recon_Sys_Store_LatestRecords(NOLOCK) WHERE Table_Type = 1

 SELECT * INTO #RECON_STORE_TEMP FROM Recon_Sys_Store_LatestRecords(NOLOCK) WHERE Table_Type = 2

 DECLARE @RSTORECOUNT INT = NULL, @RSYSCOUNT INT = NULL;
 SELECT @RSTORECOUNT = COUNT(*) FROM #RECON_SYS_TEMP
 SELECT @RSYSCOUNT = COUNT(*) FROM #RECON_STORE_TEMP

 IF(@RSTORECOUNT > 0 OR @RSYSCOUNT > 0)
 BEGIN
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (100, 'rules start'); RAISERROR('100. rules start', 0, 1) WITH NOWAIT;

 DROP TABLE IF EXISTS #ReconSysRecord;
 /* v2: collect the matching IDs first (narrow), then load the rows once.
    Same rows as the old UNION over RST.* (ID is unique in Recon_SysRecord). */
 DROP TABLE IF EXISTS #SysIds;
 SELECT x.ID INTO #SysIds FROM (
   SELECT RST.ID
   FROM [Recon_SysRecord](NOLOCK) RST INNER JOIN Recon_Clients(NOLOCK) IFS
    ON IFS.ClientID = RST.ClientId AND IFS.SystemID =RST.SystemID
   WHERE RST.ID IN (SELECT R_ID FROM #RECON_SYS_TEMP) AND IFS.ClientID  NOT IN (SELECT CLIENTID FROM #RECON_Clients)
   UNION
   SELECT RST.ID
   FROM [Recon_SysRecord](NOLOCK) RST INNER JOIN (SELECT RS.* FROM #RECON_STORE_TEMP SRT JOIN Recon_Store RS(NOLOCK)
    ON SRT.R_ID = RS.ID WHERE Table_Type = 2) AS IFS
    ON IFS.AccountNumber = RST.AccountNumber AND IFS.Client = RST.ClientId AND IFS.SystemID =RST.SystemID
   WHERE IFS.Client NOT IN ('AHMEDP','AHCANP') AND RST.ClientID NOT IN ('AHMEDP','AHCANP')  AND RST.ClientID  NOT IN (SELECT CLIENTID FROM #RECON_Clients)
   UNION
   SELECT RST.ID
   FROM [Recon_SysRecord](NOLOCK) RST INNER JOIN (SELECT RS.* FROM #RECON_STORE_TEMP SRT JOIN Recon_Store RS(NOLOCK)
    ON SRT.R_ID = RS.ID WHERE Table_Type = 2) AS IFS
    ON 'AR' + RST.RecId + '-' + RST.[AccountNumber] = IFS.[AccountNumber] AND IFS.Client = RST.ClientId AND IFS.SystemID =RST.SystemID
   WHERE IFS.Client IN ('AHMEDP','AHCANP') AND RST.ClientID IN ('AHMEDP','AHCANP')
 ) AS x
 OPTION (MAXDOP 1);
 CREATE UNIQUE CLUSTERED INDEX CX_SysIds ON #SysIds (ID);

 SELECT RST.* INTO #ReconSysRecord
 FROM [Recon_SysRecord] RST WITH (NOLOCK)
 WHERE EXISTS (SELECT 1 FROM #SysIds s WHERE s.ID = RST.ID)
 OPTION (MAXDOP 1);
 DROP TABLE #SysIds
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (101, 'rules: changed SysRecord rows'); RAISERROR('101. rules: changed SysRecord rows', 0, 1) WITH NOWAIT;

 DROP TABLE IF EXISTS #ReconStore;
 SELECT * INTO #ReconStore FROM (
   SELECT RST.*
   FROM [Recon_Store](NOLOCK) RST INNER JOIN Recon_Clients(NOLOCK) IFS
    ON IFS.ClientID = RST.Client AND IFS.SystemID =RST.SystemID
   WHERE RST.ID IN (SELECT R_ID FROM #RECON_STORE_TEMP) AND IFS.ClientID  NOT IN (SELECT CLIENTID FROM #RECON_Clients)
   --UNION
   --SELECT RST.*
   --FROM [Recon_Store](NOLOCK) RST INNER JOIN #ReconSysRecord(NOLOCK) IFS
   -- ON IFS.AccountNumber = RST.AccountNumber AND IFS.ClientID = RST.Client AND IFS.SystemID =RST.SystemID
   UNION
   SELECT IFS.*
   FROM [Recon_Store](NOLOCK) IFS INNER JOIN (SELECT RS.* FROM #RECON_SYS_TEMP SRT JOIN [Recon_SysRecord] RS(NOLOCK)
    ON SRT.R_ID = RS.ID WHERE Table_Type = 1) AS RST
    ON IFS.AccountNumber = RST.AccountNumber AND IFS.Client = RST.ClientId AND IFS.SystemID =RST.SystemID
   WHERE IFS.Client NOT IN ('AHMEDP','AHCANP') AND RST.ClientID NOT IN ('AHMEDP','AHCANP')  AND IFS.Client  NOT IN (SELECT CLIENTID FROM #RECON_Clients)
   UNION
   SELECT IFS.*
   FROM [Recon_Store](NOLOCK) IFS INNER JOIN (SELECT RS.* FROM #RECON_SYS_TEMP SRT JOIN [Recon_SysRecord] RS(NOLOCK)
    ON SRT.R_ID = RS.ID WHERE Table_Type = 1) AS RST
    ON 'AR' + RST.RecId + '-' + RST.[AccountNumber] = IFS.[AccountNumber] AND IFS.Client = RST.ClientId AND IFS.SystemID =RST.SystemID
 WHERE IFS.Client IN ('AHMEDP','AHCANP') AND RST.ClientID IN ('AHMEDP','AHCANP')
 ) AS RECONSTORE
 OPTION (MAXDOP 1);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (102, 'rules: changed Store rows'); RAISERROR('102. rules: changed Store rows', 0, 1) WITH NOWAIT;

  BEGIN TRY
   DROP TABLE #RCON_BALVARIANCE
  END TRY
  BEGIN CATCH
  END CATCH

  /* Recon Type 2 - Balance Variance */
  SELECT BAL.* INTO #RCON_BALVARIANCE FROM
  (
   SELECT
    RSR.[SystemId], RST.[ID] AS RSID, RSR.[ID] AS RSYSID, RST.[ReconFileId], 2 AS ReconTypeId, RSR.[ClientId], RSR.[AccountNumber],
    ROW_NUMBER() OVER (PARTITION BY RST.[SystemId], RST.[Client], RST.[AccountNumber] ORDER BY RST.ReconFileId DESC) AS RecordOrder,
    (RST.[Balance] - RSR.[Balance]) VarianceAmt
   FROM #ReconStore   RST
    INNER JOIN #ReconSysRecord(NOLOCK) RSR
    ON  RSR.[AccountNumber] = RST.[AccountNumber]  AND RSR.[ClientId] = RST.[Client] AND  RSR.[SystemId] = RST.[SystemID]
   WHERE RST.Client NOT IN ('AHMEDP','AHCANP')
     AND (   (NOT EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId) AND RSR.Status NOT IN (SELECT StatusCode FROM Recon_SysStatusCodes(NOLOCK) WHERE IsClosedStatus = 1))
       OR (EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId) AND NOT EXISTS (SELECT 1 FROM Recon_SysStatusCodes C1 WITH (NOLOCK) WHERE C1.IsClosedStatus = 1 AND C1.StatusCode = RSR.SEQ1Status)) )   -- v2: SEQ1 clients use SEQ1Status

   UNION

   SELECT
    RSR.[SystemId], RST.[ID] AS RSID, RSR.[ID] AS RSYSID, RST.[ReconFileId], 2 AS ReconTypeId, RSR.[ClientId], RSR.[AccountNumber],
    ROW_NUMBER() OVER (PARTITION BY RST.[SystemId], RST.[Client], RST.[AccountNumber] ORDER BY RST.ReconFileId DESC) AS RecordOrder,
  (RST.[Balance] - RSR.[Balance]) VarianceAmt
   FROM #ReconStore RST
    INNER JOIN #ReconSysRecord(NOLOCK) RSR
    ON 'AR' + RSR.RecId + '-' + RSR.[AccountNumber] = RST.[AccountNumber] AND RSR.[ClientId] = RST.[Client] AND RSR.[SystemId] = RST.[SystemID]
   WHERE RST.Client IN ('AHMEDP','AHCANP')    AND RSR.Status NOT IN
  (SELECT StatusCode FROM Recon_SysStatusCodes(NOLOCK) WHERE IsClosedStatus = 1)
  ) BAL
  where RecordOrder = 1
  OPTION (MAXDOP 1);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (103, 'rules: Out of Balance list'); RAISERROR('103. rules: Out of Balance list', 0, 1) WITH NOWAIT;

  --DROP TABLE if exists #ReconStore;
  --DROP TABLE if exists #ReconSysRecord;

  -- UPDATE UNWORKED RECONS
  UPDATE RRS
  SET
   RRS.[RStatusID] = 0
  FROM [dbo].[Recon_Results](NOLOCK) RRS
   INNER JOIN #RCON_BALVARIANCE RBV
  ON RBV.ReconTypeId = RRS.[ReconTypeId] AND RBV.RSYSID = RRS.[RSYSID] and RRS.[RSID] <> RBV.RSID
   INNER JOIN #ReconSysRecord(NOLOCK) RSR
  ON RSR.ID = RRS.[RSYSID] AND RBV.[AccountNumber] = RSR.AccountNumber AND RBV.ClientId = RSR.ClientId
   AND RBV.SystemId = RSR.SystemId
  WHERE RBV.RecordOrder = 1 AND RRS.[RStatusID] IN (0,2,3,4,7)
    AND (   (NOT EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId) AND RSR.Status NOT IN (SELECT StatusCode FROM Recon_SysStatusCodes(NOLOCK) WHERE IsClosedStatus = 1))
       OR (EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId) AND NOT EXISTS (SELECT 1 FROM Recon_SysStatusCodes C1 WITH (NOLOCK) WHERE C1.IsClosedStatus = 1 AND C1.StatusCode = RSR.SEQ1Status)) )   -- v2: SEQ1 clients use SEQ1Status

  -- UPDATE UNWORKED RECONS
  UPDATE RRS
  SET
   RRS.[RSID] = RBV.RSID,
   RRS.[ReconFileId] = RBV.[ReconFileId],
   RRS.[VarianceAmt] = RBV.VarianceAmt,
   RRS.[ModifiedDate] = GETDATE(),
   RRS.[ModifiedBy] = 0,
   RRS.[RCount] = (RRS.[RCount] + 1)
  FROM [dbo].[Recon_Results](NOLOCK) RRS
   INNER JOIN #RCON_BALVARIANCE RBV
  ON RBV.ReconTypeId = RRS.[ReconTypeId] AND RBV.RSYSID = RRS.[RSYSID] and RRS.[RSID] <> RBV.RSID
   INNER JOIN #ReconSysRecord(NOLOCK) RSR
  ON RSR.ID = RRS.[RSYSID] AND RBV.[AccountNumber] = RSR.AccountNumber AND RBV.ClientId = RSR.ClientId
   AND RBV.SystemId = RSR.SystemId
  WHERE RBV.RecordOrder = 1 AND RRS.[RStatusID] IN (0,2,3,4,7)

  UPDATE RRS
  SET
   RRS.[VarianceAmt] = RBV.VarianceAmt,
   RRS.[ModifiedDate] = GETDATE(),
   RRS.[ModifiedBy] = 0
  FROM [dbo].[Recon_Results](NOLOCK) RRS
   INNER JOIN #RCON_BALVARIANCE RBV
  ON RBV.ReconTypeId = RRS.[ReconTypeId] AND RBV.RSYSID = RRS.[RSYSID]
   INNER JOIN #ReconSysRecord(NOLOCK) RSR
  ON RSR.ID = RRS.[RSYSID] AND RBV.[AccountNumber] = RSR.AccountNumber AND RBV.ClientId = RSR.ClientId
   AND RBV.SystemId = RSR.SystemId
  WHERE RBV.RecordOrder = 1 AND RRS.[RStatusID] IN (0,2,3,4) AND RRS.[RSID] = RBV.RSID AND RRS.[VarianceAmt] != RBV.VarianceAmt

  UPDATE RRS
  SET
   RRS.[VarianceAmt] = RBV.VarianceAmt
  FROM [dbo].[Recon_Results](NOLOCK) RRS
   INNER JOIN #RCON_BALVARIANCE RBV
  ON RBV.ReconTypeId = RRS.[ReconTypeId] AND RBV.RSYSID = RRS.[RSYSID]
   INNER JOIN #ReconSysRecord(NOLOCK) RSR
  ON RSR.ID = RRS.[RSYSID] AND RBV.[AccountNumber] = RSR.AccountNumber AND RBV.ClientId = RSR.ClientId
   AND RBV.SystemId = RSR.SystemId
  WHERE RBV.RecordOrder = 1 AND RRS.[RStatusID] IN (1) AND RRS.[VarianceAmt] != RBV.VarianceAmt

    -- INSERT NEW BALANCE VARIANCE RECON
  INSERT INTO [dbo].[Recon_Results]
   ([RSID], [RSYSID], [ReconFileId], [ReconTypeId], [RStatusID], [RCount], [VarianceAmt], [ModifiedBy], [ModifiedDate])
  SELECT
   S.[RSID],
   S.[RSYSID],
   S.[ReconFileId],                S.[ReconTypeId],
   0,
   1,
   S.[VarianceAmt],
   0,
   GETDATE()  -- Current date and time
  FROM
   #RCON_BALVARIANCE AS S
  WHERE
   S.RecordOrder = 1
   AND S.VarianceAmt != 0
AND NOT EXISTS (
    SELECT 1
    FROM [dbo].[Recon_Results](NOLOCK) T
    WHERE
     T.[RStatusID] IN (0, 1, 2, 3, 4, 6, 7)
     AND T.[ReconTypeId] = S.[ReconTypeId]
     AND T.[RSYSID] = S.[RSYSID]
     AND T.[ReconFileId] = S.[ReconFileId]
   );

    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (104, 'rules: Out of Balance written'); RAISERROR('104. rules: Out of Balance written', 0, 1) WITH NOWAIT;
  BEGIN TRY
   DROP TABLE #RCON_BALVARIANCE
  END TRY
  BEGIN CATCH
  END CATCH

   --Any recon account which goes to closed (HC - CLOSED, COMPLETE, CNFBADDEBT) (RM - ARINACTCANCEL) in DD need to be deactivated
  UPDATE RR
  SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
  FROM [Recon_Results](NOLOCK) RR
  INNER JOIN #ReconSysRecord(NOLOCK) RSR ON RR.RSYSID = RSR.ID
  WHERE RR.ReconTypeId <> 3
    AND (   (NOT EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId) AND RSR.[Status] IN (SELECT StatusCode FROM Recon_SysStatusCodes(NOLOCK) WHERE IsClosedStatus = 1))
       OR (EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId) AND RSR.SEQ1Status IN (SELECT StatusCode FROM Recon_SysStatusCodes(NOLOCK) WHERE IsClosedStatus = 1)) )   -- v2: SEQ1 clients use SEQ1Status
   AND RR.RStatusID NOT IN (6 , 7)
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (105, 'rules: closed -> Inactive'); RAISERROR('105. rules: closed -> Inactive', 0, 1) WITH NOWAIT;

  /* ===== v2 change: type 1 / 3 / 5 candidates are built ONCE by
     uSP_Recon_BuildCandidates_v2 (same rules, one Store-to-SysRecord match
     instead of six full-table joins). The writes below are unchanged. ===== */
  DROP TABLE IF EXISTS #RCON_GETIXACTIVE;
  CREATE TABLE #RCON_GETIXACTIVE
  (ID NUMERIC(18,0) NOT NULL, ReconFileId INT NULL, RN BIGINT NULL, ReconTypeId INT NOT NULL);

  DROP TABLE IF EXISTS #RCON_GETIXNOTACTIVE;
  CREATE TABLE #RCON_GETIXNOTACTIVE
  (SystemId INT NULL, RSID NUMERIC(18,0) NULL, RSYSID NUMERIC(18,0) NULL, ReconFileId INT NULL,
   ReconTypeId INT NOT NULL, RecordOrder BIGINT NULL,
   Client VARCHAR(20) COLLATE DATABASE_DEFAULT NULL, AccountNumber VARCHAR(40) COLLATE DATABASE_DEFAULT NULL);

  EXEC dbo.uSP_Recon_BuildCandidates_v2;

  CREATE CLUSTERED INDEX CX_GA  ON #RCON_GETIXACTIVE (ID);
  CREATE CLUSTERED INDEX CX_GNA ON #RCON_GETIXNOTACTIVE (RSYSID);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (106, 'rules: candidates built'); RAISERROR('106. rules: candidates built', 0, 1) WITH NOWAIT;

  -- UPDATE UNWORKED RECONS
  UPDATE RRS
  SET
   RRS.[RStatusID] = 0,
   RRS.[ReconFileId] = RBV.[ReconFileId],
   RRS.[ModifiedDate] = GETDATE(),
   RRS.[ModifiedBy] = 0,
   RRS.[RCount] = (RRS.[RCount] + 1)
  FROM [dbo].[Recon_Results](NOLOCK) RRS
   INNER JOIN #RCON_GETIXACTIVE RBV ON RBV.ReconTypeId = RRS.[ReconTypeId] AND RBV.ID = RRS.[RSYSID]
  WHERE RRS.[ReconFileId] != RBV.[ReconFileId] AND RRS.[RStatusID] IN (0,2,3,4,7) AND RRS.ReconTypeId = 1 AND RBV.ReconTypeId = 1

  -- INSERT Accounts not in recon file but active in Artiva
  INSERT INTO [dbo].[Recon_Results]
   ([RSID], [RSYSID], [ReconFileId], [ReconTypeId], [RStatusID], [RCount], [ModifiedBy], [ModifiedDate])
  SELECT 0, RBV.ID, RBV.ReconFileId, rbv.ReconTypeId, 0, 1, 0, GETDATE()
  FROM #RCON_GETIXACTIVE RBV
    LEFT JOIN [dbo].[Recon_Results](NOLOCK) T ON (T.[ReconTypeId] = RBV.[ReconTypeId] AND T.[RSYSID] = RBV.ID)
  WHERE RBV.ID IS NOT NULL AND T.ID IS NULL AND (T.RStatusID NOT IN (0, 1, 2, 3, 4, 5, 7) OR T.RStatusID = 6 OR T.RStatusID IS NULL);

  BEGIN TRY
   DROP TABLE #RCON_GETIXACTIVE
  END TRY
  BEGIN CATCH
  END CATCH


  -- Drop table if exists with a check and error handling for a temporary table
  IF OBJECT_ID('tempdb..#RCON_GETIXNOTACTIVE_cte') IS NOT NULL
  BEGIN
   DROP TABLE #RCON_GETIXNOTACTIVE_cte;
  END

   ;with cte as( select RBV.*,RRS.[RSID] rrs_rsid,RRS.id RRS_ID,RRS.ReconTypeId RRS_ReconTypeId
   FROM [dbo].[Recon_Results](NOLOCK) RRS
   INNER JOIN #RCON_GETIXNOTACTIVE RBV ON  RBV.RSYSID = RRS.[RSYSID]  WHERE RBV.RecordOrder = 1 AND
   RRS.[RStatusID] IN (0,2,3,4,7) AND RRS.ReconTypeId IN (3,5))

   SELECT * into #RCON_GETIXNOTACTIVE_cte FROM CTE OPTION (MAXDOP 1)
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (108, 'rules: Active written, NotActive matched'); RAISERROR('108. rules: Active written, NotActive matched', 0, 1) WITH NOWAIT;

  -- UPDATE UNWORKED RECONS
  UPDATE RRS
  SET
   RRS.[RStatusID] = 0,
   RRS.[RSID] = RBV.RSID,
   RRS.[ReconFileId] = RBV.[ReconFileId],
   RRS.[ModifiedDate] = GETDATE(),
   RRS.[ModifiedBy] = 0,
   RRS.[RCount] = (RRS.[RCount] + 1)
  FROM [dbo].[Recon_Results](NOLOCK) RRS
    inner join (select * from #RCON_GETIXNOTACTIVE_cte
  WHERE RRS_RSID <> RSID AND ReconTypeId= RRS_ReconTypeId) RBV
    ON RRS.ID=RBV.RRS_ID

  --INSERT Accounts active in recon file but closed in Artiva
   INSERT INTO [dbo].[Recon_Results]                                                             ([RSID],[RSYSID],[ReconFileId],[ReconTypeId],[RStatusID],[RCount],[ModifiedBy],[ModifiedDate])




   Select S.[RSID],S.[RSYSID],S.[ReconFileId],S.[ReconTypeId],0,1,0,GETDATE()
    FROM #RCON_GETIXNOTACTIVE S
    LEFT JOIN [dbo].[Recon_Results](NOLOCK) T ON ( T.[ReconTypeId]= S.[ReconTypeId]
    AND  T.[RSYSID] = S.[RSYSID])
   WHERE S.RecordOrder = 1 AND S.[RSYSID] IS  NOT NULL  AND T.ID IS NULL
    AND (T.RStatusID NOT IN (0, 1, 2, 3, 4, 5, 7, 9) OR T.RStatusID = 6 OR T.RStatusID IS NULL)
   --AND S.RSYSID NOT IN (SELECT RSYSID FROM [Recon_Results](NOLOCK) WHERE ReconTypeId != 1 AND ISNULL(CONVERT(VARCHAR(100), RSYSID), '') != '')
   --AND S.[RSID] NOT IN (SELECT RSID FROM [Recon_Results](NOLOCK) WHERE ReconTypeId != 1 AND ISNULL(CONVERT(VARCHAR(100), RSID), '') != '')

   UNION

   Select S.[RSID],NULL,S.[ReconFileId],S.[ReconTypeId],0,1,0,GETDATE()
   FROM #RCON_GETIXNOTACTIVE S
    LEFT JOIN [dbo].[Recon_Results](NOLOCK) T ON ( T.[ReconTypeId]= S.[ReconTypeId]
    AND  T.[RSID] = S.[RSID] )
   WHERE   S.RecordOrder = 1 AND S.[RSYSID] IS   NULL  AND T.ID IS NULL
   AND (T.RStatusID NOT IN (0, 1, 2, 3, 4, 5, 7, 9) OR T.RStatusID = 6 OR T.RStatusID IS NULL)


-- --ADD IT TO GRACE PERIOD
--UPDATE Recon_Results
--SET RStatusID = 9
--WHERE ReconTypeId = 5 AND RStatusID = 0 AND ReconFileId IN
--(SELECT DataRunID FROM DataImportRun WHERE TimeStarted >= GETDATE()-5)
--AND ID NOT IN (SELECT RBID FROM Recon_Task)

----UPDATE GRACE PERIOD BACK TO PENDING OR UNPROCESSED
--UPDATE Recon_Results
--SET RStatusID = 0
--WHERE ReconTypeId = 5 AND RStatusID = 9 AND ReconFileId IN
--(SELECT DataRunID FROM DataImportRun WHERE TimeStarted < GETDATE()-5)
--AND ID NOT IN (SELECT RBID FROM Recon_Task)

   IF OBJECT_ID('tempdb..#RCON_GETIXNOTACTIVE') IS NOT NULL
   BEGIN
    DROP TABLE #RCON_GETIXNOTACTIVE;
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (109, 'rules: Not Active / Not in Sys written'); RAISERROR('109. rules: Not Active / Not in Sys written', 0, 1) WITH NOWAIT;
   END


  BEGIN TRY
   DROP TABLE #InSystemBalanced
  END TRY
  BEGIN CATCH
  END CATCH

  /* Recon Type 4 - In System Balanced */
  SELECT BAL.* INTO #InSystemBalanced FROM
  (
   SELECT
    RSR.[SystemId], RST.[ID] AS RSID, RSR.[ID] AS RSYSID, RST.[ReconFileId], 4 AS ReconTypeId, RSR.[ClientId], RSR.[AccountNumber],
    ROW_NUMBER() OVER (PARTITION BY RST.[SystemId], RST.[Client], RST.[AccountNumber] ORDER BY RST.ReconFileId DESC) AS RecordOrder,
    (RST.[Balance] - RSR.[Balance]) VarianceAmt
   FROM #ReconStore(NOLOCK) RST
    INNER JOIN #ReconSysRecord(NOLOCK) RSR
    ON RSR.[AccountNumber] = RST.[AccountNumber] AND RSR.[ClientId] = RST.[Client]
    AND RSR.[SystemId] = RST.[SystemID]
    INNER JOIN Recon_Clients(NOLOCK) IFS ON IFS.ClientID = RST.Client AND IFS.SystemID = RST.SystemID
   WHERE RST.[RowStatus] = 0 and (RST.[Balance] - RSR.[Balance]) = '0.00' AND RST.Client NOT IN ('AHMEDP','AHCANP')

   UNION

   SELECT
    RSR.[SystemId], RST.[ID] AS RSID, RSR.[ID] AS RSYSID, RST.[ReconFileId], 4 AS ReconTypeId, RSR.[ClientId], RSR.[AccountNumber],
    ROW_NUMBER() OVER (PARTITION BY RST.[SystemId], RST.[Client], RST.[AccountNumber] ORDER BY RST.ReconFileId DESC) AS RecordOrder,
    (RST.[Balance] - RSR.[Balance]) VarianceAmt
FROM #ReconStore(NOLOCK) RST
    INNER JOIN #ReconSysRecord(NOLOCK) RSR
    ON 'AR' + RSR.RecId + '-' + RSR.[AccountNumber] = RST.[AccountNumber] AND RSR.[ClientId] = RST.[Client]
    AND RSR.[SystemId] = RST.[SystemID]
    INNER JOIN Recon_Clients(NOLOCK) IFS ON IFS.ClientID = RST.Client AND IFS.SystemID = RST.SystemID
   WHERE RST.[RowStatus] = 0 and (RST.[Balance] - RSR.[Balance]) = '0.00' AND RST.Client IN ('AHMEDP','AHCANP')

  ) BAL
  OPTION (MAXDOP 1)

  -- UPDATE UNWORKED RECONS
  UPDATE RRS
  SET                                             RRS.[RSID] = RBV.RSID,
   RRS.[ReconFileId] = RBV.[ReconFileId],
   RRS.[VarianceAmt] = RBV.VarianceAmt,
   RRS.[ModifiedDate] = GETDATE(),
   RRS.[ModifiedBy] = 0,
   RRS.[RCount] = (RRS.[RCount] + 1),
   RRS.[RStatusID] = 0
  FROM [dbo].[Recon_Results](NOLOCK) RRS
   INNER JOIN #InSystemBalanced RBV
  ON RBV.ReconTypeId = RRS.[ReconTypeId] AND RBV.RSYSID = RRS.[RSYSID]
   INNER JOIN #ReconSysRecord(NOLOCK) RSR
  ON RSR.ID = RRS.[RSYSID] AND RBV.[AccountNumber] = RSR.AccountNumber AND RBV.ClientId = RSR.ClientId
   AND RSR.SystemId =  RBV.SystemId
  WHERE RBV.RecordOrder = 1 AND RRS.[RSID] <> RBV.RSID AND RRS.[VarianceAmt] = '0.00' --AND RSR.SystemId = @SystemID
  --AND RBV.SystemId = @SystemID

    -- INSERT NEW BALANCE VARIANCE RECON
  INSERT INTO [dbo].[Recon_Results]
   ([RSID], [RSYSID], [ReconFileId], [ReconTypeId], [RStatusID], [RCount], [VarianceAmt], [ModifiedBy], [ModifiedDate])
  SELECT
   S.[RSID],
   S.[RSYSID],
   S.[ReconFileId],
   S.[ReconTypeId],
   0,
   1,
   S.[VarianceAmt],
   0,
   GETDATE()
  FROM
   #InSystemBalanced AS S
  WHERE
   S.RecordOrder = 1
   AND NOT EXISTS (
    SELECT 1
    FROM [dbo].[Recon_Results](NOLOCK) T
    WHERE
     T.[ReconTypeId] = S.[ReconTypeId]
     AND T.[RSYSID] = S.[RSYSID]
    AND T.[ReconFileId] = S.[ReconFileId]
   );

  BEGIN TRY
   DROP TABLE #InSystemBalanced
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName) VALUES (110, 'rules: In System Balanced written'); RAISERROR('110. rules: In System Balanced written', 0, 1) WITH NOWAIT;
  END TRY
  BEGIN CATCH
  END CATCH


   DELETE FROM Recon_Sys_Store_LatestRecords WHERE ID IN (SELECT ID FROM #RECON_SYS_TEMP) AND Table_Type = 1

   DELETE FROM Recon_Sys_Store_LatestRecords WHERE ID IN (SELECT ID FROM #RECON_STORE_TEMP) AND Table_Type = 2

    -- v2: removed 'IF queue is empty THEN TRUNCATE' (could drop rows loaded meanwhile)
END

  IF OBJECT_ID('tempdb..#RECON_STORE_TEMP') IS NOT NULL
  BEGIN
   DROP TABLE #RECON_STORE_TEMP;
  END

  IF OBJECT_ID('tempdb..#RECON_SYS_TEMP') IS NOT NULL
  BEGIN
   DROP TABLE #RECON_SYS_TEMP;
  END

  IF OBJECT_ID('tempdb..#ReconStore') IS NOT NULL
  BEGIN
   DROP TABLE #ReconStore;
  END
  IF OBJECT_ID('tempdb..#ReconSysRecord') IS NOT NULL
  BEGIN
   DROP TABLE #ReconSysRecord;
  END

  IF OBJECT_ID('tempdb..#TEMPDATAIMPORTRUN') IS NOT NULL
  BEGIN
   DROP TABLE #TEMPDATAIMPORTRUN;
  END

  IF OBJECT_ID('tempdb..#RECON_Clients') IS NOT NULL
  BEGIN
   DROP TABLE #RECON_Clients;
  END
  --UnitedWestLab
  IF OBJECT_ID('tempdb..#UNITEDTEMP') IS NOT NULL
  BEGIN
   DROP TABLE #UNITEDTEMP;
  END
END
GO

IF OBJECT_ID('dbo.uSP_UpdateStatusClosed_OnResolving_v2', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_UpdateStatusClosed_OnResolving_v2 AS RETURN;');
GO
ALTER PROCEDURE [dbo].[uSP_UpdateStatusClosed_OnResolving_v2]
AS
BEGIN
 SET NOCOUNT ON;

 SELECT * INTO #TEMPDATAIMPORTRUN FROM DataImportRun WHERE INTERFACEid IN (50849, 50850, 50851, 50951)

 /* v2: clients whose open/closed status comes from SEQ1Status (Recon_ClientRules, IsActive = 1).
    Empty table or IsActive = 0 everywhere = exactly the old behaviour. */
 DROP TABLE IF EXISTS #Seq1Clients;
 SELECT ClientId, SystemId INTO #Seq1Clients
 FROM dbo.Recon_ClientRules WITH (NOLOCK)
 WHERE StatusSource = 'SEQ1' AND IsActive = 1;


   --Recon Balance Variance - ReconTypeId 2
 UPDATE Recon_Results SET RStatusID = 6, ModifiedDate = GETDATE()  WHERE ReconTypeId = 2 AND (VarianceAmt = '0.00' or VarianceAmt = '0') AND RStatusID <> 6 --AND RStatusID = 1

 --Account in balance variance received a transaciton on or after recon date then deactivate the recon,  Ignore recon which are still in active with the user
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](NOLOCK) RR
 INNER JOIN [Recon_SysRecord](NOLOCK) RSR ON RR.RSYSID = RSR.ID
 INNER JOIN [Recon_Store](NOLOCK) RS ON RR.RSID = RS.ID
 WHERE RR.ReconTypeId = 2 AND RSR.LastTransactionDate > CONVERT(DATE, RS.RowInsertDate)
  AND RR.RStatusID NOT IN (6 , 7) AND RR.ID NOT IN (SELECT RBID FROM Recon_Task(NOLOCK))
  --AND RR.ReconFileId not in (select datarunid from #TEMPDATAIMPORTRUN)

 --UPDATE RR
 --SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 --FROM [Recon_Results](NOLOCK) RR
 --INNER JOIN [Recon_SysRecord](NOLOCK) RSR ON RR.RSYSID = RSR.ID
 --WHERE RR.ReconTypeId = 2 AND RSR.LastTransactionDate > DATEADD(HOUR, -24, GETDATE())
 -- AND RR.RStatusID NOT IN (6 , 7) AND RR.ID NOT IN (SELECT RBID FROM Recon_Task(NOLOCK))

   --After recon process when the Recon file balance and dd file balance matches then close the balance variance recon
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](NOLOCK) RR
 INNER JOIN [Recon_Store](NOLOCK) RS ON RR.RSID = RS.ID
 INNER JOIN [Recon_SysRecord](NOLOCK) RSR ON RR.RSYSID = RSR.ID
 WHERE RR.ReconTypeId = 2 AND RS.[Balance] = RSR.[Balance]
  AND RR.RStatusID NOT IN (6 , 7) AND RR.ID NOT IN (SELECT RBID FROM Recon_Task(NOLOCK))
    AND RR.ReconFileId not in (select datarunid from #TEMPDATAIMPORTRUN)

  --Any recon account which goes to closed (HC - CLOSED, COMPLETE, CNFBADDEBT) (RM - ARINACTCANCEL) in DD need to be deactivated
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](NOLOCK) RR
 INNER JOIN [Recon_SysRecord](NOLOCK) RSR ON RR.RSYSID = RSR.ID
 WHERE RR.ReconTypeId <> 3  AND RSR.[Status] IN (select StatusCode from Recon_SysStatusCodes(NOLOCK) WHERE [IsClosedStatus] = 1)
  AND RR.RStatusID NOT IN (6 , 7)  AND RR.ReconFileId not in (select datarunid from #TEMPDATAIMPORTRUN)
  AND NOT EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId)   -- v2: SEQ1 clients handled below

  --UPMC - SEQ1Status Any recon account which goes to closed (HC - CLOSED, COMPLETE, CNFBADDEBT) (RM - ARINACTCANCEL) in DD need to be deactivated
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](NOLOCK) RR
 INNER JOIN [Recon_SysRecord](NOLOCK) RSR ON RR.RSYSID = RSR.ID
 WHERE RR.ReconTypeId <> 3  AND RSR.SEQ1Status IN (select StatusCode from Recon_SysStatusCodes(NOLOCK) WHERE [IsClosedStatus] = 1)
  AND RR.RStatusID NOT IN (6 , 7)  AND (RR.ReconFileId in (select datarunid from #TEMPDATAIMPORTRUN)
       OR EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId))   -- v2

 --Active in System should not have any account which are present in latest recon file. So deactivate.
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](nolock) RR
 INNER JOIN [Recon_SysRecord](nolock) RSR ON RR.RSYSID = RSR.ID
 LEFT JOIN [Recon_Store](nolock) RS ON RSR.AccountNumber = RS.AccountNumber
         AND RSR.ClientID = RS.Client
         AND RSR.SystemID = RS.SystemID
 WHERE RR.ReconTypeId = 1
   AND RR.RStatusID NOT IN (6, 7)
   AND RS.ID IS NOT NULL
     --AND RR.ReconFileId not in (select datarunid from #TEMPDATAIMPORTRUN)
AND RSR.ClientId NOT IN (SELECT ClientId FROM Recon_Clients WHERE ClientName LIKE '%PBS-EOS-EOS%');

   --Recon Accounts not active in Getix - ReconTypeId 3
   --Update RStatusID to 6 for accounts in recon file (client) and active in Artiva as well (system)
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](NOLOCK) RR --INNER JOIN [DBK_Recon].[dbo].[Recon_Store] RST ON RR.RSID = RST.ID
        INNER JOIN [Recon_SysRecord](NOLOCK) RSR ON RSR.ID = RR.RSYSID
  --INNER JOIN Recon_Clients IFS ON IFS.ClientID = RST.Client
 WHERE RR.ReconTypeId = 3
  AND RR.RStatusID <> 7
  AND RSR.[Status] NOT IN (SELECT StatusCode FROM Recon_SysStatusCodes(NOLOCK) WHERE [IsClosedStatus] = 1)
    AND RR.ReconFileId not in (select datarunid from #TEMPDATAIMPORTRUN)
    AND NOT EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId)   -- v2: SEQ1 clients handled below

   --UPMC - SEQ 1 - Recon Accounts not active in Getix - ReconTypeId 3
   --Update RStatusID to 6 for accounts in recon file (client) and active in Artiva as well (system)
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](NOLOCK) RR --INNER JOIN [DBK_Recon].[dbo].[Recon_Store] RST ON RR.RSID = RST.ID
        INNER JOIN [Recon_SysRecord](NOLOCK) RSR ON RSR.ID = RR.RSYSID
  --INNER JOIN Recon_Clients IFS ON IFS.ClientID = RST.Client
 WHERE RR.ReconTypeId = 3
  AND RR.RStatusID <> 7
  AND RSR.SEQ1Status NOT IN (SELECT StatusCode FROM Recon_SysStatusCodes(NOLOCK) WHERE [IsClosedStatus] = 1)
    AND (RR.ReconFileId in (select datarunid from #TEMPDATAIMPORTRUN)
         OR EXISTS (SELECT 1 FROM #Seq1Clients S1 WHERE S1.ClientId = RSR.ClientId AND S1.SystemId = RSR.SystemId))   -- v2

   --Recon Accounts NOT IN ARTIVA OR Getix - ReconTypeId 5
   --Update RStatusID to 6 for accounts in recon file (client) and NOT IN Artiva as well (system)
 UPDATE RR
 SET RR.RStatusID = 7   , RR.ModifiedDate = GETDATE()
 FROM [Recon_Results](nolock) RR
 INNER JOIN [Recon_Store](nolock) RSR ON RR.RSID = RSR.ID
 LEFT JOIN [Recon_SysRecord](nolock) RS ON RSR.AccountNumber = RS.AccountNumber
         AND RSR.Client = RS.ClientID
         AND RSR.SystemID = RS.SystemID
 WHERE RR.ReconTypeId = 5
   AND RR.RStatusID NOT IN (6, 7)
   AND RS.ID IS NOT NULL --AND RSR.Client NOT IN (SELECT ClientId FROM Recon_Clients WHERE ClientName LIKE '%PBS-EOS-EOS%');
     --AND RR.ReconFileId not in (select datarunid from #TEMPDATAIMPORTRUN)

 DELETE RR
 FROM [Recon_Results](NOLOCK) RR INNER JOIN [DBK_Recon].[dbo].[Recon_Store](NOLOCK) RST ON RR.RSID = RST.ID
        INNER JOIN [DBK_Recon].[dbo].[Recon_SysRecord](NOLOCK) RSR ON RSR.ID = RR.RSYSID
  INNER JOIN Recon_Clients(NOLOCK) IFS ON IFS.ClientID = RST.Client
 WHERE RR.ReconTypeId = 4 and (RST.[Balance] - RSR.[Balance]) != '0.00'
     AND RR.ReconFileId not in (select datarunid from #TEMPDATAIMPORTRUN)

 --MARKING THE NEGATIVE PAY HOLD ERROR TRANSACTIONS TO GRACE PERIOD
  UPDATE RR SET RR.RStatusID = 9  , RR.ModifiedDate = GETDATE()
 FROM Recon_Transaction_NegativePay(NOLOCK) RTN JOIN Recon_Store(NOLOCK) RS
 ON RS.AccountNumber = RTN.AccountNumber AND RS.Client = RTN.ClientCode AND RS.SystemID = RTN.SystemID
 JOIN RECON_SYSRECORD(NOLOCK) RSYS
 ON RSYS.AccountNumber = RTN.AccountNumber AND RSYS.ClientId = RTN.ClientCode AND RSYS.SystemID = RTN.SystemID
 JOIN Recon_Results(NOLOCK) RR
 ON RR.RSID = RS.ID AND RR.RSYSID = RSYS.ID
 WHERE RTN.ErrorStatus = 1 AND RTN.TransStatus = 1 AND RTN.TransAmount = RR.VarianceAmt--154
 AND RR.ReconTypeId = 2

 --MARKING THE NEGATIVE PAY RELEASED TRANSACTIONS BACK TO UNPROCESSED
  UPDATE RR SET RR.RStatusID = 0  , RR.ModifiedDate = GETDATE()
 FROM Recon_Transaction_NegativePay(NOLOCK) RTN JOIN Recon_Store(NOLOCK) RS
 ON RS.AccountNumber = RTN.AccountNumber AND RS.Client = RTN.ClientCode AND RS.SystemID = RTN.SystemID
 JOIN RECON_SYSRECORD(NOLOCK) RSYS
 ON RSYS.AccountNumber = RTN.AccountNumber AND RSYS.ClientId = RTN.ClientCode AND RSYS.SystemID = RTN.SystemID
 JOIN Recon_Results(NOLOCK) RR
 ON RR.RSID = RS.ID AND RR.RSYSID = RSYS.ID
 WHERE RTN.ErrorStatus = 3 AND RTN.TransStatus = 7 AND RR.RStatusID NOT IN (1,5,6,8,10)
 AND RTN.RowUpdateDate > RS.RowInsertDate AND RR.ReconTypeId = 2 AND RR.RStatusID IN (7,9)


 /* v2: only negative-pay rows not yet marked done (StatusId 4); before, every
    run re-read TransactionLog for ALL rows with two leading-wildcard LIKEs. */
 UPDATE RTN SET RTN.StatusId = 4,
 AdjustmentId = RTRIM(LTRIM( SUBSTRING(TL.AdditionalInfo, CHARINDEX('New Adjustment Transaction ID (DbkId) :', TL.AdditionalInfo) + 39, 26))),
 PaymentId = RTRIM(LTRIM( SUBSTRING(TL.AdditionalInfo, CHARINDEX('New Payment Transaction ID (DbkId) :', TL.AdditionalInfo) + 36, 25)))
 FROM Recon_Transaction_NegativePay RTN JOIN TransactionLog TL ON TL.TransactionID = RTN.DbkId
 WHERE ISNULL(RTN.StatusId, -1) <> 4
   AND TL.StepName LIKE '%SUCCESS%' AND TL.AdditionalInfo LIKE '%New Adjustment Transaction%'
   AND NOT EXISTS (SELECT 1 FROM Recon_Transaction_LatePayment LP WHERE LP.DbkId = RTN.DbkId)

 IF OBJECT_ID('tempdb..#TEMPDATAIMPORTRUN') IS NOT NULL
  DROP TABLE #TEMPDATAIMPORTRUN;

END
GO

IF OBJECT_ID('dbo.uSP_Recon_CleanupOrphanResults', 'P') IS NULL
    EXEC('CREATE PROCEDURE dbo.uSP_Recon_CleanupOrphanResults AS RETURN;');
GO
ALTER PROCEDURE dbo.uSP_Recon_CleanupOrphanResults
    @BatchSize INT = 4000
AS
/* ---------------------------------------------------------------------
   uSP_StoreImportRun deletes DataImportRun rows of files that are no
   longer in Recon_FileSchedule (keeps only the latest files). Their
   results stayed behind, invisible on the dashboard but processed on
   every run (4.2M had piled up by 2026-12-03).
   This removes them right after the import step, with the same rule as
   the one-off purge (script 10):
     - result's file is no longer in DataImportRun, AND
     - no Recon_Task on it, AND
     - its client row (RSID) no longer exists in Recon_Store.
   Deletes 4,000 rows per transaction (no table locks).
   --------------------------------------------------------------------- */
BEGIN
    SET NOCOUNT ON;
    SET DEADLOCK_PRIORITY LOW;

    DROP TABLE IF EXISTS #Orphans;
    CREATE TABLE #Orphans (ID NUMERIC(18,0) NOT NULL PRIMARY KEY);

    INSERT INTO #Orphans (ID)
    SELECT rr.ID
    FROM   dbo.Recon_Results rr WITH (NOLOCK)
    WHERE  NOT EXISTS (SELECT 1 FROM dbo.DataImportRun dir WITH (NOLOCK) WHERE dir.DataRunID = rr.ReconFileId)
      AND  NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = rr.ID)
      AND  (rr.RSID IS NULL
            OR NOT EXISTS (SELECT 1 FROM dbo.Recon_Store st WITH (NOLOCK) WHERE st.ID = rr.RSID));

    DECLARE @last NUMERIC(18,0) = 0, @n INT, @done BIGINT = 0, @msg NVARCHAR(200);
    DROP TABLE IF EXISTS #b;
    CREATE TABLE #b (ID NUMERIC(18,0) NOT NULL PRIMARY KEY);

    WHILE 1 = 1
    BEGIN
        TRUNCATE TABLE #b;
        INSERT INTO #b (ID) SELECT TOP (@BatchSize) ID FROM #Orphans WHERE ID > @last ORDER BY ID;
        SET @n = @@ROWCOUNT;
        IF @n = 0 BREAK;
        SELECT @last = MAX(ID) FROM #b;

        DELETE r
        FROM dbo.Recon_Results r
        JOIN #b ON #b.ID = r.ID
        WHERE NOT EXISTS (SELECT 1 FROM dbo.Recon_Task t WHERE t.RBID = r.ID);
        SET @done += @@ROWCOUNT;
    END

    SET @msg = CONCAT('Orphan results removed: ', @done);
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
END
GO

/* ---------- Seconds per step for the latest rules run ----------
   (steps 100-110 = rules, 111-115 = candidate builder, in run order)
WITH r AS (
    SELECT *, LAG(RunTime) OVER (ORDER BY Id) AS PrevTime
    FROM dbo.Recon_StepTiming
    WHERE Id >= (SELECT MAX(Id) FROM dbo.Recon_StepTiming WHERE StepNo = 100)
      AND StepNo BETWEEN 100 AND 199
)
SELECT StepNo, StepName, RunTime, DATEDIFF(SECOND, PrevTime, RunTime) AS seconds_for_step
FROM r ORDER BY Id;
*/

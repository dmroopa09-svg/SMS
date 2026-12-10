/* =====================================================================
   21 - Beacon: hide $0 HOST balance accounts from Not Active in System
   Database : DBK_Recon (KDCSQL06)   SQL Server 2016 RTM compatible
   Requested: Recon App Issues chat, 9 Dec 2026 (Juan, Jacey, Chelsea)
     - Not Active in System (ReconType 3): hide when the HOST (client file) balance is $0.
       The Artiva balance is NOT used.
     - Not in System (ReconType 5): NOT agreed yet (Chelsea: they list $0 balances there).
       Ready below as a commented line; switch on only if they confirm.

   How it works
     - New settings table dbo.Recon_ClientReconFilters (client, system, recon type, filter).
     - uSP_Recon_BuildCandidates_v2 gets one extra step (F): after the Not Active / Not in System
       candidates are built, it drops those whose Recon_Store.Balance = 0 for clients with an
       ACTIVE filter. Every other rule is unchanged. No filter active = exactly today's behaviour.
     - Only NEW results are affected. Existing open Beacon results with $0 host balance stay
       until someone works them; section 5 previews them, section 6 (optional) closes them.

   Run order: 1 (check) -> 2 (objects) -> 3 (seed, inactive) -> 4 (preview) -> 5 -> switch on (7).
   Rollback : UPDATE dbo.Recon_ClientReconFilters SET IsActive = 0;  (instant, no code change)
   ===================================================================== */
USE DBK_Recon;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---------- 1. Check: the job must be on the v2 rules (script 14) ---------- */
SELECT CASE WHEN OBJECT_DEFINITION(OBJECT_ID('dbo.uSP_RULES')) LIKE '%uSP_RULE_AllReconTypes_v2%'
            THEN 'OK - uSP_RULES calls the v2 rules; this change will take effect'
            ELSE 'STOP - uSP_RULES still calls the old rules; this change would have no effect' END AS RulesVersion;
GO

/* ---------- 2. Settings table ---------- */
IF OBJECT_ID('dbo.Recon_ClientReconFilters', 'U') IS NULL
    CREATE TABLE dbo.Recon_ClientReconFilters
    (
        ClientId     VARCHAR(20)   NOT NULL,
        SystemId     INT           NOT NULL,
        ReconTypeId  INT           NOT NULL CONSTRAINT CK_Recon_ClientReconFilters_Type CHECK (ReconTypeId IN (3, 5)),
        FilterCode   VARCHAR(30)   NOT NULL CONSTRAINT CK_Recon_ClientReconFilters_Code CHECK (FilterCode IN ('ZERO_HOST_BALANCE')),
        IsActive     BIT           NOT NULL CONSTRAINT DF_Recon_ClientReconFilters_Active DEFAULT (0),
        Notes        NVARCHAR(200) NULL,
        ModifiedDate DATETIME2(0)  NOT NULL CONSTRAINT DF_Recon_ClientReconFilters_Mod DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_Recon_ClientReconFilters PRIMARY KEY (ClientId, SystemId, ReconTypeId, FilterCode)
    );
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
END
GO

/* ---------- 3. Seed Beacon clients, INACTIVE ----------
   Check the list first: every client whose name contains "Beacon". Adjust the LIKE if needed. */
SELECT rc.SystemID, rc.ClientID, rc.ClientName, rc.IsReconEnabled
FROM dbo.Recon_Clients rc WITH (NOLOCK)
WHERE rc.ClientName LIKE '%Beacon%'
ORDER BY rc.ClientID;

INSERT INTO dbo.Recon_ClientReconFilters (ClientId, SystemId, ReconTypeId, FilterCode, IsActive, Notes)
SELECT rc.ClientID, rc.SystemID, 3, 'ZERO_HOST_BALANCE', 0, N'Beacon: hide $0 host balance from Not Active in System (Juan/Jacey, 9 Dec 2026)'
FROM dbo.Recon_Clients rc WITH (NOLOCK)
WHERE rc.ClientName LIKE '%Beacon%'
  AND NOT EXISTS (SELECT 1 FROM dbo.Recon_ClientReconFilters f
                  WHERE f.ClientId = rc.ClientID AND f.SystemId = rc.SystemID AND f.ReconTypeId = 3 AND f.FilterCode = 'ZERO_HOST_BALANCE');

-- Not in System: ONLY if Juan/Jacey/Chelsea confirm. Then run this INSERT (same list, ReconTypeId 5).
-- INSERT INTO dbo.Recon_ClientReconFilters (ClientId, SystemId, ReconTypeId, FilterCode, IsActive, Notes)
-- SELECT rc.ClientID, rc.SystemID, 5, 'ZERO_HOST_BALANCE', 0, N'Beacon: hide $0 host balance from Not in System'
-- FROM dbo.Recon_Clients rc WITH (NOLOCK) WHERE rc.ClientName LIKE '%Beacon%'
--   AND NOT EXISTS (SELECT 1 FROM dbo.Recon_ClientReconFilters f WHERE f.ClientId = rc.ClientID AND f.SystemId = rc.SystemID AND f.ReconTypeId = 5);

SELECT * FROM dbo.Recon_ClientReconFilters ORDER BY ClientId, ReconTypeId;
GO

/* ---------- 4. Preview: open Beacon results today that the rule would not have created ----------
   Counts only, no account numbers. "Open" = RStatusID 0,2,3,4,7 (as the rules procedure uses). */
SELECT r.ReconTypeId,
       CASE r.ReconTypeId WHEN 3 THEN 'Not Active in System' WHEN 5 THEN 'Not in System' END AS Bucket,
       s.Client,
       COUNT(*) AS OpenResults,
       SUM(CASE WHEN ISNULL(s.Balance, 0) = 0 THEN 1 ELSE 0 END) AS WithZeroHostBalance
FROM dbo.Recon_Results r WITH (NOLOCK)
JOIN dbo.Recon_Store s WITH (NOLOCK) ON s.ID = r.RSID
WHERE r.ReconTypeId IN (3, 5)
  AND r.RStatusID IN (0, 2, 3, 4, 7)
  AND s.Client IN (SELECT ClientId FROM dbo.Recon_ClientReconFilters)
GROUP BY r.ReconTypeId, s.Client
ORDER BY r.ReconTypeId, s.Client;
GO

/* ---------- 5. Switch on (after the preview and your manager's OK) ----------
UPDATE dbo.Recon_ClientReconFilters SET IsActive = 1, ModifiedDate = SYSDATETIME()
WHERE FilterCode = 'ZERO_HOST_BALANCE' AND ReconTypeId = 3;
*/

/* ---------- 6. OPTIONAL: existing open $0-host Beacon results ----------
   The filter stops NEW ones. The ones already open (section 4) stay until worked.
   If the team wants them gone too, agree the closing status with them first
   (which RStatusID means "closed / not required"), then we write that update. */

/* ---------- After the next rules run: what the filter removed ----------
SELECT TOP 20 RunTime, StepName, RowsCount FROM dbo.Recon_StepTiming WHERE StepNo = 116 ORDER BY Id DESC;
*/

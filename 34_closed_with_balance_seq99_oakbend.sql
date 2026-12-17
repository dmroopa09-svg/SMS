/* =====================================================================
   34 - Closed WITH balance -> Active in System: per-client status source (SEQ1 / SEQ99) + Oakbend
   Database: DBK_Recon (KDCSQL06)       Run AFTER script 33.

   Priya (call 17 Dec): same rule as LCMC for Oakbend, but Oakbend is not an insurance client,
   so its status is seq 99 (Recon_SysRecord.Status). Balance = encounter balance HCENBAL (Balance).
   Decisions stay on status; the balance is only the extra condition. Client by client.

   Order: 1 column  ->  2 Oakbend rows (off) + check  ->  3 preview  ->  4 procedure  ->  5 switch on
   LCMC rows keep working unchanged (StatusSource defaults to SEQ1).
   ===================================================================== */
USE DBK_Recon;
GO

/* ---------- 1. Status source per client ---------- */
IF COL_LENGTH('dbo.Recon_ClosedWithBalanceRules', 'StatusSource') IS NULL
    ALTER TABLE dbo.Recon_ClosedWithBalanceRules
        ADD StatusSource VARCHAR(10) NOT NULL
            CONSTRAINT DF_ClosedWithBal_Source DEFAULT ('SEQ1')
            CONSTRAINT CK_ClosedWithBal_Source CHECK (StatusSource IN ('SEQ1', 'SEQ99'));
GO

/* ---------- 2. Oakbend client codes (inactive) ----------
   Check the name first - adjust the LIKE if Oakbend is named differently in Recon_Clients. */
SELECT ClientName, ClientID, SystemID FROM dbo.Recon_Clients WITH (NOLOCK)
WHERE ClientName LIKE 'Oak%' ORDER BY ClientName, ClientID;

INSERT INTO dbo.Recon_ClosedWithBalanceRules (ClientId, SystemId, IsActive, StatusSource, Notes)
SELECT DISTINCT rc.ClientID, rc.SystemID, 0, 'SEQ99',
       N'Priya 17 Dec 2026: seq 99 closed with HCENBAL -> Active in System (' + rc.ClientName + N')'
FROM dbo.Recon_Clients rc WITH (NOLOCK)
WHERE rc.ClientName LIKE 'Oak%' AND rc.ClientID IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM dbo.Recon_ClosedWithBalanceRules x WHERE x.ClientId = rc.ClientID AND x.SystemId = rc.SystemID);

SELECT ClientId, SystemId, StatusSource, IsActive, Notes FROM dbo.Recon_ClosedWithBalanceRules ORDER BY StatusSource, ClientId;
GO

/* ---------- 3. PREVIEW (read-only): per client, using each client's status source ---------- */
SELECT cb.ClientId, cb.StatusSource, COUNT(*) AS Accounts, SUM(sr.Balance) AS Balance,
       SUM(CASE WHEN ais.ID IS NOT NULL THEN 1 ELSE 0 END)  AS AlreadyOpenActiveInSystem,
       SUM(CASE WHEN nais.ID IS NOT NULL THEN 1 ELSE 0 END) AS OpenNotActiveToMove
FROM dbo.Recon_SysRecord sr WITH (NOLOCK)
JOIN dbo.Recon_ClosedWithBalanceRules cb WITH (NOLOCK) ON cb.ClientId = sr.ClientId AND cb.SystemId = sr.SystemId
CROSS APPLY (SELECT CASE WHEN cb.StatusSource = 'SEQ99' THEN sr.Status ELSE sr.SEQ1Status END AS St) x
OUTER APPLY (SELECT TOP 1 rr.ID FROM dbo.Recon_Results rr WITH (NOLOCK)
             WHERE rr.RSYSID = sr.ID AND rr.ReconTypeId = 1 AND rr.RStatusID NOT IN (1, 6, 7, 8)) ais
OUTER APPLY (SELECT TOP 1 rr.ID FROM dbo.Recon_Results rr WITH (NOLOCK)
             WHERE rr.RSYSID = sr.ID AND rr.ReconTypeId = 3 AND rr.RStatusID NOT IN (1, 6, 7, 8)) nais
WHERE ISNULL(x.St, '') <> '' AND ISNULL(sr.Balance, 0) <> 0
  AND EXISTS (SELECT 1 FROM dbo.Recon_SysStatusCodes c WITH (NOLOCK)
              WHERE c.IsClosedStatus = 1 AND c.SystemId = sr.SystemId AND c.StatusCode = x.St)
GROUP BY cb.ClientId, cb.StatusSource
ORDER BY cb.StatusSource, cb.ClientId;
GO

/* ---------- 4. Candidates procedure: D6 now reads the status per client ---------- */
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

    /* D6. Closed WITH balance (scripts 33/34 - Priya 17 Dec 2026):
           status closed/complete but the encounter balance (HCENBAL = Recon_SysRecord.Balance) is not 0
           -> Active in System, so the team closes it completely. No file / date condition.
           Status per client: SEQ1 (insurance clients, e.g. LCMC) or SEQ99 (e.g. Oakbend). */
    DROP TABLE IF EXISTS #v2_ClosedBal;
    SELECT RSR.ID, LF.ReconFileId
    INTO   #v2_ClosedBal
    FROM   dbo.Recon_SysRecord RSR WITH (NOLOCK)
    INNER JOIN dbo.Recon_ClosedWithBalanceRules CB WITH (NOLOCK)
            ON CB.ClientId = RSR.ClientId AND CB.SystemId = RSR.SystemId AND CB.IsActive = 1
    INNER JOIN #v2_LatestFile LF ON LF.SystemID = RSR.SystemId AND LF.Client = RSR.ClientId
    CROSS APPLY (SELECT CASE WHEN CB.StatusSource = 'SEQ99' THEN RSR.Status ELSE RSR.SEQ1Status END AS St) X
    WHERE  ISNULL(X.St, '') <> ''
      AND  ISNULL(RSR.Balance, 0) <> 0
      AND  EXISTS (SELECT 1 FROM dbo.Recon_SysStatusCodes RSC WITH (NOLOCK)
                   WHERE RSC.IsClosedStatus = 1 AND RSC.SystemId = RSR.SystemId AND RSC.StatusCode = X.St)
    OPTION (MAXDOP 1);

    INSERT INTO #RCON_GETIXACTIVE (ID, ReconFileId, RN, ReconTypeId)
    SELECT c.ID, c.ReconFileId, 1, 1 FROM #v2_ClosedBal c
    WHERE NOT EXISTS (SELECT 1 FROM #RCON_GETIXACTIVE a WHERE a.ID = c.ID);
    INSERT INTO dbo.Recon_StepTiming (StepNo, StepName, RowsCount) VALUES (118, 'cand: closed with balance', @@ROWCOUNT);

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

    /* E6. (script 33) a seq 1 closed-with-balance account belongs in Active in System only */
    DELETE N FROM #RCON_GETIXNOTACTIVE N
    WHERE N.ReconTypeId = 3 AND EXISTS (SELECT 1 FROM #v2_ClosedBal c WHERE c.ID = N.RSYSID);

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
    DROP TABLE IF EXISTS #v2_ClosedBal;
END
GO


/* ---------- 5. Switch Oakbend on (after checking section 3) ----------
UPDATE dbo.Recon_ClosedWithBalanceRules SET IsActive = 1, ModifiedDate = SYSDATETIME() WHERE StatusSource = 'SEQ99';
-- then run job DBK_Recon_Refresh;  check: SELECT TOP 5 * FROM dbo.Recon_StepTiming WHERE StepNo = 118 ORDER BY 1 DESC;
*/

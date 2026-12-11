/* =====================================================================
   24 - UPMC Medipac AR / OF: what is wrong today (READ ONLY, counts only)
   Database : DBK_Recon (KDCSQL06)   SQL Server 2016 RTM compatible
   From the call with Priya (11 Dec 2026):
     1. Status must come from SEQ 1 (insurance client), not SEQ 99.
     2. Medipac AR file (GTX_AR<date>_INV, 50850): compare ONLY accounts ending in AR,
        after excluding Epic Legacy (facilities UPMCPAS/UPMCMG) and Epic Bridges.
        Medipac OF file (GXH<date>_INV, 50851): compare ONLY accounts ending in OF.
        Today "Active in System" compares a client's whole Artiva inventory (AR + OF + Epic).
     3. Not in System shows 0 for UPMC.
     4. App count (326) vs export (62,926) differ.
     5. Old migration accounts with no AR/OF suffix, older than 2019 (~11,550): to be closed.
   No account numbers are returned. Nothing is changed. Some queries scan large tables: run off-peak.
   ===================================================================== */
USE DBK_Recon;
GO
SET NOCOUNT ON;

/* UPMC client codes = the SEQ1 rule list (seeded earlier) + the processors' fallback codes */
DROP TABLE IF EXISTS #U;
SELECT DISTINCT ClientId, SystemId INTO #U FROM dbo.Recon_ClientRules WITH (NOLOCK) WHERE StatusSource = 'SEQ1';
INSERT INTO #U (ClientId, SystemId)
SELECT c.ClientID, c.SystemID FROM dbo.Recon_Clients c WITH (NOLOCK)
WHERE c.ClientID IN ('UPMC', 'UPMCAR', 'UPMCOF', 'UPMCMG', 'UPMCPAS', 'UPMCPAC')
  AND NOT EXISTS (SELECT 1 FROM #U u WHERE u.ClientId = c.ClientID AND u.SystemId = c.SystemID);

/* 1. Is SEQ 1 switched on? (IsActive = 0 means the rules still use SEQ 99 for these clients) */
SELECT '1. SEQ1 rule' AS Section, IsActive, COUNT(*) AS Clients
FROM dbo.Recon_ClientRules WITH (NOLOCK) WHERE StatusSource = 'SEQ1' GROUP BY IsActive;

SELECT '1b. UPMC client codes checked' AS Section, u.ClientId, c.ClientName, c.IsReconEnabled,
       ISNULL(r.IsActive, 0) AS Seq1On
FROM #U u
LEFT JOIN dbo.Recon_Clients c WITH (NOLOCK) ON c.ClientID = u.ClientId AND c.SystemID = u.SystemId
LEFT JOIN dbo.Recon_ClientRules r WITH (NOLOCK) ON r.ClientId = u.ClientId AND r.SystemId = u.SystemId AND r.StatusSource = 'SEQ1'
ORDER BY u.ClientId;

/* 2. Which interface feeds which client, and the account suffixes in those files (last 45 days) */
SELECT '2. Files per client' AS Section, s.Client, d.InterfaceID,
       CASE RIGHT(RTRIM(s.AccountNumber), 2) WHEN 'AR' THEN 'AR' WHEN 'OF' THEN 'OF' ELSE 'none' END AS Suffix,
       COUNT(*) AS Rows_, COUNT(DISTINCT s.ReconFileId) AS Runs, MAX(s.RowInsertDate) AS LastLoaded
FROM dbo.Recon_Store s WITH (NOLOCK)
JOIN #U u ON u.ClientId = s.Client AND u.SystemId = s.SystemID
LEFT JOIN dbo.DataImportRun d WITH (NOLOCK) ON d.DataRunID = s.ReconFileId
WHERE s.RowInsertDate >= DATEADD(DAY, -45, GETDATE())
GROUP BY s.Client, d.InterfaceID, CASE RIGHT(RTRIM(s.AccountNumber), 2) WHEN 'AR' THEN 'AR' WHEN 'OF' THEN 'OF' ELSE 'none' END
ORDER BY s.Client, d.InterfaceID, Suffix
OPTION (MAXDOP 1);

/* 3. Open results for UPMC by bucket and account suffix (open = what the app summary counts) */
SELECT '3. Open results' AS Section, x.ClientId, x.ReconTypeId,
       CASE x.ReconTypeId WHEN 1 THEN 'Active in System' WHEN 2 THEN 'Out of Balance' WHEN 3 THEN 'Not Active in System'
                          WHEN 4 THEN 'Balanced' WHEN 5 THEN 'Not in System' END AS Bucket,
       x.Suffix, COUNT(*) AS OpenResults
FROM (
    SELECT COALESCE(st.Client, sr.ClientId) AS ClientId, COALESCE(st.SystemID, sr.SystemId) AS SystemId, r.ReconTypeId,
           CASE RIGHT(RTRIM(COALESCE(sr.AccountNumber, st.AccountNumber)), 2) WHEN 'AR' THEN 'AR' WHEN 'OF' THEN 'OF' ELSE 'none' END AS Suffix
    FROM dbo.Recon_Results r WITH (NOLOCK)
    LEFT JOIN dbo.Recon_Store st     WITH (NOLOCK) ON st.ID = r.RSID AND r.RSID <> 0
    LEFT JOIN dbo.Recon_SysRecord sr WITH (NOLOCK) ON sr.ID = r.RSYSID
    WHERE r.RStatusID NOT IN (1, 6, 7, 8, 9)
) x
JOIN #U u ON u.ClientId = x.ClientId AND u.SystemId = x.SystemId
GROUP BY x.ClientId, x.ReconTypeId, x.Suffix
ORDER BY x.ClientId, x.ReconTypeId, x.Suffix
OPTION (MAXDOP 1);

/* 4. Not in System for UPMC in ANY status (are they created at all, and under which client code?) */
SELECT '4. Not in System, any status' AS Section, st.Client, r.RStatusID, COUNT(*) AS Results, MAX(r.ModifiedDate) AS LastChange
FROM dbo.Recon_Results r WITH (NOLOCK)
JOIN dbo.Recon_Store st WITH (NOLOCK) ON st.ID = r.RSID
JOIN #U u ON u.ClientId = st.Client AND u.SystemId = st.SystemID
WHERE r.ReconTypeId = 5
GROUP BY st.Client, r.RStatusID
ORDER BY st.Client, r.RStatusID;

/* 5. Old migration accounts: no AR/OF suffix, assigned before 2019 */
SELECT '5. No-suffix accounts' AS Section, sr.ClientId,
       CASE WHEN sr.AssingedDate < '2019-01-01' THEN 'before 2019' ELSE '2019 or later' END AS Assigned,
       COUNT(*) AS Accounts,
       SUM(CASE WHEN cl.StatusCode IS NULL THEN 1 ELSE 0 END) AS OpenOnSeq1,
       SUM(CASE WHEN ISNULL(sr.Balance, 0) <> 0 THEN 1 ELSE 0 END) AS WithBalance
FROM dbo.Recon_SysRecord sr WITH (NOLOCK)
JOIN #U u ON u.ClientId = sr.ClientId AND u.SystemId = sr.SystemId
LEFT JOIN dbo.Recon_SysStatusCodes cl WITH (NOLOCK)
       ON cl.SystemId = sr.SystemId AND cl.StatusCode = sr.SEQ1Status AND cl.IsClosedStatus = 1
WHERE RIGHT(RTRIM(sr.AccountNumber), 2) NOT IN ('AR', 'OF')
GROUP BY sr.ClientId, CASE WHEN sr.AssingedDate < '2019-01-01' THEN 'before 2019' ELSE '2019 or later' END
ORDER BY sr.ClientId, Assigned
OPTION (MAXDOP 1);

/* 6. When did the app summary last refresh? (app count comes from ReconSummary_Pivot) */
SELECT TOP 5 '6. Summary runs' AS Section, RunTime, StepName, RowsCount
FROM dbo.Recon_StepTiming WITH (NOLOCK)
WHERE StepName IN ('v3 start', 'Writes committed')
ORDER BY Id DESC;
GO

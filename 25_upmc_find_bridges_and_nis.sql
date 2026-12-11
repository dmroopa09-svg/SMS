/* =====================================================================
   25 - UPMC follow-up checks (READ ONLY, counts only)
   Database : DBK_Recon (KDCSQL06)
   A. Not in System for Medipac: under which client code do the processors put them?
   B. "Active in System" AR accounts that are in NO file: what makes them different from
      AR accounts that ARE in the AR file? (looking for a way to spot Epic Bridges in Recon_SysRecord)
   ===================================================================== */
USE DBK_Recon;
GO
SET NOCOUNT ON;

/* A. Not in System rows written by the UPMC processors (50849/50850/50851), by client code */
SELECT 'A. Not in System by client' AS Section, st.Client, d.InterfaceID, r.RStatusID, COUNT(*) AS Results,
       CASE WHEN EXISTS (SELECT 1 FROM dbo.Recon_Clients c WITH (NOLOCK) WHERE c.ClientID = st.Client) THEN 'yes' ELSE 'NO - app cannot show it' END AS InReconClients
FROM dbo.Recon_Results r WITH (NOLOCK)
JOIN dbo.Recon_Store st WITH (NOLOCK) ON st.ID = r.RSID
JOIN dbo.DataImportRun d WITH (NOLOCK) ON d.DataRunID = st.ReconFileId
WHERE r.ReconTypeId = 5 AND d.InterfaceID IN (50849, 50850, 50851, 50951)
GROUP BY st.Client, d.InterfaceID, r.RStatusID
ORDER BY d.InterfaceID, st.Client, r.RStatusID;
GO

/* B. AR accounts of the Medipac clients: in the AR file vs in no file at all */
DROP TABLE IF EXISTS #Seq1;
SELECT ClientId, SystemId INTO #Seq1 FROM dbo.Recon_ClientRules WITH (NOLOCK)
WHERE StatusSource = 'SEQ1' AND IsActive = 1 AND ClientId NOT IN ('UPMCMG', 'UPMCPAS');

DROP TABLE IF EXISTS #AR;
SELECT sr.ID, sr.ClientId, sr.DbID, LEN(sr.AccountNumber) AS AcctLen, LEFT(sr.AccountNumber, 2) AS Prefix2,
       YEAR(sr.AssingedDate) AS AssignedYear, sr.SEQ1Status, sr.Status AS Seq99Status,
       CASE WHEN EXISTS (SELECT 1 FROM dbo.Recon_Store st WITH (NOLOCK)
                         WHERE st.AccountNumber = sr.AccountNumber AND st.Client = sr.ClientId AND st.SystemID = sr.SystemId)
            THEN 'in a file' ELSE 'in no file' END AS InFile
INTO #AR
FROM dbo.Recon_SysRecord sr WITH (NOLOCK)
JOIN #Seq1 s ON s.ClientId = sr.ClientId AND s.SystemId = sr.SystemId
WHERE RIGHT(RTRIM(sr.AccountNumber), 2) = 'AR'
OPTION (MAXDOP 1);

SELECT 'B1. by DbID' AS Section, InFile, DbID, COUNT(*) AS Accounts FROM #AR GROUP BY InFile, DbID ORDER BY InFile, Accounts DESC;
SELECT 'B2. by account length + first 2 chars' AS Section, InFile, AcctLen, Prefix2, COUNT(*) AS Accounts
FROM #AR GROUP BY InFile, AcctLen, Prefix2 HAVING COUNT(*) > 20 ORDER BY InFile, Accounts DESC;
SELECT 'B3. by year assigned' AS Section, InFile, AssignedYear, COUNT(*) AS Accounts FROM #AR GROUP BY InFile, AssignedYear ORDER BY InFile, AssignedYear;
SELECT 'B4. seq 1 vs seq 99 status (top 30)' AS Section, InFile, SEQ1Status, Seq99Status, COUNT(*) AS Accounts
FROM #AR GROUP BY InFile, SEQ1Status, Seq99Status ORDER BY Accounts DESC OFFSET 0 ROWS FETCH NEXT 30 ROWS ONLY;
GO

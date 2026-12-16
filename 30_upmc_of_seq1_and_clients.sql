/* =====================================================================
   30 - UPMC Medipac: seq 1 rule for OF only + UPMCAR/UPMCOF in Recon_Clients
   Database: DBK_Recon (KDCSQL06)        Replaces section 2 of script 29 (do not run 29 section 2).

   Check results (file 15 Dec):
            current   seq 1 only   Priya (file 14 Dec)
     OF       5221       2167            2166   -> seq 1 only is right for OF
     AR       1672       1487            1723   -> AR keeps the current rule (seq 1, else seq 99)
   ===================================================================== */
USE DBK_Recon;
GO

/* ---------- 1. Per-suffix switch: RequireSeq1 (OF = 1, AR = 0) ---------- */
IF COL_LENGTH('dbo.Recon_SuffixFileRules', 'RequireSeq1') IS NULL
    ALTER TABLE dbo.Recon_SuffixFileRules ADD RequireSeq1 BIT NOT NULL CONSTRAINT DF_SuffixFileRules_RequireSeq1 DEFAULT (0);
GO
UPDATE dbo.Recon_SuffixFileRules SET RequireSeq1 = CASE WHEN Suffix = 'OF' THEN 1 ELSE 0 END;
SELECT Suffix, InterfaceID, RequireSeq1, IsActive FROM dbo.Recon_SuffixFileRules;
GO

/* ---------- 2. Active in System build: seq 1 required only where RequireSeq1 = 1 ---------- */
ALTER PROCEDURE dbo.uSP_Recon_MedipacActive_Build
AS
BEGIN
    SET NOCOUNT ON;
    IF OBJECT_ID('tempdb..#MedipacActive') IS NULL
    BEGIN
        RAISERROR('Create #MedipacActive (SysID NUMERIC(18,0), ReconFileId INT) before calling.', 16, 1);
        RETURN;
    END

    DROP TABLE IF EXISTS #MR;
    SELECT r.Suffix, r.AccountLength, r.ExcludeClients, r.HoldStatuses, r.RequireSeq1, lr.DataRunID, lr.FileDate
    INTO #MR
    FROM dbo.Recon_SuffixFileRules r WITH (NOLOCK)
    CROSS APPLY (SELECT TOP (1) d.DataRunID, CAST(d.TimeStarted AS DATE) AS FileDate
                 FROM dbo.DataImportRun d WITH (NOLOCK)
                 WHERE d.InterfaceID = r.InterfaceID AND d.Status IN ('TransformCompleted', 'Completed')
                 ORDER BY d.DataRunID DESC) lr
    WHERE r.IsActive = 1;
    IF NOT EXISTS (SELECT 1 FROM #MR) RETURN;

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
    CROSS APPLY (SELECT CASE WHEN m.RequireSeq1 = 1 THEN NULLIF(sr.SEQ1Status, '')         -- OF: seq 1 only
                             ELSE COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status) END       -- AR: seq 1, else seq 99
                        AS St) s
    WHERE LEN(RTRIM(sr.AccountNumber)) = m.AccountLength
      AND CHARINDEX(',' + sr.ClientId + ',', ',' + ISNULL(m.ExcludeClients, '') + ',') = 0
      AND sr.AssingedDate < m.FileDate
      AND s.St IS NOT NULL
      AND CHARINDEX(',' + s.St + ',', ',' + m.HoldStatuses + ',') = 0
      AND NOT EXISTS (SELECT 1 FROM #MClosed c WHERE c.SystemId = sr.SystemId AND c.StatusCode = s.St)
      AND NOT EXISTS (SELECT 1 FROM #MF f WHERE f.AccountNumber = sr.AccountNumber AND f.SystemID = sr.SystemId)
    OPTION (MAXDOP 1);

    DROP TABLE IF EXISTS #MR; DROP TABLE IF EXISTS #MF; DROP TABLE IF EXISTS #MClosed;
END
GO

/* ---------- 3. UPMCAR / UPMCOF in Recon_Clients (copy of the UPMCWPS row) ----------
   Without these rows the summary screen drops their Not in System items (66 AR + 100 OF, status 0). */
SELECT * FROM dbo.Recon_Clients WHERE ClientID IN ('UPMCWPS', 'UPMCAR', 'UPMCOF');   -- before

INSERT INTO dbo.Recon_Clients
    (SystemID, ClientID, IsReconEnabled, ClientName, CreatedDate, FileNamePattern, IntervalOnNewFileArrival,
     LatestFileName, LatestRunDate, LatestFileReceivedForClientID, NextFileExpectedDate)
SELECT w.SystemID, n.ClientID, w.IsReconEnabled, w.ClientName, GETDATE(), w.FileNamePattern, w.IntervalOnNewFileArrival,
       w.LatestFileName, w.LatestRunDate, w.LatestFileReceivedForClientID, w.NextFileExpectedDate
FROM dbo.Recon_Clients w
CROSS JOIN (VALUES ('UPMCAR'), ('UPMCOF')) n (ClientID)
WHERE w.ClientID = 'UPMCWPS'
  AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Clients x WHERE x.ClientID = n.ClientID AND x.SystemID = w.SystemID);

SELECT * FROM dbo.Recon_Clients WHERE ClientID IN ('UPMCWPS', 'UPMCAR', 'UPMCOF');   -- after: 3 rows, same ClientName
GO

/* ---------- 4. Apply ----------
EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 1;   -- expect ~3,050 OF Active in System to close, AR unchanged
EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 0;
-- Summary screen updates on the next DBK_Recon_Refresh run (or start the job now).

Rollback:
DELETE FROM dbo.Recon_Clients WHERE ClientID IN ('UPMCAR', 'UPMCOF');
UPDATE dbo.Recon_SuffixFileRules SET RequireSeq1 = 0;     -- back to seq 1, else seq 99 for both
*/

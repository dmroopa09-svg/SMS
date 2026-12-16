/* =====================================================================
   29 - UPMC Medipac: Active in System counts ONLY accounts that have a seq 1 status
   Database: DBK_Recon (KDCSQL06)

   Priya's 14 Dec comparison:
                         Priya   Recon app
     OF Active in System  2166     5221   <- +3055: accounts with NO seq 1 counted through the seq 99 fallback
     AR Active in System  1723     1672   <- -51  : see section 1 (read-only check)
   Her process takes seq 1 only, so an account with no seq 1 is not Active in System.

   Section 1 = read-only counts.   Section 2 = the change.   Section 3 = apply it (dry run first).
   ===================================================================== */
USE DBK_Recon;
GO

/* ---------- 1. READ-ONLY: Active in System per suffix under each rule variant ---------- */
;WITH mr AS (
    SELECT r.Suffix, r.AccountLength, r.ExcludeClients, r.HoldStatuses, lr.DataRunID, lr.FileDate
    FROM dbo.Recon_SuffixFileRules r WITH (NOLOCK)
    CROSS APPLY (SELECT TOP (1) d.DataRunID, CAST(d.TimeStarted AS DATE) AS FileDate
                 FROM dbo.DataImportRun d WITH (NOLOCK)
                 WHERE d.InterfaceID = r.InterfaceID AND d.Status IN ('TransformCompleted', 'Completed')
                 ORDER BY d.DataRunID DESC) lr
    WHERE r.IsActive = 1
), base AS (
    SELECT m.Suffix, m.FileDate, sr.AssingedDate,
           CASE WHEN ISNULL(sr.SEQ1Status, '') = '' THEN 0 ELSE 1 END AS HasSeq1,
           COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status) AS EffStatus, m.HoldStatuses, sr.SystemId
    FROM dbo.Recon_SysRecord sr WITH (NOLOCK)
    JOIN dbo.Recon_ClientRules cr WITH (NOLOCK)
      ON cr.ClientId = sr.ClientId AND cr.SystemId = sr.SystemId AND cr.StatusSource = 'SEQ1' AND cr.IsActive = 1
    JOIN mr m ON RIGHT(RTRIM(sr.AccountNumber), 2) = m.Suffix
    WHERE LEN(RTRIM(sr.AccountNumber)) = m.AccountLength
      AND CHARINDEX(',' + sr.ClientId + ',', ',' + ISNULL(m.ExcludeClients, '') + ',') = 0
      AND CHARINDEX(',' + ISNULL(COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status), '') + ',', ',' + m.HoldStatuses + ',') = 0
      AND NOT EXISTS (SELECT 1 FROM dbo.Recon_SysStatusCodes c WITH (NOLOCK)
                      WHERE c.IsClosedStatus = 1 AND c.SystemId = sr.SystemId
                        AND c.StatusCode = COALESCE(NULLIF(sr.SEQ1Status, ''), sr.Status))
      AND NOT EXISTS (SELECT 1 FROM dbo.Recon_Store st WITH (NOLOCK)
                      WHERE st.ReconFileId = m.DataRunID AND st.AccountNumber = sr.AccountNumber AND st.SystemID = sr.SystemId)
)
SELECT Suffix, MAX(FileDate) AS FileDate,
       SUM(CASE WHEN AssingedDate <  FileDate THEN 1 ELSE 0 END)                AS Now_WithFallback,
       SUM(CASE WHEN AssingedDate <  FileDate AND HasSeq1 = 1 THEN 1 ELSE 0 END) AS Seq1Only_Before,
       SUM(CASE WHEN AssingedDate <= FileDate AND HasSeq1 = 1 THEN 1 ELSE 0 END) AS Seq1Only_OnOrBefore,
       SUM(CASE WHEN HasSeq1 = 0 THEN 1 ELSE 0 END)                             AS NoSeq1_Accounts
FROM base
GROUP BY Suffix;
-- Expect OF Seq1Only_Before close to 2166.  If AR Seq1Only_OnOrBefore is closer to 1723, Priya counts
-- accounts assigned ON the file date too -> tell me and I'll switch "<" to "<=".
GO

/* ---------- 2. THE CHANGE: no seq 1 status = not Active in System (no seq 99 fallback) ---------- */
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
    SELECT r.Suffix, r.AccountLength, r.ExcludeClients, r.HoldStatuses, lr.DataRunID, lr.FileDate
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
    WHERE LEN(RTRIM(sr.AccountNumber)) = m.AccountLength
      AND CHARINDEX(',' + sr.ClientId + ',', ',' + ISNULL(m.ExcludeClients, '') + ',') = 0
      AND sr.AssingedDate < m.FileDate
      AND ISNULL(sr.SEQ1Status, '') <> ''                                                     -- seq 1 only (Priya, 14 Dec)
      AND CHARINDEX(',' + sr.SEQ1Status + ',', ',' + m.HoldStatuses + ',') = 0
      AND NOT EXISTS (SELECT 1 FROM #MClosed c WHERE c.SystemId = sr.SystemId AND c.StatusCode = sr.SEQ1Status)
      AND NOT EXISTS (SELECT 1 FROM #MF f WHERE f.AccountNumber = sr.AccountNumber AND f.SystemID = sr.SystemId)
    OPTION (MAXDOP 1);

    DROP TABLE IF EXISTS #MR; DROP TABLE IF EXISTS #MF; DROP TABLE IF EXISTS #MClosed;
END
GO

/* ---------- 3. Apply now (otherwise job step 3 does it on the next refresh) ----------
   Dry run: section C should show about 3,000 OF Active in System items to close (reason: no seq 1).
EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 1;
   Then:
EXEC dbo.uSP_Recon_UpmcMedipac_Fix @DryRun = 0;
   Rollback of this change: re-run section 2 of 26_upmc_medipac_fix.sql.
*/

/* =====================================================================
   31 - READ-ONLY: UPMC OF Active in System items closed by the seq-1 rule (script 30)
   The fix saved every closed item in Recon_Medipac_Bkp (Action 'C: close Active in System').
   ===================================================================== */
USE DBK_Recon;
GO
/* 1. Summary: how many, by client and seq 99 status */
SELECT sr.ClientId,
       RIGHT(RTRIM(sr.AccountNumber), 2)              AS Suffix,
       ISNULL(NULLIF(sr.SEQ1Status, ''), '(no seq 1)') AS Seq1Status,
       sr.Status                                      AS Seq99Status,
       COUNT(*)                                       AS Accounts,
       SUM(sr.Balance)                                AS Balance
FROM dbo.Recon_Medipac_Bkp b WITH (NOLOCK)
JOIN dbo.Recon_Results rr WITH (NOLOCK) ON rr.ID = b.RowId
JOIN dbo.Recon_SysRecord sr WITH (NOLOCK) ON sr.ID = rr.RSYSID
WHERE b.TableName = 'Recon_Results' AND b.Action = 'C: close Active in System'
  AND CAST(rr.ModifiedDate AS DATE) = '2026-12-16'          -- today's run (script 30)
GROUP BY sr.ClientId, RIGHT(RTRIM(sr.AccountNumber), 2), ISNULL(NULLIF(sr.SEQ1Status, ''), '(no seq 1)'), sr.Status
ORDER BY Accounts DESC;

/* 2. The account list (for Priya - share inside the company only) */
SELECT sr.ClientId, sr.AccountNumber, sr.SEQ1Status, sr.Status AS Seq99Status, sr.Balance,
       sr.AssingedDate, rr.ID AS ResultId, b.OldRStatusID, rr.RStatusID AS NowRStatusID, rr.ModifiedDate
FROM dbo.Recon_Medipac_Bkp b WITH (NOLOCK)
JOIN dbo.Recon_Results rr WITH (NOLOCK) ON rr.ID = b.RowId
JOIN dbo.Recon_SysRecord sr WITH (NOLOCK) ON sr.ID = rr.RSYSID
WHERE b.TableName = 'Recon_Results' AND b.Action = 'C: close Active in System'
  AND CAST(rr.ModifiedDate AS DATE) = '2026-12-16'
ORDER BY sr.ClientId, sr.Status, sr.AccountNumber;

/* 3. If Priya wants any of them back (example for one status):
UPDATE rr SET rr.RStatusID = b.OldRStatusID, rr.ModifiedDate = GETDATE()
FROM dbo.Recon_Results rr
JOIN dbo.Recon_Medipac_Bkp b ON b.RowId = rr.ID AND b.TableName = 'Recon_Results' AND b.Action = 'C: close Active in System'
JOIN dbo.Recon_SysRecord sr ON sr.ID = rr.RSYSID
WHERE CAST(rr.ModifiedDate AS DATE) = '2026-12-16' AND sr.Status = 'PENDINS';
   ...and set RequireSeq1 = 0 for OF, otherwise the next refresh closes them again. */

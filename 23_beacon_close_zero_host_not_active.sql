/* =====================================================================
   23 - Beacon: close existing open Not Active in System items with a $0 host balance,
        and switch on the filter from script 21 so new ones are not created.
   Database : DBK_Recon (KDCSQL06)    SQL Server 2016 RTM compatible
   Agreed   : Beacon team (Jacey/Chelsea), 9-10 Dec 2026 - Not Active in System only.
   Needs    : script 21 already run (Recon_ClientReconFilters seeded for the 16 Beacon codes).

   Safe by default: @DryRun = 1 only counts. Set @DryRun = 0 to make the change.
   - Closes with RStatusID = 7, the status the rules job itself uses for auto-closed items.
   - "Open" = RStatusID NOT IN (6, 7)  (the rules job treats 6 and 7 as closed).
     NOTE: the preview in script 21 counted 7 as open, so its numbers were too high.
   - Items someone is working (row in Recon_Task) are left alone, like the rules job does.
     Set @IncludeWorked = 1 to close those too.
   - Every changed row is saved first in dbo.Recon_Results_Bkp_Beacon_ZeroHost (undo at the end).
   - Updates in batches of 2,000 (Recon_Results has an update trigger; keeps locks short).
   ===================================================================== */
USE DBK_Recon;
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;

DECLARE @DryRun        BIT = 1;    -- 1 = count only, 0 = do it
DECLARE @IncludeWorked BIT = 0;    -- 1 = also close items that have a Recon_Task row
DECLARE @Batch         INT = 2000;

/* ---------- 1. Targets ---------- */
DROP TABLE IF EXISTS #T;
SELECT r.ID, r.RStatusID, r.ModifiedDate, s.Client,
       CASE WHEN EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = r.ID) THEN 1 ELSE 0 END AS HasTask
INTO #T
FROM dbo.Recon_Results r WITH (NOLOCK)
JOIN dbo.Recon_Store s WITH (NOLOCK) ON s.ID = r.RSID
JOIN dbo.Recon_ClientReconFilters f WITH (NOLOCK)
  ON f.ClientId = s.Client AND f.SystemId = s.SystemID AND f.ReconTypeId = 3 AND f.FilterCode = 'ZERO_HOST_BALANCE'
WHERE r.ReconTypeId = 3
  AND r.RStatusID NOT IN (6, 7)
  AND ISNULL(s.Balance, 0) = 0;

CREATE UNIQUE CLUSTERED INDEX CX_T ON #T (ID);

/* Counts by client (no account data) */
SELECT Client, OpenZeroHost, BeingWorked, WillClose
FROM (
    SELECT 0 AS SortKey, Client,
           COUNT(*) AS OpenZeroHost, SUM(HasTask) AS BeingWorked,
           COUNT(*) - CASE WHEN @IncludeWorked = 1 THEN 0 ELSE SUM(HasTask) END AS WillClose
    FROM #T GROUP BY Client
    UNION ALL
    SELECT 1, 'TOTAL', COUNT(*), ISNULL(SUM(HasTask), 0),
           COUNT(*) - CASE WHEN @IncludeWorked = 1 THEN 0 ELSE ISNULL(SUM(HasTask), 0) END
    FROM #T
) x
ORDER BY SortKey, Client;

IF @IncludeWorked = 0 DELETE FROM #T WHERE HasTask = 1;

IF @DryRun = 1
BEGIN
    PRINT 'Dry run: nothing changed. Check the counts, then set @DryRun = 0 and run again.';
    RETURN;
END

/* ---------- 2. Switch on the filter first, so the next rules run does not recreate them ---------- */
UPDATE dbo.Recon_ClientReconFilters
SET IsActive = 1, ModifiedDate = SYSDATETIME()
WHERE FilterCode = 'ZERO_HOST_BALANCE' AND ReconTypeId = 3 AND IsActive = 0;
PRINT CONCAT('Filter switched on for ', @@ROWCOUNT, ' Beacon client codes.');

/* ---------- 3. Backup, then close in batches ---------- */
IF OBJECT_ID('dbo.Recon_Results_Bkp_Beacon_ZeroHost', 'U') IS NULL
    CREATE TABLE dbo.Recon_Results_Bkp_Beacon_ZeroHost
    (
        ID              NUMERIC(18,0) NOT NULL,
        OldRStatusID    INT           NULL,
        OldModifiedDate DATETIME      NULL,
        ClosedAt        DATETIME2(0)  NOT NULL CONSTRAINT DF_Bkp_Beacon_ClosedAt DEFAULT (SYSDATETIME()),
        CONSTRAINT PK_Recon_Results_Bkp_Beacon_ZeroHost PRIMARY KEY (ID, ClosedAt)
    );

DECLARE @Done INT = 0, @N INT = 1;
WHILE @N > 0
BEGIN
    BEGIN TRAN;
        DROP TABLE IF EXISTS #B;
        SELECT TOP (@Batch) t.ID, t.RStatusID, t.ModifiedDate INTO #B FROM #T t ORDER BY t.ID;
        SET @N = @@ROWCOUNT;

        IF @N > 0
        BEGIN
            INSERT INTO dbo.Recon_Results_Bkp_Beacon_ZeroHost (ID, OldRStatusID, OldModifiedDate)
            SELECT ID, RStatusID, ModifiedDate FROM #B;

            UPDATE r
            SET r.RStatusID = 7, r.ModifiedDate = GETDATE()
            FROM dbo.Recon_Results r
            JOIN #B b ON b.ID = r.ID
            WHERE r.RStatusID NOT IN (6, 7);          -- still open at this moment

            SET @Done += @@ROWCOUNT;
            DELETE t FROM #T t JOIN #B b ON b.ID = t.ID;
        END
    COMMIT;
END
PRINT CONCAT('Closed ', @Done, ' Not Active in System items (RStatusID 7).');

/* ---------- 4. Check: should be 0 open $0-host Beacon Not Active items (except worked ones) ---------- */
SELECT COUNT(*) AS StillOpenZeroHost,
       SUM(CASE WHEN EXISTS (SELECT 1 FROM dbo.Recon_Task t WITH (NOLOCK) WHERE t.RBID = r.ID) THEN 1 ELSE 0 END) AS OfWhichBeingWorked
FROM dbo.Recon_Results r WITH (NOLOCK)
JOIN dbo.Recon_Store s WITH (NOLOCK) ON s.ID = r.RSID
JOIN dbo.Recon_ClientReconFilters f WITH (NOLOCK)
  ON f.ClientId = s.Client AND f.SystemId = s.SystemID AND f.ReconTypeId = 3 AND f.FilterCode = 'ZERO_HOST_BALANCE'
WHERE r.ReconTypeId = 3 AND r.RStatusID NOT IN (6, 7) AND ISNULL(s.Balance, 0) = 0;
GO

/* ---------- UNDO (only if needed) ----------
-- 1. Stop new filtering:
-- UPDATE dbo.Recon_ClientReconFilters SET IsActive = 0, ModifiedDate = SYSDATETIME() WHERE FilterCode = 'ZERO_HOST_BALANCE';
-- 2. Reopen exactly the rows this script closed (only those still at 7):
-- UPDATE r SET r.RStatusID = b.OldRStatusID, r.ModifiedDate = b.OldModifiedDate
-- FROM dbo.Recon_Results r JOIN dbo.Recon_Results_Bkp_Beacon_ZeroHost b ON b.ID = r.ID
-- WHERE r.RStatusID = 7;
*/

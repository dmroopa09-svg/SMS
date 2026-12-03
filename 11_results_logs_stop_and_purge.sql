/* =====================================================================
   11 - Recon_Results_Logs: find what writes to it, pause it, purge it
   Database : DBK_Recon  (SQL Server 2016 RTM compatible)
   Table on 2026-12-03: 228,038,850 rows, about 19 GB.

   Run section by section (highlight + F5), in order.
   TRUNCATE needs ALTER permission on the table: if DBKUser is refused,
   ask the DBA to run sections 4/5.
   ===================================================================== */
USE DBK_Recon;
GO

/* ---------- 1. Who writes to Recon_Results_Logs? ---------- */
-- Triggers (most likely writer if every result change is logged)
SELECT OBJECT_NAME(tr.parent_id) AS on_table, tr.name AS trigger_name,
       tr.is_disabled, te.type_desc AS fires_on
FROM sys.triggers tr
JOIN sys.trigger_events te ON te.object_id = tr.object_id
WHERE OBJECT_DEFINITION(tr.object_id) LIKE '%Recon_Results_Logs%';

-- Procedures / functions / views that mention it
SELECT OBJECT_SCHEMA_NAME(m.object_id) + '.' + OBJECT_NAME(m.object_id) AS module_name,
       o.type_desc
FROM sys.sql_modules m
JOIN sys.objects o ON o.object_id = m.object_id
WHERE m.definition LIKE '%Recon_Results_Logs%'
ORDER BY o.type_desc, module_name;

-- Anything that would block TRUNCATE (foreign keys pointing at it)
SELECT fk.name AS foreign_key, OBJECT_NAME(fk.parent_object_id) AS from_table
FROM sys.foreign_keys fk
WHERE fk.referenced_object_id = OBJECT_ID('dbo.Recon_Results_Logs');
GO

/* ---------- 2. Pause the logging ----------
   If section 1 showed a TRIGGER: disable it (instant, fully reversible).
   Fill in the trigger name from section 1. */
-- DISABLE TRIGGER dbo.<trigger_name> ON dbo.Recon_Results;
--
-- To turn it back on later:
-- ENABLE TRIGGER dbo.<trigger_name> ON dbo.Recon_Results;
--
-- If the logging is an INSERT inside a procedure instead: comment that
-- INSERT out in the procedure (keep a copy of the original first).
GO

/* ---------- 3. Date columns and date range (to choose what to keep) ---------- */
SELECT c.name AS date_column, ty.name AS data_type
FROM sys.columns c
JOIN sys.types ty ON ty.user_type_id = c.user_type_id
WHERE c.object_id = OBJECT_ID('dbo.Recon_Results_Logs')
  AND ty.name IN ('date', 'datetime', 'datetime2', 'smalldatetime', 'datetimeoffset');
-- Then, with the right column name:
-- SELECT MIN(<date_column>) AS oldest, MAX(<date_column>) AS newest
-- FROM dbo.Recon_Results_Logs WITH (NOLOCK);
GO

/* ---------- 4. OPTION A: empty the table completely ----------
   Instant, minimal log. Do this only if no one needs the history.
   Pause the logging first (section 2). */
-- TRUNCATE TABLE dbo.Recon_Results_Logs;
GO

/* ---------- 5. OPTION B: keep the last @KeepDays days, remove the rest ----------
   Copies the recent rows aside, truncates, puts them back.
   Pause the logging first (section 2). Set @DateColumn from section 3. */
DECLARE @Run        BIT     = 0;          -- 1 = actually do it
DECLARE @KeepDays   INT     = 30;
DECLARE @DateColumn SYSNAME = N'';        -- e.g. N'RowInsertDate'

IF @Run = 1
BEGIN
    IF COL_LENGTH('dbo.Recon_Results_Logs', @DateColumn) IS NULL
    BEGIN
        RAISERROR('Set @DateColumn to a real date column of Recon_Results_Logs (see section 3).', 16, 1);
        RETURN;
    END

    DECLARE @cols NVARCHAR(MAX), @sql NVARCHAR(MAX), @hasIdentity BIT, @kept BIGINT;

    SELECT @cols = STUFF((SELECT ', ' + QUOTENAME(c.name)
                          FROM sys.columns c
                          WHERE c.object_id = OBJECT_ID('dbo.Recon_Results_Logs')
                            AND c.is_computed = 0
                          ORDER BY c.column_id
                          FOR XML PATH('')), 1, 2, '');

    SELECT @hasIdentity = CASE WHEN EXISTS (SELECT 1 FROM sys.identity_columns
                                            WHERE object_id = OBJECT_ID('dbo.Recon_Results_Logs'))
                               THEN 1 ELSE 0 END;

    /* 5a. Copy the rows to keep */
    DROP TABLE IF EXISTS dbo.Recon_Results_Logs_Keep;
    SET @sql = N'SELECT ' + @cols + N' INTO dbo.Recon_Results_Logs_Keep
                 FROM dbo.Recon_Results_Logs WITH (NOLOCK)
                 WHERE ' + QUOTENAME(@DateColumn) + N' >= DATEADD(DAY, -@d, CAST(GETDATE() AS DATE));';
    RAISERROR('Copying rows to keep (scans the table once, may take a while)...', 0, 1) WITH NOWAIT;
    EXEC sys.sp_executesql @sql, N'@d INT', @d = @KeepDays;

    SELECT @kept = COUNT(*) FROM dbo.Recon_Results_Logs_Keep;
    DECLARE @msg NVARCHAR(200) = CONCAT('Rows kept aside: ', @kept);
    RAISERROR(@msg, 0, 1) WITH NOWAIT;

    /* 5b. Empty the table and put the kept rows back */
    BEGIN TRANSACTION;
        TRUNCATE TABLE dbo.Recon_Results_Logs;

        SET @sql = CASE WHEN @hasIdentity = 1 THEN N'SET IDENTITY_INSERT dbo.Recon_Results_Logs ON; ' ELSE N'' END
                 + N'INSERT INTO dbo.Recon_Results_Logs (' + @cols + N') SELECT ' + @cols + N' FROM dbo.Recon_Results_Logs_Keep; '
                 + CASE WHEN @hasIdentity = 1 THEN N'SET IDENTITY_INSERT dbo.Recon_Results_Logs OFF;' ELSE N'' END;
        EXEC sys.sp_executesql @sql;
    COMMIT TRANSACTION;

    RAISERROR('Done. Check the row count below, then drop the copy.', 0, 1) WITH NOWAIT;
    SELECT COUNT(*) AS rows_now FROM dbo.Recon_Results_Logs;
    -- DROP TABLE dbo.Recon_Results_Logs_Keep;
END
GO

/* ---------- 6. Before turning logging back on ----------
   Decide a retention rule (for example 30-90 days) so the table cannot
   grow to 228M rows again. A small nightly job can delete rows older
   than that in batches of 4,000. */

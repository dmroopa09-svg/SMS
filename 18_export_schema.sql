/* =====================================================================
   18 - Export the database SCHEMA only (no data)
   Run in DBK_Recon (and in any other database the new app will read).
   SQL Server 2016 compatible. Read-only: it only reads system catalogs.

   Output: 5 result grids. For each grid, right-click the top-left corner
   -> "Save Results As..." -> CSV:
     1_columns.csv   2_indexes.csv   3_foreign_keys.csv
     4_table_sizes.csv   5_objects.csv
   Zip the five files and attach the zip to the chat.

   Nothing here returns table rows, account numbers, balances or patient
   data: only table/column names, types, keys, indexes, row counts, and
   the NAMES of procedures/views/triggers (not their code).
   ===================================================================== */
SET NOCOUNT ON;

/* ---------- 1. Columns ---------- */
SELECT s.name AS SchemaName, t.name AS TableName, c.column_id AS Ord, c.name AS ColumnName,
       ty.name AS DataType,
       CASE WHEN ty.name IN ('varchar','char','varbinary','binary')
                 THEN CASE WHEN c.max_length = -1 THEN 'max' ELSE CAST(c.max_length AS VARCHAR(10)) END
            WHEN ty.name IN ('nvarchar','nchar')
                 THEN CASE WHEN c.max_length = -1 THEN 'max' ELSE CAST(c.max_length / 2 AS VARCHAR(10)) END
            WHEN ty.name IN ('decimal','numeric') THEN CONCAT(c.precision, ',', c.scale)
            WHEN ty.name IN ('datetime2','time','datetimeoffset') THEN CAST(c.scale AS VARCHAR(10))
            ELSE '' END AS Size,
       c.is_nullable AS IsNullable, c.is_identity AS IsIdentity, c.is_computed AS IsComputed,
       CASE WHEN pk.column_id IS NOT NULL THEN 1 ELSE 0 END AS IsPK,
       dc.definition AS DefaultValue
FROM sys.tables t
JOIN sys.schemas s  ON s.schema_id = t.schema_id
JOIN sys.columns c  ON c.object_id = t.object_id
JOIN sys.types ty   ON ty.user_type_id = c.user_type_id
LEFT JOIN sys.default_constraints dc ON dc.object_id = c.default_object_id
LEFT JOIN (SELECT ic.object_id, ic.column_id
           FROM sys.indexes i
           JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
           WHERE i.is_primary_key = 1) pk
       ON pk.object_id = c.object_id AND pk.column_id = c.column_id
WHERE t.is_ms_shipped = 0
ORDER BY s.name, t.name, c.column_id;

/* ---------- 2. Indexes ---------- */
SELECT s.name AS SchemaName, t.name AS TableName, i.name AS IndexName, i.type_desc AS IndexType,
       i.is_primary_key AS IsPK, i.is_unique AS IsUnique,
       STUFF((SELECT ', ' + c.name + CASE WHEN ic.is_descending_key = 1 THEN ' DESC' ELSE '' END
              FROM sys.index_columns ic
              JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0
              ORDER BY ic.key_ordinal
              FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 2, '') AS KeyColumns,
       STUFF((SELECT ', ' + c.name
              FROM sys.index_columns ic
              JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
              WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
              ORDER BY ic.index_column_id
              FOR XML PATH(''), TYPE).value('.', 'NVARCHAR(MAX)'), 1, 2, '') AS IncludedColumns,
       i.filter_definition AS FilterDefinition
FROM sys.indexes i
JOIN sys.tables t  ON t.object_id = i.object_id
JOIN sys.schemas s ON s.schema_id = t.schema_id
WHERE i.type > 0 AND t.is_ms_shipped = 0
ORDER BY s.name, t.name, i.index_id;

/* ---------- 3. Foreign keys (may be empty if the app has none) ---------- */
SELECT fk.name AS ForeignKey,
       OBJECT_SCHEMA_NAME(fk.parent_object_id) + '.' + OBJECT_NAME(fk.parent_object_id) AS FromTable,
       pc.name AS FromColumn,
       OBJECT_SCHEMA_NAME(fk.referenced_object_id) + '.' + OBJECT_NAME(fk.referenced_object_id) AS ToTable,
       rc.name AS ToColumn
FROM sys.foreign_keys fk
JOIN sys.foreign_key_columns fkc ON fkc.constraint_object_id = fk.object_id
JOIN sys.columns pc ON pc.object_id = fkc.parent_object_id     AND pc.column_id = fkc.parent_column_id
JOIN sys.columns rc ON rc.object_id = fkc.referenced_object_id AND rc.column_id = fkc.referenced_column_id
ORDER BY FromTable, fk.name;

/* ---------- 4. Table sizes (row counts only) ---------- */
SELECT s.name AS SchemaName, t.name AS TableName,
       (SELECT SUM(p.rows) FROM sys.partitions p
        WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS RowCnt,
       (SELECT CAST(SUM(a.total_pages) * 8 / 1024.0 AS DECIMAL(12, 1))
        FROM sys.partitions p
        JOIN sys.allocation_units a ON a.container_id = p.partition_id
        WHERE p.object_id = t.object_id) AS SizeMB
FROM sys.tables t
JOIN sys.schemas s ON s.schema_id = t.schema_id
WHERE t.is_ms_shipped = 0
ORDER BY RowCnt DESC;

/* ---------- 5. Procedures, views, functions, triggers: NAMES only ---------- */
SELECT o.type_desc AS ObjectType, SCHEMA_NAME(o.schema_id) AS SchemaName, o.name AS ObjectName,
       OBJECT_NAME(o.parent_object_id) AS OnTable, o.modify_date AS LastModified
FROM sys.objects o
WHERE o.type IN ('P', 'V', 'FN', 'IF', 'TF', 'TR') AND o.is_ms_shipped = 0
ORDER BY o.type_desc, o.name;

/* ---------- Optional: small lookup tables (codes, not patient data) ----------
   These let the new app show proper names for statuses and types.
   Uncomment the ones that exist, save each grid as CSV too.
-- SELECT * FROM dbo.Recon_SysStatusCodes;
-- SELECT * FROM dbo.Recon_Type;          -- recon type names (1-5), if this table exists
-- SELECT * FROM dbo.Recon_Status;        -- RStatusID names (0-10), if this table exists
*/

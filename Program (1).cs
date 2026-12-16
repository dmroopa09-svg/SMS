// DBK_ErrorImporter - fast incremental version (C# 7.3 compatible)
//
// How it decides what to read from Mongo (error_store.UpDt, UTC):
//   1. TxnErr_ImportState.LastUpDtUtc is NULL      -> ONE-TIME load of the last InitialDays (60), day by day,
//                                                      then a full summary rebuild.
//   2. Watermark exists (every normal run)          -> only errors changed since the last run
//                                                      (watermark - OverlapMinutes .. now).
//   3. "DBK_ErrorImporter.exe hours 12"             -> forced: only the last 12 hours (any N).
//   4. "DBK_ErrorImporter.exe backfill 60"          -> forced reload of N days + full summary rebuild.
// The watermark only moves forward after a window is fully stored, so a failed run is simply retried next time.
//
// Needs: MongoDB.Driver (2.x), System.Data.SqlClient, System.Configuration. SQL objects from script 28.

using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using MongoDB.Bson;
using MongoDB.Driver;

namespace DBK_ErrorImporter
{
    internal sealed class Window
    {
        public DateTime From;
        public DateTime To;
        public Window(DateTime f, DateTime t) { From = f; To = t; }
        public override string ToString() { return From.ToString("yyyy-MM-dd HH:mm") + " -> " + To.ToString("yyyy-MM-dd HH:mm") + " UTC"; }
    }

    internal static class Program
    {
        // ---------- settings (App.config) ----------
        static string SqlCs { get { return ConfigurationManager.ConnectionStrings["ReconDb"].ConnectionString; } }
        static string Cfg(string key, string def) { var v = ConfigurationManager.AppSettings[key]; return string.IsNullOrWhiteSpace(v) ? def : v; }
        static int CfgInt(string key, int def) { int v; return int.TryParse(Cfg(key, null), out v) ? v : def; }

        static readonly int Parallelism    = CfgInt("Parallelism", 4);
        static readonly int SliceMinutes   = CfgInt("SliceMinutes", 60);
        static readonly int LookupBatch    = CfgInt("LookupBatch", 2000);
        static readonly int BulkBatch      = CfgInt("BulkBatch", 20000);
        static readonly int InitialDays    = CfgInt("InitialDays", 60);
        static readonly int OverlapMinutes = CfgInt("OverlapMinutes", 10);
        static readonly string DetailValueField = Cfg("DetailValueField", "V");   // value field inside DetailPayLoad items

        // DetailPayLoad item ids -> columns
        const int D_SEQ = 1019, D_AMOUNT = 445, D_DATE = 442, D_DESC = 444, D_TYPE = 443, D_CLIENTCODE = 292;
        static readonly BsonArray DetailIds = new BsonArray { D_SEQ, D_AMOUNT, D_DATE, D_DESC, D_TYPE, D_CLIENTCODE,
            "1019", "445", "442", "444", "443", "292" };   // int or string, whichever is stored

        static IMongoDatabase _db;
        static long _skippedNoTxn, _errorsRead, _srcFound;

        static int Main(string[] args)
        {
            try { return Run(args); }
            catch (Exception ex) { Log("FAILED: " + ex); RunLog("importer FAILED", 0, 0, ex.Message); return 1; }
        }

        static int Run(string[] args)
        {
            var total = Stopwatch.StartNew();
            using (var lockConn = new SqlConnection(SqlCs))
            {
                lockConn.Open();
                if (!TryGetRunLock(lockConn)) { Log("Another import is still running - exiting."); return 0; }

                _db = new MongoClient(Cfg("MongoUri", null)).GetDatabase(Cfg("MongoDb", "dbk_data"));
                var categories = GetCategories();

                DateTime now = DateTime.UtcNow.AddMinutes(-1);
                DateTime? watermark = ReadWatermark();
                string mode = args.Length > 0 ? args[0].ToLowerInvariant() : "";
                int n = args.Length > 1 ? int.Parse(args[1]) : 0;

                List<Window> windows;
                bool fullSummary = false, moveWatermark = true;

                if (mode == "hours" && n > 0)
                {
                    windows = SplitByDay(now.AddHours(-n), now);
                    moveWatermark = !watermark.HasValue || watermark.Value < now;
                    Log("Mode: last " + n + " hours");
                }
                else if (mode == "backfill" && n > 0)
                {
                    windows = SplitByDay(now.AddDays(-n), now);
                    fullSummary = true;
                    Log("Mode: backfill " + n + " days");
                }
                else if (!watermark.HasValue)
                {
                    windows = SplitByDay(now.AddDays(-InitialDays), now);
                    fullSummary = true;
                    Log("Mode: FIRST RUN - one-time load of " + InitialDays + " days");
                }
                else
                {
                    windows = SplitByDay(watermark.Value.AddMinutes(-OverlapMinutes), now);
                    Log("Mode: incremental since " + watermark.Value.ToString("yyyy-MM-dd HH:mm:ss") + " UTC");
                }

                ExecSql("UPDATE dbo.TxnErr_ImportState SET LastRunStarted = SYSDATETIME() WHERE Id = 1");

                long allRows = 0;
                foreach (var w in windows)
                {
                    var sw = Stopwatch.StartNew();
                    long read0 = Interlocked.Read(ref _errorsRead), skip0 = Interlocked.Read(ref _skippedNoTxn), src0 = Interlocked.Read(ref _srcFound);
                    long rows = ProcessWindow(w, categories);
                    long read = Interlocked.Read(ref _errorsRead) - read0, skipped = Interlocked.Read(ref _skippedNoTxn) - skip0,
                         src = Interlocked.Read(ref _srcFound) - src0;
                    ExecSql("EXEC dbo.uSP_TxnErr_ApplyStage");
                    string note = string.Format("{0}: errors read {1:N0}, source found {2:N0}, no transaction {3:N0}, rows {4:N0}, {5:N0}s",
                                                w, read, src, skipped, rows, sw.Elapsed.TotalSeconds);
                    Log(note);
                    RunLog("importer window", rows, sw.Elapsed.TotalSeconds, note);
                    if (read > 0 && rows == 0)
                        throw new Exception("Errors were found in Mongo but none matched a transaction - stopping, watermark NOT moved. " + note);
                    if (moveWatermark) SaveWatermark(w.To, rows);
                    allRows += rows;
                }

                var fs = Stopwatch.StartNew();
                ExecSql("EXEC dbo.uSP_TxnErr_Finish @FullRebuild = " + (fullSummary ? "1" : "0"));
                Log(string.Format("Summary/purge done in {0:N0}s", fs.Elapsed.TotalSeconds));

                ExecSql("UPDATE dbo.TxnErr_ImportState SET LastRunEnded = SYSDATETIME(), LastRunRows = " + allRows + " WHERE Id = 1");
                Log(string.Format("DONE: {0:N0} rows, {1:N0} errors without transaction skipped, {2:N1} min",
                    allRows, _skippedNoTxn, total.Elapsed.TotalMinutes));
                return 0;
            }
        }

        // ---------- windows ----------
        static List<Window> SplitByDay(DateTime from, DateTime to)
        {
            var list = new List<Window>();
            for (var f = from; f < to; f = f.AddDays(1))
                list.Add(new Window(f, f.AddDays(1) < to ? f.AddDays(1) : to));
            return list;
        }

        static long ProcessWindow(Window w, List<string> categories)
        {
            var slices = new List<Window>();
            for (var f = w.From; f < w.To; f = f.AddMinutes(SliceMinutes))
                slices.Add(new Window(f, f.AddMinutes(SliceMinutes) < w.To ? f.AddMinutes(SliceMinutes) : w.To));

            long rows = 0;
            Parallel.ForEach(slices, new ParallelOptions { MaxDegreeOfParallelism = Parallelism },
                s => Interlocked.Add(ref rows, ProcessSlice(s, categories)));
            return rows;
        }

        // ---------- one time slice: errors -> sourcedata -> transactions -> stage ----------
        static long ProcessSlice(Window s, List<string> categories)
        {
            var errors = _db.GetCollection<BsonDocument>("error_store");
            var fb = Builders<BsonDocument>.Filter;
            var filter = fb.In("DTyp", new BsonValue[] { 1008, "1008" })
                       & fb.Gte("UpDt", s.From) & fb.Lt("UpDt", s.To);
            filter &= categories.Count > 0
                ? fb.In("ErrCgry", categories)
                : fb.Nin("ErrCgry", new[] { "NegativePayRejection" });

            var projection = Builders<BsonDocument>.Projection
                .Include("AppId").Include("SrcId").Include("IfaceID").Include("Status")
                .Include("ErrTyp").Include("ErrRsn").Include("ErrCgry");

            var table = NewStageTable();
            var buffer = new List<BsonDocument>(LookupBatch);
            long written = 0;

            using (var cursor = errors.Find(filter, new FindOptions { BatchSize = 5000, NoCursorTimeout = true })
                                      .Project(projection).ToCursor())
            {
                while (cursor.MoveNext())
                {
                    foreach (var e in cursor.Current)
                    {
                        buffer.Add(e); Interlocked.Increment(ref _errorsRead);
                        if (buffer.Count >= LookupBatch) { AddRows(buffer, table); buffer.Clear(); }
                        if (table.Rows.Count >= BulkBatch) { written += Flush(table); }
                    }
                }
            }
            if (buffer.Count > 0) AddRows(buffer, table);
            written += Flush(table);
            return written;
        }

        static void AddRows(List<BsonDocument> errs, DataTable table)
        {
            // 1. SrcId -> DbkId (sourcedata_store), one $in query per batch
            var srcIds = errs.Where(e => e.Contains("SrcId") && !e["SrcId"].IsBsonNull)
                             .Select(e => e["SrcId"]).Distinct().ToList();
            var dbkBySrc = new Dictionary<string, BsonValue>();
            if (srcIds.Count > 0)
            {
                var sd = _db.GetCollection<BsonDocument>("sourcedata_store")
                    .Find(Builders<BsonDocument>.Filter.In("_id", BothForms(srcIds)))
                    .Project(Builders<BsonDocument>.Projection.Include("DbkId")).ToList();
                foreach (var d in sd)
                    if (d.Contains("DbkId") && !d["DbkId"].IsBsonNull) dbkBySrc[d["_id"].ToString()] = d["DbkId"];
                Interlocked.Add(ref _srcFound, dbkBySrc.Count);
            }

            // 2. transaction id per error: DbkId when the source was found, otherwise the SrcId itself
            var txnIdOf = new Dictionary<BsonDocument, BsonValue>();
            foreach (var e in errs)
            {
                if (!e.Contains("SrcId") || e["SrcId"].IsBsonNull) continue;
                BsonValue dbk;
                txnIdOf[e] = dbkBySrc.TryGetValue(e["SrcId"].ToString(), out dbk) ? dbk : e["SrcId"];
            }
            if (txnIdOf.Count == 0) return;

            // 3. transactions (only needed fields + only the 6 detail items), one $in aggregate per batch
            var pipeline = new[]
            {
                new BsonDocument("$match", new BsonDocument("_id", new BsonDocument("$in", BothForms(txnIdOf.Values.Distinct())))),
                new BsonDocument("$project", new BsonDocument
                {
                    { "AccNo", 1 }, { "IRunId", 1 }, { "Status", 1 }, { "RiDt", 1 }, { "SysId", 1 }, { "UpDt", 1 }, { "SrcId", 1 },
                    { "DetailPayLoad", new BsonDocument("$filter", new BsonDocument
                        {
                            { "input", "$DetailPayLoad" }, { "as", "d" },
                            { "cond", new BsonDocument("$in", new BsonArray { "$$d.I", DetailIds }) }
                        }) }
                })
            };
            var txns = _db.GetCollection<BsonDocument>("transaction_store")
                          .Aggregate<BsonDocument>(pipeline, new AggregateOptions { AllowDiskUse = true }).ToList()
                          .ToDictionary(t => t["_id"].ToString());

            // 4. rows (same mapping as the old importer)
            foreach (var kv in txnIdOf)
            {
                var e = kv.Key;
                BsonDocument t;
                if (!txns.TryGetValue(kv.Value.ToString(), out t)) { Interlocked.Increment(ref _skippedNoTxn); continue; }

                var det = Details(t);
                bool foundViaSource = dbkBySrc.ContainsKey(e["SrcId"].ToString());
                var r = table.NewRow();
                r["TransSrcID"]       = Db(T(foundViaSource ? Str(e, "SrcId") : Str(t, "SrcId"), 25));
                r["SystemID"]         = Db(T(Str(t, "SysId"), 100));
                r["DataRunID"]        = Db(T(Str(t, "IRunId"), 100));
                r["AccountNumber"]    = Db(T(Str(t, "AccNo"), 100));
                r["TransType"]        = Db(T(Get(det, D_TYPE), 100));
                r["TransAmount"]      = Amount(Get(det, D_AMOUNT));
                r["TransDate"]        = Db(T(Get(det, D_DATE), 100));
                r["TransStatus"]      = Db(T(Str(t, "Status"), 100));
                r["ErrorID"]          = Db(T(Str(e, "_id"), 100));
                r["ErrorCat"]         = Db(T(Str(e, "ErrCgry"), 100));
                r["ErrorType"]        = Db(T(Str(e, "ErrTyp"), 100));
                r["ErrorReason"]      = Db(Str(e, "ErrRsn"));
                r["ErrorStatus"]      = Db(T(Str(e, "Status"), 100));
                r["RowInsertDate"]    = Date(t, "RiDt");
                r["RowUpdateDate"]    = Date(t, "UpDt");
                r["ModifiedBy"]       = "DBK_ErrorImporter";
                r["TransDescription"] = Db(Get(det, D_DESC));
                r["SeqNumber"]        = Db(T(Get(det, D_SEQ), 100));
                r["ClientCode"]       = Db(Get(det, D_CLIENTCODE));
                r["AppId"]            = Db(T(Str(e, "AppId"), 10));
                r["DbkId"]            = Db(T(Str(t, "_id"), 100));
                lock (table) table.Rows.Add(r);
            }
        }

        // ---------- stage table + bulk copy ----------
        static readonly string[] StageCols =
        {
            "TransSrcID", "SystemID", "ClientID", "DataRunID", "AccountNumber", "TransType", "TransAmount", "TransDate",
            "TransStatus", "ErrorID", "ErrorCat", "ErrorType", "ErrorReason", "ErrorStatus", "RowInsertDate", "RowUpdateDate",
            "ModifiedBy", "ClientName", "TransSubType", "TransDescription", "SeqNumber", "ClientCode", "AppId", "DbkId"
        };

        static DataTable NewStageTable()
        {
            var t = new DataTable();
            foreach (var c in StageCols)
            {
                Type type = c == "TransAmount" ? typeof(decimal)
                          : (c == "RowInsertDate" || c == "RowUpdateDate") ? typeof(DateTime) : typeof(string);
                t.Columns.Add(c, type).AllowDBNull = true;
            }
            return t;
        }

        static long Flush(DataTable table)
        {
            int n = table.Rows.Count;
            if (n == 0) return 0;
            using (var bulk = new SqlBulkCopy(SqlCs, SqlBulkCopyOptions.TableLock))
            {
                bulk.DestinationTableName = "dbo.TxnErr_Stage";
                bulk.BatchSize = BulkBatch;
                bulk.BulkCopyTimeout = 0;
                foreach (var c in StageCols) bulk.ColumnMappings.Add(c, c);
                bulk.WriteToServer(table);
            }
            table.Clear();
            return n;
        }

        // ---------- SQL helpers ----------
        static bool TryGetRunLock(SqlConnection conn)
        {
            using (var cmd = new SqlCommand(
                "DECLARE @r INT; EXEC @r = sp_getapplock @Resource = 'TxnErr_Import', @LockMode = 'Exclusive', @LockOwner = 'Session', @LockTimeout = 0; SELECT @r;", conn))
                return Convert.ToInt32(cmd.ExecuteScalar()) >= 0;
        }

        static DateTime? ReadWatermark()
        {
            using (var c = new SqlConnection(SqlCs))
            using (var cmd = new SqlCommand("SELECT LastUpDtUtc FROM dbo.TxnErr_ImportState WHERE Id = 1", c))
            {
                c.Open();
                var v = cmd.ExecuteScalar();
                return v == null || v == DBNull.Value ? (DateTime?)null : DateTime.SpecifyKind((DateTime)v, DateTimeKind.Utc);
            }
        }

        static void SaveWatermark(DateTime utc, long rows)
        {
            using (var c = new SqlConnection(SqlCs))
            using (var cmd = new SqlCommand(
                "UPDATE dbo.TxnErr_ImportState SET LastUpDtUtc = @w WHERE Id = 1 AND (LastUpDtUtc IS NULL OR LastUpDtUtc < @w)", c))
            {
                cmd.Parameters.Add("@w", SqlDbType.DateTime2).Value = utc;
                c.Open();
                cmd.ExecuteNonQuery();
            }
        }

        static void ExecSql(string sql)
        {
            using (var c = new SqlConnection(SqlCs))
            using (var cmd = new SqlCommand(sql, c) { CommandTimeout = 0 })
            {
                c.Open();
                cmd.ExecuteNonQuery();
            }
        }

        // Categories: App.config "ErrorCategories" (comma list). Empty = all except NegativePayRejection.
        // To keep using the old list from SQL, replace this body with:  return DataImporterSql.GetErrorCategories()
        //     .Where(x => x != "NegativePayRejection").Concat(new[] { "Unknown" }).Distinct().ToList();
        static List<string> GetCategories()
        {
            return Cfg("ErrorCategories", "").Split(new[] { ',' }, StringSplitOptions.RemoveEmptyEntries)
                .Select(x => x.Trim()).Where(x => x.Length > 0 && x != "NegativePayRejection").Distinct().ToList();
        }

        // ---------- value helpers ----------
        static Dictionary<int, BsonValue> Details(BsonDocument t)
        {
            var d = new Dictionary<int, BsonValue>();
            if (!t.Contains("DetailPayLoad") || !t["DetailPayLoad"].IsBsonArray) return d;
            foreach (var item in t["DetailPayLoad"].AsBsonArray)
            {
                if (!item.IsBsonDocument) continue;
                var doc = item.AsBsonDocument;
                int id;
                if (!doc.Contains("I") || !int.TryParse(doc["I"].ToString(), out id) || d.ContainsKey(id)) continue;
                if (doc.Contains(DetailValueField)) d[id] = doc[DetailValueField];
                else { var other = doc.Elements.FirstOrDefault(x => x.Name != "I"); if (other.Name != null) d[id] = other.Value; }
            }
            return d;
        }

        static string Get(Dictionary<int, BsonValue> d, int id)
        {
            BsonValue v;
            return d.TryGetValue(id, out v) && !v.IsBsonNull ? v.ToString() : null;
        }

        static string Str(BsonDocument doc, string f)
        {
            return doc.Contains(f) && !doc[f].IsBsonNull ? doc[f].ToString() : null;
        }

        static string T(string s, int max) { return s == null || s.Length <= max ? s : s.Substring(0, max); }
        static object Db(string s) { return (object)s ?? DBNull.Value; }

        static object Amount(string s)
        {
            decimal v;
            if (s != null && decimal.TryParse(s.Replace(",", ""), NumberStyles.Any, CultureInfo.InvariantCulture, out v))
                return Math.Round(v, 2);
            return DBNull.Value;
        }

        static object Date(BsonDocument doc, string f)
        {
            if (!doc.Contains(f) || doc[f].IsBsonNull) return DBNull.Value;
            var v = doc[f];
            DateTime dt;
            if (v.IsValidDateTime) dt = v.ToUniversalTime().ToLocalTime();       // stored as local time, like the old importer
            else if (!DateTime.TryParse(v.ToString(), out dt)) return DBNull.Value;
            return dt.Year < 1753 ? (object)DBNull.Value : dt;
        }

        // An id may be stored as a string in one collection and as an ObjectId in another: ask for both forms.
        static BsonArray BothForms(IEnumerable<BsonValue> ids)
        {
            var set = new HashSet<BsonValue>();
            foreach (var v in ids)
            {
                if (v == null || v.IsBsonNull) continue;
                set.Add(v);
                ObjectId oid;
                if (v.IsString && ObjectId.TryParse(v.AsString, out oid)) set.Add(oid);
                else if (v.IsObjectId) set.Add(v.AsObjectId.ToString());
            }
            return new BsonArray(set);
        }

        static void RunLog(string step, long rows, double seconds, string note)
        {
            try
            {
                using (var c = new SqlConnection(SqlCs))
                using (var cmd = new SqlCommand("INSERT INTO dbo.TxnErr_RunLog (Step, Rows_, Seconds, Note) VALUES (@s, @r, @sec, @n)", c))
                {
                    cmd.Parameters.AddWithValue("@s", step);
                    cmd.Parameters.AddWithValue("@r", rows);
                    cmd.Parameters.AddWithValue("@sec", Math.Round((decimal)seconds, 1));
                    cmd.Parameters.AddWithValue("@n", note.Length > 400 ? note.Substring(0, 400) : note);
                    c.Open(); cmd.ExecuteNonQuery();
                }
            }
            catch { /* logging must never stop the import */ }
        }

        static void Log(string msg)
        {
            string line = DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + msg;
            Console.WriteLine(line);
            try { System.IO.File.AppendAllText(System.IO.Path.Combine(AppDomain.CurrentDomain.BaseDirectory,
                      "DBK_ErrorImporter_" + DateTime.Now.ToString("yyyyMMdd") + ".log"), line + Environment.NewLine); } catch { }
        }
    }
}

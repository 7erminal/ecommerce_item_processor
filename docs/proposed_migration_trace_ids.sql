-- =============================================================================
-- PROPOSAL ONLY: NOT APPLIED, NOT REGISTERED, NOT IN AN AUTO-RUN DIRECTORY.
-- Observability columns for request correlation (trace IDs) on main records.
-- =============================================================================
--
-- Purpose: let an operator go from a stored row to the log lines of the request
-- that created it. The values are observability labels only: never used for
-- auth, authorization, routing, uniqueness, idempotency or as keys.
--
-- Scope (tables where a user action creates the row):
--
--   items         INCLUDED. Meaning: "CREATED BY request". Rows are inserted by
--                 POST /v1/items/ (admin action via the gateway). Written once
--                 at INSERT and never updated. Rows are later updated in place by
--                 PUT /v1/items/:id, /update-item-image/:id, /quantity/:id,
--                 /price/:id and soft delete, so "last modified by" would be
--                 overwritten on every change. That history belongs in logs.
--
--   item_reviews  INCLUDED. Meaning: "CREATED BY request". Rows are inserted by
--                 POST /v1/item-reviews/ (customer action). Written once at
--                 INSERT and never updated (PUT /v1/item-reviews/:id exists but
--                 does not touch these columns).
--
--   item_prices   SKIPPED. Rows are created only inside the POST /v1/items/
--                 request, so "created by" would duplicate items.* (join via
--                 items.item_price_id). They're then updated in place by
--                 PUT /v1/items/:id. Item_pricesController is not routed.
--
--   item_quantity SKIPPED. Rows are created inside POST /v1/items/ (or
--                 PUT /v1/items/:id when missing), duplicating items.*. They're
--                 then mutated in place on every stock change (PUT
--                 /v1/items/quantity/:id is called by the transaction service per
--                 order), so "last modified by" would be overwritten constantly.
--                 Item_quantityController is not routed.
--
-- Column names: observability_request_id, trace_id, session_id. All are
-- VARCHAR(64) NULL, matching the trace-ID contract (8-64 chars of [A-Za-z0-9_-]).
-- No indexes, no backfill (existing rows stay NULL), no default, no key or
-- constraint changes. Columns are appended at the end of the table.
--
-- Name check: none of these names appear in mysql_migration.sql,
-- migrations/20260615_001_create_used_models_tables.sql, database/migrations/*.go
-- or models/*.go. Confirm against the LIVE schema with preflight query (2).
--
-- Which schema source does deployment use? NONE automatically.
--   * .github/workflows/deploy.yml only does git pull, go build and a pm2
--     restart. It has no migration step.
--   * main.go does not call orm.RunSyncdb or migration.Upgrade.
--   * database/migrations/ is a bee-tool package (package main with no main();
--     it only runs via `bee migrate`). Its DDL does NOT match the current models:
--     it uses items.category where the model expects category_id, and
--     item_prices.item_id/currency_id where the model expects currency. Its
--     20250322_202758 migration references a non-existent column status_id. It
--     cannot be what built the live schema as the code now expects it.
--   * mysql_migration.sql and migrations/20260615_001_*.sql both match the
--     models' column names. They differ only in NULL/DEFAULT clauses and one
--     FK constraint name. Both are manual scripts.
--   => The live schema was applied by hand. Apply this file by hand too. Do NOT
--      copy it into database/migrations/ or migrations/.
--
-- -----------------------------------------------------------------------------
-- PREFLIGHT: run these first and record the output. I had no DB access, so row
-- counts, sizes and engine/version are unknown.
-- -----------------------------------------------------------------------------
-- (1) Server engine and version. This decides the lock behaviour below.
SELECT VERSION() AS server_version, @@version_comment AS distribution, @@innodb_version AS innodb_version;

-- (2) The new columns must NOT exist yet (expect 0 rows).
SELECT table_name, column_name
FROM information_schema.columns
WHERE table_schema = DATABASE()
  AND table_name IN ('items', 'item_reviews')
  AND column_name IN ('observability_request_id', 'trace_id', 'session_id');

-- (3) Engine, approximate rows and size (information_schema rows are estimates).
SELECT table_name, engine, table_rows,
       ROUND((data_length + index_length) / 1024 / 1024, 2) AS total_mb,
       row_format
FROM information_schema.tables
WHERE table_schema = DATABASE()
  AND table_name IN ('items', 'item_reviews');

-- (4) Exact row counts (cheap at this service's expected scale).
SELECT 'items' AS t, COUNT(*) FROM items
UNION ALL
SELECT 'item_reviews', COUNT(*) FROM item_reviews;

-- (5) MySQL 8.0.29+ only: INSTANT ADD COLUMN is limited to 64 row versions per
--     table. Check the current count (column absent on older versions/MariaDB).
-- SELECT name, total_row_versions FROM information_schema.innodb_tables
-- WHERE name IN (CONCAT(DATABASE(), '/items'), CONCAT(DATABASE(), '/item_reviews'));

-- (6) Long-running transactions that would block the metadata lock.
SELECT trx_id, trx_started, TIMESTAMPDIFF(SECOND, trx_started, NOW()) AS age_s
FROM information_schema.innodb_trx ORDER BY trx_started LIMIT 10;

-- -----------------------------------------------------------------------------
-- LOCK RISK
-- -----------------------------------------------------------------------------
-- * MySQL 8.0.12+ (InnoDB): ALGORITHM=INSTANT is a metadata-only change with no
--   table rebuild. It still takes a brief exclusive metadata lock (MDL). If any
--   transaction holds the table open, the ALTER waits, and every later query on
--   that table queues behind it. That queueing is the real risk. The
--   lock_wait_timeout below makes the ALTER give up quickly instead of stalling
--   traffic. Retry off-peak.
-- * Specifying ALGORITHM=INSTANT makes the statement FAIL rather than silently
--   fall back to a table copy if INSTANT isn't supported.
-- * MySQL 5.7, or 8.0 before 8.0.12: INSTANT is not available. Use the commented
--   INPLACE/LOCK=NONE variant: an online rebuild with concurrent DML allowed. It
--   costs I/O and time proportional to table size (see preflight 3) and still
--   takes brief MDLs at the start and end.
-- * MariaDB 10.3.2+: INSTANT ADD COLUMN at the end of the table is supported.
-- * Neither table is expected to be large. The contention to watch is the
--   transaction service's PUT /v1/items/quantity/:id, which updates items.
--
-- -----------------------------------------------------------------------------
-- APPLY ORDER (one statement at a time, off-peak, confirming each before the next)
-- -----------------------------------------------------------------------------
--   1. Run preflight (1)-(6).
--   2. ALTER items.
--   3. ALTER item_reviews. The two are independent; this order is just the
--      lowest-risk, most valuable table first.
--   4. Re-run preflight (2): expect 6 rows.
--   5. ONLY THEN deploy a follow-up code change that adds the three fields to
--      models.Items / models.Item_reviews and sets them on INSERT. Beego ORM
--      selects every mapped column explicitly, so shipping the model fields
--      BEFORE the columns exist would break every read of these tables. The
--      current change ships NO model fields.
-- -----------------------------------------------------------------------------

SET SESSION lock_wait_timeout = 5;

-- 2. items
ALTER TABLE items
  ADD COLUMN observability_request_id VARCHAR(64) NULL,
  ADD COLUMN trace_id                 VARCHAR(64) NULL,
  ADD COLUMN session_id               VARCHAR(64) NULL,
  ALGORITHM = INSTANT;
-- MySQL 5.7 / pre-8.0.12 alternative (online rebuild):
-- ALTER TABLE items
--   ADD COLUMN observability_request_id VARCHAR(64) NULL,
--   ADD COLUMN trace_id                 VARCHAR(64) NULL,
--   ADD COLUMN session_id               VARCHAR(64) NULL,
--   ALGORITHM = INPLACE, LOCK = NONE;

-- 3. item_reviews
ALTER TABLE item_reviews
  ADD COLUMN observability_request_id VARCHAR(64) NULL,
  ADD COLUMN trace_id                 VARCHAR(64) NULL,
  ADD COLUMN session_id               VARCHAR(64) NULL,
  ALGORITHM = INSTANT;
-- MySQL 5.7 / pre-8.0.12 alternative:
-- ALTER TABLE item_reviews
--   ADD COLUMN observability_request_id VARCHAR(64) NULL,
--   ADD COLUMN trace_id                 VARCHAR(64) NULL,
--   ADD COLUMN session_id               VARCHAR(64) NULL,
--   ALGORITHM = INPLACE, LOCK = NONE;

-- -----------------------------------------------------------------------------
-- ROLLBACK (only before any code writes the columns; data in them is
-- observability-only and safe to lose). DROP COLUMN is INSTANT on MySQL 8.0.29+,
-- otherwise an online rebuild.
-- -----------------------------------------------------------------------------
-- ALTER TABLE item_reviews DROP COLUMN session_id, DROP COLUMN trace_id, DROP COLUMN observability_request_id;
-- ALTER TABLE items        DROP COLUMN session_id, DROP COLUMN trace_id, DROP COLUMN observability_request_id;

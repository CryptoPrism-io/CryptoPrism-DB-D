-- cp_backtest: one btree index on "timestamp" for each big table that has none.
-- Idempotent. Safe to re-run. Rollback: 2026_12_26_cp_backtest_timestamp_indexes_rollback.sql
-- Targets: cp_backtest only. Not dbcp.
--
-- Why: these tables hold ~2.7M rows each and had no index, so every
--   DELETE FROM "FE_X" WHERE "timestamp" = :ts
-- written by the daily DMV scripts (push_to_db_backtest in gcp_dmv_*.py,
-- replay_day.py) and the OHLCV refresh (ohlcv_refresh.R, bounded by
-- "timestamp" >= $1 AND "timestamp" < $2) read the whole table. The readers
-- (CryptoPrism-DB-Backtest production/db.py read_ohlcv, prism/pull.py,
-- src/backtest.py) filter by a "timestamp" range, never by slug alone.
-- The *_SIGNALS tables already have the same index (ix_fe_*_signals_timestamp).
--
-- How to run:
--   * Must run as the table owner (dbcp_admin). dbcp_app cannot create these.
--   * CREATE INDEX CONCURRENTLY cannot run inside a transaction block: run with
--     psql in autocommit (no -1 / --single-transaction, no BEGIN).
--   * Run one statement at a time, smallest table first (the order below), and
--     check the RDS EBSByteBalance% between builds. Each build reads the table twice.
--   * If a build fails it leaves an INVALID index, and IF NOT EXISTS will then skip
--     it. Check with:
--       SELECT indexrelid::regclass FROM pg_index WHERE NOT indisvalid;
--     drop that index with the rollback statement and run the build again.

CREATE INDEX CONCURRENTLY IF NOT EXISTS "ix_fe_pct_change_timestamp"  ON "FE_PCT_CHANGE"  ("timestamp");  -- ~278 MB
CREATE INDEX CONCURRENTLY IF NOT EXISTS "ix_1k_coins_ohlcv_timestamp" ON "1K_coins_ohlcv" ("timestamp");  -- ~322 MB
CREATE INDEX CONCURRENTLY IF NOT EXISTS "ix_fe_ratios_timestamp"      ON "FE_RATIOS"      ("timestamp");  -- ~425 MB
CREATE INDEX CONCURRENTLY IF NOT EXISTS "ix_fe_momentum_timestamp"    ON "FE_MOMENTUM"    ("timestamp");  -- ~604 MB
CREATE INDEX CONCURRENTLY IF NOT EXISTS "ix_fe_metrics_timestamp"     ON "FE_METRICS"     ("timestamp");  -- ~681 MB
CREATE INDEX CONCURRENTLY IF NOT EXISTS "ix_fe_tvv_timestamp"         ON "FE_TVV"         ("timestamp");  -- ~987 MB
CREATE INDEX CONCURRENTLY IF NOT EXISTS "ix_fe_oscillator_timestamp"  ON "FE_OSCILLATOR"  ("timestamp");  -- ~1.2 GB

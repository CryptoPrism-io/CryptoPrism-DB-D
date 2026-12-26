-- Rollback for 2026_12_26_cp_backtest_timestamp_indexes.sql.
-- Idempotent. Drops only the indexes that migration adds. No table data changes.
-- Targets: cp_backtest only.
-- DROP INDEX CONCURRENTLY cannot run inside a transaction block: run with psql in
-- autocommit (no -1 / --single-transaction, no BEGIN), as the table owner (dbcp_admin).

DROP INDEX CONCURRENTLY IF EXISTS "ix_fe_oscillator_timestamp";
DROP INDEX CONCURRENTLY IF EXISTS "ix_fe_tvv_timestamp";
DROP INDEX CONCURRENTLY IF EXISTS "ix_fe_metrics_timestamp";
DROP INDEX CONCURRENTLY IF EXISTS "ix_fe_momentum_timestamp";
DROP INDEX CONCURRENTLY IF EXISTS "ix_fe_ratios_timestamp";
DROP INDEX CONCURRENTLY IF EXISTS "ix_1k_coins_ohlcv_timestamp";
DROP INDEX CONCURRENTLY IF EXISTS "ix_fe_pct_change_timestamp";

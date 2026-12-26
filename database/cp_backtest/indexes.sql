-- One statement per index. apply.py runs each on its own, outside a transaction.
-- These tables had no index, so reading or replacing one day scanned every day.
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_1k_coins_ohlcv_timestamp ON "1K_coins_ohlcv" ("timestamp");
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_fe_pct_change_timestamp ON "FE_PCT_CHANGE" ("timestamp");
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_fe_ratios_timestamp ON "FE_RATIOS" ("timestamp");
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_fe_momentum_timestamp ON "FE_MOMENTUM" ("timestamp");
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_fe_metrics_timestamp ON "FE_METRICS" ("timestamp");
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_fe_tvv_timestamp ON "FE_TVV" ("timestamp");
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_fe_oscillator_timestamp ON "FE_OSCILLATOR" ("timestamp");

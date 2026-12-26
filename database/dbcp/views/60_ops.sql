-- Health of the data and of the server. No view here shows a user's email, key or messages.
CREATE OR REPLACE VIEW ops.table_freshness AS
SELECT * FROM (
  SELECT '1K_coins_ohlcv' AS table_name, max("timestamp") AS newest, interval '49 hours' AS allowed FROM public."1K_coins_ohlcv"
  UNION ALL SELECT 'FE_DMV_ALL', max("timestamp"), interval '49 hours' FROM public."FE_DMV_ALL"
  UNION ALL SELECT 'FE_NEWS_SIGNALS', max("timestamp"), interval '49 hours' FROM public."FE_NEWS_SIGNALS"
  UNION ALL SELECT 'ML_SIGNALS', max("timestamp"), interval '49 hours' FROM public."ML_SIGNALS"
  UNION ALL SELECT 'ML_SIGNALS_V2', max("timestamp"), interval '49 hours' FROM public."ML_SIGNALS_V2"
  UNION ALL SELECT 'ML_REGIME', max("timestamp"), interval '49 hours' FROM public."ML_REGIME"
  UNION ALL SELECT 'FE_FEAR_GREED_CMC', max("timestamp") AT TIME ZONE 'UTC', interval '56 hours' FROM public."FE_FEAR_GREED_CMC"
  UNION ALL SELECT 'cc_news', max(published_on), interval '3 hours' FROM public.cc_news
  UNION ALL SELECT 'live_ingestion_checkpoints', min(updated_at), interval '5 minutes' FROM public.live_ingestion_checkpoints
  UNION ALL SELECT 'app.market_daily (cache)', max(day)::timestamptz, interval '73 hours' FROM app.market_daily
  UNION ALL SELECT 'onchain_daily_metrics', max(metric_date)::timestamptz, interval '9 days' FROM public.onchain_daily_metrics
) f;
CREATE OR REPLACE VIEW ops.stale_tables AS
SELECT table_name, newest, now() - newest AS age, allowed FROM ops.table_freshness WHERE newest IS NULL OR now() - newest > allowed;
CREATE OR REPLACE VIEW ops.expected_days_30d AS
SELECT generate_series((now() AT TIME ZONE 'UTC')::date - 29, (now() AT TIME ZONE 'UTC')::date - 2, interval '1 day')::date AS day;
CREATE OR REPLACE VIEW ops.daily_row_counts_30d AS
WITH counted AS (
  SELECT 'ohlcv' AS table_name, ("timestamp" AT TIME ZONE 'UTC')::date AS day FROM public."1K_coins_ohlcv" WHERE "timestamp" >= now() - interval '31 days'
  UNION ALL SELECT 'signals', ("timestamp" AT TIME ZONE 'UTC')::date FROM public."ML_SIGNALS" WHERE "timestamp" >= now() - interval '31 days'
  UNION ALL SELECT 'ensemble', ("timestamp" AT TIME ZONE 'UTC')::date FROM public."ML_SIGNALS_V2" WHERE "timestamp" >= now() - interval '31 days'
  UNION ALL SELECT 'news_signals', ("timestamp" AT TIME ZONE 'UTC')::date FROM public."FE_NEWS_SIGNALS" WHERE "timestamp" >= now() - interval '31 days'
  UNION ALL SELECT 'regime', ("timestamp" AT TIME ZONE 'UTC')::date FROM public."ML_REGIME" WHERE "timestamp" >= now() - interval '31 days')
SELECT table_name, day, count(*) AS row_count FROM counted GROUP BY 1, 2;
CREATE OR REPLACE VIEW ops.missing_days_30d AS
SELECT t.table_name, e.day FROM ops.expected_days_30d e
CROSS JOIN (VALUES ('ohlcv'), ('signals'), ('ensemble'), ('news_signals'), ('regime')) t(table_name)
LEFT JOIN ops.daily_row_counts_30d c USING (table_name, day) WHERE c.day IS NULL;
CREATE OR REPLACE VIEW ops.thin_days_30d AS
SELECT c.table_name, c.day, c.row_count, t.typical FROM ops.daily_row_counts_30d c
JOIN (SELECT table_name, percentile_cont(0.5) WITHIN GROUP (ORDER BY row_count) AS typical
      FROM ops.daily_row_counts_30d GROUP BY table_name) t USING (table_name)
WHERE c.row_count < 0.9 * t.typical AND c.day < (now() AT TIME ZONE 'UTC')::date;
CREATE OR REPLACE VIEW ops.duplicate_prices_7d AS
SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, count(*) AS row_count FROM public."1K_coins_ohlcv"
WHERE "timestamp" >= now() - interval '7 days' GROUP BY 1, 2 HAVING count(*) > 1;
CREATE OR REPLACE VIEW ops.bad_prices_30d AS
SELECT slug, "timestamp", open, high, low, close, volume FROM public."1K_coins_ohlcv"
WHERE "timestamp" >= now() - interval '30 days' AND (close IS NULL OR close <= 0 OR high < low OR volume < 0);
CREATE OR REPLACE VIEW ops.job_runs_failed_7d AS
SELECT job_name, start_time, end_time, status, left(error_message, 300) AS error FROM public.etl_runs
WHERE start_time >= now() - interval '7 days' AND status <> 'success';
CREATE OR REPLACE VIEW ops.job_last_run AS
SELECT DISTINCT ON (job_name) job_name, start_time, end_time, status, rows_processed FROM public.etl_runs ORDER BY job_name, start_time DESC;
CREATE OR REPLACE VIEW ops.onchain_pipeline_last_run AS
SELECT DISTINCT ON (chain, pipeline) chain, pipeline, status, started_at, duration_seconds, cost_usd, left(error_message, 300) AS error
FROM public.onchain_pipeline_runs ORDER BY chain, pipeline, started_at DESC;
CREATE OR REPLACE VIEW ops.onchain_failures_30d AS
SELECT chain, pipeline, status, started_at, left(error_message, 300) AS error, metric_errors FROM public.onchain_pipeline_runs
WHERE status <> 'success' AND started_at >= now() - interval '30 days';
CREATE OR REPLACE VIEW ops.live_collector AS
SELECT source, stream, cursor, updated_at, now() - updated_at AS age FROM public.live_ingestion_checkpoints;
CREATE OR REPLACE VIEW ops.api_usage_windows AS
SELECT bucket, window_start, count(*) AS subjects, sum(count) AS units FROM public.usage_counters GROUP BY 1, 2;
CREATE OR REPLACE VIEW ops.connections AS
SELECT usename, datname, client_addr, application_name, state, count(*) AS sessions, max(now() - state_change) AS longest_in_state
FROM pg_stat_activity WHERE backend_type = 'client backend' GROUP BY 1, 2, 3, 4, 5;
CREATE OR REPLACE VIEW ops.connection_limit AS
SELECT count(*) AS used, current_setting('max_connections')::int AS allowed,
       current_setting('superuser_reserved_connections')::int AS reserved
FROM pg_stat_activity WHERE backend_type = 'client backend';
CREATE OR REPLACE VIEW ops.stuck_sessions AS
SELECT pid, usename, client_addr, state, now() - state_change AS in_state_for, wait_event, left(query, 200) AS query FROM pg_stat_activity
WHERE backend_type = 'client backend' AND ((state LIKE 'idle in transaction%' AND now() - state_change > interval '1 minute')
   OR (state = 'active' AND now() - query_start > interval '5 minutes'));
CREATE OR REPLACE VIEW ops.blocked_queries AS
SELECT a.pid, a.client_addr, now() - a.query_start AS waiting_for, pg_blocking_pids(a.pid) AS blocked_by, left(a.query, 200) AS query
FROM pg_stat_activity a WHERE cardinality(pg_blocking_pids(a.pid)) > 0;
CREATE OR REPLACE VIEW ops.table_sizes AS
SELECT schemaname, relname AS table_name, pg_total_relation_size(relid) AS total_bytes, pg_indexes_size(relid) AS index_bytes,
       n_live_tup AS live_rows, n_dead_tup AS dead_rows
FROM pg_stat_user_tables;
CREATE OR REPLACE VIEW ops.tables_needing_vacuum AS
SELECT schemaname, relname AS table_name, n_live_tup AS live_rows, n_dead_tup AS dead_rows, n_ins_since_vacuum AS new_rows,
       greatest(last_vacuum, last_autovacuum) AS last_vacuum, greatest(last_analyze, last_autoanalyze) AS last_analyze
FROM pg_stat_user_tables WHERE n_dead_tup > 1000 AND n_dead_tup > 0.1 * n_live_tup OR n_ins_since_vacuum > 100000;
CREATE OR REPLACE VIEW ops.full_scans AS
SELECT relname AS table_name, seq_scan, seq_tup_read, idx_scan, pg_relation_size(relid) AS table_bytes FROM pg_stat_user_tables
WHERE seq_scan > 0 AND pg_relation_size(relid) > 8 * 1024 * 1024 ORDER BY seq_tup_read DESC;
CREATE OR REPLACE VIEW ops.unused_indexes AS
SELECT s.relname AS table_name, s.indexrelname AS index_name, s.idx_scan, pg_relation_size(s.indexrelid) AS index_bytes
FROM pg_stat_user_indexes s JOIN pg_index i USING (indexrelid)
WHERE s.idx_scan < 50 AND NOT i.indisunique ORDER BY index_bytes DESC;
CREATE OR REPLACE VIEW ops.duplicate_indexes AS
SELECT indrelid::regclass::text AS table_name, array_agg(indexrelid::regclass::text ORDER BY indexrelid) AS indexes,
       sum(pg_relation_size(indexrelid)) AS total_bytes
FROM pg_index GROUP BY indrelid, indkey::text, indclass::text, indoption::text, coalesce(pg_get_expr(indpred, indrelid), ''),
         coalesce(pg_get_expr(indexprs, indrelid), ''), indnkeyatts
HAVING count(*) > 1;
CREATE OR REPLACE VIEW ops.slow_queries AS
SELECT d.datname, s.calls, s.mean_exec_time AS mean_ms, s.total_exec_time / 1000 AS total_seconds,
       s.shared_blks_read * 8 / 1024 AS disk_read_mb, s.rows, left(s.query, 300) AS query
FROM pg_stat_statements s JOIN pg_database d ON d.oid = s.dbid WHERE s.calls >= 5 ORDER BY s.total_exec_time DESC LIMIT 100;
CREATE OR REPLACE VIEW ops.disk_heavy_queries AS
SELECT d.datname, s.calls, s.shared_blks_read * 8 / 1024 AS disk_read_mb, s.shared_blks_read * 8.0 / 1024 / s.calls AS mb_per_call,
       s.mean_exec_time AS mean_ms, left(s.query, 300) AS query
FROM pg_stat_statements s JOIN pg_database d ON d.oid = s.dbid ORDER BY s.shared_blks_read DESC LIMIT 100;
CREATE OR REPLACE VIEW ops.cache_hit_ratio AS
SELECT datname, blks_hit::float8 / nullif(blks_hit + blks_read, 0) AS hit_ratio, blks_read * 8 / 1024 AS disk_read_mb, stats_reset
FROM pg_stat_database WHERE datname IS NOT NULL;
CREATE OR REPLACE VIEW ops.saved_views AS
SELECT schemaname, viewname AS view_name, 'view' AS kind FROM pg_views WHERE schemaname IN ('app', 'ml', 'ops')
UNION ALL SELECT schemaname, matviewname, 'stored' FROM pg_matviews WHERE schemaname IN ('app', 'ml', 'ops');

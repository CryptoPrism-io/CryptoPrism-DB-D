CREATE SCHEMA IF NOT EXISTS research;
CREATE SCHEMA IF NOT EXISTS ops;

CREATE OR REPLACE VIEW research.dmv_scores_latest AS
SELECT slug, "timestamp", "Durability_Score" AS durability, "Momentum_Score" AS momentum, "Valuation_Score" AS valuation
FROM public."FE_DMV_SCORES" WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_DMV_SCORES");
CREATE OR REPLACE VIEW research.dmv_scores_90d AS
SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, "Durability_Score" AS durability, "Momentum_Score" AS momentum,
       "Valuation_Score" AS valuation
FROM public."FE_DMV_SCORES" WHERE "timestamp" >= now() - interval '90 days';
CREATE OR REPLACE VIEW research.dmv_market_90d AS
SELECT day, count(*) AS coins, avg(durability) AS durability, avg(momentum) AS momentum, avg(valuation) AS valuation
FROM research.dmv_scores_90d GROUP BY day;
CREATE OR REPLACE VIEW research.signal_counts_90d AS
SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, bullish, bearish, neutral FROM public."FE_DMV_ALL"
WHERE "timestamp" >= now() - interval '90 days';

-- Every signal of one day in one row per coin. Filter on "timestamp", never on DATE("timestamp"),
-- so each table reads one day through its index.
CREATE OR REPLACE VIEW research.signal_matrix AS
SELECT p.slug, p."timestamp", p.m_pct_1d, p.d_pct_cum_ret, p.d_pct_var, p.d_pct_cvar, p.d_pct_vol_1d,
       m.m_mom_roc_bin, m."m_mom_williams_%_bin", m.m_mom_smi_bin, m.m_mom_cmo_bin, m.m_mom_mom_bin,
       o.m_osc_macd_crossover_bin, o.m_osc_cci_bin, o.m_osc_adx_bin, o.m_osc_uo_bin, o.m_osc_ao_bin, o.m_osc_trix_bin,
       t.m_tvv_obv_1d_binary, t.d_tvv_sma9_18, t.d_tvv_ema9_18, t.d_tvv_sma21_108, t.d_tvv_ema21_108, t.m_tvv_cmf,
       r.m_rat_alpha_bin, r.d_rat_beta_bin, r.v_rat_sharpe_bin, r.v_rat_sortino_bin, r.v_rat_teynor_bin, r.v_rat_common_sense_bin,
       r.v_rat_information_bin, r.v_rat_win_loss_bin, r.m_rat_win_rate_bin, r.m_rat_ror_bin, r.d_rat_pain_bin
FROM public."FE_PCT_CHANGE" p
LEFT JOIN public."FE_MOMENTUM_SIGNALS" m ON m.slug = p.slug AND m."timestamp" = p."timestamp"
LEFT JOIN public."FE_OSCILLATORS_SIGNALS" o ON o.slug = p.slug AND o."timestamp" = p."timestamp"
LEFT JOIN public."FE_TVV_SIGNALS" t ON t.slug = p.slug AND t."timestamp" = p."timestamp"
LEFT JOIN public."FE_RATIOS_SIGNALS" r ON r.slug = p.slug AND r."timestamp" = p."timestamp";
CREATE OR REPLACE VIEW research.signal_matrix_latest AS
SELECT * FROM research.signal_matrix WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_PCT_CHANGE");

CREATE OR REPLACE VIEW research.prices_90d AS
SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, open, high, low, close, volume, market_cap
FROM public."1K_coins_ohlcv" WHERE "timestamp" >= now() - interval '90 days';
CREATE OR REPLACE VIEW research.momentum_latest AS
SELECT * FROM public."FE_MOMENTUM" WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_MOMENTUM");
CREATE OR REPLACE VIEW research.oscillators_latest AS
SELECT * FROM public."FE_OSCILLATOR" WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_OSCILLATOR");
CREATE OR REPLACE VIEW research.volume_trend_latest AS
SELECT * FROM public."FE_TVV" WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_TVV");
CREATE OR REPLACE VIEW research.ratios_latest AS
SELECT * FROM public."FE_RATIOS" WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_RATIOS");
CREATE OR REPLACE VIEW research.metrics_latest AS
SELECT * FROM public."FE_METRICS" WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_METRICS");
CREATE OR REPLACE VIEW research.btc_residuals_30d AS
SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, avg(beta_30d) AS beta_30d, avg(alpha_30d) AS alpha_30d,
       sum(residual_1h) AS residual_1d, avg(residual_vol_ratio) AS residual_vol_ratio
FROM public."FE_BTC_RESIDUALS" WHERE "timestamp" >= now() - interval '30 days' GROUP BY 1, 2;

CREATE OR REPLACE VIEW research.prism_latest AS
SELECT * FROM public.prism_scores WHERE date = (SELECT max(date) FROM public.prism_scores);
CREATE OR REPLACE VIEW research.prism_graded AS
SELECT date, slug, grade, liquidity, volatility, drawdown, tail_risk FROM research.prism_latest WHERE status = 'graded' ORDER BY grade DESC;
CREATE OR REPLACE VIEW research.prism_status_counts AS
SELECT date, status, count(*) AS coins FROM public.prism_scores GROUP BY 1, 2;
CREATE OR REPLACE VIEW research.prism_changes_7d AS
SELECT n.slug, n.date, o.grade AS grade_before, n.grade, n.grade - o.grade AS change
FROM research.prism_latest n JOIN public.prism_scores o ON o.slug = n.slug AND o.date = n.date - 7
WHERE n.status = 'graded' AND o.status = 'graded';
CREATE OR REPLACE VIEW research.trend_reads_latest AS
SELECT * FROM public.dmv_reads WHERE date = (SELECT max(date) FROM public.dmv_reads);
CREATE OR REPLACE VIEW research.trend_direction_counts AS
SELECT date, direction, count(*) AS coins FROM public.dmv_reads GROUP BY 1, 2;
CREATE OR REPLACE VIEW research.strategy_open_trades AS
SELECT trade_id, slug, entry_date, entry_px, stop0 FROM public.signals_trades WHERE exit_date IS NULL;
CREATE OR REPLACE VIEW research.strategy_closed_trades AS
SELECT trade_id, slug, entry_date, entry_px, exit_date, exit_px, reason, r_multiple, pnl FROM public.signals_trades WHERE exit_date IS NOT NULL;
CREATE OR REPLACE VIEW research.strategy_vs_bitcoin AS
SELECT date, equity, btc_equity, equity / nullif(btc_equity, 0) - 1 AS ahead_of_btc, drawdown, open_trades FROM public.signals_equity;
CREATE OR REPLACE VIEW research.strategy_market_latest AS SELECT * FROM public.signals_market ORDER BY date DESC LIMIT 1;

CREATE OR REPLACE VIEW ops.daily_row_counts_30d AS
SELECT 'ohlcv' AS table_name, "timestamp", count(*) AS row_count FROM public."1K_coins_ohlcv" WHERE "timestamp" >= now() - interval '31 days' GROUP BY 2
UNION ALL SELECT 'dmv_scores', "timestamp", count(*) FROM public."FE_DMV_SCORES" WHERE "timestamp" >= now() - interval '31 days' GROUP BY 2
UNION ALL SELECT 'pct_change', "timestamp", count(*) FROM public."FE_PCT_CHANGE" WHERE "timestamp" >= now() - interval '31 days' GROUP BY 2
UNION ALL SELECT 'ratios', "timestamp", count(*) FROM public."FE_RATIOS" WHERE "timestamp" >= now() - interval '31 days' GROUP BY 2;
CREATE OR REPLACE VIEW ops.missing_days_30d AS
SELECT t.table_name, d::date AS day
FROM generate_series((now() AT TIME ZONE 'UTC')::date - 29, (now() AT TIME ZONE 'UTC')::date - 2, interval '1 day') d
CROSS JOIN (VALUES ('ohlcv'), ('dmv_scores'), ('pct_change'), ('ratios')) t(table_name)
WHERE NOT EXISTS (SELECT 1 FROM ops.daily_row_counts_30d c WHERE c.table_name = t.table_name AND (c."timestamp" AT TIME ZONE 'UTC')::date = d::date);
CREATE OR REPLACE VIEW ops.table_sizes AS
SELECT relname AS table_name, pg_total_relation_size(relid) AS total_bytes, pg_indexes_size(relid) AS index_bytes,
       n_live_tup AS live_rows, n_dead_tup AS dead_rows FROM pg_stat_user_tables;
CREATE OR REPLACE VIEW ops.full_scans AS
SELECT relname AS table_name, seq_scan, seq_tup_read, idx_scan, pg_relation_size(relid) AS table_bytes FROM pg_stat_user_tables
WHERE seq_scan > 0 AND pg_relation_size(relid) > 8 * 1024 * 1024 ORDER BY seq_tup_read DESC;

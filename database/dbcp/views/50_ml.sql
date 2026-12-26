-- For internal jobs. Backfilled days use the model active when they were filled: see created_at.
CREATE OR REPLACE VIEW ml.active_model AS
SELECT model_id, model_name, model_type, target, train_from, train_to, val_from, val_to, val_ic_1d, val_ic_3d, val_ic_7d,
       val_accuracy, artifact_path, created_at
FROM public."ML_MODEL_REGISTRY" WHERE is_active;
CREATE OR REPLACE VIEW ml.signals_latest AS
SELECT * FROM public."ML_SIGNALS" WHERE "timestamp" = (SELECT max("timestamp") FROM public."ML_SIGNALS");
CREATE OR REPLACE VIEW ml.ensemble_latest AS
SELECT * FROM public."ML_SIGNALS_V2" WHERE "timestamp" = (SELECT max("timestamp") FROM public."ML_SIGNALS_V2");
CREATE OR REPLACE VIEW ml.ensemble_long_candidates AS
SELECT slug, "timestamp", signal_score, direction, confidence, regime_state FROM ml.ensemble_latest
WHERE signal_score > 0 ORDER BY signal_score DESC LIMIT 100;
CREATE OR REPLACE VIEW ml.ensemble_short_candidates AS
SELECT slug, "timestamp", signal_score, direction, confidence, regime_state FROM ml.ensemble_latest
WHERE signal_score < 0 ORDER BY signal_score LIMIT 100;
CREATE OR REPLACE VIEW ml.model_agreement AS
SELECT slug, "timestamp", a.signal_score AS daily_score, b.signal_score AS ensemble_score, a.direction AS daily_direction,
       b.direction AS ensemble_direction, a.direction = b.direction AS agree
FROM ml.signals_latest a JOIN ml.ensemble_latest b USING (slug, "timestamp");
CREATE OR REPLACE VIEW ml.signals_by_day_60d AS
SELECT "timestamp", model_id, count(*) AS coins, avg(signal_score) AS avg_score, count(*) FILTER (WHERE direction = 1) AS up,
       count(*) FILTER (WHERE direction = -1) AS down, max(created_at) AS written_at
FROM public."ML_SIGNALS" WHERE "timestamp" >= now() - interval '60 days' GROUP BY 1, 2;
CREATE OR REPLACE VIEW ml.ensemble_by_day_60d AS
SELECT "timestamp", model_id, regime_state, count(*) AS coins, avg(signal_score) AS avg_score, max(created_at) AS written_at
FROM public."ML_SIGNALS_V2" WHERE "timestamp" >= now() - interval '60 days' GROUP BY 1, 2, 3;
CREATE OR REPLACE VIEW ml.backfilled_signal_days AS
SELECT 'ML_SIGNALS' AS table_name, "timestamp", model_id, written_at FROM ml.signals_by_day_60d WHERE written_at > "timestamp" + interval '3 days'
UNION ALL
SELECT 'ML_SIGNALS_V2', "timestamp", model_id, written_at FROM ml.ensemble_by_day_60d WHERE written_at > "timestamp" + interval '3 days';
CREATE OR REPLACE VIEW ml.regime_latest AS
SELECT "timestamp", regime_state, confidence, created_at FROM public."ML_REGIME" ORDER BY "timestamp" DESC LIMIT 1;
CREATE OR REPLACE VIEW ml.regime_daily AS
SELECT ("timestamp" AT TIME ZONE 'UTC')::date AS day, regime_state, confidence, created_at FROM public."ML_REGIME";
CREATE OR REPLACE VIEW ml.regime_changes AS
SELECT day, previous_state, regime_state, confidence
FROM (SELECT *, lag(regime_state) OVER (ORDER BY day) AS previous_state FROM ml.regime_daily) d
WHERE previous_state IS DISTINCT FROM regime_state;
CREATE OR REPLACE VIEW ml.labels_recent AS
SELECT slug, "timestamp", close_price, forward_ret_1d, forward_ret_3d, forward_ret_7d, label_1d, label_3d, label_7d
FROM public."ML_LABELS" WHERE "timestamp" >= now() - interval '60 days';
CREATE OR REPLACE VIEW ml.signal_outcomes_60d AS
SELECT s.slug, s."timestamp", s.model_id, s.signal_score, s.direction, l.forward_ret_1d, l.forward_ret_3d, l.label_3d,
       s.created_at <= s."timestamp" + interval '3 days' AS made_at_the_time
FROM public."ML_SIGNALS" s JOIN public."ML_LABELS" l USING (slug, "timestamp")
WHERE s."timestamp" >= now() - interval '60 days' AND l.forward_ret_3d IS NOT NULL;
CREATE OR REPLACE VIEW ml.daily_rank_correlation_60d AS
SELECT "timestamp", model_id, count(*) AS coins, corr(score_rank, return_rank) AS rank_ic_3d
FROM (SELECT "timestamp", model_id, rank() OVER (PARTITION BY "timestamp", model_id ORDER BY signal_score) AS score_rank,
             rank() OVER (PARTITION BY "timestamp", model_id ORDER BY forward_ret_3d) AS return_rank
      FROM ml.signal_outcomes_60d WHERE made_at_the_time) r
GROUP BY 1, 2;
CREATE OR REPLACE VIEW ml.trades_closed AS
SELECT id, slug, symbol, direction, entry_time, exit_time, hold_days, entry_price, exit_price, pnl_usdt, pnl_pct, signal_score, model_id
FROM public."ML_TRADES" WHERE status = 'CLOSED';
CREATE OR REPLACE VIEW ml.trade_summary AS
SELECT direction, count(*) AS trades, sum(pnl_usdt) AS pnl_usdt, avg(pnl_pct) AS avg_pnl_pct,
       count(*) FILTER (WHERE pnl_usdt > 0)::float8 / count(*) AS win_rate, avg(hold_days) AS avg_hold_days
FROM ml.trades_closed GROUP BY direction;
CREATE OR REPLACE VIEW ml.backtest_results_latest AS
SELECT DISTINCT ON (model_id) * FROM public."ML_BACKTEST_RESULTS" ORDER BY model_id, created_at DESC;

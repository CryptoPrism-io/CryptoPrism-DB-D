-- Indicators for the newest day. Raw values only: gating and wording stay in the API.
CREATE OR REPLACE VIEW app.dmv_scores_latest AS
SELECT s.slug, a.name, s."timestamp", s."Durability_Score" AS durability, s."Momentum_Score" AS momentum,
       s."Valuation_Score" AS valuation, a.bullish, a.bearish, a.neutral
FROM public."FE_DMV_SCORES" s JOIN public."FE_DMV_ALL" a USING (slug, "timestamp");
CREATE OR REPLACE VIEW app.signal_counts AS
SELECT slug, name, "timestamp", bullish, bearish, neutral, bullish - bearish AS net,
       bullish::float8 / nullif(bullish + bearish, 0) AS bullish_share
FROM public."FE_DMV_ALL";
CREATE OR REPLACE VIEW app.signal_counts_market AS
SELECT "timestamp", count(*) AS coins, avg(bullish) AS avg_bullish, avg(bearish) AS avg_bearish,
       count(*) FILTER (WHERE bullish > bearish) AS more_bullish, count(*) FILTER (WHERE bearish > bullish) AS more_bearish
FROM public."FE_DMV_ALL" GROUP BY "timestamp";
CREATE OR REPLACE VIEW app.momentum_latest AS
SELECT slug, name, "timestamp", close, m_mom_rsi_9 AS rsi_9, m_mom_rsi_18 AS rsi_18, m_mom_rsi_27 AS rsi_27,
       m_mom_rsi_54 AS rsi_54, m_mom_rsi_108 AS rsi_108, m_mom_roc AS roc, "m_mom_williams_%" AS williams_r,
       m_mom_smi AS smi, m_mom_cmo AS cmo, m_mom_mom AS momentum, m_mom_tsi AS tsi
FROM public."FE_MOMENTUM";
CREATE OR REPLACE VIEW app.rsi_oversold AS
SELECT slug, name, "timestamp", close, rsi_18 FROM app.momentum_latest WHERE rsi_18 < 30 ORDER BY rsi_18;
CREATE OR REPLACE VIEW app.rsi_overbought AS
SELECT slug, name, "timestamp", close, rsi_18 FROM app.momentum_latest WHERE rsi_18 > 70 ORDER BY rsi_18 DESC;
CREATE OR REPLACE VIEW app.oscillators_latest AS
SELECT slug, name, "timestamp", close, "MACD" AS macd, "Signal" AS macd_signal, "MACD" - "Signal" AS macd_histogram,
       "CCI" AS cci, "ADX" AS adx, "+DI" AS plus_di, "-DI" AS minus_di, "UO" AS ultimate, "AO" AS awesome, "TRIX" AS trix,
       "Supertrend_Line" AS supertrend, "Supertrend_Dir" AS supertrend_direction,
       "Aroon_Up" AS aroon_up, "Aroon_Down" AS aroon_down, "Aroon_Osc" AS aroon_oscillator
FROM public."FE_OSCILLATOR";
CREATE OR REPLACE VIEW app.trending_coins AS
SELECT slug, name, "timestamp", close, adx, plus_di, minus_di, supertrend_direction
FROM app.oscillators_latest WHERE adx >= 25 ORDER BY adx DESC;
CREATE OR REPLACE VIEW app.volume_trend_latest AS
SELECT slug, name, "timestamp", close, volume, obv, m_tvv_obv_1d AS obv_change_1d, "SMA9" AS sma_9, "SMA18" AS sma_18,
       "SMA21" AS sma_21, "SMA108" AS sma_108, "EMA9" AS ema_9, "EMA18" AS ema_18, "EMA21" AS ema_21, "EMA108" AS ema_108,
       "ATR" AS atr, "VWAP" AS vwap, "CMF" AS cmf, "Keltner_Upper" AS keltner_upper, "Keltner_Lower" AS keltner_lower,
       "Donchian_Upper" AS donchian_upper, "Donchian_Lower" AS donchian_lower
FROM public."FE_TVV";
CREATE OR REPLACE VIEW app.bollinger_latest AS
SELECT slug, name, "timestamp", close, "BB_Mid" AS middle, "BB_Upper" AS upper, "BB_Lower" AS lower,
       "BB_Width" AS width, "BB_Pct_B" AS percent_b
FROM public."FE_TVV";
CREATE OR REPLACE VIEW app.bollinger_squeeze AS
SELECT * FROM (SELECT *, percent_rank() OVER (ORDER BY width) AS width_rank FROM app.bollinger_latest WHERE width > 0) ranked
WHERE width_rank <= 0.1 ORDER BY width;
CREATE OR REPLACE VIEW app.above_long_average AS
SELECT slug, name, "timestamp", close, sma_108, close / nullif(sma_108, 0) - 1 AS from_average
FROM app.volume_trend_latest WHERE close > sma_108;
CREATE OR REPLACE VIEW app.ratios_latest AS
SELECT slug, name, "timestamp", m_rat_alpha AS alpha, d_rat_beta AS beta, m_rat_omega AS omega, v_rat_sharpe AS sharpe,
       v_rat_sortino AS sortino, v_rat_teynor AS treynor, v_rat_common_sense AS common_sense,
       v_rat_information AS information, v_rat_win_loss AS win_loss, m_rat_win_rate AS win_rate,
       m_rat_ror AS risk_of_ruin, d_rat_pain AS pain
FROM public."FE_RATIOS";
CREATE OR REPLACE VIEW app.risk_latest AS
SELECT p.slug, p.name, p."timestamp", p.m_pct_1d AS return_1d, p.d_pct_cum_ret AS cumulative_return,
       p.d_pct_var AS value_at_risk, p.d_pct_cvar AS conditional_value_at_risk, p.d_pct_vol_1d AS volume_change_1d,
       r.d_rat_beta AS beta, r.d_rat_pain AS pain
FROM public."FE_PCT_CHANGE" p LEFT JOIN public."FE_RATIOS" r USING (slug, "timestamp");
CREATE OR REPLACE VIEW app.all_time_range AS
SELECT m.slug, m."timestamp", m.all_time_high, m.all_time_low, m.ath_date, m.atl_date, m.days_since_ath, m.days_since_atl,
       c.price, c.price / nullif(m.all_time_high, 0) - 1 AS from_all_time_high, m.age_days, m.market_cap_category
FROM app.metrics_source() m LEFT JOIN app.listings_source() c ON c.slug = m.slug;
CREATE OR REPLACE VIEW app.new_coins AS
SELECT slug, "timestamp", age_days, market_cap, market_cap_category FROM app.metrics_source()
WHERE age_days <= 90 ORDER BY age_days;
CREATE OR REPLACE VIEW app.price_levels_latest AS
SELECT l.slug, l."timestamp", l.fib_swing_low, l.fib_swing_high, l.fib_0_236, l.fib_0_382, l.fib_0_500, l.fib_0_618,
       l.fib_0_786, l.atr_band_lower, l.atr_band_mid, l.atr_band_upper, d.m_dow_support AS support, d.m_dow_resistance AS resistance
FROM public."FE_PRICE_LEVELS" l LEFT JOIN public."FE_DOW_PATTERNS" d USING (slug, "timestamp");
CREATE OR REPLACE VIEW app.candlestick_patterns_latest AS
SELECT c.slug, c."timestamp", v.pattern, v.direction
FROM public."FE_CANDLESTICK_SIGNALS" c CROSS JOIN LATERAL (VALUES
  ('marubozu', m_cnd_marubozu_bin), ('hammer', m_cnd_hammer_bin), ('hanging man', m_cnd_hanging_man_bin),
  ('shooting star', m_cnd_shooting_star_bin), ('engulfing', m_cnd_engulfing_bin), ('harami', m_cnd_harami_bin),
  ('piercing', m_cnd_piercing_bin), ('dark cloud', m_cnd_dark_cloud_bin), ('star', m_cnd_star_bin)) v(pattern, direction)
WHERE v.direction <> 0;
CREATE OR REPLACE VIEW app.chart_patterns_latest AS
SELECT d.slug, d."timestamp", v.pattern, v.direction
FROM public."FE_DOW_PATTERNS" d CROSS JOIN LATERAL (VALUES
  ('double top', m_dow_dbl_top_bin), ('double bottom', m_dow_dbl_bot_bin), ('triple top', m_dow_trpl_top_bin),
  ('triple bottom', m_dow_trpl_bot_bin), ('range break up', m_dow_range_break_up_bin),
  ('range break down', m_dow_range_break_dn_bin), ('flag', m_dow_flag_bin)) v(pattern, direction)
WHERE v.direction <> 0;
CREATE OR REPLACE VIEW app.coin_overview AS
SELECT c.slug, c.cmc_id, c.name, c.symbol, c.cmc_rank, c.price, c.percent_change24h, c.percent_change7d, c.market_cap, c.volume24h,
       s."Durability_Score" AS durability, s."Momentum_Score" AS momentum, s."Valuation_Score" AS valuation,
       a.bullish, a.bearish, a.neutral, m.m_mom_rsi_18 AS rsi_18, o."ADX" AS adx, t."ATR" AS atr,
       r.v_rat_sharpe AS sharpe, r.d_rat_beta AS beta, p.return_30d, p.return_90d, p.volatility_30d,
       a."timestamp" AS indicators_as_of
FROM app.coins c
LEFT JOIN public."FE_DMV_ALL" a USING (slug) LEFT JOIN public."FE_DMV_SCORES" s USING (slug)
LEFT JOIN public."FE_MOMENTUM" m USING (slug) LEFT JOIN public."FE_OSCILLATOR" o USING (slug)
LEFT JOIN public."FE_TVV" t USING (slug) LEFT JOIN public."FE_RATIOS" r USING (slug)
LEFT JOIN app.coin_performance p USING (slug);

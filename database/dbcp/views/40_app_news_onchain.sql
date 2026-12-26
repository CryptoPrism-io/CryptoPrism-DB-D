CREATE OR REPLACE VIEW app.news_feed AS
SELECT n.id, n.title, coalesce(n.source_name, n.source) AS source, n.url, n.published_on, n.categories, n.imageurl AS image_url,
       s.composite_score AS sentiment, s.event_type, s.coins_mentioned
FROM public.cc_news n LEFT JOIN LATERAL (
  SELECT composite_score, event_type, coins_mentioned FROM public."FE_NEWS_SENTIMENT"
  WHERE news_id = n.id ORDER BY processed_at DESC NULLS LAST LIMIT 1) s ON true;
CREATE OR REPLACE VIEW app.news_24h AS SELECT * FROM app.news_feed WHERE published_on >= now() - interval '24 hours';
CREATE OR REPLACE VIEW app.news_by_coin_7d AS
SELECT coin AS slug, s.news_id, n.title, coalesce(n.source_name, n.source) AS source, n.url, s.published_on,
       s.composite_score AS sentiment, s.event_type
FROM public."FE_NEWS_SENTIMENT" s JOIN public.cc_news n ON n.id = s.news_id CROSS JOIN LATERAL unnest(s.coins_mentioned) AS coin
WHERE s.published_on >= now() - interval '7 days';
CREATE OR REPLACE VIEW app.news_events_7d AS
SELECT news_id, published_on, event_type, composite_score AS sentiment, coins_mentioned FROM public."FE_NEWS_SENTIMENT"
WHERE published_on >= now() - interval '7 days' AND event_type <> 'OTHER';
CREATE OR REPLACE VIEW app.news_sentiment_24h AS
SELECT count(*) AS articles, avg(composite_score) AS avg_sentiment, count(*) FILTER (WHERE composite_score > 0.3) AS positive,
       count(*) FILTER (WHERE composite_score < -0.3) AS negative, max(published_on) AS newest
FROM public."FE_NEWS_SENTIMENT" WHERE published_on >= now() - interval '24 hours';
CREATE OR REPLACE VIEW app.news_signals_latest AS
SELECT * FROM public."FE_NEWS_SIGNALS" WHERE "timestamp" = (SELECT max("timestamp") FROM public."FE_NEWS_SIGNALS");
CREATE OR REPLACE VIEW app.news_volume_spikes AS
SELECT slug, "timestamp", news_volume_1d, news_volume_zscore_1d, news_sentiment_1d FROM app.news_signals_latest
WHERE news_volume_zscore_1d >= 2 ORDER BY news_volume_zscore_1d DESC;
CREATE OR REPLACE VIEW app.news_coins_30d AS
SELECT slug, sum(articles) AS articles, sum(avg_sentiment * articles) / sum(articles) AS avg_sentiment, max(day) AS newest_day
FROM app.coin_news_daily WHERE day > (now() AT TIME ZONE 'UTC')::date - 30 GROUP BY slug;
CREATE OR REPLACE VIEW app.news_sources_7d AS
SELECT coalesce(source_name, source) AS source, count(*) AS articles, max(published_on) AS newest FROM public.cc_news
WHERE published_on >= now() - interval '7 days' GROUP BY 1;

-- On-chain metrics are filled at different times, so every row carries its own date.
CREATE OR REPLACE VIEW app.onchain_metric_latest AS
SELECT DISTINCT ON (chain, metric) chain, metric, metric_date, value, value_usd FROM public.onchain_daily_metrics
ORDER BY chain, metric, metric_date DESC;
CREATE OR REPLACE VIEW app.onchain_chain_summary AS
SELECT chain, max(metric_date) AS newest, max(value) FILTER (WHERE metric = 'active_addresses') AS active_addresses,
       max(metric_date) FILTER (WHERE metric = 'active_addresses') AS active_addresses_date,
       max(value) FILTER (WHERE metric = 'tx_count') AS transactions, max(metric_date) FILTER (WHERE metric = 'tx_count') AS transactions_date,
       max(value) FILTER (WHERE metric = 'whale_tx_count') AS whale_transactions,
       max(metric_date) FILTER (WHERE metric = 'whale_tx_count') AS whale_transactions_date
FROM app.onchain_metric_latest GROUP BY chain;
CREATE OR REPLACE VIEW app.onchain_active_addresses_90d AS
SELECT chain, metric_date, value AS active_addresses FROM public.onchain_daily_metrics
WHERE metric = 'active_addresses' AND metric_date > (now() AT TIME ZONE 'UTC')::date - 90;
CREATE OR REPLACE VIEW app.onchain_bitcoin_valuation AS
SELECT metric_date, max(value) FILTER (WHERE metric = 'mvrv_ratio') AS mvrv, max(value) FILTER (WHERE metric = 'nupl') AS nupl,
       max(value) FILTER (WHERE metric = 'sopr') AS sopr, max(value) FILTER (WHERE metric = 'realized_price') AS realized_price,
       max(value) FILTER (WHERE metric = 'nvt_ratio') AS nvt
FROM public.onchain_daily_metrics
WHERE chain = 'btc' AND metric IN ('mvrv_ratio', 'nupl', 'sopr', 'realized_price', 'nvt_ratio') GROUP BY metric_date;
CREATE OR REPLACE VIEW app.onchain_bitcoin_mining AS
SELECT metric_date, max(value) FILTER (WHERE metric = 'hash_rate_ehs') AS hash_rate_ehs,
       max(value) FILTER (WHERE metric = 'mining_difficulty') AS difficulty,
       max(value) FILTER (WHERE metric = 'fee_revenue_btc') AS fee_revenue_btc
FROM public.onchain_daily_metrics
WHERE chain = 'btc' AND metric IN ('hash_rate_ehs', 'mining_difficulty', 'fee_revenue_btc') GROUP BY metric_date;
CREATE OR REPLACE VIEW app.onchain_scores_latest AS
SELECT DISTINCT ON (chain, token_id) chain, token_id, score_date, overall, network_activity, whale_behavior, holder_conviction,
       usage_growth, inputs_used
FROM public.onchain_scores ORDER BY chain, token_id, score_date DESC;
CREATE OR REPLACE VIEW app.whale_transfers_30d AS
SELECT chain, tx_date, tx_hash, from_address, to_address, value_native, value_usd, token_symbol FROM public.onchain_whale_txs
WHERE tx_date > (now() AT TIME ZONE 'UTC')::date - 30;
CREATE OR REPLACE VIEW app.exchange_flow_90d AS
SELECT chain, flow_date, inflow_usd, outflow_usd, net_flow_usd FROM public.onchain_exchange_flow WHERE flow_date > (now() AT TIME ZONE 'UTC')::date - 90;
CREATE OR REPLACE VIEW app.supply_distribution_latest AS
SELECT d.chain, d.snapshot_date, d.cohort, d.address_count, d.total_balance_native, d.pct_of_supply
FROM public.onchain_supply_distribution d
WHERE d.snapshot_date = (SELECT max(snapshot_date) FROM public.onchain_supply_distribution WHERE chain = d.chain);
-- live_metrics is large and has no index that starts with time. This steps through its unique
-- key (source, entity, metric, bucket_ts) one series at a time instead of reading the table.
CREATE OR REPLACE VIEW app.live_metric_latest AS
WITH RECURSIVE series AS (
  (SELECT source, entity, metric FROM public.live_metrics ORDER BY source, entity, metric LIMIT 1)
  UNION ALL
  SELECT n.source, n.entity, n.metric FROM series s CROSS JOIN LATERAL (
    SELECT source, entity, metric FROM public.live_metrics
    WHERE (source, entity, metric) > (s.source, s.entity, s.metric) ORDER BY source, entity, metric LIMIT 1) n)
SELECT s.source::varchar AS source, s.entity, s.metric, l.bucket_ts, l.value, l.value_usd, l.observed_at
FROM series s CROSS JOIN LATERAL (
  SELECT bucket_ts, value, value_usd, observed_at FROM public.live_metrics
  WHERE source = s.source AND entity = s.entity AND metric = s.metric ORDER BY bucket_ts DESC LIMIT 1) l;
CREATE OR REPLACE VIEW app.derivatives_latest AS
SELECT DISTINCT ON (symbol, metric) symbol, metric, metric_date, value, value_usd, source FROM public.derivatives_metrics
ORDER BY symbol, metric, metric_date DESC;
CREATE OR REPLACE VIEW app.open_interest_90d AS
SELECT symbol, metric_date, value, value_usd FROM public.derivatives_metrics WHERE metric = 'open_interest' AND metric_date > (now() AT TIME ZONE 'UTC')::date - 90;
CREATE OR REPLACE VIEW app.funding_rate_90d AS
SELECT symbol, metric_date, value AS funding_rate FROM public.derivatives_metrics WHERE metric = 'funding_rate' AND metric_date > (now() AT TIME ZONE 'UTC')::date - 90;
CREATE OR REPLACE VIEW app.long_short_ratio_90d AS
SELECT symbol, metric_date, value AS long_short_ratio FROM public.derivatives_metrics WHERE metric = 'long_short_ratio' AND metric_date > (now() AT TIME ZONE 'UTC')::date - 90;
CREATE OR REPLACE VIEW app.liquidation_heatmap_latest AS
SELECT h.symbol, h.snapshot_time, h.price_level, h.long_liq_usd, h.short_liq_usd
FROM (VALUES ('BTCUSDT'), ('ETHUSDT'), ('SOLUSDT')) s(symbol)
JOIN public.liquidation_heatmap h ON h.symbol = s.symbol
 AND h.snapshot_time = (SELECT max(snapshot_time) FROM public.liquidation_heatmap WHERE symbol = s.symbol);
CREATE OR REPLACE VIEW app.defi_latest AS
SELECT DISTINCT ON (protocol, metric) protocol, metric, metric_date, value FROM public.defi_metrics
ORDER BY protocol, metric, metric_date DESC;
CREATE OR REPLACE VIEW app.defi_tvl_365d AS
SELECT protocol, metric_date, value AS tvl_usd FROM public.defi_metrics WHERE metric = 'tvl' AND metric_date > (now() AT TIME ZONE 'UTC')::date - 365;
CREATE OR REPLACE VIEW app.stablecoin_supply_365d AS
SELECT protocol AS stablecoin, metric_date, value AS supply_usd FROM public.defi_metrics
WHERE metric = 'stablecoin_supply' AND metric_date > (now() AT TIME ZONE 'UTC')::date - 365;

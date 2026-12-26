-- Stored results. ops.refresh_cache() rebuilds them after the daily DMV run.
CREATE MATERIALIZED VIEW IF NOT EXISTS app.coin_performance AS
WITH closes AS (
  SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, close, volume,
         ln(close / nullif(lag(close) OVER w, 0)) AS log_return
  FROM public."1K_coins_ohlcv"
  WHERE "timestamp" >= now() - interval '370 days' AND close > 0
  WINDOW w AS (PARTITION BY slug ORDER BY "timestamp")
), dated AS (
  SELECT *, max(day) OVER (PARTITION BY slug) AS last_day FROM closes
)
SELECT slug, max(last_day) AS as_of, count(*) AS days_stored,
       max(close) FILTER (WHERE day = last_day) AS close,
       max(close) FILTER (WHERE day = last_day) / max(close) FILTER (WHERE day = last_day - 7) - 1 AS return_7d,
       max(close) FILTER (WHERE day = last_day) / max(close) FILTER (WHERE day = last_day - 30) - 1 AS return_30d,
       max(close) FILTER (WHERE day = last_day) / max(close) FILTER (WHERE day = last_day - 90) - 1 AS return_90d,
       max(close) FILTER (WHERE day = last_day) / max(close) FILTER (WHERE day = last_day - 365) - 1 AS return_365d,
       max(close) FILTER (WHERE day > last_day - 365) AS high_365d,
       min(close) FILTER (WHERE day > last_day - 365) AS low_365d,
       stddev_samp(log_return) FILTER (WHERE day > last_day - 30) * sqrt(365) AS volatility_30d,
       stddev_samp(log_return) FILTER (WHERE day > last_day - 90) * sqrt(365) AS volatility_90d,
       avg(volume) FILTER (WHERE day > last_day - 30) AS avg_volume_30d
FROM dated GROUP BY slug
WITH NO DATA;
CREATE UNIQUE INDEX IF NOT EXISTS ux_coin_performance ON app.coin_performance (slug);

-- Same rule as compute_market_breadth in CryptoPrism-News-Fetcher: top 50 by market cap, 20-row average.
CREATE MATERIALIZED VIEW IF NOT EXISTS app.market_breadth_daily AS
WITH daily AS (
  SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, close, market_cap,
         avg(close) OVER (PARTITION BY slug ORDER BY "timestamp" ROWS BETWEEN 19 PRECEDING AND CURRENT ROW) AS ma20
  FROM public."1K_coins_ohlcv" WHERE "timestamp" >= now() - interval '400 days'
), ranked AS (
  SELECT *, row_number() OVER (PARTITION BY day ORDER BY market_cap DESC) AS size_rank
  FROM daily WHERE market_cap IS NOT NULL
)
SELECT day, count(*) FILTER (WHERE close > ma20)::float8 / count(*) AS share_above_ma20, count(*) AS coins
FROM ranked WHERE size_rank <= 50 AND day > (now() AT TIME ZONE 'UTC')::date - 380
GROUP BY day
WITH NO DATA;
CREATE UNIQUE INDEX IF NOT EXISTS ux_market_breadth_daily ON app.market_breadth_daily (day);

CREATE MATERIALIZED VIEW IF NOT EXISTS app.market_daily AS
SELECT ("timestamp" AT TIME ZONE 'UTC')::date AS day, count(*) AS coins, sum(market_cap) AS market_cap,
       sum(volume) AS volume, max(close) FILTER (WHERE slug = 'bitcoin') AS btc_close,
       max(close) FILTER (WHERE slug = 'ethereum') AS eth_close,
       max(market_cap) FILTER (WHERE slug = 'bitcoin') / nullif(sum(market_cap), 0) AS btc_share
FROM public."1K_coins_ohlcv" WHERE "timestamp" >= now() - interval '400 days'
GROUP BY 1
WITH NO DATA;
CREATE UNIQUE INDEX IF NOT EXISTS ux_market_daily ON app.market_daily (day);

CREATE MATERIALIZED VIEW IF NOT EXISTS app.coin_news_daily AS
SELECT coin AS slug, (published_on AT TIME ZONE 'UTC')::date AS day, count(DISTINCT news_id) AS articles,
       avg(composite_score) AS avg_sentiment, count(*) FILTER (WHERE composite_score > 0.3) AS positive,
       count(*) FILTER (WHERE composite_score < -0.3) AS negative
FROM public."FE_NEWS_SENTIMENT" CROSS JOIN LATERAL unnest(coins_mentioned) AS coin
WHERE published_on >= now() - interval '120 days'
GROUP BY 1, 2
WITH NO DATA;
CREATE UNIQUE INDEX IF NOT EXISTS ux_coin_news_daily ON app.coin_news_daily (slug, day);

CREATE OR REPLACE FUNCTION ops.refresh_cache() RETURNS TABLE (view_name text, seconds float8)
LANGUAGE plpgsql AS $$
DECLARE item record; started timestamptz;
BEGIN
  FOR item IN SELECT format('%I.%I', schemaname, matviewname) AS name, ispopulated
              FROM pg_matviews WHERE schemaname = 'app' ORDER BY 1 LOOP
    started := clock_timestamp();
    EXECUTE format('REFRESH MATERIALIZED VIEW %s %s',
                   CASE WHEN item.ispopulated THEN 'CONCURRENTLY' ELSE '' END, item.name);
    view_name := item.name;
    seconds := extract(epoch FROM clock_timestamp() - started);
    RETURN NEXT;
  END LOOP;
END $$;

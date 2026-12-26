-- Coins and market. The live FE_ tables hold one row per coin, for the newest day only.
CREATE OR REPLACE VIEW app.coins AS
SELECT slug, id AS cmc_id, name, symbol, cmc_rank, price, percent_change1h, percent_change24h, percent_change7d,
       percent_change30d, percent_change60d, percent_change90d, market_cap, fully_diluted_market_cap,
       volume24h, volume24h / nullif(market_cap, 0) AS turnover, max_supply, market_pair_count, last_updated
FROM app.listings_source() WHERE slug <> '';

CREATE OR REPLACE VIEW app.coin_identity AS SELECT slug, cmc_id, name, symbol, cmc_rank FROM app.coins;
CREATE OR REPLACE VIEW app.top_100_coins AS SELECT * FROM app.coins WHERE cmc_rank <= 100 ORDER BY cmc_rank;
CREATE OR REPLACE VIEW app.gainers_24h AS
SELECT slug, name, symbol, cmc_rank, price, percent_change24h, volume24h FROM app.coins
WHERE percent_change24h > 0 AND volume24h >= 1000000 ORDER BY percent_change24h DESC LIMIT 50;
CREATE OR REPLACE VIEW app.losers_24h AS
SELECT slug, name, symbol, cmc_rank, price, percent_change24h, volume24h FROM app.coins
WHERE percent_change24h < 0 AND volume24h >= 1000000 ORDER BY percent_change24h LIMIT 50;
CREATE OR REPLACE VIEW app.gainers_7d AS
SELECT slug, name, symbol, cmc_rank, price, percent_change7d, volume24h FROM app.coins
WHERE percent_change7d > 0 AND volume24h >= 1000000 ORDER BY percent_change7d DESC LIMIT 50;
CREATE OR REPLACE VIEW app.losers_7d AS
SELECT slug, name, symbol, cmc_rank, price, percent_change7d, volume24h FROM app.coins
WHERE percent_change7d < 0 AND volume24h >= 1000000 ORDER BY percent_change7d LIMIT 50;
CREATE OR REPLACE VIEW app.most_traded AS
SELECT slug, name, symbol, cmc_rank, price, volume24h, turnover FROM app.coins ORDER BY volume24h DESC NULLS LAST LIMIT 100;
CREATE OR REPLACE VIEW app.high_turnover AS
SELECT slug, name, symbol, cmc_rank, price, volume24h, market_cap, turnover FROM app.coins
WHERE market_cap >= 10000000 AND turnover >= 0.2 ORDER BY turnover DESC;
CREATE OR REPLACE VIEW app.dilution AS
SELECT slug, name, symbol, market_cap, fully_diluted_market_cap,
       market_cap / nullif(fully_diluted_market_cap, 0) AS circulating_share
FROM app.coins WHERE fully_diluted_market_cap > 0 AND market_cap > 0;
CREATE OR REPLACE VIEW app.global_market AS SELECT * FROM app.global_source();
CREATE OR REPLACE VIEW app.market_mood_24h AS
SELECT count(*) AS coins, count(*) FILTER (WHERE percent_change24h > 0) AS rising,
       count(*) FILTER (WHERE percent_change24h < 0) AS falling,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY percent_change24h) AS median_change24h,
       sum(volume24h) AS volume24h, sum(market_cap) AS market_cap
FROM app.coins;
CREATE OR REPLACE VIEW app.market_cap_bands AS
SELECT CASE WHEN market_cap >= 1e10 THEN '10B and up' WHEN market_cap >= 1e9 THEN '1B to 10B'
            WHEN market_cap >= 1e8 THEN '100M to 1B' WHEN market_cap >= 1e7 THEN '10M to 100M' ELSE 'under 10M' END AS band,
       count(*) AS coins, sum(market_cap) AS market_cap, sum(volume24h) AS volume24h,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY percent_change24h) AS median_change24h
FROM app.coins WHERE market_cap > 0 GROUP BY 1;
CREATE OR REPLACE VIEW app.market_breadth_latest AS
SELECT * FROM app.market_breadth_daily ORDER BY day DESC LIMIT 1;
CREATE OR REPLACE VIEW app.near_365d_high AS
SELECT p.slug, c.name, c.symbol, c.cmc_rank, p.as_of, p.close, p.high_365d, p.close / p.high_365d - 1 AS from_high
FROM app.coin_performance p JOIN app.coins c USING (slug)
WHERE p.days_stored >= 90 AND p.close >= 0.95 * p.high_365d ORDER BY from_high DESC;
CREATE OR REPLACE VIEW app.near_365d_low AS
SELECT p.slug, c.name, c.symbol, c.cmc_rank, p.as_of, p.close, p.low_365d, p.close / p.low_365d - 1 AS from_low
FROM app.coin_performance p JOIN app.coins c USING (slug)
WHERE p.days_stored >= 90 AND p.close <= 1.05 * p.low_365d ORDER BY from_low;
CREATE OR REPLACE VIEW app.volatility_ranking AS
SELECT p.slug, c.name, c.symbol, c.cmc_rank, p.as_of, p.volatility_30d, p.volatility_90d
FROM app.coin_performance p JOIN app.coins c USING (slug)
WHERE p.days_stored >= 30 ORDER BY p.volatility_30d DESC NULLS LAST;
CREATE OR REPLACE VIEW app.returns_vs_bitcoin AS
SELECT p.slug, p.as_of, p.return_7d - b.return_7d AS excess_7d, p.return_30d - b.return_30d AS excess_30d,
       p.return_90d - b.return_90d AS excess_90d, p.return_365d - b.return_365d AS excess_365d
FROM app.coin_performance p JOIN app.coin_performance b ON b.slug = 'bitcoin' AND b.as_of = p.as_of;
CREATE OR REPLACE VIEW app.prices_30d AS
SELECT slug, ("timestamp" AT TIME ZONE 'UTC')::date AS day, open, high, low, close, volume, market_cap
FROM public."1K_coins_ohlcv" WHERE "timestamp" >= now() - interval '31 days';
CREATE OR REPLACE VIEW app.prices_latest_day AS
SELECT slug, name, symbol, "timestamp", open, high, low, close, volume, market_cap
FROM public."1K_coins_ohlcv" WHERE "timestamp" = (SELECT max("timestamp") FROM public."1K_coins_ohlcv");
CREATE OR REPLACE VIEW app.fear_greed_daily AS
SELECT DISTINCT ON ("timestamp"::date) "timestamp"::date AS day, fear_greed_index, sentiment
FROM public."FE_FEAR_GREED_CMC" ORDER BY "timestamp"::date DESC, "timestamp" DESC;
CREATE OR REPLACE VIEW app.fear_greed_latest AS SELECT * FROM app.fear_greed_daily ORDER BY day DESC LIMIT 1;
CREATE OR REPLACE VIEW app.coin_links AS
SELECT slug, name, logo, description, website, twitter, reddit, explorer, technical_doc, source_code
FROM app.coin_info_source();

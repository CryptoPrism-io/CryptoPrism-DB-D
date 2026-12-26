-- One statement per index. apply.py runs each on its own, outside a transaction.

-- News search matches text inside a title or category list, which no btree can serve.
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_cc_news_search_trgm ON cc_news USING gin (title gin_trgm_ops, categories gin_trgm_ops);

-- One coin's price history, read from the index alone. Its days are scattered over the table.
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_1k_coins_ohlcv_history ON "1K_coins_ohlcv" (slug, "timestamp") INCLUDE (open, high, low, close, volume, market_cap);

-- The API reads the newest day of events for the market overview; no index started with time.
CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_fe_news_events_timestamp ON "FE_NEWS_EVENTS" ("timestamp" DESC);

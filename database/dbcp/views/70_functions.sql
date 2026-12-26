-- Saved queries that take a value. Each one reads through an index.
CREATE OR REPLACE FUNCTION app.coin_history(coin text, days integer DEFAULT 90)
RETURNS TABLE (day date, open float8, high float8, low float8, close float8, volume float8, market_cap float8)
LANGUAGE sql STABLE AS $$
  SELECT (p."timestamp" AT TIME ZONE 'UTC')::date, p.open, p.high, p.low, p.close, p.volume, p.market_cap
  FROM public."1K_coins_ohlcv" p
  WHERE p.slug = coin AND p."timestamp" > now() - make_interval(days => days + 1) ORDER BY p."timestamp"
$$;
-- Text of three letters or more uses ix_cc_news_search_trgm.
CREATE OR REPLACE FUNCTION app.search_news(phrase text, how_many integer DEFAULT 20)
RETURNS TABLE (id text, title text, source text, url text, published_on timestamptz)
LANGUAGE sql STABLE AS $$
  SELECT n.id::text, n.title, coalesce(n.source_name, n.source), n.url, n.published_on FROM public.cc_news n
  WHERE n.title ILIKE '%' || phrase || '%' OR n.categories ILIKE '%' || phrase || '%'
  ORDER BY n.published_on DESC LIMIT how_many
$$;
CREATE OR REPLACE FUNCTION app.coin_news(coin text, days integer DEFAULT 7)
RETURNS TABLE (news_id text, title text, url text, published_on timestamptz, sentiment float8, event_type text)
LANGUAGE sql STABLE AS $$
  SELECT s.news_id::text, n.title, n.url, s.published_on, s.composite_score, s.event_type
  FROM public."FE_NEWS_SENTIMENT" s JOIN public.cc_news n ON n.id = s.news_id
  WHERE coin = ANY (s.coins_mentioned) AND s.published_on >= now() - make_interval(days => days)
  ORDER BY s.published_on DESC
$$;
CREATE OR REPLACE FUNCTION app.onchain_series(chain_name text, metric_name text, days integer DEFAULT 90)
RETURNS TABLE (metric_date date, value float8, value_usd float8)
LANGUAGE sql STABLE AS $$
  SELECT m.metric_date, m.value, m.value_usd FROM public.onchain_daily_metrics m
  WHERE m.chain = chain_name AND m.metric = metric_name AND m.metric_date > current_date - days ORDER BY m.metric_date
$$;
CREATE OR REPLACE FUNCTION ml.coin_signals(coin text, days integer DEFAULT 90)
RETURNS TABLE (day date, signal_score float8, direction integer, confidence float8, regime_state text, written_at timestamptz)
LANGUAGE sql STABLE AS $$
  SELECT (s."timestamp" AT TIME ZONE 'UTC')::date, s.signal_score, s.direction::integer, s.confidence, s.regime_state, s.created_at
  FROM public."ML_SIGNALS_V2" s WHERE s.slug = coin AND s."timestamp" >= now() - make_interval(days => days) ORDER BY s."timestamp"
$$;

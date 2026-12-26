-- Jobs drop and recreate these four tables, which Postgres refuses while a view depends on them.
-- A SQL function's text body records no dependency, and a simple STABLE one is inlined,
-- so views read through these at no cost.
CREATE SCHEMA IF NOT EXISTS app;
CREATE SCHEMA IF NOT EXISTS ml;
CREATE SCHEMA IF NOT EXISTS ops;

CREATE OR REPLACE FUNCTION app.listings_source()
RETURNS TABLE (id bigint, slug text, name text, symbol text, cmc_rank bigint, price float8,
               percent_change1h float8, percent_change24h float8, percent_change7d float8,
               percent_change30d float8, percent_change60d float8, percent_change90d float8,
               market_cap float8, fully_diluted_market_cap float8, volume24h float8,
               max_supply float8, market_pair_count bigint, last_updated text, date_added text)
LANGUAGE sql STABLE AS $$
  SELECT id::bigint, slug::text, name::text, symbol::text, cmc_rank::bigint, price::float8,
         percent_change1h::float8, percent_change24h::float8, percent_change7d::float8,
         percent_change30d::float8, percent_change60d::float8, percent_change90d::float8,
         market_cap::float8, fully_dillutted_market_cap::float8, volume24h::float8,
         max_supply::float8, market_pair_count::bigint, last_updated::text, date_added::text
  FROM public.crypto_listings_latest_1000
$$;

CREATE OR REPLACE FUNCTION app.metrics_source()
RETURNS TABLE (slug text, "timestamp" timestamptz, market_cap float8, all_time_high float8,
               all_time_low float8, ath_date timestamp, atl_date timestamp, days_since_ath bigint,
               days_since_atl bigint, age_days bigint, market_cap_category text)
LANGUAGE sql STABLE AS $$
  SELECT slug::text, "timestamp"::timestamptz, market_cap::float8, v_met_ath::float8,
         v_met_atl::float8, ath_date::timestamp, atl_date::timestamp, d_met_ath_days::bigint,
         d_met_atl_days::bigint, d_met_coin_age_d::bigint, m_cap_cat::text
  FROM public."FE_METRICS"
$$;

CREATE OR REPLACE FUNCTION app.global_source()
RETURNS TABLE (last_updated text, total_market_cap float8, total_volume24h float8, btc_dominance float8,
               eth_dominance float8, btc_dominance_change24h float8, eth_dominance_change24h float8,
               altcoin_market_cap float8, altcoin_volume24h float8, defi_market_cap float8,
               defi_volume24h float8, stablecoin_market_cap float8, stablecoin_volume24h float8,
               derivatives_volume24h float8, market_cap_change24h_pct float8, volume_change24h_pct float8,
               active_currencies integer, active_exchanges integer)
LANGUAGE sql STABLE AS $$
  SELECT last_updated::text, total_market_cap::float8, total_volume24h::float8, btc_dominance::float8,
         eth_dominance::float8, btc_dominance24h_percentage_change::float8,
         eth_dominance24h_percentage_change::float8, altcoin_market_cap::float8,
         altcoin_volume24h::float8, defi_market_cap::float8, defi_volume24h::float8,
         stablecoin_market_cap::float8, stablecoin_volume24h::float8, derivatives_volume24h::float8,
         total_market_cap_yesterday_percentage_change::float8,
         total_volume24h_yesterday_percentage_change::float8,
         active_crypto_currencies::integer, active_exchanges::integer
  FROM public.crypto_global_latest
$$;

CREATE OR REPLACE FUNCTION app.coin_info_source()
RETURNS TABLE (slug text, name text, logo text, description text, website text, twitter text, reddit text,
               explorer text, technical_doc text, source_code text)
LANGUAGE sql STABLE AS $$
  SELECT slug::text, name::text, logo::text, description::text, website::text, twitter::text, reddit::text,
         explorer::text, technical_doc::text, source_code::text
  FROM public."FE_CC_INFO_URL"
$$;

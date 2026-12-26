# Saved views, indexes and cache

`dbcp` and `cp_backtest` hold saved views next to the tables. `apply.py` creates them; it is safe to run again.

    python database/apply.py dbcp                       # list what would run
    python database/apply.py dbcp --write               # indexes, then views
    python database/apply.py cp_backtest --write --only views

| Schema | Database | For |
|---|---|---|
| `app` | dbcp | App pages: coins, movers, indicators, news, on-chain, derivatives, DeFi |
| `ml` | dbcp | Models, signals, regime, trades |
| `ops` | both | Freshness, missing days, connections, slow queries, index use |
| `research` | cp_backtest | History, signal matrix, Prism Score, strategy record |

`SELECT * FROM ops.saved_views` lists every view in `dbcp`. Saved queries that take a value are functions:
`app.coin_history(coin, days)`, `app.search_news(phrase, how_many)`, `app.coin_news(coin, days)`,
`app.onchain_series(chain, metric, days)` and `ml.coin_signals(coin, days)`.

## Cache

`app.coin_performance`, `app.market_breadth_daily`, `app.market_daily` and `app.coin_news_daily` are stored results.
DMV.yml refills them each day with `ops.refresh_cache()`. If that fails, `ops.stale_tables` names the cache.

## Rules

- Filter on `"timestamp"` with a range. `DATE("timestamp") = ...` cannot use an index.
- Postgres refuses to drop a table that a view reads. Four tables may be dropped and rebuilt by jobs
  (`crypto_listings_latest_1000`, `FE_METRICS`, `crypto_global_latest`, `FE_CC_INFO_URL`), so read them through
  the functions in `dbcp/views/00_sources.sql`.
- Do not add views to `cp_ai` or `cp_backtest_h`: the hourly jobs drop and rebuild tables there.
- `CREATE OR REPLACE VIEW` cannot rename, retype or remove a column. Drop the view first in the same file.
- Check CloudWatch `EBSByteBalance%` before building an index on a large table. At 0% the database stalls.
- Views hold raw values. Verdicts and plan limits stay in the API. No view reads user data.

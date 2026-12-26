"""The saved views against an empty copy of the live tables.

Needs a throwaway Postgres 16 with pg_trgm, at TEST_PG_URL on localhost:
    TEST_PG_URL=postgresql://postgres@localhost:5432/postgres pytest database/tests
"""

import asyncio
import json
import os
import re
import sys
from pathlib import Path
from urllib.parse import urlparse

import pytest

asyncpg = pytest.importorskip("asyncpg")
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import apply  # noqa: E402

URL = os.environ.get("TEST_PG_URL", "")
if URL and urlparse(URL).hostname not in {"localhost", "127.0.0.1"}:
    raise RuntimeError("these tests drop databases: TEST_PG_URL must be local")
pytestmark = pytest.mark.skipif(not URL, reason="TEST_PG_URL not set")

SCHEMA = json.loads((Path(__file__).parent / "schema.json").read_text())
SAVED = """
    SELECT format('%I.%I', schemaname, viewname) FROM pg_views WHERE schemaname IN ('app', 'ml', 'ops', 'research')
    UNION ALL SELECT format('%I.%I', schemaname, matviewname) FROM pg_matviews WHERE schemaname = 'app'
"""


def table_sql(name, columns):
    return f'CREATE TABLE "{name}" ({", ".join(f"{chr(34)}{c}{chr(34)} {t}" for c, t in columns)})'


async def connect(database):
    return await asyncpg.connect(re.sub(r"/[^/]*$", f"/{database}", URL))


async def fresh(database):
    admin = await asyncpg.connect(URL)
    await admin.execute(f'DROP DATABASE IF EXISTS "{database}" WITH (FORCE)')
    await admin.execute(f'CREATE DATABASE "{database}"')
    await admin.close()
    con = await connect(database)
    for name, columns in SCHEMA[database].items():
        await con.execute(table_sql(name, columns))
    await con.execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")
    if database == "dbcp":
        try:
            await con.execute("CREATE EXTENSION pg_stat_statements")
        except asyncpg.PostgresError:
            pytest.skip("pg_stat_statements is not installed")
    return con


def run(database, check):
    async def body():
        con = await fresh(database)
        try:
            await apply.apply_views(con, database)
            return await check(con)
        finally:
            await con.close()

    return asyncio.run(body())


@pytest.mark.parametrize("database", ["dbcp", "cp_backtest"])
def test_every_saved_view_can_be_read_and_applied_twice(database):
    async def check(con):
        await apply.apply_views(con, database)
        if database == "dbcp":
            await con.fetch("SELECT * FROM ops.refresh_cache()")
            await con.fetch("SELECT * FROM ops.refresh_cache()")
            for call in ("app.coin_history('x')", "app.search_news('etf')", "app.coin_news('x')",
                         "app.onchain_series('btc', 'sopr')", "ml.coin_signals('x')"):
                await con.fetch(f"SELECT * FROM {call}")
        views = [row[0] for row in await con.fetch(SAVED)]
        for view in views:
            await con.fetch(f"SELECT * FROM {view}")
        return len(views)

    assert run(database, check) >= {"dbcp": 100, "cp_backtest": 20}[database]


@pytest.mark.parametrize("database", ["dbcp", "cp_backtest"])
def test_every_index_builds_and_a_second_run_does_nothing(database):
    async def check(con):
        statements = apply.index_statements((apply.ROOT / database / "indexes.sql").read_text())
        first = [await apply.build_index(con, s) for s in statements]
        return first, [await apply.build_index(con, s) for s in statements]

    first, second = run(database, check)
    assert all("built" in line for line in first)
    assert all("already there" in line for line in second)


@pytest.mark.parametrize("table", ["crypto_listings_latest_1000", "FE_METRICS", "crypto_global_latest", "FE_CC_INFO_URL"])
def test_a_job_can_still_drop_and_recreate_its_table(table):
    async def check(con):
        await con.execute(f'DROP TABLE "{table}"')
        await con.execute(table_sql(table, SCHEMA["dbcp"][table]))
        for view in ("app.coins", "app.all_time_range", "app.global_market", "app.coin_links"):
            await con.fetch(f"SELECT * FROM {view}")

    run("dbcp", check)


def test_coin_performance_measures_calendar_days():
    async def check(con):
        await con.execute("""
            INSERT INTO "1K_coins_ohlcv" (slug, "timestamp", close, volume, market_cap)
            SELECT 'x', date_trunc('day', now(), 'UTC') - make_interval(days => d) - interval '1 second', 100 + d, 1, 1
            FROM generate_series(0, 40) d WHERE d <> 7
        """)
        await con.fetch("SELECT * FROM ops.refresh_cache()")
        return await con.fetchrow("SELECT close, return_7d, return_30d, days_stored FROM app.coin_performance")

    close, week, month, days = run("dbcp", check)
    assert (close, days) == (100, 40)
    assert week is None, "a missing day must not borrow a neighbour's price"
    assert month == pytest.approx(100 / 130 - 1)


def test_missing_day_is_reported():
    async def check(con):
        await con.execute("""
            INSERT INTO "ML_REGIME" ("timestamp", regime_state)
            SELECT date_trunc('day', now(), 'UTC') - make_interval(days => d), 'range_bound' FROM generate_series(0, 31) d WHERE d <> 5
        """)
        return await con.fetch("SELECT day = (now() AT TIME ZONE 'UTC')::date - 5 FROM ops.missing_days_30d WHERE table_name = 'regime'")

    assert [row[0] for row in run("dbcp", check)] == [True]


def test_no_saved_view_reads_private_columns():
    text = "".join(p.read_text() for d in SCHEMA for p in apply.view_files(d))
    for table in ("users", "api_keys", "saarthi_", "waitlist", "early_access_signups", "scan_turns", "saved_items"):
        assert not re.search(rf"\b(FROM|JOIN)\s+(public\.)?{table}", text), table


def test_live_metric_latest_gives_the_newest_value_of_every_series():
    async def check(con):
        await con.execute("""
            INSERT INTO live_metrics (id, source, entity, metric, bucket_ts, value)
            SELECT row_number() OVER (), s, e, m, now() - make_interval(mins => t), t
            FROM unnest(ARRAY['a', 'b']) s, unnest(ARRAY['x', 'y']) e, unnest(ARRAY['p', 'q']) m, generate_series(1, 3) t
        """)
        return await con.fetch("SELECT source, entity, metric, value FROM app.live_metric_latest")

    rows = run("dbcp", check)
    assert len(rows) == 8 and {row["value"] for row in rows} == {1}

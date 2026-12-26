"""gcp_dmv_met.py end to end on a throwaway Postgres: whole history, listed coins only.

ATH, ATL and cumulative return need every row of a coin, so the script can't read a
recent window. Coins outside crypto_listings_latest_1000 never reach FE_METRICS, so it
doesn't read them.

    TEST_DATABASE_URL=postgresql://postgres@127.0.0.1:5432/postgres python -m pytest -k dmv_met -v
"""

import os
import subprocess
import sys
from pathlib import Path

import numpy as np
import pandas as pd
import pytest
from sqlalchemy import create_engine, make_url

DB_URL = os.getenv("TEST_DATABASE_URL")
pytestmark = pytest.mark.skipif(not DB_URL, reason="TEST_DATABASE_URL not set")
SCRIPT = Path(__file__).parents[1] / "technical_analysis" / "gcp_dmv_met.py"
LIVE, BT = "dmvmet_test_live", "dmvmet_test_bt"


def ohlcv(coin_id, slug, days, start_close, high_on_first_day=None):
    ts = pd.date_range(end=pd.Timestamp.now("UTC").normalize() - pd.Timedelta(seconds=1), periods=days, freq="D")
    close = start_close * np.linspace(1, 2, days)
    high = close * 1.01
    if high_on_first_day:
        high[0] = high_on_first_day
    return pd.DataFrame({"id": coin_id, "slug": slug, "name": slug.title(), "symbol": slug[:3].upper(),
                         "timestamp": ts, "open": close, "high": high, "low": close * 0.99, "close": close,
                         "volume": 1e6, "market_cap": close * 1e7})


@pytest.fixture
def databases():
    url = make_url(DB_URL)
    admin = create_engine(url, isolation_level="AUTOCOMMIT")
    with admin.connect() as c:
        for db in (LIVE, BT):
            c.exec_driver_sql(f"DROP DATABASE IF EXISTS {db} WITH (FORCE)")
            c.exec_driver_sql(f"CREATE DATABASE {db}")
    live = create_engine(url.set(database=LIVE))
    bt = create_engine(url.set(database=BT))
    yield url, live, bt
    live.dispose()
    bt.dispose()
    with admin.connect() as c:
        for db in (LIVE, BT):
            c.exec_driver_sql(f"DROP DATABASE IF EXISTS {db} WITH (FORCE)")
    admin.dispose()


def test_metrics_use_the_whole_history_of_listed_coins_only(databases):
    url, live, bt = databases
    # bitcoin's ATH is on its first day, 2000 days back: far outside any recent window.
    pd.concat([ohlcv(1, "bitcoin", 2000, 100.0, high_on_first_day=10_000.0),
               ohlcv(2, "unlisted", 300, 5.0)], ignore_index=True).to_sql("1K_coins_ohlcv", live, index=False)
    pd.DataFrame({"id": [1], "slug": ["bitcoin"], "cmc_rank": [1], "date_added": ["2013-04-28T00:00:00.000Z"],
                  "last_updated": ["2026-12-25T00:00:00.000Z"]}).to_sql("crypto_listings_latest_1000", live, index=False)
    with bt.begin() as c:  # the script appends to these in cp_backtest
        c.exec_driver_sql('CREATE TABLE "FE_METRICS" ("timestamp" timestamptz, id bigint, slug text, market_cap float8, '
                          "m_pct_1d float8, d_pct_cum_ret float8, v_met_ath float8, v_met_atl float8, ath_date timestamp, "
                          "atl_date timestamp, d_met_ath_days bigint, d_met_atl_days bigint, d_met_ath_week bigint, "
                          "d_met_ath_month bigint, d_met_atl_week bigint, d_met_atl_month bigint, date_added timestamp, "
                          "last_updated timestamp, d_met_coin_age_d bigint, d_met_coin_age_m bigint, "
                          "d_met_coin_age_y bigint, m_cap_cat text)")
        c.exec_driver_sql('CREATE TABLE "FE_METRICS_SIGNAL" ("timestamp" timestamptz, id bigint, slug text, '
                          "m_pct_1d_signal bigint, d_pct_cum_ret_signal bigint, d_met_ath_month_signal float8, "
                          "d_market_cap_signal float8, d_met_coin_age_y_signal float8)")

    env = dict(os.environ, DB_HOST=url.host, DB_PORT=str(url.port or 5432), DB_USER=url.username,
               DB_PASSWORD=url.password or "unused", DB_NAME=LIVE, DB_NAME_BT=BT, GITHUB_ACTIONS="1", MPLBACKEND="Agg")
    run = subprocess.run([sys.executable, str(SCRIPT)], env=env, capture_output=True, text=True, timeout=300)
    assert run.returncode == 0, run.stdout[-2000:] + run.stderr[-3000:]

    metrics = pd.read_sql('SELECT * FROM "FE_METRICS"', live)
    assert list(metrics["slug"]) == ["bitcoin"]
    row = metrics.iloc[0]
    assert row["v_met_ath"] == 10_000.0
    assert row["v_met_atl"] == pytest.approx(99.0)
    assert row["d_pct_cum_ret"] == pytest.approx(1.0)  # close doubled since the first row
    assert pd.read_sql('SELECT slug FROM "FE_METRICS"', bt)["slug"].tolist() == ["bitcoin"]

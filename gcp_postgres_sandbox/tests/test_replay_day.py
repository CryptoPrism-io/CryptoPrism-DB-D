"""replay_day.py must touch one day of cp_backtest and nothing else."""

import sys
from datetime import date, datetime, timezone
from pathlib import Path

import pandas as pd
import pytest
from sqlalchemy.engine import make_url

sys.path.insert(0, str(Path(__file__).parents[1] / "technical_analysis"))
import replay_day  # noqa: E402

DAY = date(2026, 12, 22)


def at(day):
    return datetime(2026, 12, day, 23, 59, 59, tzinfo=timezone.utc)


def test_only_the_replayed_day_is_written():
    df = pd.DataFrame({"slug": ["a", "b"], "timestamp": [at(22), at(20)]})
    assert list(replay_day.rows_to_write(df, DAY)["slug"]) == ["a"]


def test_a_delete_for_another_day_is_refused():
    sql = 'DELETE FROM "FE_TVV" WHERE "timestamp" = %s'
    assert not replay_day.deletes_another_day(sql, (at(22),), DAY)
    assert replay_day.deletes_another_day(sql, (at(20),), DAY)
    assert replay_day.deletes_another_day(sql, (), DAY)
    assert not replay_day.deletes_another_day(sql, (at(22), ["bitcoin"]), DAY)
    assert replay_day.deletes_another_day(sql, (at(20), ["bitcoin"]), DAY)


def test_now_is_the_morning_after():
    query = replay_day.rewrite_query("x >= NOW() - INTERVAL '110 days'", DAY)
    assert query == "x >= TIMESTAMPTZ '2026-12-23 06:00+00' - INTERVAL '110 days'"


def test_core_reads_one_day_of_each_signal_table():
    columns = {"FE_A": ["slug", "a"], "FE_B": ["slug", "b"]}
    query = replay_day.rewrite_query('FROM "FE_A" AS o JOIN "FE_B" AS m USING (slug)', DAY, columns)
    assert query.count("2026-12-22 00:00+00") == 2
    assert '(SELECT "slug", "b" FROM "FE_B" WHERE' in query


def test_difference_counts_changed_cells():
    new = pd.DataFrame({"slug": ["a", "b"], "x": [1.0, 2.0]})
    stored = pd.DataFrame({"slug": ["a", "b"], "x": [1.0, 3.0]})
    assert "cells=2 different=1" in replay_day.difference(new, stored)


def test_write_table_is_skipped_on_live_and_refused_on_backtest():
    write_table = replay_day.live_only_write_table("dbcp")
    live = type("E", (), {"url": make_url("postgresql+pg8000://u@h/dbcp")})()
    backtest = type("E", (), {"url": make_url("postgresql+pg8000://u@h/cp_backtest")})()
    assert write_table(pd.DataFrame({"x": [1]}), "FE_TVV", live) is None
    with pytest.raises(SystemExit, match="replace all of FE_TVV"):
        write_table(pd.DataFrame({"x": [1]}), "FE_TVV", backtest)


def test_the_coins_are_the_ones_priced_that_day():
    query = replay_day.rewrite_query(
        """SELECT "public"."1K_coins_ohlcv".* FROM "public"."1K_coins_ohlcv"
        INNER JOIN "public"."crypto_listings_latest_1000"
        ON "public"."1K_coins_ohlcv"."slug" = "public"."crypto_listings_latest_1000"."slug"
        WHERE "public"."crypto_listings_latest_1000"."cmc_rank" <= 1000""", DAY)
    assert '= day_listings."slug"' in query and 'day_listings."cmc_rank" <= 1000' in query
    assert query.count("SELECT DISTINCT slug") == 1 and query.count("AS day_listings") == 1
    plain = replay_day.rewrite_query("SELECT slug FROM crypto_listings_latest_1000", DAY)
    assert plain.startswith("SELECT slug FROM (SELECT priced.slug") and plain.endswith("AS day_listings")


def test_a_coin_that_left_the_list_keeps_its_listing_date():
    coins = pd.DataFrame({"slug": ["a", "b", "c"], "date_added": ["2020-01-01", None, None]})
    known = pd.DataFrame({"slug": ["a", "b"], "date_added": pd.to_datetime(["2019-01-01 00:00", "2021-05-05 12:00"])})
    filled = replay_day.fill_listing_dates(coins, known)["date_added"]
    assert filled[0] == "2020-01-01" and filled[1] == "2021-05-05" and pd.isna(filled[2])

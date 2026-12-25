"""Partial-day detector for the OHLCV tables. Synthetic counts, no database.

The write-side fix (replace the last N days instead of skipping existing keys) is
in R and is tested by gcp_postgres_sandbox/tests/r/test_ohlcv_refresh.R.
"""

from datetime import date, timedelta

import pandas as pd

from quality_assurance.ohlcv_partial_days import COUNT_SQL, find_partial_days


def counts(values, first=date(2026, 9, 1)):
    return pd.DataFrame({"day": [first + timedelta(days=i) for i in range(len(values))],
                         "coins": values})


def test_steady_days_are_not_flagged():
    assert find_partial_days(counts([1000, 1002, 998, 1001, 999, 1000])).empty


def test_one_short_day_is_flagged():
    out = find_partial_days(counts([1000, 1000, 1000, 620, 1000, 1000, 1000]))
    assert list(out["day"]) == [date(2026, 9, 4)]
    assert out["coins"].iloc[0] == 620
    assert out["reference"].iloc[0] == 1000


def test_threshold_is_strict_95_percent():
    assert find_partial_days(counts([1000, 1000, 950, 1000, 1000])).empty
    assert list(find_partial_days(counts([1000, 1000, 949, 1000, 1000]))["day"]) == [date(2026, 9, 3)]


def test_two_adjacent_short_days_are_both_flagged():
    out = find_partial_days(counts([1000, 1000, 1000, 500, 600, 1000, 1000, 1000]))
    assert list(out["day"]) == [date(2026, 9, 4), date(2026, 9, 5)]


def test_missing_day_counts_as_zero():
    data = counts([1000, 1000, 1000, 1000, 1000]).drop(index=2)
    out = find_partial_days(data)
    assert list(out["day"]) == [date(2026, 9, 3)]
    assert out["coins"].iloc[0] == 0


def test_short_latest_day_is_flagged():
    out = find_partial_days(counts([1000, 1000, 1000, 1000, 300]))
    assert list(out["day"]) == [date(2026, 9, 5)]


def test_window_start_and_end_add_empty_days():
    out = find_partial_days(counts([1000, 1000, 1000], first=date(2026, 9, 2)),
                            start=date(2026, 9, 1), end=date(2026, 9, 5))
    assert list(out["day"]) == [date(2026, 9, 1), date(2026, 9, 5)]


def test_empty_input():
    assert find_partial_days(counts([])).empty


def test_count_query_is_read_only_and_per_utc_day():
    sql = COUNT_SQL.format(table="1K_coins_ohlcv")
    assert sql.lstrip().upper().startswith("SELECT")
    assert "COUNT(DISTINCT slug)" in sql
    assert "AT TIME ZONE 'UTC'" in sql

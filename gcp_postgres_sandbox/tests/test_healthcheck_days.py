"""The hourly check must notice a day that is missing or half written."""

import sys
from datetime import date, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parents[2]))
from aws_pipeline_healthcheck import thin_days  # noqa: E402

TODAY = date(2026, 12, 26)
FULL = {TODAY - timedelta(days=n): 1000 for n in range(2, 9)}


def test_a_full_week_is_fine_while_yesterday_is_still_being_written():
    assert thin_days(FULL, TODAY) == []


def test_a_missing_day_and_a_one_coin_day_are_reported():
    counts = {**FULL, date(2026, 12, 20): 1}
    del counts[date(2026, 12, 22)]
    assert thin_days(counts, TODAY) == [(date(2026, 12, 20), 1), (date(2026, 12, 22), 0)]

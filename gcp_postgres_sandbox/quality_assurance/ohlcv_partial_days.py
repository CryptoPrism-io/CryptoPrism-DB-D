"""Find OHLCV days with fewer coins than the days around them.

A day is "partial" when its distinct-coin count is below `threshold` (default 0.95)
times the median count of up to `window` days on each side. Days with no rows at
all count as 0 coins, so wholly missing days show up too.

Read-only. Uses the same DB_* variables as the pipeline scripts (from .env when not
on GitHub Actions) and opens the session with default_transaction_read_only=on.

    python gcp_postgres_sandbox/quality_assurance/ohlcv_partial_days.py --days 120

Exit code 1 when partial days are found, so it can gate a workflow.
"""

import argparse
import os
import sys
from datetime import date, timedelta
from typing import Optional

import pandas as pd

COUNT_SQL = (
    'SELECT ("timestamp" AT TIME ZONE \'UTC\')::date AS day, COUNT(DISTINCT slug) AS coins '
    'FROM "{table}" WHERE "timestamp" >= %(since)s GROUP BY 1 ORDER BY 1'
)


def find_partial_days(counts: pd.DataFrame, threshold: float = 0.95, window: int = 3,
                      start: Optional[date] = None, end: Optional[date] = None) -> pd.DataFrame:
    """Return the partial days in `counts` (columns: day, coins).

    The result has columns day, coins, reference (neighbour median) and ratio.
    """
    if counts.empty and (start is None or end is None):
        return pd.DataFrame(columns=["day", "coins", "reference", "ratio"])
    series = counts.assign(day=pd.to_datetime(counts["day"])).set_index("day")["coins"].astype(float)
    first = pd.Timestamp(start) if start is not None else series.index.min()
    last = pd.Timestamp(end) if end is not None else series.index.max()
    series = series.reindex(pd.date_range(first, last, freq="D"), fill_value=0.0)

    rows = []
    values = series.to_numpy()
    for i, day in enumerate(series.index):
        neighbours = list(values[max(0, i - window):i]) + list(values[i + 1:i + 1 + window])
        if not neighbours:
            continue
        reference = float(pd.Series(neighbours).median())
        if reference > 0 and values[i] < threshold * reference:
            rows.append({"day": day.date(), "coins": int(values[i]), "reference": reference,
                         "ratio": round(values[i] / reference, 4)})
    return pd.DataFrame(rows, columns=["day", "coins", "reference", "ratio"])


def _engine(db_name: str):
    from sqlalchemy import create_engine
    from sqlalchemy.engine import URL

    if os.getenv("GITHUB_ACTIONS") != "true":
        try:
            from dotenv import load_dotenv
            load_dotenv()
        except ImportError:
            pass
    missing = [v for v in ("DB_HOST", "DB_USER", "DB_PASSWORD") if not os.getenv(v)]
    if missing:
        sys.exit("Missing environment variables: " + ", ".join(missing))
    url = URL.create("postgresql+psycopg2", username=os.environ["DB_USER"],
                     password=os.environ["DB_PASSWORD"], host=os.environ["DB_HOST"],
                     port=int(os.getenv("DB_PORT", "5432")), database=db_name)
    return create_engine(url, connect_args={
        "sslmode": os.getenv("DB_SSLMODE", "require"),
        "options": "-c default_transaction_read_only=on",
    })


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--db", default=None, help="database name (default: DB_NAME, else dbcp)")
    parser.add_argument("--table", default="1K_coins_ohlcv")
    parser.add_argument("--days", type=int, default=120)
    parser.add_argument("--threshold", type=float, default=0.95)
    parser.add_argument("--window", type=int, default=3)
    args = parser.parse_args(argv)

    db_name = args.db or os.getenv("DB_NAME") or "dbcp"
    today = date.today()
    since = today - timedelta(days=args.days)
    with _engine(db_name).connect() as conn:
        counts = pd.read_sql_query(COUNT_SQL.format(table=args.table.replace('"', '""')),
                                   conn, params={"since": since.isoformat()})

    partial = find_partial_days(counts, args.threshold, args.window, start=since,
                                end=pd.to_datetime(counts["day"]).max() if not counts.empty else today)
    print(f"{db_name}.{args.table}: {len(counts)} days with rows since {since}")
    if partial.empty:
        print("No partial days.")
        return 0
    print(partial.to_string(index=False))
    print(f"Earliest partial day: {partial['day'].min()}. To heal, dispatch the OHLCV workflow "
          f"with start_date={partial['day'].min()} (it now replaces every fetched day).")
    return 1


if __name__ == "__main__":
    sys.exit(main())

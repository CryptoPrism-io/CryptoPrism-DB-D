"""Run one DMV script as if today were the day after --as-of, for a day the pipeline missed.

The daily scripts only ever write the newest day, so a day lost to an outage stays missing from
cp_backtest. This runs the same script, unedited, with four changes:

- it sees no OHLCV row after the as-of day, and NOW() / Timestamp.now() are the next day
- the coins are the ones priced on the as-of day, not the ones listed today. Taking today's list
  would leave out every coin that has dropped off since, and flatter any backtest on that day
- the live database (DB_NAME) is read-only: its TRUNCATEs, inserts and write_table calls are skipped
- only rows dated the as-of day are deleted from or written to cp_backtest (DB_NAME_BT)

--dry-run writes nothing. It compares the result with the rows cp_backtest already holds, so a
day the pipeline did write shows whether a replay can be trusted.

gcp_dmv_core.py joins the live signal tables, which hold only the newest day. In a replay it
reads that day's signals from cp_backtest instead, so run it after the other scripts.

Known limit: a coin that is not listed today takes its listing date from the FE_METRICS history,
and is left out of FE_METRICS if it has none.

    python replay_day.py --as-of 2026-12-22 gcp_dmv_mom.py
    python replay_day.py --as-of 2026-12-22 --dry-run gcp_dmv_mom.py
"""

from __future__ import annotations

import argparse
import os
import re
import runpy
import sys
from datetime import date, timedelta
from pathlib import Path

import pandas as pd
import sqlalchemy
from sqlalchemy import event

import db_write

WRITES = re.compile(r"^\s*(TRUNCATE|DELETE|INSERT|UPDATE|DROP|CREATE|ALTER)\b", re.IGNORECASE)
LISTINGS = re.compile(r'(?:"public"\.)?"?\bcrypto_listings_latest_1000\b"?(\.)?')
SIGNAL_TABLE = re.compile(r'(FROM|JOIN)\s+"(FE_\w+)"')


def utc_dates(values) -> pd.Series:
    return pd.to_datetime(pd.Series(values), utc=True).dt.date


def rows_to_write(df: pd.DataFrame, as_of: date) -> pd.DataFrame:
    return df[(utc_dates(df["timestamp"]) == as_of).to_numpy()]


def rewrite_query(query: str, as_of: date, columns: dict[str, list[str]] | None = None) -> str:
    """The script's own query, as it would have answered on the day after as_of.

    `columns` is for core: each signal table's columns in the live database. Core counts cells
    by position, so cp_backtest has to answer with exactly those columns in that order.
    """
    query = query.replace("NOW()", f"TIMESTAMPTZ '{as_of + timedelta(days=1)} 06:00+00'")
    if columns:
        day = (
            f"\"timestamp\" >= TIMESTAMPTZ '{as_of} 00:00+00' "
            f"AND \"timestamp\" < TIMESTAMPTZ '{as_of + timedelta(days=1)} 00:00+00'"
        )

        def one_day(match):
            names = ", ".join(f'"{name}"' for name in columns[match[2]])
            return f'{match[1]} (SELECT {names} FROM "{match[2]}" WHERE {day})'

        return SIGNAL_TABLE.sub(one_day, query)

    coins = (
        f"(SELECT priced.slug, 1 AS cmc_rank, listed.date_added, '{as_of}' AS last_updated "
        'FROM (SELECT DISTINCT slug FROM "1K_coins_ohlcv" '
        f"WHERE \"timestamp\" >= TIMESTAMPTZ '{as_of} 00:00+00' "
        f"AND \"timestamp\" < TIMESTAMPTZ '{as_of + timedelta(days=1)} 00:00+00') AS priced "
        'LEFT JOIN "public"."crypto_listings_latest_1000" AS listed USING (slug)) AS day_listings'
    )
    return LISTINGS.sub(lambda match: "day_listings." if match[1] else coins, query)


def fill_listing_dates(coins: pd.DataFrame, known: pd.DataFrame) -> pd.DataFrame:
    """Give coins that are no longer listed the date_added that FE_METRICS stored for them.

    As a plain day, like the listings: pandas reads a column in the format of its first row.
    """
    dates = known.drop_duplicates("slug").set_index("slug")["date_added"].astype(str).str[:10]
    return coins.assign(date_added=coins["date_added"].fillna(coins["slug"].map(dates)))


def deletes_another_day(statement: str, parameters, as_of: date) -> bool:
    """A coin whose newest row is older makes a script delete that whole older day."""
    if not re.match(r"\s*DELETE\b", statement, re.IGNORECASE):
        return False
    values = parameters.values() if isinstance(parameters, dict) else parameters
    moments = [value for value in values if not isinstance(value, list)]  # a list is the slugs
    return [utc_dates([value])[0] for value in moments] != [as_of]


def difference(new: pd.DataFrame, stored: pd.DataFrame) -> str:
    both = new.merge(stored, on="slug", suffixes=("", "__stored"))
    cells = wrong = 0
    worst: dict[str, int] = {}
    for column in new.columns:
        if column in ("slug", "timestamp", "id") or f"{column}__stored" not in both:
            continue
        a, b = both[column], both[f"{column}__stored"]
        x, y = pd.to_numeric(a, errors="coerce"), pd.to_numeric(b, errors="coerce")
        if x.notna().any() or y.notna().any():
            x, y = x.astype(float), y.astype(float)
            same = ((x - y).abs() <= 1e-6 * y.abs().clip(lower=1e-9)) | (x == y)
            same |= x.isna() & y.isna()
        else:
            same = (a.astype(str) == b.astype(str)) | (a.isna() & b.isna())
        cells += len(same)
        wrong += int((~same).sum())
        if (~same).any():
            worst[column] = int((~same).sum())
    top = dict(sorted(worst.items(), key=lambda item: -item[1])[:6])
    return (
        f"new={len(new)} stored={len(stored)} matched={len(both)} "
        f"cells={cells} different={wrong} {top}"
    )


def live_only_write_table(live: str):
    """db_write.write_table for a replay: live writes are skipped like its to_sql.

    write_table replaces every row of a table, so on cp_backtest it would erase
    history. The daily scripts only use it for live tables; refuse anything else.
    """

    def write_table(df, table, engine, *args, **kwargs):
        if engine.url.database == live:
            return None
        raise SystemExit(f"replay: write_table would replace all of {table} in {engine.url.database}")

    return write_table


def install(as_of: date, live: str, backtest: str, core: bool, dry_run: bool) -> dict[str, int]:
    """Patch pandas and SQLAlchemy for this process. Returns rows written, by table."""
    written: dict[str, int] = {}
    real_create, real_read, real_to_sql = (
        sqlalchemy.create_engine, pd.read_sql_query, pd.DataFrame.to_sql,
    )
    real_now = pd.Timestamp.now
    engines = {}

    def create_engine(url, *args, **kwargs):
        engine = real_create(url, *args, **kwargs)
        name = engine.url.database
        if name not in (live, backtest):
            raise SystemExit(f"replay: unexpected database {name}")
        engines[name] = engine

        if name == live or dry_run:
            # Skipping is for the script's sake. This is the guarantee.
            @event.listens_for(engine, "connect")
            def read_only(connection, _record):
                cursor = connection.cursor()
                cursor.execute("SET default_transaction_read_only = on")
                connection.commit()
                cursor.close()

            @event.listens_for(engine, "before_cursor_execute", retval=True)
            def skip_writes(_conn, _cursor, statement, parameters, _context, _many):
                return ("SELECT 1", ()) if WRITES.match(statement) else (statement, parameters)

        else:

            @event.listens_for(engine, "before_cursor_execute", retval=True)
            def keep_other_days(_conn, _cursor, statement, parameters, _context, _many):
                if deletes_another_day(statement, parameters, as_of):
                    return "SELECT 1", ()
                return statement, parameters

        return engine

    def read_sql_query(query, con, *args, **kwargs):
        query, columns = str(query), None
        if core:
            columns = {
                table: list(real_read(f'SELECT * FROM "{table}" LIMIT 0', con).columns)
                for _, table in SIGNAL_TABLE.findall(query)
            }
        query = rewrite_query(query, as_of, columns)
        if backtest not in engines:
            engines[backtest] = real_create(engines[live].url.set(database=backtest))
        if core:
            con = engines[backtest]
        df = real_read(query, con, *args, **kwargs)
        if "date_added" in df.columns and df["date_added"].isna().any():
            known = real_read(
                'SELECT DISTINCT slug, date_added FROM "FE_METRICS" WHERE date_added IS NOT NULL '
                f"AND \"timestamp\" >= TIMESTAMPTZ '{as_of - timedelta(days=5)} 00:00+00' "
                f"AND \"timestamp\" < TIMESTAMPTZ '{as_of + timedelta(days=5)} 00:00+00'",
                engines[backtest],
            )
            df = fill_listing_dates(df, known)
            print(f"replay: {df['date_added'].isna().sum()} coins have no known listing date", flush=True)
        if "timestamp" in df.columns:
            df = df[(utc_dates(df["timestamp"]) <= as_of).to_numpy()].reset_index(drop=True)
        return df

    def to_sql(self, name, con, *args, **kwargs):
        if con.engine.url.database == live:
            return None
        rows = rows_to_write(self, as_of)
        if len(rows) == 0:
            raise SystemExit(f"replay: nothing to write to {name} for {as_of}")
        written[name] = written.get(name, 0) + len(rows)
        if dry_run:
            stored = real_read(
                f'SELECT * FROM "{name}" WHERE "timestamp" >= TIMESTAMPTZ \'{as_of} 00:00+00\' '
                f"AND \"timestamp\" < TIMESTAMPTZ '{as_of + timedelta(days=1)} 00:00+00'",
                con,
            )
            print(f"replay compare {name}: {difference(rows, stored)}", flush=True)
            return None
        return real_to_sql(rows, name, con, *args, **kwargs)

    class Timestamp(pd.Timestamp):
        @classmethod
        def now(cls, tz=None):
            moment = real_now("UTC").normalize().replace(
                year=as_of.year, month=as_of.month, day=as_of.day
            ) + pd.Timedelta(days=1, hours=6)
            return moment.tz_convert(tz) if tz else moment.tz_localize(None)

    sqlalchemy.create_engine = create_engine
    db_write.write_table = live_only_write_table(live)
    pd.read_sql_query = read_sql_query
    pd.DataFrame.to_sql = to_sql
    pd.Timestamp = Timestamp
    return written


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--as-of", type=date.fromisoformat, required=True)
    parser.add_argument("--dry-run", action="store_true", help="write nothing, compare with the stored rows")
    parser.add_argument("script")
    args = parser.parse_args()
    if args.as_of >= pd.Timestamp.now("UTC").date():
        raise SystemExit("replay: --as-of must be a finished UTC day")

    script = Path(__file__).with_name(Path(args.script).name)
    live, backtest = os.environ.get("DB_NAME", "dbcp"), os.environ.get("DB_NAME_BT", "cp_backtest")
    if live == backtest:
        raise SystemExit("replay: DB_NAME and DB_NAME_BT are the same database")
    written = install(args.as_of, live, backtest, script.name == "gcp_dmv_core.py", args.dry_run)
    sys.path.insert(0, str(script.parent))
    sys.argv = [str(script)]
    runpy.run_path(str(script), run_name="__main__")
    if not written:
        raise SystemExit(f"replay: {script.name} wrote nothing")
    print(f"replay {args.as_of} dry_run={args.dry_run}: {written}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

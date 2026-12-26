"""Fast, lock-safe "replace all rows of a table" for pandas DataFrames.

Replaces two patterns:

- ``df.to_sql(table, engine, if_exists="replace")``: DROP TABLE + CREATE + INSERT.
- ``TRUNCATE table`` (committed) then ``df.to_sql(table, engine, if_exists="append")``.

DROP and TRUNCATE need an ACCESS EXCLUSIVE lock, so they queue behind every
open reader (API, dashboards, idle-in-transaction sessions) and every new
reader queues behind them. A committed TRUNCATE also leaves the table empty
until the inserts finish, and leaves it empty for good if they fail.

``write_table`` does the whole write in one transaction:

1. Set a local ``lock_timeout`` so a blocked lock fails fast instead of hanging.
2. ``LOCK TABLE ... IN SHARE ROW EXCLUSIVE MODE`` (one writer at a time;
   plain readers are not blocked), then ``DELETE FROM`` the table. Readers
   see the old rows until commit, then the new rows.
3. One ``COPY ... FROM STDIN`` from an in-memory CSV (psycopg2 or pg8000).

``keep_schema=False`` (default, like ``to_sql(..., if_exists="replace")``): if
the table is missing, or its columns differ from what to_sql would create,
the table is recreated with ``df.head(0).to_sql(..., if_exists="replace")``.

``keep_schema=True`` (like TRUNCATE + ``to_sql(..., if_exists="append")``):
the table and its column types are kept. Where a df column's type differs
from the table's, rows go through a temporary staging table and
``INSERT ... SELECT``, so Postgres applies the same casts an INSERT would (for
example float 1.0 into a bigint column). If the table is missing, it is
created as ``to_sql`` append would.
"""

from __future__ import annotations

import csv
import io
import logging
import re
import time

import pandas as pd
from pandas.io.sql import SQLDatabase, SQLTable
from sqlalchemy import text
from sqlalchemy.engine import Connection, Engine

logger = logging.getLogger("db_write")

# Marker for NULL in the CSV sent to COPY. Using a marker (not the empty
# string) keeps empty strings as '' and missing values as NULL, like to_sql.
_NULL = r"\N"
_STAGE = "_db_write_stage"

# Existing column types that can take the type to_sql would create, without
# changing the stored values. Anything else means the table is recreated.
_COMPATIBLE = {
    "double precision": {"double precision"},
    "real": {"real", "double precision"},
    "bigint": {"bigint"},
    "integer": {"integer", "bigint"},
    "smallint": {"smallint", "integer", "bigint"},
    "text": {"text", "character varying"},
    "boolean": {"boolean"},
    "date": {"date"},
    "timestamp with time zone": {"timestamp with time zone"},
    "timestamp without time zone": {"timestamp without time zone"},
    "time without time zone": {"time without time zone"},
    "time with time zone": {"time with time zone"},
}

_TYPE_ALIASES = {"float": "double precision", "float(53)": "double precision", "float(24)": "real"}

_LOCK_TIMEOUT_RE = re.compile(r"^\d+(ms|s|min)?$")


def _quote_ident(name: str) -> str:
    return '"' + str(name).replace('"', '""') + '"'


def _desired_columns(conn: Connection, df: pd.DataFrame, table: str) -> list:
    """SQLAlchemy columns exactly as to_sql would create them for the full df."""
    return list(SQLTable(table, SQLDatabase(conn), frame=df, index=False).table.columns)


def _pg_type_name(conn: Connection, column) -> str:
    type_name = column.type.compile(dialect=conn.dialect).lower()
    return _TYPE_ALIASES.get(type_name, type_name)


def _lock_timeout_and_columns(
    conn: Connection, table: str, lock_timeout: str
) -> list[tuple[str, str, str]] | None:
    """Set the transaction's lock_timeout and read the columns of ``table``.

    One round trip: set_config(..., true) is SET LOCAL. Returns (name, base
    type, full type) per column of ``table`` in the current schema, or None
    if it doesn't exist.
    """
    rows = conn.execute(
        text(
            """
            SELECT a.attname, format_type(a.atttypid, NULL), format_type(a.atttypid, a.atttypmod)
            FROM (SELECT set_config('lock_timeout', :lock_timeout, true)) AS s
            LEFT JOIN (
                pg_attribute a
                JOIN pg_class c ON c.oid = a.attrelid
                JOIN pg_namespace n ON n.oid = c.relnamespace
            ) ON n.nspname = current_schema()
              AND c.relname = :table
              AND c.relkind IN ('r', 'p')
              AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attnum
            """
        ),
        {"table": table, "lock_timeout": lock_timeout},
    ).fetchall()
    return [(r[0], r[1], r[2]) for r in rows if r[0] is not None] or None


def _columns_match(existing: list[tuple[str, str, str]], desired: list[tuple[str, str]]) -> bool:
    if [e[0] for e in existing] != [n for n, _ in desired]:
        return False
    return all(e[1] in _COMPATIBLE.get(want, {want}) for e, (_, want) in zip(existing, desired))


def _to_csv_buffer(df: pd.DataFrame) -> io.StringIO:
    buf = io.StringIO()
    df.to_csv(
        buf,
        index=False,
        header=False,
        na_rep=_NULL,
        quoting=csv.QUOTE_MINIMAL,
        lineterminator="\n",
    )
    buf.seek(0)
    return buf


def _copy(conn: Connection, table: str, df: pd.DataFrame, temporary: bool = False) -> None:
    driver = conn.dialect.driver
    if driver not in ("psycopg2", "pg8000"):
        # No COPY support wired up for this driver: batched INSERTs, same transaction.
        if temporary:
            raise NotImplementedError(f"write_table: keep_schema needs psycopg2 or pg8000, not {driver}")
        df.to_sql(table, conn, if_exists="append", index=False, method="multi", chunksize=1000)
        return
    column_list = ", ".join(_quote_ident(c) for c in df.columns)
    copy_sql = (
        f"COPY {_quote_ident(table)} ({column_list}) FROM STDIN "
        f"WITH (FORMAT csv, NULL '{_NULL}')"
    )
    buf = _to_csv_buffer(df)
    cursor = conn.connection.cursor()
    try:
        if driver == "psycopg2":
            cursor.copy_expert(copy_sql, buf)
        else:
            cursor.execute(copy_sql, stream=buf)
    finally:
        cursor.close()


def _lock_and_delete(conn: Connection, target: str) -> None:
    """Delete all rows, holding off other writers until commit.

    Two concurrent DELETE + COPY writers would otherwise both keep their rows
    (READ COMMITTED: the second DELETE can't see the first one's new rows).
    SHARE ROW EXCLUSIVE conflicts with itself and with other writers, not with
    plain readers (ACCESS SHARE). lock_timeout bounds the wait.
    """
    conn.exec_driver_sql(f"LOCK TABLE {target} IN SHARE ROW EXCLUSIVE MODE")
    conn.exec_driver_sql(f"DELETE FROM {target}")


def _same_type(have: str | None, want: str) -> bool:
    """True if COPY straight into a column of type ``have`` stores what an INSERT of ``want`` would."""
    return have == want or (want == "text" and have in ("text", "character varying"))


def _copy_and_cast(conn, target: str, existing, desired, df: pd.DataFrame) -> None:
    """COPY into a staging table, then INSERT ... SELECT so Postgres applies
    the same casts as an INSERT of the df's types would (e.g. float -> bigint)."""
    full_types = {e[0]: e[2] for e in existing}
    # Text goes straight into the target's type, as an untyped INSERT literal would.
    stage_cols = ", ".join(
        f"{_quote_ident(name)} "
        + (full_types[name] if want == "text" and name in full_types else want)
        for name, want in desired
    )
    conn.exec_driver_sql(f"CREATE TEMP TABLE {_STAGE} ({stage_cols}) ON COMMIT DROP")
    _copy(conn, _STAGE, df, temporary=True)
    column_list = ", ".join(_quote_ident(c) for c in df.columns)
    conn.exec_driver_sql(f"INSERT INTO {target} ({column_list}) SELECT {column_list} FROM {_STAGE}")


def _pgcode(exc: BaseException) -> str | None:
    for err in (exc, getattr(exc, "orig", None)):
        if err is None:
            continue
        if getattr(err, "pgcode", None):  # psycopg2
            return err.pgcode
        if err.args and isinstance(err.args[0], dict):  # pg8000
            return err.args[0].get("C")
    return None


def write_table(
    df: pd.DataFrame | pd.Series,
    table: str,
    engine: Engine,
    lock_timeout: str = "15s",
    keep_schema: bool = False,
) -> int:
    """Replace all rows of ``table`` with ``df`` in one transaction.

    keep_schema=False: same result as ``df.to_sql(table, engine, if_exists="replace", index=False)``.
    keep_schema=True: same result as TRUNCATE + ``df.to_sql(table, engine, if_exists="append", index=False)``.
    Returns the number of rows written. If a lock can't be taken within
    ``lock_timeout``, logs one line and raises; nothing is changed.
    """
    if isinstance(df, pd.Series):  # to_sql accepts a Series too
        df = df.to_frame()
    if not _LOCK_TIMEOUT_RE.match(lock_timeout):
        raise ValueError(f"bad lock_timeout: {lock_timeout!r}")

    started = time.monotonic()
    database = engine.url.database
    target = _quote_ident(table)
    try:
        with engine.begin() as conn:
            existing = _lock_timeout_and_columns(conn, table, lock_timeout)
            columns = _desired_columns(conn, df, table)
            desired = [(c.name, _pg_type_name(conn, c)) for c in columns]

            if existing is None or (not keep_schema and not _columns_match(existing, desired)):
                mode = "create+copy" if existing is None else "recreate+copy"
                # Types come from the full df: an empty frame would lose the
                # inference for object columns holding dates or datetimes.
                df.head(0).to_sql(
                    table, conn, if_exists="replace", index=False,
                    dtype={c.name: c.type for c in columns},
                )
                if len(df):
                    _copy(conn, table, df)
            elif not keep_schema:
                mode = "delete+copy"
                _lock_and_delete(conn, target)
                if len(df):
                    _copy(conn, table, df)
            else:
                _lock_and_delete(conn, target)
                target_types = {e[0]: e[1] for e in existing}
                if all(_same_type(target_types.get(name), want) for name, want in desired):
                    mode = "delete+copy"
                    if len(df):
                        _copy(conn, table, df)
                else:
                    mode = "delete+copy+insert"
                    if len(df):
                        _copy_and_cast(conn, target, existing, desired, df)
    except Exception as exc:
        elapsed = time.monotonic() - started
        if _pgcode(exc) == "55P03":  # lock_not_available
            logger.error(
                "write_table %s.%s: lock not acquired within %s (%.1fs); another "
                "session holds a conflicting lock. Nothing was changed.",
                database, table, lock_timeout, elapsed,
            )
        else:
            logger.error("write_table %s.%s failed after %.1fs: %s", database, table, elapsed, exc)
        raise

    elapsed = time.monotonic() - started
    logger.info("write_table %s.%s: %d rows in %.2fs (%s)", database, table, len(df), elapsed, mode)
    return len(df)


def replace_rows(df: pd.DataFrame, table: str, engine: Engine) -> None:
    """Put ``df`` into a history table, replacing only the rows it holds, in one transaction.

    Rows are matched on (slug, timestamp). A coin whose newest row is old must not cost the other
    coins that whole day: until 2026-12 this deleted by timestamp alone, which left 15 Oct 2026
    with one coin in cp_backtest.
    """
    with engine.begin() as conn:
        for ts, rows in df.groupby("timestamp"):
            conn.execute(
                text(f'DELETE FROM {_quote_ident(table)} WHERE "timestamp" = :ts AND slug = ANY(:slugs)'),
                {"ts": ts.to_pydatetime(), "slugs": rows["slug"].tolist()},
            )
        df.to_sql(table, con=conn, if_exists="append", index=False, method="multi", chunksize=200)

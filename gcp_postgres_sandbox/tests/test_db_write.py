"""Tests for gcp_postgres_sandbox/technical_analysis/db_write.py against a real Postgres.

Run against a throwaway Postgres you own, never production:

    TEST_DATABASE_URL=postgresql://postgres@127.0.0.1:5432/postgres python -m pytest -k db_write -v

Each test runs with psycopg2 and with pg8000 (skipped if not installed). The tests create and
drop their own tables (prefixed ``dbw_test_``). Without TEST_DATABASE_URL
they are skipped.
"""

import datetime as dt
import os
import sys
import threading
import time
from pathlib import Path

import numpy as np
import pandas as pd
import pytest
from sqlalchemy import create_engine, text
from sqlalchemy.engine import make_url
from sqlalchemy.exc import DBAPIError

_root = Path(__file__).resolve().parents[1]
for _path in (_root / "gcp_postgres_sandbox" / "technical_analysis", _root / "technical_analysis"):
    if _path.is_dir():
        sys.path.insert(0, str(_path))
from db_write import replace_rows, write_table  # noqa: E402

DB_URL = os.getenv("TEST_DATABASE_URL")
pytestmark = pytest.mark.skipif(not DB_URL, reason="TEST_DATABASE_URL not set")


def url_for(driver):
    return make_url(DB_URL).set(drivername=f"postgresql+{driver}")


@pytest.fixture(params=["psycopg2", "pg8000"])
def engine(request):
    pytest.importorskip(request.param)
    eng = create_engine(url_for(request.param))
    yield eng
    with eng.begin() as conn:
        for (name,) in conn.execute(text(
            "SELECT tablename FROM pg_tables WHERE schemaname = current_schema() "
            "AND tablename ILIKE 'dbw_test_%'"
        )):
            conn.exec_driver_sql(f'DROP TABLE IF EXISTS "{name}"')
    eng.dispose()


def column_types(engine, table):
    with engine.connect() as conn:
        return conn.execute(text(
            "SELECT a.attname, format_type(a.atttypid, a.atttypmod) FROM pg_attribute a "
            "JOIN pg_class c ON c.oid = a.attrelid "
            "WHERE c.relname = :t AND c.relnamespace = current_schema()::regnamespace "
            "AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum"
        ), {"t": table}).fetchall()


def read(engine, table):
    return pd.read_sql(f'SELECT * FROM "{table}"', engine)


def tricky_frame(n=50):
    rng = np.random.default_rng(7)
    ts = pd.date_range("2026-12-25 00:00", periods=n, freq="h", tz="UTC")
    df = pd.DataFrame({
        "slug": [f"coin-{i}" for i in range(n)],
        "Name With Caps": ['quote "x", comma' if i % 7 == 0 else f"Coin {i}" for i in range(n)],
        "timestamp": ts,
        "naive_ts": ts.tz_localize(None) + pd.Timedelta(microseconds=123456),
        "day": [dt.date(2026, 12, 1) + dt.timedelta(days=i % 20) for i in range(n)],
        "close": rng.normal(100, 30, n) * 1e-3 + 1 / 3,
        "m_pct_1d": rng.normal(0, 1, n),
        "volume": rng.integers(0, 2**53, n),
        "flag": rng.integers(0, 2, n).astype(bool),
        "rank": pd.array([i if i % 5 else None for i in range(n)], dtype="Int64"),
        "note": [None if i % 3 == 0 else ("" if i % 3 == 1 else "line1\nline2 ü") for i in range(n)],
    })
    df.loc[::4, "close"] = np.nan
    df.loc[1, "m_pct_1d"] = np.inf
    df.loc[2, "m_pct_1d"] = -np.inf
    df.loc[3, "timestamp"] = pd.NaT
    return df


def test_same_result_as_to_sql_replace(engine):
    df = tricky_frame()
    df.to_sql("dbw_test_old", engine, if_exists="replace", index=False)
    assert write_table(df, "dbw_test_New", engine) == len(df)

    assert [t for _, t in column_types(engine, "dbw_test_old")] == \
        [t for _, t in column_types(engine, "dbw_test_New")]
    old, new = read(engine, "dbw_test_old"), read(engine, "dbw_test_New")
    pd.testing.assert_frame_equal(old, new, check_exact=True)

    # And the values match what went in.
    assert new["close"].isna().sum() == df["close"].isna().sum()
    assert new.loc[1, "m_pct_1d"] == np.inf and new.loc[2, "m_pct_1d"] == -np.inf
    assert pd.isna(new.loc[3, "timestamp"])
    assert new.loc[0, "timestamp"] == df.loc[0, "timestamp"]
    assert new.loc[0, "naive_ts"] == df.loc[0, "naive_ts"]
    assert list(new["note"][:3]) == [None, "", "line1\nline2 ü"]
    assert new["volume"].tolist() == df["volume"].tolist()
    np.testing.assert_array_equal(new["close"].to_numpy(), df["close"].to_numpy())


def test_rewrite_keeps_table_grants_and_indexes(engine):
    write_table(tricky_frame(30), "dbw_test_keep", engine)
    with engine.begin() as conn:
        conn.exec_driver_sql('CREATE INDEX dbw_test_keep_slug ON "dbw_test_keep" (slug)')
        conn.exec_driver_sql('GRANT SELECT ON "dbw_test_keep" TO PUBLIC')
        oid_before = conn.exec_driver_sql("SELECT 'dbw_test_keep'::regclass::oid").scalar()

    df2 = tricky_frame(40)
    write_table(df2, "dbw_test_keep", engine)

    with engine.connect() as conn:
        assert conn.exec_driver_sql("SELECT 'dbw_test_keep'::regclass::oid").scalar() == oid_before
        assert conn.exec_driver_sql("SELECT to_regclass('dbw_test_keep_slug')").scalar() is not None
        assert conn.exec_driver_sql(
            "SELECT has_table_privilege('public', 'dbw_test_keep', 'SELECT')"
        ).scalar()
    assert len(read(engine, "dbw_test_keep")) == 40


def test_changed_columns_recreate_table(engine):
    write_table(tricky_frame(10), "dbw_test_cols", engine)

    df2 = pd.DataFrame({"slug": ["a", "b"], "new_col": [1.5, None]})
    write_table(df2, "dbw_test_cols", engine)
    assert [c for c, _ in column_types(engine, "dbw_test_cols")] == ["slug", "new_col"]
    pd.testing.assert_frame_equal(read(engine, "dbw_test_cols"), df2)

    # A type change on the same column name also recreates (float -> text).
    df3 = pd.DataFrame({"slug": ["a"], "new_col": ["now text"]})
    write_table(df3, "dbw_test_cols", engine)
    assert column_types(engine, "dbw_test_cols")[1][1] == "text"
    pd.testing.assert_frame_equal(read(engine, "dbw_test_cols"), df3)


def test_series_is_written_like_to_sql(engine):
    s = pd.Series([1.5, None, 3.0], name="close")
    s.to_sql("dbw_test_s_old", engine, if_exists="replace", index=False)
    write_table(s, "dbw_test_s_new", engine)
    pd.testing.assert_frame_equal(read(engine, "dbw_test_s_old"), read(engine, "dbw_test_s_new"))


def test_empty_frame_empties_table_but_keeps_it(engine):
    df = tricky_frame(5)
    write_table(df, "dbw_test_empty", engine)
    write_table(df.head(0), "dbw_test_empty", engine)
    assert len(read(engine, "dbw_test_empty")) == 0
    assert len(column_types(engine, "dbw_test_empty")) == df.shape[1]


def _hold_lock(engine, sql, ready, release):
    with engine.connect() as conn:
        conn.exec_driver_sql("BEGIN")
        conn.exec_driver_sql(sql)
        ready.set()
        release.wait(30)
        conn.exec_driver_sql("ROLLBACK")


def _with_lock_held(engine, sql):
    ready, release = threading.Event(), threading.Event()
    t = threading.Thread(target=_hold_lock, args=(engine, sql, ready, release), daemon=True)
    t.start()
    assert ready.wait(10)
    return release, t


@pytest.mark.parametrize("keep", [False, True])
def test_open_reader_does_not_block_write(engine, keep):
    """An idle-in-transaction reader (the API / leaked connection case) used to
    block DROP TABLE forever. DELETE + COPY does not need that lock."""
    df = tricky_frame(20)
    write_table(df, "dbw_test_reader", engine)
    release, t = _with_lock_held(engine, 'SELECT count(*) FROM "dbw_test_reader"')
    try:
        started = time.monotonic()
        write_table(tricky_frame(25), "dbw_test_reader", engine, lock_timeout="2s", keep_schema=keep)
        assert time.monotonic() - started < 2

        # The old method waits on the same reader (here cut off by a lock_timeout).
        old_engine = create_engine(engine.url)
        event_sql = "SET lock_timeout = 1000"
        from sqlalchemy import event

        @event.listens_for(old_engine, "connect")
        def set_timeout(dbapi_conn, _record):
            cur = dbapi_conn.cursor()
            cur.execute(event_sql)
            cur.close()
            dbapi_conn.commit()

        # pg8000 reports the lock timeout as "in failed transaction block".
        with pytest.raises(DBAPIError, match="lock timeout|failed transaction"):
            df.to_sql("dbw_test_reader", old_engine, if_exists="replace", index=False)
        old_engine.dispose()
    finally:
        release.set()
        t.join()
    assert len(read(engine, "dbw_test_reader")) == 25


@pytest.mark.parametrize(
    "case", ["conflicting_lock", "conflicting_lock_keep_schema", "schema_change_with_reader"]
)
def test_blocked_write_fails_fast_and_changes_nothing(engine, case):
    df = tricky_frame(20)
    keep = False
    write_table(df, "dbw_test_block", engine)
    if case == "conflicting_lock":
        lock_sql, new_df = 'LOCK TABLE "dbw_test_block" IN SHARE MODE', tricky_frame(30)
    elif case == "conflicting_lock_keep_schema":
        lock_sql, new_df = 'LOCK TABLE "dbw_test_block" IN SHARE MODE', tricky_frame(30)
        keep = True
    else:
        lock_sql, new_df = 'SELECT 1 FROM "dbw_test_block" LIMIT 1', pd.DataFrame({"x": [1]})

    release, t = _with_lock_held(engine, lock_sql)
    try:
        started = time.monotonic()
        with pytest.raises(DBAPIError, match="lock timeout"):
            write_table(new_df, "dbw_test_block", engine, lock_timeout="1s", keep_schema=keep)
        assert time.monotonic() - started < 5
    finally:
        release.set()
        t.join()
    assert len(read(engine, "dbw_test_block")) == 20
    assert column_types(engine, "dbw_test_block")[0][0] == "slug"


@pytest.mark.parametrize("keep", [False, True])
def test_concurrent_reader_never_sees_empty_or_missing_table(engine, keep):
    n_old, n_new = 200_000, 200_001
    big = pd.DataFrame({"slug": np.arange(n_new).astype(str), "v": np.random.default_rng(1).random(n_new)})
    write_table(big.head(n_old), "dbw_test_live", engine)

    seen, errors, stop = set(), [], threading.Event()

    def reader():
        with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as conn:
            while not stop.is_set():
                try:
                    seen.add(conn.exec_driver_sql('SELECT count(*) FROM "dbw_test_live"').scalar())
                except Exception as exc:  # table missing would land here
                    errors.append(exc)

    t = threading.Thread(target=reader, daemon=True)
    t.start()
    time.sleep(0.2)
    write_table(big, "dbw_test_live", engine, keep_schema=keep)
    time.sleep(0.2)
    stop.set()
    t.join()

    assert not errors
    assert seen <= {n_old, n_new}
    assert n_new in seen


@pytest.mark.parametrize("keep", [False, True])
def test_concurrent_writers_leave_one_set_of_rows(engine, keep):
    """Two writers at once: the second waits for the first, then replaces it.
    Without the writer lock both row sets survived (300k + 300k = 600k)."""
    n = 150_000
    rng = np.random.default_rng(5)
    frames = [pd.DataFrame({"slug": np.arange(n).astype(str), "v": rng.random(n), "w": float(k)}) for k in (1, 2)]
    write_table(frames[0].head(10), "dbw_test_race", engine, keep_schema=keep)

    errors, reader_waits, stop = [], [], threading.Event()

    def writer(df):
        try:
            write_table(df, "dbw_test_race", engine, lock_timeout="30s", keep_schema=keep)
        except Exception as exc:
            errors.append(exc)

    def reader():
        with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as conn:
            while not stop.is_set():
                started = time.monotonic()
                conn.exec_driver_sql('SELECT count(*) FROM "dbw_test_race"').scalar()
                reader_waits.append(time.monotonic() - started)

    r = threading.Thread(target=reader, daemon=True)
    r.start()
    writers = [threading.Thread(target=writer, args=(df,)) for df in frames]
    for t in writers:
        t.start()
    for t in writers:
        t.join()
    stop.set()
    r.join()

    assert not errors
    result = read(engine, "dbw_test_race")
    assert len(result) == n
    assert result["w"].nunique() == 1  # all rows from one writer
    assert max(reader_waits) < 1.0  # the writer lock never blocks plain readers


def test_second_writer_fails_within_lock_timeout(engine):
    write_table(tricky_frame(10), "dbw_test_wlock", engine)
    release, t = _with_lock_held(engine, 'LOCK TABLE "dbw_test_wlock" IN SHARE ROW EXCLUSIVE MODE')
    try:
        started = time.monotonic()
        with pytest.raises(DBAPIError, match="lock timeout|failed transaction"):
            write_table(tricky_frame(20), "dbw_test_wlock", engine, lock_timeout="1s")
        assert time.monotonic() - started < 5
    finally:
        release.set()
        t.join()
    assert len(read(engine, "dbw_test_wlock")) == 10


# ---- keep_schema=True: the TRUNCATE + to_sql(append) pattern -----------------

KEEP_DDL = """
CREATE TABLE "{name}" (
    id bigint,
    slug text NOT NULL,
    "timestamp" timestamptz NOT NULL,
    m_val double precision,
    m_bin bigint,
    "Mixed Case" double precision,
    note varchar(40),
    day date,
    extra_col text DEFAULT 'kept',
    PRIMARY KEY (slug, "timestamp")
)"""


def keep_frame(n=30):
    ts = pd.Timestamp("2026-12-25", tz="UTC")
    return pd.DataFrame({
        "id": np.arange(n),
        "slug": [f"coin-{i}" for i in range(n)],
        "timestamp": ts,
        "m_val": [np.nan if i % 6 == 0 else i / 7 for i in range(n)],
        "m_bin": [np.nan if i % 5 == 0 else [1.0, -1.0, 0.0, 2.6][i % 4] for i in range(n)],
        "Mixed Case": np.linspace(-1, 1, n),
        "note": [None if i % 3 == 0 else ("" if i % 3 == 1 else 'a "b", c') for i in range(n)],
        "day": [dt.date(2026, 12, 1) + dt.timedelta(days=i % 9) for i in range(n)],
    })


def truncate_and_append(df, table, engine):
    """The pattern the daily scripts used before write_table."""
    with engine.connect() as conn:
        conn.execute(text(f'TRUNCATE TABLE "{table}"'))
        conn.commit()
    df.to_sql(table, con=engine, if_exists="append", index=False, method="multi", chunksize=200)


def test_keep_schema_same_result_as_truncate_and_append(engine):
    with engine.begin() as conn:
        conn.exec_driver_sql(KEEP_DDL.format(name="dbw_test_k_old"))
        conn.exec_driver_sql(KEEP_DDL.format(name="dbw_test_k_new"))
    types_before = column_types(engine, "dbw_test_k_new")
    for df in (keep_frame(30), keep_frame(45)):  # second pass replaces the first
        truncate_and_append(df, "dbw_test_k_old", engine)
        write_table(df, "dbw_test_k_new", engine, keep_schema=True)

    assert column_types(engine, "dbw_test_k_new") == types_before
    old = read(engine, "dbw_test_k_old").sort_values("slug", ignore_index=True)
    new = read(engine, "dbw_test_k_new").sort_values("slug", ignore_index=True)
    pd.testing.assert_frame_equal(old, new, check_exact=True)
    assert len(new) == 45
    assert set(new["extra_col"]) == {"kept"}
    assert new.loc[new.slug == "coin-3", "m_bin"].item() == 3  # 2.6 rounded, as INSERT does


def test_keep_schema_bad_rows_roll_back_and_keep_old_rows(engine):
    with engine.begin() as conn:
        conn.exec_driver_sql(KEEP_DDL.format(name="dbw_test_k_bad"))
    write_table(keep_frame(10), "dbw_test_k_bad", engine, keep_schema=True)

    dup = pd.concat([keep_frame(5), keep_frame(5)])  # violates the primary key
    with pytest.raises(Exception, match="duplicate key|unique"):
        write_table(dup, "dbw_test_k_bad", engine, keep_schema=True)
    unknown = keep_frame(5).assign(not_a_column=1.0)
    with pytest.raises(Exception, match="not_a_column"):
        write_table(unknown, "dbw_test_k_bad", engine, keep_schema=True)

    assert len(read(engine, "dbw_test_k_bad")) == 10  # TRUNCATE + append left it empty here


def test_keep_schema_missing_table_is_created_like_append(engine):
    df = keep_frame(8)
    df.to_sql("dbw_test_k_made_old", engine, if_exists="append", index=False)
    write_table(df, "dbw_test_k_made_new", engine, keep_schema=True)
    assert [t for _, t in column_types(engine, "dbw_test_k_made_old")] == \
        [t for _, t in column_types(engine, "dbw_test_k_made_new")]
    pd.testing.assert_frame_equal(read(engine, "dbw_test_k_made_old"), read(engine, "dbw_test_k_made_new"))


def history(engine, *rows):
    frame = pd.DataFrame(rows, columns=["slug", "timestamp", "v"])
    frame["timestamp"] = pd.to_datetime(frame["timestamp"], utc=True)
    return frame


def stored(engine):
    with engine.connect() as conn:
        return sorted(map(tuple, conn.execute(text(
            "SELECT slug, extract(day FROM timestamp AT TIME ZONE 'UTC')::int, v FROM dbw_test_hist"
        ))))


def seed(engine):
    with engine.begin() as conn:
        conn.execute(text("CREATE TABLE dbw_test_hist (slug text, timestamp timestamptz, v int NOT NULL)"))
    replace_rows(history(engine, ("a", "2026-10-15", 1), ("b", "2026-10-15", 1)), "dbw_test_hist", engine)


def test_a_coin_that_lags_does_not_erase_the_day_for_others(engine):
    seed(engine)
    replace_rows(history(engine, ("a", "2026-10-16", 2), ("b", "2026-10-15", 9)), "dbw_test_hist", engine)
    assert stored(engine) == [("a", 15, 1), ("a", 16, 2), ("b", 15, 9)]


def test_a_failed_insert_keeps_the_stored_rows_and_shows_the_real_error(engine):
    seed(engine)
    bad = history(engine, ("a", "2026-10-15", 5), ("b", "2026-10-15", None))
    with pytest.raises(DBAPIError, match="null value"):
        replace_rows(bad, "dbw_test_hist", engine)
    assert stored(engine) == [("a", 15, 1), ("b", 15, 1)]

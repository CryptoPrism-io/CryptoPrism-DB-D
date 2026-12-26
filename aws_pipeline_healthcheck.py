#!/usr/bin/env python3
"""
AWS pipeline health check for CryptoPrism-DB-D.

Purpose: detect, from the SAME context the pipeline runs in (a GitHub Actions
runner), whether an AWS-side change has broken the data pipeline -- e.g. an RDS
security-group lockdown, a rotated DB password, or a changed RDS endpoint.

Why this exists: the old env_test exited 0 even when the DB was unreachable, so a
broken pipeline still showed a green check. This script exits NON-ZERO on any real
failure, so CI goes red and we catch breakage here instead of in production.

Run it as the FIRST job in the daily chain (or on demand after any AWS change).

Reads the same env vars the workflows already provide:
    DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, DB_NAME
Optional:
    DB_SSLMODE                 (default: require)
    HEALTHCHECK_MAX_AGE_DAYS   (default: 2)  max allowed staleness for daily tables
    DB_NAME_BT                 also check the daily history tables in this database
    HEALTHCHECK_SKIP_FRESHNESS (set to "1" to only test connectivity/auth)

Exit codes: 0 = healthy, 1 = a check failed.
"""
import os
import sys
import socket
from datetime import datetime, date, timedelta, timezone


def fail(msg: str) -> "None":
    # GitHub Actions error annotation + plain line, then hard fail.
    print(f"::error::[healthcheck] {msg}")
    print(f"\nHEALTHCHECK FAILED: {msg}")
    sys.exit(1)


def ok(msg: str) -> None:
    print(f"[healthcheck] OK   - {msg}")


def to_utc(v):
    """Normalise a date / datetime / date-string to an aware UTC datetime, else None.

    Some columns (e.g. crypto_listings_latest_1000.last_updated) are stored as text,
    so handle strings by parsing the leading 'YYYY-MM-DD[ HH:MM:SS]' portion.
    """
    if isinstance(v, datetime):
        return v if v.tzinfo else v.replace(tzinfo=timezone.utc)
    if isinstance(v, date):
        return datetime(v.year, v.month, v.day, tzinfo=timezone.utc)
    if isinstance(v, str):
        s = v.strip().replace("T", " ")
        for fmt in ("%Y-%m-%d %H:%M:%S", "%Y-%m-%d"):
            try:
                return datetime.strptime(s[: len(fmt) + 2], fmt).replace(tzinfo=timezone.utc)
            except ValueError:
                continue
        try:
            return datetime.strptime(s[:10], "%Y-%m-%d").replace(tzinfo=timezone.utc)
        except ValueError:
            return None
    return None


def step(msg: str) -> None:
    print(f"[healthcheck] .... - {msg}")


# The daily history tables in cp_backtest. A day lost here stays lost until somebody replays it.
HISTORY_TABLES = [
    "FE_MOMENTUM", "FE_MOMENTUM_SIGNALS", "FE_OSCILLATOR", "FE_OSCILLATORS_SIGNALS", "FE_TVV",
    "FE_TVV_SIGNALS", "FE_RATIOS", "FE_RATIOS_SIGNALS", "FE_METRICS", "FE_METRICS_SIGNAL",
    "FE_PCT_CHANGE", "FE_DMV_ALL", "FE_DMV_SCORES", "FE_CANDLESTICK_SIGNALS", "FE_DOW_PATTERNS",
    "FE_PRICE_LEVELS",
]
HISTORY_DAYS = 7
MIN_COINS = 900


def thin_days(counts: dict, today: date) -> list:
    """(day, coins) for each recent day with too few coins. Yesterday may still be on its way."""
    days = [today - timedelta(days=n) for n in range(HISTORY_DAYS + 1, 1, -1)]
    return [(day, counts.get(day, 0)) for day in days if counts.get(day, 0) < MIN_COINS]


def day_counts(cur, table: str, today: date) -> dict:
    cur.execute(
        f"""SELECT ("timestamp" AT TIME ZONE 'UTC')::date, count(DISTINCT slug) FROM "{table}"
            WHERE "timestamp" >= %s AND "timestamp" < %s GROUP BY 1""",
        (datetime.combine(today - timedelta(days=HISTORY_DAYS + 1), datetime.min.time(), timezone.utc),
         datetime.combine(today, datetime.min.time(), timezone.utc)),
    )
    return dict(cur.fetchall())


def history_problems(cur, tables: list, today: date) -> list:
    problems = []
    for table in tables:
        try:
            thin = thin_days(day_counts(cur, table, today), today)
        except Exception as e:  # noqa: BLE001
            cur.connection.rollback()
            problems.append(f"{table}: could not count its days ({e})")
            continue
        if thin:
            problems.append(f"{table}: too few coins on " + ", ".join(f"{d} ({n})" for d, n in thin))
        else:
            ok(f"{table} has every one of the last {HISTORY_DAYS} finished days")
    return problems


def main() -> None:
    # ---- 1. Config present --------------------------------------------------
    required = ["DB_HOST", "DB_PORT", "DB_USER", "DB_PASSWORD", "DB_NAME"]
    missing = [k for k in required if not os.getenv(k)]
    if missing:
        fail(f"missing required env vars: {', '.join(missing)}")

    host = os.environ["DB_HOST"]
    port = int(os.environ["DB_PORT"])
    user = os.environ["DB_USER"]
    dbname = os.environ["DB_NAME"]
    sslmode = os.getenv("DB_SSLMODE", "require")
    max_age = int(os.getenv("HEALTHCHECK_MAX_AGE_DAYS", "2"))

    print(f"[healthcheck] target {user}@{host}:{port}/{dbname} sslmode={sslmode}")

    # ---- 2. TCP reachability (catches SG / network changes, with a clear hint)
    step(f"TCP connect to {host}:{port}")
    try:
        with socket.create_connection((host, port), timeout=15):
            ok("port reachable")
    except OSError as e:
        fail(
            f"cannot reach {host}:{port} ({e}). "
            "This is almost always an RDS security-group / network change "
            "blocking this runner's IP. If on a GitHub-hosted runner, the runner's "
            "egress IP must be allowed into the RDS SG (or run on the self-hosted runner)."
        )

    # ---- 3. Auth + live query (catches rotated password / perms) -------------
    try:
        import psycopg2
    except ImportError:
        fail("psycopg2 not installed (pip install psycopg2-binary)")

    try:
        conn = psycopg2.connect(
            host=host, port=port, user=user, password=os.environ["DB_PASSWORD"],
            dbname=dbname, sslmode=sslmode, connect_timeout=20,
        )
    except Exception as e:  # noqa: BLE001 - report any driver error verbatim
        fail(f"DB connect/auth failed: {e}")

    cur = conn.cursor()
    cur.execute("SELECT 1")
    cur.fetchone()
    ok("DB connect + auth + query")

    if os.getenv("HEALTHCHECK_SKIP_FRESHNESS") == "1":
        print("\n[healthcheck] connectivity/auth healthy (freshness skipped).")
        conn.close()
        sys.exit(0)

    # ---- 4. Data freshness (catches silent write failures) ------------------
    # Only DB-D-owned tables that MUST update daily. (onchain/news are out of scope.)
    checks = [
        ("crypto_listings_latest_1000", "last_updated"),
        ("1K_coins_ohlcv", "timestamp"),
        # DMV outputs the API reads. These froze for 4 days (2026-11-19..22) while
        # the checks above stayed green, so they are checked too.
        ("FE_DMV_ALL", "timestamp"),
        ("FE_DMV_SCORES", "timestamp"),
        ("ML_SIGNALS_V2", "timestamp"),
    ]
    now = datetime.now(timezone.utc)
    problems = []
    for table, col in checks:
        try:
            cur.execute(f'SELECT max("{col}") FROM "{table}"')
            mx = cur.fetchone()[0]
        except Exception as e:  # noqa: BLE001
            conn.rollback()
            problems.append(f"{table}: could not query ({e})")
            continue
        if mx is None:
            problems.append(f"{table}: table is empty")
            continue
        # Normalise to an aware datetime for age math (handles text date columns).
        mxt = to_utc(mx)
        if mxt is None:
            problems.append(f"{table}: could not parse max({col})={mx!r} ({type(mx).__name__})")
            continue
        age_days = (now - mxt).total_seconds() / 86400
        if age_days > max_age:
            problems.append(f"{table}: stale - newest {col}={mx} ({age_days:.1f} days old, limit {max_age})")
        else:
            ok(f"{table} fresh (newest {col}={mx}, {age_days:.1f} days old)")

    # ---- 5. Whole days (catches a day that was half written, or erased later) -
    problems += history_problems(cur, ["1K_coins_ohlcv"], now.date())
    conn.close()

    backtest = os.getenv("DB_NAME_BT")
    if backtest:
        try:
            conn = psycopg2.connect(
                host=host, port=port, user=user, password=os.environ["DB_PASSWORD"],
                dbname=backtest, sslmode=sslmode, connect_timeout=20,
            )
        except Exception as e:  # noqa: BLE001
            fail(f"{backtest} connect failed: {e}")
        problems += history_problems(conn.cursor(), HISTORY_TABLES, now.date())
        conn.close()

    if problems:
        fail("data problems:\n  - " + "\n  - ".join(problems))

    print("\n[healthcheck] ALL CHECKS PASSED - AWS path and pipeline are healthy.")
    sys.exit(0)


if __name__ == "__main__":
    main()

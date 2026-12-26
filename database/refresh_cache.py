"""Refill the stored views of dbcp. DMV.yml runs this once the day's indicators are written."""

import os

import psycopg2

with psycopg2.connect(
    host=os.environ["DB_HOST"],
    port=os.environ.get("DB_PORT") or "5432",
    dbname=os.environ["DB_NAME"],
    user=os.environ["DB_USER"],
    password=os.environ["DB_PASSWORD"],
    application_name="refresh-cache",
    options="-c statement_timeout=300000 -c lock_timeout=30000",
) as con, con.cursor() as cur:
    cur.execute("SELECT view_name, seconds FROM ops.refresh_cache()")
    for name, seconds in cur.fetchall():
        print(f"{name}: {seconds:.1f} s")

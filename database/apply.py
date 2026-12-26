"""Create the saved indexes and views of one database. Safe to run again.

    python database/apply.py dbcp                  # list what would run
    python database/apply.py dbcp --write          # indexes, then views
    python database/apply.py dbcp --write --only views

Connects with DATABASE_URL, replacing its database name with the one given.
"""

import argparse
import asyncio
import os
import re
from pathlib import Path

import asyncpg

ROOT = Path(__file__).resolve().parent
INDEX_NAME = re.compile(r"CREATE INDEX CONCURRENTLY IF NOT EXISTS (\w+) ON", re.I)


def url_for(database: str) -> str:
    url = re.sub(r"\+\w+://", "://", os.environ["DATABASE_URL"])
    url = re.sub(r"[?&]ssl(mode)?=[^&]*", "", url)
    return re.sub(r"/[^/?]*(\?|$)", rf"/{database}\1", url)


def index_statements(sql: str) -> list[str]:
    code = "\n".join(line for line in sql.splitlines() if not line.lstrip().startswith("--"))
    statements = [part.strip() for part in code.split(";") if part.strip()]
    for statement in statements:
        if not INDEX_NAME.match(statement):
            raise ValueError(f"not a named concurrent index: {statement[:80]}")
    return statements


def view_files(database: str) -> list[Path]:
    return sorted((ROOT / database / "views").glob("*.sql"))


async def build_index(con: asyncpg.Connection, statement: str) -> str:
    name = INDEX_NAME.match(statement)[1]
    valid = await con.fetchval(
        "SELECT indisvalid FROM pg_index WHERE indexrelid = to_regclass($1)", f"public.{name}"
    )
    if valid:
        return f"{name}: already there"
    if valid is False:
        # An interrupted concurrent build leaves an unusable index under this name.
        await con.execute(f'DROP INDEX CONCURRENTLY "{name}"')
    await con.execute(statement)
    size = await con.fetchval("SELECT pg_size_pretty(pg_relation_size(to_regclass($1)))", f"public.{name}")
    return f"{name}: built, {size}"


async def apply_views(con: asyncpg.Connection, database: str) -> str:
    """Every view file in one transaction, so a mistake in one leaves the old set in place."""
    async with con.transaction():
        await con.execute("SET LOCAL lock_timeout = '5s'")
        for path in view_files(database):
            await con.execute(path.read_text())
    return f"{database}: applied {len(view_files(database))} view files"


async def main(database: str, write: bool, only: str | None) -> None:
    indexes = index_statements((ROOT / database / "indexes.sql").read_text())
    if not write:
        print(*[INDEX_NAME.match(s)[1] for s in indexes], *view_files(database), sep="\n")
        return
    con = await asyncpg.connect(
        url_for(database),
        ssl=os.environ.get("DB_OBJECTS_SSL", "require"),
        server_settings={"application_name": "db-objects", "statement_timeout": "0"},
    )
    try:
        if only != "views":
            await con.execute("SET lock_timeout = '30s'")
            if database == "dbcp":
                await con.execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")
            for statement in indexes:
                print(await build_index(con, statement), flush=True)
        if only != "indexes":
            print(await apply_views(con, database), flush=True)
    finally:
        await con.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("database", choices=["dbcp", "cp_backtest"])
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--only", choices=["indexes", "views"])
    args = parser.parse_args()
    asyncio.run(main(args.database, args.write, args.only))

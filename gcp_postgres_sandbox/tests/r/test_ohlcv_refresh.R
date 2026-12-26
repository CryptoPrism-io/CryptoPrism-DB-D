#!/usr/bin/env Rscript
# Tests for gcp_postgres_sandbox/data_ingestion/ohlcv_refresh.R.
#
# Part 1 (pure functions) needs base R only.
# Part 2 runs the replace against a THROWAWAY Postgres when OHLCV_TEST_PG_HOST is
# set (CI starts a postgres service container with trust auth, so no password).
# It refuses any host other than localhost / 127.0.0.1, and reads only
# OHLCV_TEST_PG_* variables, never DB_*.
#
# Run from the repo root:  Rscript gcp_postgres_sandbox/tests/r/test_ohlcv_refresh.R

source(file.path("gcp_postgres_sandbox", "data_ingestion", "ohlcv_refresh.R"))

failures <- 0L
check <- function(name, ok) {
  if (isTRUE(ok)) {
    cat("ok   ", name, "\n")
  } else {
    cat("FAIL ", name, "\n")
    failures <<- failures + 1L
  }
}

ts <- function(day, time = "23:59:59.999") as.POSIXct(paste(day, time), tz = "UTC")

ohlcv <- function(slug, day, close = 1, time = "23:59:59.999") {
  data.frame(
    id = as.integer(match(slug, letters)), slug = slug, name = toupper(slug), symbol = toupper(slug),
    timestamp = ts(day, time), open = close, high = close, low = close, close = close,
    volume = 10, market_cap = 100, stringsAsFactors = FALSE
  )
}

# ---- Part 1: pure functions -------------------------------------------------

check("refresh days defaults to 3", ohlcv_refresh_days("") == 3L)
check("refresh days reads a value", ohlcv_refresh_days("5") == 5L)
check("refresh days rejects 0", inherits(try(ohlcv_refresh_days("0"), silent = TRUE), "try-error"))
check("refresh days rejects text", inherits(try(ohlcv_refresh_days("x"), silent = TRUE), "try-error"))

today <- as.Date("2026-12-06")
check("daily run starts N days back", ohlcv_fetch_start(today, "", 3L) == as.Date("2026-12-03"))
check("backfill date wins", ohlcv_fetch_start(today, "2026-10-01", 3L) == as.Date("2026-10-01"))

check("no end date means up to now", is.null(ohlcv_backfill_end("2026-12-02", "")))
check("end date is read", ohlcv_backfill_end("2026-12-02", "2026-12-02") == as.Date("2026-12-02"))
check("end date needs a start date", inherits(try(ohlcv_backfill_end("", "2026-12-02"), silent = TRUE), "try-error"))
check("end before start is refused",
      inherits(try(ohlcv_backfill_end("2026-12-03", "2026-12-02"), silent = TRUE), "try-error"))
span <- rbind(ohlcv("a", "2026-12-01"), ohlcv("a", "2026-12-02"), ohlcv("b", "2026-12-02", time = "00:00:00"),
              ohlcv("a", "2026-12-03", time = "00:00:00"))
one_day <- ohlcv_keep_window(span, as.Date("2026-12-02"), as.Date("2026-12-02"))
check("window keeps only its own UTC days", identical(one_day$slug, c("a", "b")))

raw <- rbind(
  ohlcv("a", "2026-12-04", close = 1, time = "12:00:00"),   # earlier same-day row
  ohlcv("a", "2026-12-04", close = 2),                      # latest same-day row wins
  ohlcv("b", "2026-12-04", close = 3),
  ohlcv("b", "2026-12-04", close = 3),                      # exact duplicate
  ohlcv("c", "2026-12-05", close = 4)
)
raw$extra <- "dropped"
raw <- rbind(raw, transform(ohlcv("d", "2026-12-05"), extra = "x", slug = NA))
prepared <- ohlcv_prepare_rows(raw)
check("prepare keeps only OHLCV columns", identical(colnames(prepared), OHLCV_COLUMNS))
check("prepare drops rows without slug", !any(is.na(prepared$slug)))
check("prepare keeps one row per slug-day", nrow(prepared) == 3L)
check("prepare keeps the latest timestamp of a day", prepared$close[prepared$slug == "a"] == 2)
check("prepare rejects missing columns",
      inherits(try(ohlcv_prepare_rows(raw[, c("slug", "timestamp")]), silent = TRUE), "try-error"))
check("utc day of a late-UTC timestamp", ohlcv_utc_day(ts("2026-12-04")) == as.Date("2026-12-04"))
as_text <- ohlcv("a", "2026-12-04")
as_text$timestamp <- "2026-12-04 23:59:59"
check("text timestamps become POSIXct", inherits(ohlcv_prepare_rows(as_text)$timestamp, "POSIXct"))

bad <- rbind(ohlcv("a", "2026-12-04", close = 1), ohlcv("b", "2026-12-04", close = 1),
             ohlcv("c", "2026-12-04", close = 1), ohlcv("d", "2026-12-04", close = 1),
             ohlcv("e", "2026-12-04", close = 1))
bad$close[2] <- NA
bad$open[3] <- 0
bad$low[4] <- -1
logged <- character()
kept <- ohlcv_drop_bad_prices(bad, log = function(m) logged <<- c(logged, m))
check("bad prices: NA, zero and negative rows dropped", identical(kept$slug, c("a", "e")))
check("bad prices: dropped count is logged", length(logged) == 1L && grepl("Dropped 3 ", logged))
check("bad prices: clean data logs nothing",
      { logged <- character(); ohlcv_drop_bad_prices(kept, log = function(m) logged <<- c(logged, m)); length(logged) == 0L })
same_day <- rbind(ohlcv("a", "2026-12-04", close = 2, time = "12:00:00"), ohlcv("a", "2026-12-04", close = NA))
check("bad latest row does not hide a good earlier row of the same day",
      ohlcv_prepare_rows(ohlcv_drop_bad_prices(same_day, log = function(m) NULL))$close == 2)

del <- ohlcv_delete_sql("1K_coins_ohlcv", "stage")
check("delete is scoped to staged slug-days",
      grepl('t.slug = s.slug AND (t."timestamp")::date = s.day', del, fixed = TRUE))
check("delete is bounded by the fetched window", grepl('t."timestamp" < $2', del, fixed = TRUE))
check("table names are quoted", grepl('DELETE FROM "1K_coins_ohlcv"', del, fixed = TRUE))
check("quote escapes double quotes", ohlcv_quote_ident('a"b') == '"a""b"')
check("insert lists every OHLCV column",
      grepl('("id", "slug", "name", "symbol", "timestamp", "open", "high", "low", "close", "volume", "market_cap")',
            ohlcv_insert_sql("t", "s"), fixed = TRUE))

# ---- Part 2: against a throwaway Postgres -----------------------------------

pg_host <- Sys.getenv("OHLCV_TEST_PG_HOST")
if (!nzchar(pg_host)) {
  cat("skip  database tests (OHLCV_TEST_PG_HOST not set)\n")
} else {
  if (!pg_host %in% c("localhost", "127.0.0.1")) stop("database tests only run against localhost")
  con <- DBI::dbConnect(
    RPostgres::Postgres(), host = pg_host,
    port = as.integer(Sys.getenv("OHLCV_TEST_PG_PORT", "5432")),
    dbname = Sys.getenv("OHLCV_TEST_PG_DB", "ohlcv_test"),
    user = Sys.getenv("OHLCV_TEST_PG_USER", "postgres"),
    password = Sys.getenv("OHLCV_TEST_PG_PASSWORD")
  )

  ddl <- function(name, pk) paste0(
    'CREATE TABLE "', name, '" (id integer, slug text, name text, symbol text, ',
    '"timestamp" timestamptz, open double precision, high double precision, low double precision, ',
    'close double precision, volume double precision, market_cap double precision',
    if (pk) ', PRIMARY KEY (slug, "timestamp")' else '', ')'
  )
  tables <- c("108_1K_coins_ohlcv", "1K_coins_ohlcv")
  reset <- function() {
    for (t in tables) DBI::dbExecute(con, paste0('DROP TABLE IF EXISTS "', t, '"'))
    DBI::dbExecute(con, ddl("108_1K_coins_ohlcv", pk = TRUE))   # with a unique key
    DBI::dbExecute(con, ddl("1K_coins_ohlcv", pk = FALSE))      # without one, like prod
  }
  seed <- function(table, rows) DBI::dbWriteTable(con, table, rows, append = TRUE, row.names = FALSE)
  coins_on <- function(table, day) DBI::dbGetQuery(con, paste0(
    "SELECT slug, count(*)::int AS n, max(close) AS close FROM \"", table, "\" ",
    "WHERE (\"timestamp\" AT TIME ZONE 'UTC')::date = '", day, "' GROUP BY slug ORDER BY slug"))
  total <- function(table) DBI::dbGetQuery(con, paste0('SELECT count(*)::int AS n FROM "', table, '"'))$n
  quiet <- function(...) invisible(NULL)

  # Day 12-04 was written partially: coin c missing, and in 1K_coins_ohlcv coin a
  # also has an intraday row from an earlier run. Coin z is not in today's fetch.
  # 12-01 is outside the refresh window.
  reset()
  old <- rbind(ohlcv("a", "2026-12-04", close = 1), ohlcv("b", "2026-12-04", close = 1),
               ohlcv("z", "2026-12-04", close = 9), ohlcv("a", "2026-12-01", close = 7))
  seed("108_1K_coins_ohlcv", old)
  seed("1K_coins_ohlcv", rbind(old, ohlcv("a", "2026-12-04", close = 0.5, time = "06:00:00")))

  fetched <- rbind(
    ohlcv("a", "2026-12-04", close = 2), ohlcv("b", "2026-12-04", close = 2), ohlcv("c", "2026-12-04", close = 2),
    ohlcv("a", "2026-12-05", close = 3), ohlcv("b", "2026-12-05", close = 3), ohlcv("c", "2026-12-05", close = 3)
  )
  ohlcv_replace_rows(con, tables, fetched, log = quiet)

  for (t in tables) {
    d4 <- coins_on(t, "2026-12-04")
    check(paste(t, "heals the partial day (c added)"), identical(d4$slug, c("a", "b", "c", "z")))
    check(paste(t, "one row per coin-day"), all(d4$n == 1L))
    check(paste(t, "fetched values replace old ones"), all(d4$close[d4$slug != "z"] == 2))
    check(paste(t, "coin not in the fetch is untouched"), d4$close[d4$slug == "z"] == 9)
    check(paste(t, "day outside the window is untouched"), coins_on(t, "2026-12-01")$close == 7)
    check(paste(t, "new day written"), nrow(coins_on(t, "2026-12-05")) == 3L)
  }

  before <- sapply(tables, total)
  ohlcv_replace_rows(con, tables, fetched, log = quiet)
  check("rerun with the same rows changes nothing (idempotent)", identical(sapply(tables, total), before))

  # A later fetch that misses coins must not delete what is already there.
  ohlcv_replace_rows(con, tables, ohlcv("a", "2026-12-05", close = 4), log = quiet)
  d5 <- coins_on("1K_coins_ohlcv", "2026-12-05")
  check("partial fetch keeps coins it did not return", identical(d5$slug, c("a", "b", "c")))
  check("partial fetch still updates the coins it did return", d5$close[d5$slug == "a"] == 4)

  # Any error rolls back every table on the connection.
  before <- sapply(tables, total)
  err <- try(ohlcv_replace_rows(con, c("1K_coins_ohlcv", "no_such_table"),
                                ohlcv("q", "2026-12-05"), log = quiet), silent = TRUE)
  check("error is raised", inherits(err, "try-error"))
  check("error rolls back earlier tables", identical(sapply(tables, total), before))
  check("staging table is dropped", !DBI::dbExistsTable(con, "ohlcv_refresh_stage"))

  # Duplicate-key incident: a PK table that already holds the exact key must not fail.
  reset()
  seed("108_1K_coins_ohlcv", ohlcv("a", "2026-12-05", close = 1))
  ok <- !inherits(try(ohlcv_replace_rows(con, "108_1K_coins_ohlcv", ohlcv("a", "2026-12-05", close = 5),
                                         log = quiet), silent = TRUE), "try-error")
  check("existing key in a PK table is replaced, not a duplicate-key error",
        ok && coins_on("108_1K_coins_ohlcv", "2026-12-05")$close == 5)

  # A bad re-fetch must not overwrite a good stored row; good rows still replace.
  reset()
  seed("1K_coins_ohlcv", rbind(ohlcv("a", "2026-12-05", close = 1), ohlcv("b", "2026-12-05", close = 1)))
  refetch <- rbind(ohlcv("a", "2026-12-05", close = 6), ohlcv("b", "2026-12-05", close = 6))
  refetch$close[2] <- 0
  ohlcv_replace_rows(con, "1K_coins_ohlcv", refetch, log = quiet)
  d5 <- coins_on("1K_coins_ohlcv", "2026-12-05")
  check("bad re-fetch row leaves the stored row untouched", d5$close[d5$slug == "b"] == 1 && d5$n[d5$slug == "b"] == 1L)
  check("good rows in the same fetch are still replaced", d5$close[d5$slug == "a"] == 6)
  allbad <- refetch; allbad$open <- NA
  ohlcv_replace_rows(con, "1K_coins_ohlcv", allbad, log = quiet)
  check("an all-bad fetch writes nothing", identical(coins_on("1K_coins_ohlcv", "2026-12-05")$close, c(6, 1)))

  # lock_timeout is set inside the transaction.
  lt <- NULL
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, "SET LOCAL lock_timeout = '5min'")
    lt <- DBI::dbGetQuery(con, "SHOW lock_timeout")[[1]]
  })
  check("lock_timeout SQL is valid", identical(lt, "5min"))
  check("replace sets lock_timeout before the lock",
        { src <- paste(deparse(ohlcv_replace_rows), collapse = "\n")
          regexpr("lock_timeout", src) > 0 && regexpr("lock_timeout", src) < regexpr("OHLCV_LOCK_SQL", src) })

  check("empty fetch writes nothing", length(ohlcv_replace_rows(con, tables, fetched[0, ], log = quiet)) == 0L)

  for (t in tables) DBI::dbExecute(con, paste0('DROP TABLE IF EXISTS "', t, '"'))
  DBI::dbDisconnect(con)
}

if (failures > 0L) {
  cat(failures, "test(s) failed\n")
  quit(status = 1)
}
cat("all OHLCV refresh tests passed\n")

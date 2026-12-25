# Replace-not-skip writes for the daily OHLCV tables.
#
# The old write skipped every (slug, timestamp) that already existed in ANY of the
# three OHLCV tables. A run that wrote a partial day (some coins not yet published
# by CMC) therefore froze that day: the next run saw the date as present and never
# added the missing coins. Here each run re-fetches the last few days and REPLACES
# them, per (slug, UTC day), so a later complete run heals an earlier partial one.
#
# Only base R and DBI. Sourced by gcp_108k_1kcoins.R and by
# gcp_postgres_sandbox/tests/r/test_ohlcv_refresh.R.

OHLCV_COLUMNS <- c("id", "slug", "name", "symbol", "timestamp",
                   "open", "high", "low", "close", "volume", "market_cap")

OHLCV_REFRESH_DAYS_DEFAULT <- 3L

# Serialises concurrent runs (manual dispatch during the daily chain). Held until
# the transaction ends. Advisory locks are per database.
OHLCV_LOCK_SQL <- "SELECT pg_advisory_xact_lock(hashtext('cryptoprism_ohlcv_refresh'))"

# Number of past UTC days each daily run re-fetches and replaces.
ohlcv_refresh_days <- function(value = Sys.getenv("OHLCV_REFRESH_DAYS")) {
  if (!nzchar(value)) return(OHLCV_REFRESH_DAYS_DEFAULT)
  n <- suppressWarnings(as.integer(value))
  if (is.na(n) || n < 1L) stop(paste("OHLCV_REFRESH_DAYS must be a positive integer, got:", value))
  n
}

# Fetch start: an explicit backfill date wins; otherwise today minus the refresh
# window. The workflow always sets OHLCV_START_DATE, to "" on scheduled runs.
ohlcv_fetch_start <- function(today, start_env = "", refresh_days = OHLCV_REFRESH_DAYS_DEFAULT) {
  if (nzchar(start_env)) return(as.Date(start_env))
  as.Date(today) - refresh_days
}

# Last UTC day of a backfill, or NULL for "up to now". A bounded backfill keeps the
# write small: rewriting every day since an old gap can exhaust the RDS disk allowance.
ohlcv_backfill_end <- function(start_env = "", end_env = "") {
  if (!nzchar(end_env)) return(NULL)
  if (!nzchar(start_env)) stop("OHLCV_END_DATE needs OHLCV_START_DATE")
  end <- as.Date(end_env)
  if (end < as.Date(start_env)) stop("OHLCV_END_DATE is before OHLCV_START_DATE")
  end
}

# Rows whose UTC day lies in [start, end].
ohlcv_keep_window <- function(df, start, end) {
  ts <- df$timestamp
  if (!inherits(ts, "POSIXt")) ts <- as.POSIXct(ts, tz = "UTC")
  day <- ohlcv_utc_day(ts)
  df[!is.na(day) & day >= start & day <= end, , drop = FALSE]
}

ohlcv_utc_day <- function(ts) {
  if (inherits(ts, "POSIXt")) as.Date(ts, tz = "UTC") else as.Date(ts)
}

# Keep the OHLCV columns, drop rows without a key, and keep one row per
# (slug, UTC day): the one with the latest timestamp.
ohlcv_prepare_rows <- function(df) {
  missing <- setdiff(OHLCV_COLUMNS, colnames(df))
  if (length(missing) > 0) stop(paste("OHLCV data is missing columns:", paste(missing, collapse = ", ")))
  df <- as.data.frame(df)[, OHLCV_COLUMNS, drop = FALSE]
  df <- df[!is.na(df$slug) & nzchar(df$slug) & !is.na(df$timestamp), , drop = FALSE]
  if (nrow(df) == 0) return(df)
  if (!inherits(df$timestamp, "POSIXt")) df$timestamp <- as.POSIXct(df$timestamp, tz = "UTC")
  day <- ohlcv_utc_day(df$timestamp)
  ord <- order(df$slug, day, df$timestamp)
  df <- df[ord, , drop = FALSE]
  day <- day[ord]
  keep <- !duplicated(data.frame(slug = df$slug, day = day), fromLast = TRUE)
  df <- df[keep, , drop = FALSE]
  rownames(df) <- NULL
  df
}

OHLCV_PRICE_COLUMNS <- c("open", "high", "low", "close")

# Drop rows whose open/high/low/close is NA, zero or negative. A bad re-fetch must
# never overwrite a good stored row: the coin-day is left out of the stage, so the
# DELETE does not touch it and its old row stays.
ohlcv_drop_bad_prices <- function(df, log = message) {
  missing <- setdiff(OHLCV_PRICE_COLUMNS, colnames(df))
  if (length(missing) > 0) stop(paste("OHLCV data is missing columns:", paste(missing, collapse = ", ")))
  df <- as.data.frame(df)
  good <- rep(TRUE, nrow(df))
  for (col in OHLCV_PRICE_COLUMNS) {
    v <- suppressWarnings(as.numeric(df[[col]]))
    good <- good & !is.na(v) & is.finite(v) & v > 0
  }
  dropped <- sum(!good)
  if (dropped > 0) log(sprintf("Dropped %d fetched rows with NA, zero or negative open/high/low/close", dropped))
  df[good, , drop = FALSE]
}

ohlcv_quote_ident <- function(x) paste0('"', gsub('"', '""', x, fixed = TRUE), '"')

# Delete every row of `table` whose (slug, UTC day) appears in `stage`. Coins and
# days the fetch did not return are never touched. $1/$2 bound the scan to the
# fetched days so the timestamp index can be used.
ohlcv_delete_sql <- function(table, stage) {
  paste0(
    "DELETE FROM ", ohlcv_quote_ident(table), " AS t ",
    "USING (SELECT DISTINCT slug, (\"timestamp\")::date AS day FROM ", ohlcv_quote_ident(stage), ") AS s ",
    "WHERE t.slug = s.slug AND (t.\"timestamp\")::date = s.day ",
    "AND t.\"timestamp\" >= $1 AND t.\"timestamp\" < $2"
  )
}

ohlcv_insert_sql <- function(table, stage) {
  cols <- paste(ohlcv_quote_ident(OHLCV_COLUMNS), collapse = ", ")
  paste0("INSERT INTO ", ohlcv_quote_ident(table), " (", cols, ") SELECT ", cols,
         " FROM ", ohlcv_quote_ident(stage))
}

# Replace `rows` in every table of `tables` on one connection, in ONE transaction:
# lock, then delete-then-insert per table. Any error rolls back all tables on this
# connection, so a retry starts from the same state. Running it twice with the same
# rows leaves the same data (idempotent). Works with or without a unique key.
ohlcv_replace_rows <- function(con, tables, rows, stage = "ohlcv_refresh_stage", log = message) {
  rows <- ohlcv_prepare_rows(ohlcv_drop_bad_prices(rows, log = log))
  if (nrow(rows) == 0) {
    log("No OHLCV rows to write")
    return(invisible(list()))
  }
  days <- ohlcv_utc_day(rows$timestamp)
  bounds <- list(format(min(days)), format(max(days) + 1))

  DBI::dbWriteTable(con, stage, rows, temporary = TRUE, overwrite = TRUE, row.names = FALSE)
  on.exit(try(DBI::dbExecute(con, paste("DROP TABLE IF EXISTS", ohlcv_quote_ident(stage))),
              silent = TRUE), add = TRUE)

  counts <- list()
  DBI::dbWithTransaction(con, {
    DBI::dbExecute(con, "SET LOCAL TIME ZONE 'UTC'")
    # Fail loudly if another run holds the lock too long, instead of hanging.
    DBI::dbExecute(con, "SET LOCAL lock_timeout = '5min'")
    DBI::dbExecute(con, OHLCV_LOCK_SQL)
    for (tbl in tables) {
      deleted <- DBI::dbExecute(con, ohlcv_delete_sql(tbl, stage), params = bounds)
      inserted <- DBI::dbExecute(con, ohlcv_insert_sql(tbl, stage))
      counts[[tbl]] <- c(deleted = deleted, inserted = inserted)
      log(sprintf("%s: replaced %d rows with %d rows (%s to %s, %d coins)",
                  tbl, deleted, inserted, bounds[[1]], format(max(days)),
                  length(unique(rows$slug))))
    }
  })
  invisible(counts)
}

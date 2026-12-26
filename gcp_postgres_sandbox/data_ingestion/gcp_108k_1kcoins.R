library(crypto2)
library(dplyr)
library(DBI)
library(RPostgres)
library(dotenv)

# Replace-not-skip OHLCV writes (ohlcv_replace_rows and friends) live next to this file.
script_file_arg <- grep("^--file=", commandArgs(trailingOnly = FALSE), value = TRUE)
ingestion_dir <- if (length(script_file_arg) > 0) {
  dirname(normalizePath(sub("^--file=", "", script_file_arg[1])))
} else {
  file.path(getwd(), "gcp_postgres_sandbox", "data_ingestion")
}
source(file.path(ingestion_dir, "ohlcv_refresh.R"))

# Load environment variables from .env file (only for local development)
if (!Sys.getenv("GITHUB_ACTIONS") == "true") {
  # Find the project root by going up from the script's directory
  script_dir <- getwd()
  project_root <- normalizePath(file.path(script_dir, '..', '..'))
  env_path <- file.path(project_root, '.env')
  
  if (file.exists(env_path)) {
    dotenv::load_dot_env(file = env_path)
    print(paste("✅ Loaded .env from:", env_path))
  } else {
    print(paste("⚠️ .env file not found at:", env_path))
  }
} else {
  print("🔹 Running in GitHub Actions: Using GitHub Secrets.")
}

# Configuration (use environment variables for production)
CONFIG <- list(
  db_host = Sys.getenv("DB_HOST"),
  db_name = Sys.getenv("DB_NAME"),
  db_name_bt = Sys.getenv("DB_NAME_BT", "cp_backtest"),
  db_user = Sys.getenv("DB_USER"),
  db_password = Sys.getenv("DB_PASSWORD"),
  db_port = as.integer(Sys.getenv("DB_PORT", "5432"))
)

# Validate required environment variables
required_vars <- c("db_host", "db_user", "db_password", "db_name")
missing_vars <- c()

for (var in required_vars) {
  if (is.null(CONFIG[[var]]) || CONFIG[[var]] == "" || is.na(CONFIG[[var]])) {
    missing_vars <- c(missing_vars, var)
  }
}

if (length(missing_vars) > 0) {
  stop(paste("❌ Missing environment variables:", paste(missing_vars, collapse = ", ")))
}

print(paste("✅ Database Configuration Loaded: DB_HOST =", CONFIG$db_host, "DB_PORT =", CONFIG$db_port))

# Helper: open a fresh DB connection.
# sslmode=require is mandatory for AWS RDS; keepalives stop the connection from
# being reaped during the multi-minute CMC history fetch (the cause of the
# "SSL error: unexpected eof while reading" failures on writes after migration).
connect_db <- function(dbname) {
  dbConnect(
    RPostgres::Postgres(),
    host = CONFIG$db_host,
    dbname = dbname,
    user = CONFIG$db_user,
    password = CONFIG$db_password,
    port = CONFIG$db_port,
    sslmode = "require",
    keepalives = 1,
    keepalives_idle = 30,
    keepalives_interval = 10,
    keepalives_count = 5
  )
}

# Establish database connections
con <- connect_db(CONFIG$db_name)
con_bt <- connect_db(CONFIG$db_name_bt)

# Check if the connection is valid
if (dbIsValid(con)) {
  print("Connection successful")
} else {
  print("Connection failed")
  stop("Database connection failed")
}

# Read crypto listings from database instead of API
print("Reading crypto listings from database...")
crypto.listings.latest <- dbReadTable(con, "crypto_listings_latest_1000")

# Alternative: Use SQL query for more control
# crypto.listings.latest <- dbGetQuery(con, "
#   SELECT * FROM crypto_listings_latest_1000 
#   WHERE cmc_rank > 0 AND cmc_rank < 2000
#   ORDER BY cmc_rank ASC
# ")

# Filter the data based on cmc_rank (if not already filtered in SQL)
crypto.listings.latest <- crypto.listings.latest %>%
  filter(cmc_rank > 0 & cmc_rank < 2000) %>%
  arrange(cmc_rank)

print(paste("Loaded", nrow(crypto.listings.latest), "coins from database"))

# Ensure the dataframe has the required columns for crypto_history()
# crypto_history() typically expects: id, slug, name, symbol
required_cols <- c("id", "slug", "name", "symbol")
missing_cols <- setdiff(required_cols, colnames(crypto.listings.latest))

if (length(missing_cols) > 0) {
  print(paste("Warning: Missing required columns:", paste(missing_cols, collapse = ", ")))
  print("Available columns:", paste(colnames(crypto.listings.latest), collapse = ", "))
}

# Get historical data using the database listings
print("Fetching historical OHLCV data...")

# OHLCV_START_DATE lets us run a one-time historical backfill (e.g. fill a gap
# after migration) without code changes. Daily runs start OHLCV_REFRESH_DAYS
# (default 3) days back, and every fetched (slug, day) is replaced below, so a day
# written partially by one run is completed by the next runs.
# NOTE: the workflow ALWAYS sets this env var -- to "" on workflow_run/scheduled
# triggers, since there is no dispatch input. Sys.getenv()'s default only kicks
# in when a var is UNSET, not when it is set to "", so we must handle the empty
# string explicitly. Otherwise as.Date("") -> NA and crypto2's convert_date()
# fails with "missing value where TRUE/FALSE needed".
ohlcv_start_date <- ohlcv_fetch_start(Sys.Date(), Sys.getenv("OHLCV_START_DATE"), ohlcv_refresh_days())
ohlcv_end_date <- ohlcv_backfill_end(Sys.getenv("OHLCV_START_DATE"), Sys.getenv("OHLCV_END_DATE"))
print(paste("Using OHLCV start_date =", ohlcv_start_date, "end_date =",
            if (is.null(ohlcv_end_date)) "now" else format(ohlcv_end_date)))

all_coins <- crypto_history(
  coin_list = crypto.listings.latest,
  convert = "USD",
  limit = 2000,
  start_date = ohlcv_start_date,
  end_date = if (is.null(ohlcv_end_date)) Sys.Date()+1 else ohlcv_end_date+1,
  sleep = 0
)

# Select required columns
all_coins <- all_coins[, c("id", "slug", "name", "symbol", "timestamp", "open","high", "low", "close", "volume", "market_cap")]

print(paste("Fetched OHLCV data for", nrow(all_coins), "records"))
if (!is.null(ohlcv_end_date)) {
  all_coins <- ohlcv_keep_window(all_coins, ohlcv_start_date, ohlcv_end_date)
  print(paste("Kept", nrow(all_coins), "records inside the backfill window"))
  if (nrow(all_coins) == 0) stop("The source returned no rows for the backfill window")
}

# Get global crypto quotes (still from API as this is market-wide data)
print("Fetching global crypto quotes...")
crypto_global_quote <- crypto_global_quotes(
  which = "latest",
  convert = "USD",
  start_date = Sys.Date()-1,
  end_date = Sys.Date(),
  interval = "daily",
  quote = TRUE,
  requestLimit = 1,
  sleep = 0,
  wait = 60,
  finalWait = FALSE
)

# Write dataframes to database
print("Writing data to database...")

# The CMC history fetch above can run for several minutes; AWS RDS may have
# reaped the idle connections opened before the fetch. Reconnect fresh before
# any writes to avoid "SSL error: unexpected eof while reading".
print("Reconnecting to database after fetch (avoid stale/idle connection)...")
try(dbDisconnect(con), silent = TRUE)
try(dbDisconnect(con_bt), silent = TRUE)
con <- connect_db(CONFIG$db_name)
con_bt <- connect_db(CONFIG$db_name_bt)

# Write global quotes
dbWriteTable(con, "crypto_global_latest", crypto_global_quote, overwrite = TRUE, row.names = FALSE)
print("✓ Written crypto_global_latest")

# Replace, not skip: each fetched (slug, UTC day) overwrites whatever that table
# already holds for it, so a partial day written by an earlier run is completed.
# Each table is checked on its own (the old code skipped a key found in ANY table,
# so a row missing from one table never arrived). One transaction per database:
# dbcp's two tables commit together; cp_backtest commits separately. A failure
# stops the run; rerunning is safe because the write is idempotent.
print(paste("Replacing", nrow(all_coins), "fetched rows in the OHLCV tables..."))
ohlcv_replace_rows(con, c("108_1K_coins_ohlcv", "1K_coins_ohlcv"), all_coins, log = print)
ohlcv_replace_rows(con_bt, "1K_coins_ohlcv", all_coins, log = print)

# Optional: Update the listings table if needed
# dbWriteTable(con, "crypto_listings_latest_1000", crypto.listings.latest, overwrite = TRUE, row.names = FALSE)
# dbWriteTable(con_bt, "crypto_listings_latest_1000", crypto.listings.latest, overwrite = TRUE, row.names = FALSE)

print("All data processing completed successfully!")

# Close connections
dbDisconnect(con)
dbDisconnect(con_bt)
print("Database connections closed.")

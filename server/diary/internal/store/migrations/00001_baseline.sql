-- Baseline schema for the diary server (P1-5, 2026-12-22).
-- Captures exactly the schema the previous hand-rolled migrate() created
-- with CREATE ... IF NOT EXISTS, so applying it to the existing production
-- database is a no-op for data (goose only records version 1). New schema
-- changes go in new numbered migrations, never by editing this file.
-- Note: diary_entries.photos_json is included here for fresh databases;
-- pre-photos databases get the column from the ensureColumn step that still
-- runs after goose Up (CREATE TABLE IF NOT EXISTS cannot add a column).

-- +goose Up
CREATE TABLE IF NOT EXISTS diary_entries (
id TEXT PRIMARY KEY,
day_key TEXT NOT NULL,
created_at INTEGER NOT NULL,
updated_at INTEGER NOT NULL,
text TEXT NOT NULL,
raw_text TEXT NOT NULL,
source TEXT NOT NULL,
mood_json TEXT NOT NULL DEFAULT '[]',
topics_json TEXT NOT NULL DEFAULT '[]',
people_json TEXT NOT NULL DEFAULT '[]',
linked_tx_ids_json TEXT NOT NULL DEFAULT '[]',
photos_json TEXT NOT NULL DEFAULT '[]',
revision INTEGER NOT NULL DEFAULT 1,
deleted_at INTEGER,
server_seq INTEGER NOT NULL
		);

CREATE INDEX IF NOT EXISTS idx_entries_day ON diary_entries(day_key, created_at);

CREATE INDEX IF NOT EXISTS idx_entries_seq ON diary_entries(server_seq);

CREATE TABLE IF NOT EXISTS daily_spending (
day_key TEXT PRIMARY KEY,
expense_cents INTEGER NOT NULL DEFAULT 0,
income_cents INTEGER NOT NULL DEFAULT 0,
tx_count INTEGER NOT NULL DEFAULT 0,
category_totals_json TEXT NOT NULL DEFAULT '{}',
updated_at INTEGER NOT NULL
		);

CREATE TABLE IF NOT EXISTS analysis_reports (
id TEXT PRIMARY KEY,
period_start TEXT NOT NULL,
period_end TEXT NOT NULL,
title TEXT NOT NULL,
body_markdown TEXT NOT NULL,
created_at INTEGER NOT NULL,
read_at INTEGER
		);

CREATE INDEX IF NOT EXISTS idx_reports_created ON analysis_reports(created_at);

CREATE INDEX IF NOT EXISTS idx_reports_period ON analysis_reports(period_start, period_end);

CREATE TABLE IF NOT EXISTS daily_digests (
logical_date TEXT PRIMARY KEY,
text TEXT NOT NULL,
generated_at INTEGER,
source_fragment_ids_json TEXT NOT NULL DEFAULT '[]',
source_fingerprint TEXT NOT NULL DEFAULT '',
edited_manually INTEGER NOT NULL DEFAULT 0,
updated_at INTEGER NOT NULL,
revision INTEGER NOT NULL DEFAULT 1,
server_seq INTEGER NOT NULL
		);

CREATE INDEX IF NOT EXISTS idx_digests_seq ON daily_digests(server_seq);

CREATE TABLE IF NOT EXISTS server_meta (
key TEXT PRIMARY KEY,
value TEXT NOT NULL
		);

CREATE TABLE IF NOT EXISTS oss_object_index (
object_key TEXT PRIMARY KEY,
day_key TEXT NOT NULL DEFAULT '',
category TEXT NOT NULL DEFAULT 'other',
etag TEXT NOT NULL DEFAULT '',
last_modified INTEGER NOT NULL DEFAULT 0,
size_bytes INTEGER NOT NULL DEFAULT 0,
extracted_at INTEGER NOT NULL DEFAULT 0,
status TEXT NOT NULL DEFAULT 'indexed',
error_msg TEXT NOT NULL DEFAULT ''
		);

CREATE INDEX IF NOT EXISTS idx_oss_obj_day ON oss_object_index(day_key);

CREATE INDEX IF NOT EXISTS idx_oss_obj_cat ON oss_object_index(category);

CREATE TABLE IF NOT EXISTS xiaoer_daily_assets (
day_key TEXT NOT NULL,
kind TEXT NOT NULL,
source_key TEXT NOT NULL,
source_etag TEXT NOT NULL DEFAULT '',
compressed INTEGER NOT NULL DEFAULT 1,
payload BLOB NOT NULL,
updated_at INTEGER NOT NULL,
PRIMARY KEY (day_key, kind, source_key)
		);

CREATE INDEX IF NOT EXISTS idx_xiaoer_assets_day ON xiaoer_daily_assets(day_key);

CREATE INDEX IF NOT EXISTS idx_xiaoer_assets_kind ON xiaoer_daily_assets(kind);

CREATE TABLE IF NOT EXISTS finance_tx_index (
id TEXT PRIMARY KEY,
day_key TEXT NOT NULL,
tx_time INTEGER NOT NULL,
type TEXT NOT NULL,
amount_cents INTEGER NOT NULL,
category TEXT NOT NULL DEFAULT '',
merchant TEXT NOT NULL DEFAULT '',
note TEXT NOT NULL DEFAULT '',
platform TEXT NOT NULL DEFAULT '',
source TEXT NOT NULL DEFAULT '',
updated_at INTEGER NOT NULL
		);

CREATE INDEX IF NOT EXISTS idx_finance_tx_day ON finance_tx_index(day_key, tx_time);

CREATE INDEX IF NOT EXISTS idx_finance_tx_time ON finance_tx_index(tx_time);

CREATE TABLE IF NOT EXISTS consumption_candidates (
id TEXT PRIMARY KEY,
kind TEXT NOT NULL,
day_key TEXT NOT NULL,
tx_id TEXT NOT NULL DEFAULT '',
suggested_note TEXT NOT NULL DEFAULT '',
suggested_amount_cents INTEGER,
suggested_category TEXT NOT NULL DEFAULT '',
suggested_merchant TEXT NOT NULL DEFAULT '',
event_time INTEGER NOT NULL DEFAULT 0,
source_type TEXT NOT NULL,
source_key TEXT NOT NULL DEFAULT '',
evidence_snippet TEXT NOT NULL DEFAULT '',
attribution_verified INTEGER NOT NULL DEFAULT 0,
attribution_warning TEXT NOT NULL DEFAULT '',
status TEXT NOT NULL DEFAULT 'pending',
created_at INTEGER NOT NULL,
updated_at INTEGER NOT NULL
		);

CREATE INDEX IF NOT EXISTS idx_cc_status_day ON consumption_candidates(status, day_key DESC);

INSERT OR IGNORE INTO server_meta(key, value) VALUES ('seq', '0');

INSERT OR IGNORE INTO server_meta(key, value) VALUES ('digest_seq', '0');

-- +goose Down
-- Baseline is intentionally not reversible: dropping these tables would
-- destroy diary data. Restore from backup instead.
SELECT 1;

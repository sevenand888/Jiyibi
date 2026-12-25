-- iRecorder keyboard-record work sessions .
-- Raw typed/pasted text is NEVER stored here: only event IDs for dedup,
-- per-day counts, and AI one-line summaries of work segments ("上班干了啥").
-- Original jsonl stays in OSS (example-imports/iRecorder/) and is read
-- streaming, redacted, only during import / on-demand viewer lookups.

-- +goose Up
CREATE TABLE IF NOT EXISTS irecorder_events_seen (
event_id TEXT PRIMARY KEY,
day_key TEXT NOT NULL,
source_key TEXT NOT NULL DEFAULT '',
seen_at INTEGER NOT NULL
		);

CREATE INDEX IF NOT EXISTS idx_irecorder_seen_day ON irecorder_events_seen(day_key);

CREATE TABLE IF NOT EXISTS irecorder_days (
day_key TEXT PRIMARY KEY,
event_count INTEGER NOT NULL DEFAULT 0,
type_count INTEGER NOT NULL DEFAULT 0,
paste_count INTEGER NOT NULL DEFAULT 0,
duplicate_count INTEGER NOT NULL DEFAULT 0,
invalid_count INTEGER NOT NULL DEFAULT 0,
first_at INTEGER NOT NULL DEFAULT 0,
last_at INTEGER NOT NULL DEFAULT 0,
source_keys_json TEXT NOT NULL DEFAULT '[]',
fingerprint TEXT NOT NULL DEFAULT '',
summary_status TEXT NOT NULL DEFAULT 'pending',
last_error TEXT NOT NULL DEFAULT '',
updated_at INTEGER NOT NULL DEFAULT 0
		);

CREATE TABLE IF NOT EXISTS work_session_cards (
id TEXT PRIMARY KEY,
day_key TEXT NOT NULL,
ordinal INTEGER NOT NULL,
start_at INTEGER NOT NULL,
end_at INTEGER NOT NULL,
main_apps_json TEXT NOT NULL DEFAULT '[]',
event_count INTEGER NOT NULL DEFAULT 0,
type_count INTEGER NOT NULL DEFAULT 0,
paste_count INTEGER NOT NULL DEFAULT 0,
summary TEXT NOT NULL DEFAULT '',
summary_status TEXT NOT NULL DEFAULT 'pending',
status TEXT NOT NULL DEFAULT 'pending',
source_keys_json TEXT NOT NULL DEFAULT '[]',
created_at INTEGER NOT NULL,
updated_at INTEGER NOT NULL,
UNIQUE(day_key, ordinal)
		);

CREATE INDEX IF NOT EXISTS idx_work_cards_day ON work_session_cards(day_key, ordinal);

CREATE INDEX IF NOT EXISTS idx_work_cards_status ON work_session_cards(status, day_key DESC);

-- +goose Down
DROP TABLE IF EXISTS work_session_cards;
DROP TABLE IF EXISTS irecorder_days;
DROP TABLE IF EXISTS irecorder_events_seen;

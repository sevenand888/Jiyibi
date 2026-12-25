-- AI token-usage ledger : one row per completed
-- server-side AI call (weekly analysis, finance agent, iRecorder
-- summary), priced at list price into integer micro-CNY. Only token
-- counts and cost are stored, never prompt or completion text.
-- priced=0 means the model had no known list price; cost stays 0 and
-- the call is reported as unpriced instead of guessed.

-- +goose Up
CREATE TABLE IF NOT EXISTS ai_usage (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	day_key TEXT NOT NULL,
	created_at INTEGER NOT NULL,
	provider TEXT NOT NULL,
	model TEXT NOT NULL,
	purpose TEXT NOT NULL DEFAULT '',
	prompt_tokens INTEGER NOT NULL DEFAULT 0,
	cached_tokens INTEGER NOT NULL DEFAULT 0,
	completion_tokens INTEGER NOT NULL DEFAULT 0,
	total_tokens INTEGER NOT NULL DEFAULT 0,
	cost_micro_cny INTEGER NOT NULL DEFAULT 0,
	priced INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_ai_usage_day ON ai_usage(day_key);
CREATE INDEX IF NOT EXISTS idx_ai_usage_model ON ai_usage(provider, model);

-- +goose Down
DROP TABLE IF EXISTS ai_usage;

-- Package 3.2: Source, monotonic version, and proven window metadata for
-- derived daily_spending and finance_tx_index so complete windows can safely
-- delete removed days/transactions without stale leftovers or late-client rollbacks.

-- +goose Up
ALTER TABLE daily_spending ADD COLUMN source_id TEXT NOT NULL DEFAULT '';
ALTER TABLE daily_spending ADD COLUMN version INTEGER NOT NULL DEFAULT 0;

ALTER TABLE finance_tx_index ADD COLUMN source_id TEXT NOT NULL DEFAULT '';
ALTER TABLE finance_tx_index ADD COLUMN version INTEGER NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS finance_sync_windows (
    ledger_id TEXT NOT NULL,
    kind TEXT NOT NULL, -- 'daily_spending' | 'recent_txs'
    source_id TEXT NOT NULL,
    last_version INTEGER NOT NULL DEFAULT 0,
    window_start TEXT NOT NULL DEFAULT '',
    window_end TEXT NOT NULL DEFAULT '',
    timezone TEXT NOT NULL DEFAULT 'Asia/Shanghai',
    total_count INTEGER NOT NULL DEFAULT 0,
    included_count INTEGER NOT NULL DEFAULT 0,
    complete INTEGER NOT NULL DEFAULT 0,
    commit_id TEXT NOT NULL DEFAULT '',
    updated_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (ledger_id, kind)
);

CREATE INDEX IF NOT EXISTS idx_daily_spending_source ON daily_spending(source_id, day_key);
CREATE INDEX IF NOT EXISTS idx_finance_tx_source ON finance_tx_index(source_id, day_key);

-- +goose Down
-- Keep columns and window table intact on rollback so existing data is never lost.
SELECT 1;

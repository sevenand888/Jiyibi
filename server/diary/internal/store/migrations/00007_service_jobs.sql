-- Package 7: Durable SQLite job ledger with atomic leases, fencing tokens,
-- idempotency keys, and crash recovery. Never stores diary text, user
-- questions, raw keystrokes, or model outputs.

-- +goose Up
CREATE TABLE IF NOT EXISTS service_jobs (
    id TEXT PRIMARY KEY,
    job_type TEXT NOT NULL, -- 'weekly_analysis' | 'xiaoer_import' | 'irecorder_import' | 'daily_backup'
    scope_key TEXT NOT NULL DEFAULT '',
    idempotency_key TEXT NOT NULL UNIQUE,
    status TEXT NOT NULL DEFAULT 'queued', -- queued | running | succeeded | retry | needs_review | skipped | failed
    attempts INTEGER NOT NULL DEFAULT 0,
    max_attempts INTEGER NOT NULL DEFAULT 3,
    next_run_at INTEGER NOT NULL DEFAULT 0,
    lease_owner TEXT NOT NULL DEFAULT '',
    lease_version INTEGER NOT NULL DEFAULT 0,
    lease_expires_at INTEGER NOT NULL DEFAULT 0,
    paid_call_started INTEGER NOT NULL DEFAULT 0,
    error_category TEXT NOT NULL DEFAULT '',
    error_detail TEXT NOT NULL DEFAULT '',
    result_ref TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_service_jobs_status_next ON service_jobs(status, next_run_at);
CREATE INDEX IF NOT EXISTS idx_service_jobs_lease ON service_jobs(status, lease_expires_at);

-- +goose Down
SELECT 1;

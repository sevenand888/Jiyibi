-- Package 8: Resumable OSS scan checkpoints and stable segment identity
-- for iRecorder work session cards so re-segmentation preserves confirmed /
-- dismissed decisions even when ordinals shift.

-- +goose Up
CREATE TABLE IF NOT EXISTS oss_scan_checkpoints (
    purpose TEXT NOT NULL,
    prefix TEXT NOT NULL,
    generation INTEGER NOT NULL DEFAULT 1,
    marker TEXT NOT NULL DEFAULT '',
    last_key TEXT NOT NULL DEFAULT '',
    last_etag TEXT NOT NULL DEFAULT '',
    scanned_count INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL DEFAULT 'idle', -- idle | scanning | completed | invalidated
    updated_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (purpose, prefix)
);

ALTER TABLE work_session_cards ADD COLUMN segment_key TEXT NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS idx_work_cards_segment ON work_session_cards(day_key, segment_key);

-- +goose Down
SELECT 1;

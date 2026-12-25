-- Package 5: Independent monotonic change sequence for analysis_reports so
-- report creation, same-ID regeneration, and first read-mark propagate reliably
-- across devices (even when created_at timestamps collide in the same ms).

-- +goose Up
ALTER TABLE analysis_reports ADD COLUMN report_seq INTEGER NOT NULL DEFAULT 0;

WITH ordered AS (
    SELECT id, ROW_NUMBER() OVER (ORDER BY created_at ASC, id ASC) AS seq
    FROM analysis_reports
)
UPDATE analysis_reports
SET report_seq = (SELECT ordered.seq FROM ordered WHERE ordered.id = analysis_reports.id);

CREATE INDEX IF NOT EXISTS idx_reports_seq ON analysis_reports(report_seq);

INSERT OR REPLACE INTO server_meta(key, value)
VALUES ('report_seq', CAST(COALESCE((SELECT MAX(report_seq) FROM analysis_reports), 0) AS TEXT));

-- +goose Down
SELECT 1;

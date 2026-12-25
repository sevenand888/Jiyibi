-- Disable Xiaoer audio-to-bill linking .
-- Xiaoer recordings are inaccurate, so pending consumption/missed-expense
-- candidates are marked invalidated and will no longer be returned by
-- ?status=pending. Already accepted (confirmed/booked) and manually dismissed
-- candidates are preserved untouched. Xiaoer diary assets, OSS index, and
-- health/footprint imports are unaffected.

-- +goose Up
UPDATE consumption_candidates
SET status = 'invalidated',
    updated_at = CAST(strftime('%s', 'now') AS INTEGER) * 1000
WHERE status = 'pending';

-- +goose Down
-- Intentionally keep invalidated status on rollback so stale audio-derived
-- bill candidates are never resurrected automatically.
SELECT 1;

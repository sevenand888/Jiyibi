-- sqlc pilot (P1-5): analysis_reports existence/read marking.

-- name: CountReportsForPeriod :one
SELECT COUNT(*) FROM analysis_reports WHERE period_start = ? AND period_end = ?;

-- name: MarkReportRead :execrows
UPDATE analysis_reports SET read_at = COALESCE(read_at, ?) WHERE id = ?;

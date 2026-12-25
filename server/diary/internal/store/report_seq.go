package store

import (
	"context"
	"database/sql"
	"errors"
	"strconv"
	"strings"
)

const metaReportSeq = "report_seq"

func nextReportSeqTx(ctx context.Context, tx *sql.Tx) (int64, error) {
	var raw string
	err := tx.QueryRowContext(ctx, `SELECT value FROM server_meta WHERE key = ?`, metaReportSeq).Scan(&raw)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return 0, err
	}
	cur, parseErr := strconv.ParseInt(strings.TrimSpace(raw), 10, 64)
	if parseErr != nil || cur < 0 {
		cur = 0
	}
	next := cur + 1
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO server_meta(key, value) VALUES (?, ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value;`,
		metaReportSeq, strconv.FormatInt(next, 10),
	); err != nil {
		return 0, err
	}
	return next, nil
}

// SaveReportWithSeq inserts or updates an analysis report and assigns a new
// monotonic report_seq inside the same transaction.
func (s *Store) SaveReportWithSeq(ctx context.Context, r AnalysisReport) (int64, error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	seq, err := nextReportSeqTx(ctx, tx)
	if err != nil {
		return 0, err
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO analysis_reports(id, period_start, period_end, title, body_markdown, created_at, read_at, report_seq)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			period_start = excluded.period_start,
			period_end = excluded.period_end,
			title = excluded.title,
			body_markdown = excluded.body_markdown,
			created_at = excluded.created_at,
			read_at = COALESCE(analysis_reports.read_at, excluded.read_at),
			report_seq = excluded.report_seq;`,
		r.ID, r.PeriodStart, r.PeriodEnd, r.Title, r.BodyMarkdown, r.CreatedAt, r.ReadAt, seq,
	); err != nil {
		return 0, err
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return seq, nil
}

// MarkReportReadIdempotent marks a report read ONCE, preserving the original
// read_at timestamp on duplicate calls, and bumps report_seq only on the first read.
func (s *Store) MarkReportReadIdempotent(ctx context.Context, id string, readAtMs int64) (found bool, effectiveReadAt int64, seq int64, err error) {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return false, 0, 0, err
	}
	defer tx.Rollback()

	var existingReadAt sql.NullInt64
	var existingSeq int64
	err = tx.QueryRowContext(ctx,
		`SELECT read_at, report_seq FROM analysis_reports WHERE id = ?`,
		id,
	).Scan(&existingReadAt, &existingSeq)
	if errors.Is(err, sql.ErrNoRows) {
		return false, 0, 0, nil
	}
	if err != nil {
		return false, 0, 0, err
	}
	if existingReadAt.Valid {
		// Duplicate read: keep original timestamp and sequence unchanged.
		return true, existingReadAt.Int64, existingSeq, nil
	}

	nextSeq, err := nextReportSeqTx(ctx, tx)
	if err != nil {
		return false, 0, 0, err
	}
	if _, err := tx.ExecContext(ctx,
		`UPDATE analysis_reports SET read_at = ?, report_seq = ? WHERE id = ? AND read_at IS NULL`,
		readAtMs, nextSeq, id,
	); err != nil {
		return false, 0, 0, err
	}
	if err := tx.Commit(); err != nil {
		return false, 0, 0, err
	}
	return true, readAtMs, nextSeq, nil
}

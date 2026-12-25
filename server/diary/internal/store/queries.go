package store

import (
	"compress/gzip"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"jiyibi-diary/internal/store/sqlcgen"
)

func (s *Store) ListEntriesInRange(ctx context.Context, startDay, endDay string) ([]DiaryEntry, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, day_key, created_at, updated_at, text, raw_text, source,
		       mood_json, topics_json, people_json, linked_tx_ids_json, photos_json,
		       revision, deleted_at, server_seq
		FROM diary_entries
		WHERE deleted_at IS NULL AND day_key >= ? AND day_key <= ?
		ORDER BY day_key ASC, created_at ASC;`, startDay, endDay)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]DiaryEntry, 0)
	for rows.Next() {
		e, err := scanEntry(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

func (s *Store) ListSpendingInRange(ctx context.Context, startDay, endDay string) ([]DailySpending, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT day_key, expense_cents, income_cents, tx_count, category_totals_json
		FROM daily_spending
		WHERE day_key >= ? AND day_key <= ?
		ORDER BY day_key ASC;`, startDay, endDay)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]DailySpending, 0)
	for rows.Next() {
		var sp DailySpending
		var catsJSON string
		if err := rows.Scan(&sp.DayKey, &sp.ExpenseCents, &sp.IncomeCents, &sp.TxCount, &catsJSON); err != nil {
			return nil, err
		}
		sp.CategoryTotals = map[string]int{}
		_ = json.Unmarshal([]byte(catsJSON), &sp.CategoryTotals)
		out = append(out, sp)
	}
	return out, rows.Err()
}

func (s *Store) ListReports(ctx context.Context, sinceMs int64) ([]AnalysisReport, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, period_start, period_end, title, body_markdown, created_at, read_at
		FROM analysis_reports
		WHERE created_at > ?
		ORDER BY period_end DESC, created_at DESC;`, sinceMs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]AnalysisReport, 0)
	for rows.Next() {
		r, err := scanReport(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

func (s *Store) SaveReport(ctx context.Context, r AnalysisReport) error {
	_, err := s.SaveReportWithSeq(ctx, r)
	return err
}

func (s *Store) ReportExistsForPeriod(ctx context.Context, periodStart, periodEnd string) (bool, error) {
	cnt, err := s.q.CountReportsForPeriod(ctx, sqlcgen.CountReportsForPeriodParams{
		PeriodStart: periodStart,
		PeriodEnd:   periodEnd,
	})
	return cnt > 0, err
}

func (s *Store) MarkReportRead(ctx context.Context, id string, readAtMs int64) (bool, error) {
	found, _, _, err := s.MarkReportReadIdempotent(ctx, id, readAtMs)
	return found, err
}

func (s *Store) SetMeta(ctx context.Context, key, value string) error {
	return s.q.SetMeta(ctx, sqlcgen.SetMetaParams{Key: key, Value: value})
}

func (s *Store) GetMeta(ctx context.Context, key string) string {
	val, _ := s.q.GetMeta(ctx, key)
	return val
}

func (s *Store) ListDigestsInRange(ctx context.Context, startDay, endDay string) ([]DailyDigest, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT logical_date, text, generated_at, source_fragment_ids_json, source_fingerprint,
		       edited_manually, updated_at, revision, server_seq
		FROM daily_digests
		WHERE logical_date >= ? AND logical_date <= ?
		ORDER BY logical_date ASC;`, startDay, endDay)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]DailyDigest, 0)
	for rows.Next() {
		d, err := scanDigest(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

func (s *Store) HealthStats(ctx context.Context) (HealthStats, error) {
	var hs HealthStats
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM diary_entries WHERE deleted_at IS NULL`).Scan(&hs.EntriesCount); err != nil {
		return hs, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM daily_digests`).Scan(&hs.DigestsCount); err != nil {
		return hs, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM analysis_reports`).Scan(&hs.ReportsCount); err != nil {
		return hs, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM daily_spending`).Scan(&hs.SpendingDaysCount); err != nil {
		return hs, err
	}
	_, _ = fmt.Sscanf(s.GetMeta(ctx, "last_analyze_at"), "%d", &hs.LastAnalyzeAt)
	hs.LastAnalyzeStatus = s.GetMeta(ctx, "last_analyze_status")
	hs.LastAnalyzeError = s.GetMeta(ctx, "last_analyze_error")
	_, _ = fmt.Sscanf(s.GetMeta(ctx, "last_backup_at"), "%d", &hs.LastBackupAt)
	return hs, nil
}

// Backup writes a consistent SQLite snapshot using VACUUM INTO, compresses it with gzip,
// and prunes older snapshots so at most `keep` backups remain on disk.
func (s *Store) Backup(ctx context.Context, backupDir string, keep int, now time.Time) (string, error) {
	if keep < 1 {
		keep = 7
	}
	if err := os.MkdirAll(backupDir, 0o700); err != nil {
		return "", fmt.Errorf("create backup dir: %w", err)
	}
	stamp := now.Format("20060102-150405")
	tmpSQLite := filepath.Join(backupDir, fmt.Sprintf(".tmp-diary-%s.sqlite", stamp))
	finalGZ := filepath.Join(backupDir, fmt.Sprintf("diary-%s.sqlite.gz", stamp))
	defer os.Remove(tmpSQLite)

	escapedPath := strings.ReplaceAll(tmpSQLite, "'", "''")
	if _, err := s.db.ExecContext(ctx, fmt.Sprintf("VACUUM INTO '%s';", escapedPath)); err != nil {
		return "", fmt.Errorf("vacuum into: %w", err)
	}

	in, err := os.Open(tmpSQLite)
	if err != nil {
		return "", fmt.Errorf("open snapshot: %w", err)
	}
	defer in.Close()

	out, err := os.OpenFile(finalGZ, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return "", fmt.Errorf("create gz backup: %w", err)
	}
	gz := gzip.NewWriter(out)
	if _, err := io.Copy(gz, in); err != nil {
		_ = gz.Close()
		_ = out.Close()
		_ = os.Remove(finalGZ)
		return "", fmt.Errorf("compress backup: %w", err)
	}
	if err := gz.Close(); err != nil {
		_ = out.Close()
		_ = os.Remove(finalGZ)
		return "", fmt.Errorf("close gzip: %w", err)
	}
	if err := out.Close(); err != nil {
		_ = os.Remove(finalGZ)
		return "", fmt.Errorf("close backup file: %w", err)
	}

	// Retain only the newest `keep` diary-*.sqlite.gz files.
	entries, err := os.ReadDir(backupDir)
	if err == nil {
		var files []string
		for _, e := range entries {
			if !e.IsDir() && strings.HasPrefix(e.Name(), "diary-") && strings.HasSuffix(e.Name(), ".sqlite.gz") {
				files = append(files, e.Name())
			}
		}
		sort.Strings(files)
		if len(files) > keep {
			for _, old := range files[:len(files)-keep] {
				_ = os.Remove(filepath.Join(backupDir, old))
			}
		}
	}

	_ = s.SetMeta(ctx, "last_backup_at", fmt.Sprintf("%d", now.UnixMilli()))
	return finalGZ, nil
}

// MARK: - Internal SQL helpers

func getEntryTx(ctx context.Context, tx *sql.Tx, id string) (DiaryEntry, bool, error) {
	row := tx.QueryRowContext(ctx, `
		SELECT id, day_key, created_at, updated_at, text, raw_text, source,
		       mood_json, topics_json, people_json, linked_tx_ids_json, photos_json,
		       revision, deleted_at, server_seq
		FROM diary_entries WHERE id = ? LIMIT 1;`, id)
	e, err := scanEntry(row)
	if errors.Is(err, sql.ErrNoRows) {
		return DiaryEntry{}, false, nil
	}
	if err != nil {
		return DiaryEntry{}, false, err
	}
	return e, true, nil
}

func upsertEntryTx(ctx context.Context, tx *sql.Tx, e DiaryEntry) error {
	moodJSON, _ := json.Marshal(e.Mood)
	topicsJSON, _ := json.Marshal(e.Topics)
	peopleJSON, _ := json.Marshal(e.People)
	txIDsJSON, _ := json.Marshal(e.LinkedTxIDs)
	photosJSON, _ := json.Marshal(e.Photos)
	_, err := tx.ExecContext(ctx, `
		INSERT INTO diary_entries(
			id, day_key, created_at, updated_at, text, raw_text, source,
			mood_json, topics_json, people_json, linked_tx_ids_json, photos_json,
			revision, deleted_at, server_seq
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			day_key = excluded.day_key,
			created_at = excluded.created_at,
			updated_at = excluded.updated_at,
			text = excluded.text,
			raw_text = excluded.raw_text,
			source = excluded.source,
			mood_json = excluded.mood_json,
			topics_json = excluded.topics_json,
			people_json = excluded.people_json,
			linked_tx_ids_json = excluded.linked_tx_ids_json,
			photos_json = excluded.photos_json,
			revision = excluded.revision,
			deleted_at = excluded.deleted_at,
			server_seq = excluded.server_seq;`,
		e.ID, e.DayKey, e.CreatedAt, e.UpdatedAt, e.Text, e.RawText, e.Source,
		string(moodJSON), string(topicsJSON), string(peopleJSON), string(txIDsJSON), string(photosJSON),
		e.Revision, e.DeletedAt, e.ServerSeq,
	)
	return err
}

type rowScanner interface {
	Scan(dest ...any) error
}

func scanEntry(r rowScanner) (DiaryEntry, error) {
	var e DiaryEntry
	var moodJSON, topicsJSON, peopleJSON, txJSON, photosJSON string
	var deleted sql.NullInt64
	if err := r.Scan(
		&e.ID, &e.DayKey, &e.CreatedAt, &e.UpdatedAt, &e.Text, &e.RawText, &e.Source,
		&moodJSON, &topicsJSON, &peopleJSON, &txJSON, &photosJSON,
		&e.Revision, &deleted, &e.ServerSeq,
	); err != nil {
		return e, err
	}
	if deleted.Valid {
		v := deleted.Int64
		e.DeletedAt = &v
	}
	_ = json.Unmarshal([]byte(moodJSON), &e.Mood)
	_ = json.Unmarshal([]byte(topicsJSON), &e.Topics)
	_ = json.Unmarshal([]byte(peopleJSON), &e.People)
	_ = json.Unmarshal([]byte(txJSON), &e.LinkedTxIDs)
	_ = json.Unmarshal([]byte(photosJSON), &e.Photos)
	e.normalize()
	return e, nil
}

func scanReport(r rowScanner) (AnalysisReport, error) {
	var rep AnalysisReport
	var readAt sql.NullInt64
	if err := r.Scan(&rep.ID, &rep.PeriodStart, &rep.PeriodEnd, &rep.Title, &rep.BodyMarkdown, &rep.CreatedAt, &readAt); err != nil {
		return rep, err
	}
	if readAt.Valid {
		v := readAt.Int64
		rep.ReadAt = &v
	}
	return rep, nil
}

func getDigestTx(ctx context.Context, tx *sql.Tx, logicalDate string) (DailyDigest, bool, error) {
	row := tx.QueryRowContext(ctx, `
		SELECT logical_date, text, generated_at, source_fragment_ids_json, source_fingerprint,
		       edited_manually, updated_at, revision, server_seq
		FROM daily_digests WHERE logical_date = ? LIMIT 1;`, logicalDate)
	d, err := scanDigest(row)
	if errors.Is(err, sql.ErrNoRows) {
		return DailyDigest{}, false, nil
	}
	if err != nil {
		return DailyDigest{}, false, err
	}
	return d, true, nil
}

func upsertDigestTx(ctx context.Context, tx *sql.Tx, d DailyDigest) error {
	idsJSON, _ := json.Marshal(d.SourceFragmentIDs)
	editedInt := 0
	if d.EditedManually {
		editedInt = 1
	}
	_, err := tx.ExecContext(ctx, `
		INSERT INTO daily_digests(
			logical_date, text, generated_at, source_fragment_ids_json, source_fingerprint,
			edited_manually, updated_at, revision, server_seq
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(logical_date) DO UPDATE SET
			text = excluded.text,
			generated_at = excluded.generated_at,
			source_fragment_ids_json = excluded.source_fragment_ids_json,
			source_fingerprint = excluded.source_fingerprint,
			edited_manually = excluded.edited_manually,
			updated_at = excluded.updated_at,
			revision = excluded.revision,
			server_seq = excluded.server_seq;`,
		d.LogicalDate, d.Text, d.GeneratedAt, string(idsJSON), d.SourceFingerprint,
		editedInt, d.UpdatedAt, d.Revision, d.ServerSeq,
	)
	return err
}

func scanDigest(r rowScanner) (DailyDigest, error) {
	var d DailyDigest
	var generatedAt sql.NullInt64
	var idsJSON string
	var editedInt int
	if err := r.Scan(
		&d.LogicalDate, &d.Text, &generatedAt, &idsJSON, &d.SourceFingerprint,
		&editedInt, &d.UpdatedAt, &d.Revision, &d.ServerSeq,
	); err != nil {
		return d, err
	}
	if generatedAt.Valid {
		v := generatedAt.Int64
		d.GeneratedAt = &v
	}
	d.EditedManually = editedInt != 0
	_ = json.Unmarshal([]byte(idsJSON), &d.SourceFragmentIDs)
	d.normalize()
	return d, nil
}

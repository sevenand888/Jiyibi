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
	"slices"
	"sort"
	"strings"
	"time"

	"jiyibi-diary/internal/store/sqlcgen"

	_ "modernc.org/sqlite"
)

// DiaryPhotoMeta stores only photo metadata; image binaries are NEVER stored on this server.
type DiaryPhotoMeta struct {
	ID        string  `json:"id"`
	CreatedAt int64   `json:"created_at"`
	OSSKey    *string `json:"oss_key,omitempty"`
	OSSURL    *string `json:"oss_url,omitempty"`
}

func optStrEqual(a, b *string) bool {
	av := ""
	if a != nil {
		av = *a
	}
	bv := ""
	if b != nil {
		bv = *b
	}
	return av == bv
}

func photosEqual(a, b []DiaryPhotoMeta) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i].ID != b[i].ID || a[i].CreatedAt != b[i].CreatedAt ||
			!optStrEqual(a[i].OSSKey, b[i].OSSKey) || !optStrEqual(a[i].OSSURL, b[i].OSSURL) {
			return false
		}
	}
	return true
}

type DiaryEntry struct {
	ID          string           `json:"id"`
	DayKey      string           `json:"day_key"`
	CreatedAt   int64            `json:"created_at"`
	UpdatedAt   int64            `json:"updated_at"`
	Text        string           `json:"text"`
	RawText     string           `json:"raw_text"`
	Source      string           `json:"source"`
	Mood        []string         `json:"mood"`
	Topics      []string         `json:"topics"`
	People      []string         `json:"people"`
	LinkedTxIDs []string         `json:"linked_tx_ids"`
	Photos      []DiaryPhotoMeta `json:"photos"`
	Revision    int              `json:"revision"`
	DeletedAt   *int64           `json:"deleted_at"`
	ServerSeq   int64            `json:"server_seq,omitempty"`
}

func (e *DiaryEntry) normalize() {
	if e.Mood == nil {
		e.Mood = []string{}
	}
	if e.Topics == nil {
		e.Topics = []string{}
	}
	if e.People == nil {
		e.People = []string{}
	}
	if e.LinkedTxIDs == nil {
		e.LinkedTxIDs = []string{}
	}
	if e.Photos == nil {
		e.Photos = []DiaryPhotoMeta{}
	} else {
		// Sanitize metadata-only fields (strip whitespace on optional OSS fields).
		clean := make([]DiaryPhotoMeta, 0, len(e.Photos))
		for _, p := range e.Photos {
			p.ID = strings.ToLower(strings.TrimSpace(p.ID))
			if p.ID == "" {
				continue
			}
			if p.OSSKey != nil {
				v := strings.TrimSpace(*p.OSSKey)
				if v == "" {
					p.OSSKey = nil
				} else {
					p.OSSKey = &v
				}
			}
			if p.OSSURL != nil {
				v := strings.TrimSpace(*p.OSSURL)
				if v == "" {
					p.OSSURL = nil
				} else {
					p.OSSURL = &v
				}
			}
			clean = append(clean, p)
		}
		e.Photos = clean
	}
	if e.Source == "" {
		e.Source = "text"
	}
	if e.Revision < 1 {
		e.Revision = 1
	}
}

func (e DiaryEntry) contentEqual(o DiaryEntry) bool {
	if e.DayKey != o.DayKey || e.Text != o.Text || e.RawText != o.RawText || e.Source != o.Source {
		return false
	}
	if !slices.Equal(e.Mood, o.Mood) || !slices.Equal(e.Topics, o.Topics) ||
		!slices.Equal(e.People, o.People) || !slices.Equal(e.LinkedTxIDs, o.LinkedTxIDs) ||
		!photosEqual(e.Photos, o.Photos) {
		return false
	}
	if (e.DeletedAt == nil) != (o.DeletedAt == nil) {
		return false
	}
	if e.DeletedAt != nil && o.DeletedAt != nil && *e.DeletedAt != *o.DeletedAt {
		return false
	}
	return true
}

type DailySpending struct {
	DayKey         string         `json:"day_key"`
	ExpenseCents   int64          `json:"expense_cents"`
	IncomeCents    int64          `json:"income_cents"`
	TxCount        int            `json:"tx_count"`
	CategoryTotals map[string]int `json:"category_totals"`
}

type AnalysisReport struct {
	ID           string `json:"id"`
	PeriodStart  string `json:"period_start"`
	PeriodEnd    string `json:"period_end"`
	Title        string `json:"title"`
	BodyMarkdown string `json:"body_markdown"`
	CreatedAt    int64  `json:"created_at"`
	ReadAt       *int64 `json:"read_at"`
}

type SyncConflict struct {
	ID          string     `json:"id"`
	Reason      string     `json:"reason"`
	ServerEntry DiaryEntry `json:"server_entry"`
}

// DailyDigest stores an independently organized plain-text summary for a logical day.
type DailyDigest struct {
	LogicalDate       string   `json:"logical_date"`
	Text              string   `json:"text"`
	GeneratedAt       *int64   `json:"generated_at"`
	SourceFragmentIDs []string `json:"source_fragment_ids"`
	SourceFingerprint string   `json:"source_fingerprint"`
	EditedManually    bool     `json:"edited_manually"`
	UpdatedAt         int64    `json:"updated_at"`
	Revision          int      `json:"revision"`
	ServerSeq         int64    `json:"server_seq,omitempty"`
}

func (d *DailyDigest) normalize() {
	d.LogicalDate = strings.TrimSpace(d.LogicalDate)
	if d.SourceFragmentIDs == nil {
		d.SourceFragmentIDs = []string{}
	} else {
		clean := make([]string, 0, len(d.SourceFragmentIDs))
		for _, id := range d.SourceFragmentIDs {
			v := strings.ToLower(strings.TrimSpace(id))
			if v != "" {
				clean = append(clean, v)
			}
		}
		d.SourceFragmentIDs = clean
	}
	if d.Revision < 1 {
		d.Revision = 1
	}
}

func (d DailyDigest) contentEqual(o DailyDigest) bool {
	if d.LogicalDate != o.LogicalDate || d.Text != o.Text ||
		d.SourceFingerprint != o.SourceFingerprint || d.EditedManually != o.EditedManually {
		return false
	}
	if (d.GeneratedAt == nil) != (o.GeneratedAt == nil) {
		return false
	}
	if d.GeneratedAt != nil && o.GeneratedAt != nil && *d.GeneratedAt != *o.GeneratedAt {
		return false
	}
	aIDs := append([]string(nil), d.SourceFragmentIDs...)
	bIDs := append([]string(nil), o.SourceFragmentIDs...)
	sort.Strings(aIDs)
	sort.Strings(bIDs)
	return slices.Equal(aIDs, bIDs)
}

type DigestConflict struct {
	LogicalDate  string      `json:"logical_date"`
	Reason       string      `json:"reason"`
	ServerDigest DailyDigest `json:"server_digest"`
}

type SyncRequest struct {
	Cursor        int64             `json:"cursor"`
	Entries       []DiaryEntry      `json:"entries"`
	DailySpending []DailySpending   `json:"daily_spending"`
	RecentTxs     []FinanceTxRecord `json:"recent_txs,omitempty"`
	ReportsSince  int64             `json:"reports_since"`
	DigestCursor  int64             `json:"digest_cursor"`
	Digests       []DailyDigest     `json:"digests"`
}

type SyncResponse struct {
	ServerCursor      int64            `json:"server_cursor"`
	ServerTime        int64            `json:"server_time"`
	AcceptedIDs       []string         `json:"accepted_ids"`
	Conflicts         []SyncConflict   `json:"conflicts"`
	Changes           []DiaryEntry     `json:"changes"`
	Reports           []AnalysisReport `json:"reports"`
	DigestCursor      int64            `json:"digest_cursor"`
	DigestAcceptedIDs []string         `json:"digest_accepted_ids"`
	DigestConflicts   []DigestConflict `json:"digest_conflicts"`
	DigestChanges     []DailyDigest    `json:"digest_changes"`
}

type HealthStats struct {
	EntriesCount      int
	DigestsCount      int
	ReportsCount      int
	SpendingDaysCount int
	LastAnalyzeAt     int64
	LastAnalyzeStatus string
	LastAnalyzeError  string
	LastBackupAt      int64
}

type Store struct {
	db     *sql.DB
	dbPath string
	// q holds sqlc-generated queries for settled CRUD (P1-5 pilot);
	// everything else stays hand-written SQL in this package.
	q *sqlcgen.Queries
}

func Open(dbPath string) (*Store, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o700); err != nil {
		return nil, fmt.Errorf("create db dir: %w", err)
	}
	dsn := dbPath + "?_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)&_pragma=foreign_keys(1)&_pragma=synchronous(NORMAL)"
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	// Single writer pool prevents SQLite lock contention on low-memory VPS.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	s := &Store{db: db, dbPath: dbPath, q: sqlcgen.New(db)}
	if err := s.migrate(context.Background()); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error {
	return s.db.Close()
}

func (s *Store) ensureColumn(ctx context.Context, table, column, def string) error {
	rows, err := s.db.QueryContext(ctx, fmt.Sprintf("PRAGMA table_info(%s);", table))
	if err != nil {
		return fmt.Errorf("pragma table_info(%s): %w", table, err)
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, colType string
		var notNull int
		var dflt sql.NullString
		var pk int
		if err := rows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk); err != nil {
			return err
		}
		if name == column {
			return nil
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	if _, err := s.db.ExecContext(ctx, fmt.Sprintf("ALTER TABLE %s ADD COLUMN %s %s;", table, column, def)); err != nil {
		return fmt.Errorf("alter table %s add %s: %w", table, column, err)
	}
	return nil
}

func (s *Store) Sync(ctx context.Context, req SyncRequest, nowMs int64) (SyncResponse, error) {
	resp := SyncResponse{
		ServerTime:        nowMs,
		AcceptedIDs:       make([]string, 0),
		Conflicts:         make([]SyncConflict, 0),
		Changes:           make([]DiaryEntry, 0),
		Reports:           make([]AnalysisReport, 0),
		DigestAcceptedIDs: make([]string, 0),
		DigestConflicts:   make([]DigestConflict, 0),
		DigestChanges:     make([]DailyDigest, 0),
	}

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return resp, err
	}
	defer tx.Rollback()

	var currentSeq int64
	if err := tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM server_meta WHERE key = 'seq'`).Scan(&currentSeq); err != nil {
		return resp, err
	}
	var currentDigestSeq int64
	if err := tx.QueryRowContext(ctx, `SELECT CAST(value AS INTEGER) FROM server_meta WHERE key = 'digest_seq'`).Scan(&currentDigestSeq); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			currentDigestSeq = 0
		} else {
			return resp, err
		}
	}

	pushedAccepted := make(map[string]struct{}, len(req.Entries))
	pushedConflicts := make(map[string]struct{}, len(req.Entries))

	for _, incoming := range req.Entries {
		incoming.ID = strings.ToLower(strings.TrimSpace(incoming.ID))
		if incoming.ID == "" || incoming.DayKey == "" {
			continue
		}
		incoming.normalize()

		existing, found, err := getEntryTx(ctx, tx, incoming.ID)
		if err != nil {
			return resp, err
		}

		if !found {
			currentSeq++
			incoming.ServerSeq = currentSeq
			if err := upsertEntryTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
			pushedAccepted[incoming.ID] = struct{}{}
			continue
		}

		existing.normalize()
		switch {
		case incoming.Revision > existing.Revision:
			currentSeq++
			incoming.ServerSeq = currentSeq
			if err := upsertEntryTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
			pushedAccepted[incoming.ID] = struct{}{}

		case incoming.Revision == existing.Revision:
			if incoming.contentEqual(existing) {
				resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
				pushedAccepted[incoming.ID] = struct{}{}
			} else if incoming.UpdatedAt > existing.UpdatedAt {
				currentSeq++
				incoming.ServerSeq = currentSeq
				if err := upsertEntryTx(ctx, tx, incoming); err != nil {
					return resp, err
				}
				resp.AcceptedIDs = append(resp.AcceptedIDs, incoming.ID)
				pushedAccepted[incoming.ID] = struct{}{}
			} else {
				if _, duplicate := pushedConflicts[incoming.ID]; duplicate {
					continue
				}
				pushedConflicts[incoming.ID] = struct{}{}
				resp.Conflicts = append(resp.Conflicts, SyncConflict{
					ID:          incoming.ID,
					Reason:      "same_revision_conflict",
					ServerEntry: existing,
				})
			}

		default:
			// incoming.Revision < existing.Revision: keep server newer revision and surface conflict
			if _, duplicate := pushedConflicts[incoming.ID]; duplicate {
				continue
			}
			pushedConflicts[incoming.ID] = struct{}{}
			resp.Conflicts = append(resp.Conflicts, SyncConflict{
				ID:          incoming.ID,
				Reason:      "server_newer_revision",
				ServerEntry: existing,
			})
		}
	}

	if _, err := tx.ExecContext(ctx, `UPDATE server_meta SET value = ? WHERE key = 'seq'`, fmt.Sprintf("%d", currentSeq)); err != nil {
		return resp, err
	}

	pushedDigestAccepted := make(map[string]struct{}, len(req.Digests))
	pushedDigestConflicts := make(map[string]struct{}, len(req.Digests))
	for _, incoming := range req.Digests {
		incoming.normalize()
		if incoming.LogicalDate == "" {
			continue
		}
		existing, found, err := getDigestTx(ctx, tx, incoming.LogicalDate)
		if err != nil {
			return resp, err
		}
		if !found {
			currentDigestSeq++
			incoming.ServerSeq = currentDigestSeq
			if err := upsertDigestTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
			pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
			continue
		}
		existing.normalize()
		switch {
		case incoming.Revision > existing.Revision:
			currentDigestSeq++
			incoming.ServerSeq = currentDigestSeq
			if err := upsertDigestTx(ctx, tx, incoming); err != nil {
				return resp, err
			}
			resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
			pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
		case incoming.Revision == existing.Revision:
			if incoming.contentEqual(existing) {
				resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
				pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
			} else if incoming.UpdatedAt > existing.UpdatedAt {
				currentDigestSeq++
				incoming.ServerSeq = currentDigestSeq
				if err := upsertDigestTx(ctx, tx, incoming); err != nil {
					return resp, err
				}
				resp.DigestAcceptedIDs = append(resp.DigestAcceptedIDs, incoming.LogicalDate)
				pushedDigestAccepted[incoming.LogicalDate] = struct{}{}
			} else {
				if _, duplicate := pushedDigestConflicts[incoming.LogicalDate]; duplicate {
					continue
				}
				pushedDigestConflicts[incoming.LogicalDate] = struct{}{}
				resp.DigestConflicts = append(resp.DigestConflicts, DigestConflict{
					LogicalDate:  incoming.LogicalDate,
					Reason:       "same_revision_conflict",
					ServerDigest: existing,
				})
			}
		default:
			if _, duplicate := pushedDigestConflicts[incoming.LogicalDate]; duplicate {
				continue
			}
			pushedDigestConflicts[incoming.LogicalDate] = struct{}{}
			resp.DigestConflicts = append(resp.DigestConflicts, DigestConflict{
				LogicalDate:  incoming.LogicalDate,
				Reason:       "server_newer_revision",
				ServerDigest: existing,
			})
		}
	}

	if _, err := tx.ExecContext(ctx, `
		INSERT INTO server_meta(key, value) VALUES ('digest_seq', ?)
		ON CONFLICT(key) DO UPDATE SET value = excluded.value;`,
		fmt.Sprintf("%d", currentDigestSeq),
	); err != nil {
		return resp, err
	}

	// Upsert aggregated daily spending (no merchant/note details exist in schema).
	for _, sp := range req.DailySpending {
		dayKey := strings.TrimSpace(sp.DayKey)
		if dayKey == "" {
			continue
		}
		if sp.CategoryTotals == nil {
			sp.CategoryTotals = map[string]int{}
		}
		catsJSON, err := json.Marshal(sp.CategoryTotals)
		if err != nil {
			return resp, err
		}
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO daily_spending(day_key, expense_cents, income_cents, tx_count, category_totals_json, updated_at)
			VALUES (?, ?, ?, ?, ?, ?)
			ON CONFLICT(day_key) DO UPDATE SET
				expense_cents = excluded.expense_cents,
				income_cents = excluded.income_cents,
				tx_count = excluded.tx_count,
				category_totals_json = excluded.category_totals_json,
				updated_at = excluded.updated_at;`,
			dayKey, sp.ExpenseCents, sp.IncomeCents, sp.TxCount, string(catsJSON), nowMs,
		); err != nil {
			return resp, err
		}
	}

	// Upsert recent finance transaction metadata (never contains diary text).
	for _, ftx := range req.RecentTxs {
		id := strings.ToLower(strings.TrimSpace(ftx.ID))
		dayKey := strings.TrimSpace(ftx.DayKey)
		if id == "" || dayKey == "" || ftx.AmountCents <= 0 {
			continue
		}
		txType := strings.TrimSpace(ftx.Type)
		if txType != "收入" && txType != "income" {
			txType = "支出"
		} else {
			txType = "收入"
		}
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO finance_tx_index(
				id, day_key, tx_time, type, amount_cents, category, merchant, note, platform, source, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(id) DO UPDATE SET
				day_key = excluded.day_key,
				tx_time = excluded.tx_time,
				type = excluded.type,
				amount_cents = excluded.amount_cents,
				category = excluded.category,
				merchant = excluded.merchant,
				note = excluded.note,
				platform = excluded.platform,
				source = excluded.source,
				updated_at = excluded.updated_at;`,
			id, dayKey, ftx.TxTime, txType, ftx.AmountCents,
			strings.TrimSpace(ftx.Category), strings.TrimSpace(ftx.Merchant),
			strings.TrimSpace(ftx.Note), strings.TrimSpace(ftx.Platform),
			strings.TrimSpace(ftx.Source), nowMs,
		); err != nil {
			return resp, err
		}
	}
	if len(req.RecentTxs) > 0 {
		cutoffMs := nowMs - int64(90*24)*int64(time.Hour/time.Millisecond)
		_, _ = tx.ExecContext(ctx, `DELETE FROM finance_tx_index WHERE tx_time > 0 AND tx_time < ?;`, cutoffMs)
	}

	// Pull changes newer than cursor (skipping rows just accepted from this same request).
	rows, err := tx.QueryContext(ctx, `
		SELECT id, day_key, created_at, updated_at, text, raw_text, source,
		       mood_json, topics_json, people_json, linked_tx_ids_json, photos_json,
		       revision, deleted_at, server_seq
		FROM diary_entries
		WHERE server_seq > ?
		ORDER BY server_seq ASC;`, req.Cursor)
	if err != nil {
		return resp, err
	}
	for rows.Next() {
		entry, err := scanEntry(rows)
		if err != nil {
			rows.Close()
			return resp, err
		}
		if _, skip := pushedAccepted[entry.ID]; skip {
			continue
		}
		if _, skip := pushedConflicts[entry.ID]; skip {
			continue
		}
		resp.Changes = append(resp.Changes, entry)
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return resp, err
	}
	if err := rows.Close(); err != nil {
		return resp, err
	}

	// Pull new analysis reports since client timestamp.
	rRows, err := tx.QueryContext(ctx, `
		SELECT id, period_start, period_end, title, body_markdown, created_at, read_at
		FROM analysis_reports
		WHERE created_at > ?
		ORDER BY period_end DESC, created_at DESC;`, req.ReportsSince)
	if err != nil {
		return resp, err
	}
	for rRows.Next() {
		rep, err := scanReport(rRows)
		if err != nil {
			rRows.Close()
			return resp, err
		}
		resp.Reports = append(resp.Reports, rep)
	}
	if err := rRows.Err(); err != nil {
		rRows.Close()
		return resp, err
	}
	if err := rRows.Close(); err != nil {
		return resp, err
	}

	// Pull daily digest changes newer than digest_cursor.
	dRows, err := tx.QueryContext(ctx, `
		SELECT logical_date, text, generated_at, source_fragment_ids_json, source_fingerprint,
		       edited_manually, updated_at, revision, server_seq
		FROM daily_digests
		WHERE server_seq > ?
		ORDER BY server_seq ASC;`, req.DigestCursor)
	if err != nil {
		return resp, err
	}
	for dRows.Next() {
		d, err := scanDigest(dRows)
		if err != nil {
			dRows.Close()
			return resp, err
		}
		if _, skip := pushedDigestAccepted[d.LogicalDate]; skip {
			continue
		}
		if _, skip := pushedDigestConflicts[d.LogicalDate]; skip {
			continue
		}
		resp.DigestChanges = append(resp.DigestChanges, d)
	}
	if err := dRows.Err(); err != nil {
		dRows.Close()
		return resp, err
	}
	if err := dRows.Close(); err != nil {
		return resp, err
	}

	resp.ServerCursor = currentSeq
	resp.DigestCursor = currentDigestSeq
	if err := tx.Commit(); err != nil {
		return resp, err
	}
	return resp, nil
}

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
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO analysis_reports(id, period_start, period_end, title, body_markdown, created_at, read_at)
		VALUES (?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			period_start = excluded.period_start,
			period_end = excluded.period_end,
			title = excluded.title,
			body_markdown = excluded.body_markdown,
			created_at = excluded.created_at,
			read_at = COALESCE(analysis_reports.read_at, excluded.read_at);`,
		r.ID, r.PeriodStart, r.PeriodEnd, r.Title, r.BodyMarkdown, r.CreatedAt, r.ReadAt,
	)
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
	affected, err := s.q.MarkReportRead(ctx, sqlcgen.MarkReportReadParams{
		ReadAt: sql.NullInt64{Int64: readAtMs, Valid: true},
		ID:     id,
	})
	if err != nil {
		return false, err
	}
	return affected > 0, nil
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

package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

// Work-session cards derived from iRecorder keyboard records
// . A card is one continuous work segment: start/end,
// main apps, typed vs pasted counts, and a one-line AI summary. Raw typed
// text is never stored in this database — summaries are produced from
// redacted text during import, and originals stay in OSS.
const (
	WorkCardStatusPending   = "pending"
	WorkCardStatusConfirmed = "confirmed"
	WorkCardStatusDismissed = "dismissed"

	WorkSummaryDone    = "done"
	WorkSummaryPending = "pending"
	WorkSummaryError   = "error"
	WorkSummaryNoAI    = "pending_no_ai"
)

type WorkSessionCard struct {
	ID            string   `json:"id"`
	DayKey        string   `json:"day_key"`
	Ordinal       int      `json:"ordinal"`
	StartAt       int64    `json:"start_at"` // Unix ms
	EndAt         int64    `json:"end_at"`   // Unix ms
	MainApps      []string `json:"main_apps"`
	EventCount    int      `json:"event_count"`
	TypeCount     int      `json:"type_count"`
	PasteCount    int      `json:"paste_count"`
	Summary       string   `json:"summary"`
	SummaryStatus string   `json:"summary_status"` // done | pending | pending_no_ai | error
	Status        string   `json:"status"`         // pending | confirmed | dismissed
	SourceKeys    []string `json:"source_keys,omitempty"`
	CreatedAt     int64    `json:"created_at"`
	UpdatedAt     int64    `json:"updated_at"`
}

// IRecorderDay is the per-day import ledger: counts and the source-object
// fingerprint that makes re-imports skip unchanged days entirely.
type IRecorderDay struct {
	DayKey         string   `json:"day_key"`
	EventCount     int      `json:"event_count"`
	TypeCount      int      `json:"type_count"`
	PasteCount     int      `json:"paste_count"`
	DuplicateCount int      `json:"duplicate_count"`
	InvalidCount   int      `json:"invalid_count"`
	FirstAt        int64    `json:"first_at"`
	LastAt         int64    `json:"last_at"`
	SourceKeys     []string `json:"source_keys"`
	Fingerprint    string   `json:"-"`
	SummaryStatus  string   `json:"summary_status"`
	LastError      string   `json:"last_error,omitempty"`
	UpdatedAt      int64    `json:"updated_at"`
}

func (s *Store) GetIRecorderDay(ctx context.Context, dayKey string) (IRecorderDay, bool, error) {
	var d IRecorderDay
	var keysJSON string
	err := s.db.QueryRowContext(ctx, `
		SELECT day_key, event_count, type_count, paste_count, duplicate_count, invalid_count,
		       first_at, last_at, source_keys_json, fingerprint, summary_status, last_error, updated_at
		FROM irecorder_days WHERE day_key = ?;`, dayKey).Scan(
		&d.DayKey, &d.EventCount, &d.TypeCount, &d.PasteCount, &d.DuplicateCount, &d.InvalidCount,
		&d.FirstAt, &d.LastAt, &keysJSON, &d.Fingerprint, &d.SummaryStatus, &d.LastError, &d.UpdatedAt,
	)
	if err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return IRecorderDay{}, false, nil
		}
		return IRecorderDay{}, false, err
	}
	_ = json.Unmarshal([]byte(keysJSON), &d.SourceKeys)
	if d.SourceKeys == nil {
		d.SourceKeys = []string{}
	}
	return d, true, nil
}

func (s *Store) UpsertIRecorderDay(ctx context.Context, d IRecorderDay) error {
	keysJSON, _ := json.Marshal(d.SourceKeys)
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO irecorder_days(
			day_key, event_count, type_count, paste_count, duplicate_count, invalid_count,
			first_at, last_at, source_keys_json, fingerprint, summary_status, last_error, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(day_key) DO UPDATE SET
			event_count = excluded.event_count,
			type_count = excluded.type_count,
			paste_count = excluded.paste_count,
			duplicate_count = excluded.duplicate_count,
			invalid_count = excluded.invalid_count,
			first_at = excluded.first_at,
			last_at = excluded.last_at,
			source_keys_json = excluded.source_keys_json,
			fingerprint = excluded.fingerprint,
			summary_status = excluded.summary_status,
			last_error = excluded.last_error,
			updated_at = excluded.updated_at;`,
		d.DayKey, d.EventCount, d.TypeCount, d.PasteCount, d.DuplicateCount, d.InvalidCount,
		d.FirstAt, d.LastAt, string(keysJSON), d.Fingerprint, d.SummaryStatus, d.LastError, d.UpdatedAt,
	)
	return err
}

// SeenEventDays returns event_id -> day_key for the given IDs that were
// already imported. IDs seen on the same day are re-included when that day
// is reprocessed (e.g. summary retry); IDs seen on another day are
// cross-day duplicates and skipped.
func (s *Store) SeenEventDays(ctx context.Context, eventIDs []string) (map[string]string, error) {
	out := make(map[string]string)
	const chunk = 400
	for start := 0; start < len(eventIDs); start += chunk {
		end := min(start+chunk, len(eventIDs))
		batch := eventIDs[start:end]
		placeholders := strings.TrimSuffix(strings.Repeat("?,", len(batch)), ",")
		args := make([]any, len(batch))
		for i, id := range batch {
			args[i] = id
		}
		rows, err := s.db.QueryContext(ctx,
			`SELECT event_id, day_key FROM irecorder_events_seen WHERE event_id IN (`+placeholders+`);`, args...)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var id, day string
			if err := rows.Scan(&id, &day); err != nil {
				rows.Close()
				return nil, err
			}
			out[id] = day
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return nil, err
		}
		rows.Close()
	}
	return out, nil
}

// MarkEventsSeen records imported event IDs (IDs only, never text).
// Returns how many were newly inserted.
func (s *Store) MarkEventsSeen(ctx context.Context, dayKey, sourceKey string, eventIDs []string, nowMs int64) (int, error) {
	if len(eventIDs) == 0 {
		return 0, nil
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	stmt, err := tx.PrepareContext(ctx, `
		INSERT OR IGNORE INTO irecorder_events_seen(event_id, day_key, source_key, seen_at)
		VALUES (?, ?, ?, ?);`)
	if err != nil {
		return 0, err
	}
	defer stmt.Close()
	inserted := 0
	for _, id := range eventIDs {
		res, err := stmt.ExecContext(ctx, id, dayKey, sourceKey, nowMs)
		if err != nil {
			return inserted, err
		}
		if n, _ := res.RowsAffected(); n > 0 {
			inserted++
		}
	}
	return inserted, tx.Commit()
}

// ReplaceWorkCardsForDay upserts the day's cards by (day_key, ordinal),
// preserving each existing card's confirmation status and creation time.
// Pending cards beyond the new set are removed; confirmed/dismissed ones
// are kept so a re-segmentation never resurrects or deletes the user's call.
func (s *Store) ReplaceWorkCardsForDay(ctx context.Context, dayKey string, cards []WorkSessionCard, nowMs int64) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, c := range cards {
		appsJSON, _ := json.Marshal(c.MainApps)
		keysJSON, _ := json.Marshal(c.SourceKeys)
		status := c.Status
		if status == "" {
			status = WorkCardStatusPending
		}
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO work_session_cards(
				id, day_key, ordinal, start_at, end_at, main_apps_json,
				event_count, type_count, paste_count, summary, summary_status,
				status, source_keys_json, created_at, updated_at
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(day_key, ordinal) DO UPDATE SET
				start_at = excluded.start_at,
				end_at = excluded.end_at,
				main_apps_json = excluded.main_apps_json,
				event_count = excluded.event_count,
				type_count = excluded.type_count,
				paste_count = excluded.paste_count,
				summary = excluded.summary,
				summary_status = excluded.summary_status,
				source_keys_json = excluded.source_keys_json,
				updated_at = excluded.updated_at;`,
			c.ID, dayKey, c.Ordinal, c.StartAt, c.EndAt, string(appsJSON),
			c.EventCount, c.TypeCount, c.PasteCount, c.Summary, c.SummaryStatus,
			status, string(keysJSON), nowMs, nowMs,
		); err != nil {
			return err
		}
	}
	if _, err := tx.ExecContext(ctx, `
		DELETE FROM work_session_cards
		WHERE day_key = ? AND ordinal >= ? AND status = ?;`,
		dayKey, len(cards), WorkCardStatusPending); err != nil {
		return err
	}
	return tx.Commit()
}

const workCardColumns = `id, day_key, ordinal, start_at, end_at, main_apps_json,
	event_count, type_count, paste_count, summary, summary_status, status,
	source_keys_json, created_at, updated_at`

func scanWorkCard(scan func(...any) error) (WorkSessionCard, error) {
	var c WorkSessionCard
	var appsJSON, keysJSON string
	err := scan(&c.ID, &c.DayKey, &c.Ordinal, &c.StartAt, &c.EndAt, &appsJSON,
		&c.EventCount, &c.TypeCount, &c.PasteCount, &c.Summary, &c.SummaryStatus,
		&c.Status, &keysJSON, &c.CreatedAt, &c.UpdatedAt)
	if err != nil {
		return c, err
	}
	_ = json.Unmarshal([]byte(appsJSON), &c.MainApps)
	_ = json.Unmarshal([]byte(keysJSON), &c.SourceKeys)
	if c.MainApps == nil {
		c.MainApps = []string{}
	}
	return c, nil
}

// ListWorkCards returns cards newest day first. status "" or "all" means
// every status; dayKey "" means every day.
func (s *Store) ListWorkCards(ctx context.Context, status, dayKey string, limit int) ([]WorkSessionCard, error) {
	if limit <= 0 || limit > 500 {
		limit = 200
	}
	query := `SELECT ` + workCardColumns + ` FROM work_session_cards WHERE 1=1`
	args := []any{}
	if status != "" && status != "all" {
		query += ` AND status = ?`
		args = append(args, status)
	}
	if dayKey != "" {
		query += ` AND day_key = ?`
		args = append(args, dayKey)
	}
	query += ` ORDER BY day_key DESC, ordinal ASC LIMIT ?;`
	args = append(args, limit)
	rows, err := s.db.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]WorkSessionCard, 0)
	for rows.Next() {
		c, err := scanWorkCard(rows.Scan)
		if err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

// ListWorkCardsInRange returns non-dismissed cards for weekly analysis.
func (s *Store) ListWorkCardsInRange(ctx context.Context, startDay, endDay string) ([]WorkSessionCard, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+workCardColumns+` FROM work_session_cards
		WHERE day_key >= ? AND day_key <= ? AND status != ?
		ORDER BY day_key ASC, ordinal ASC;`, startDay, endDay, WorkCardStatusDismissed)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]WorkSessionCard, 0)
	for rows.Next() {
		c, err := scanWorkCard(rows.Scan)
		if err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func (s *Store) ResolveWorkCard(ctx context.Context, id, action string, nowMs int64) (bool, error) {
	var newStatus string
	switch strings.ToLower(strings.TrimSpace(action)) {
	case "accept", "confirm", "confirmed":
		newStatus = WorkCardStatusConfirmed
	case "dismiss", "dismissed", "ignore":
		newStatus = WorkCardStatusDismissed
	case "pending", "reopen":
		newStatus = WorkCardStatusPending
	default:
		return false, fmt.Errorf("invalid action %q (must be confirm, dismiss or pending)", action)
	}
	res, err := s.db.ExecContext(ctx, `
		UPDATE work_session_cards SET status = ?, updated_at = ? WHERE id = ?;`,
		newStatus, nowMs, strings.TrimSpace(id))
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

type IRecorderStats struct {
	DaysCount       int    `json:"days_count"`
	CardsCount      int    `json:"cards_count"`
	PendingCards    int    `json:"pending_cards"`
	EventsSeen      int    `json:"events_seen"`
	LatestDayKey    string `json:"latest_day_key,omitempty"`
	LastImportAt    int64  `json:"last_import_at"`
	LastImportState string `json:"last_import_status,omitempty"`
	LastImportError string `json:"last_import_error,omitempty"`
}

func (s *Store) IRecorderStats(ctx context.Context) (IRecorderStats, error) {
	var st IRecorderStats
	_, _ = fmt.Sscanf(s.GetMeta(ctx, "irecorder_last_import_at"), "%d", &st.LastImportAt)
	st.LastImportState = s.GetMeta(ctx, "irecorder_last_import_status")
	st.LastImportError = s.GetMeta(ctx, "irecorder_last_import_error")
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM irecorder_days;`).Scan(&st.DaysCount); err != nil {
		return st, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM work_session_cards;`).Scan(&st.CardsCount); err != nil {
		return st, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM work_session_cards WHERE status = ?;`, WorkCardStatusPending).Scan(&st.PendingCards); err != nil {
		return st, err
	}
	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM irecorder_events_seen;`).Scan(&st.EventsSeen); err != nil {
		return st, err
	}
	_ = s.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(day_key), '') FROM irecorder_days;`).Scan(&st.LatestDayKey)
	return st, nil
}

func (s *Store) RecordIRecorderImportMeta(ctx context.Context, runAtMs int64, status, errMsg string) {
	_ = s.SetMeta(ctx, "irecorder_last_import_at", fmt.Sprintf("%d", runAtMs))
	_ = s.SetMeta(ctx, "irecorder_last_import_status", status)
	_ = s.SetMeta(ctx, "irecorder_last_import_error", errMsg)
}

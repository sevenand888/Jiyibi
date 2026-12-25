package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
)

// OSSScanCheckpoint tracks resumable marker progress for a single (purpose, prefix)
// scan without holding all objects in memory.
type OSSScanCheckpoint struct {
	Purpose      string `json:"purpose"`
	Prefix       string `json:"prefix"`
	Generation   int64  `json:"generation"`
	Marker       string `json:"marker"`
	LastKey      string `json:"last_key"`
	LastETag     string `json:"last_etag"`
	ScannedCount int    `json:"scanned_count"`
	Status       string `json:"status"`
	UpdatedAt    int64  `json:"updated_at"`
}

func (s *Store) GetOSSScanCheckpoint(ctx context.Context, purpose, prefix string) (OSSScanCheckpoint, bool, error) {
	var cp OSSScanCheckpoint
	err := s.db.QueryRowContext(ctx, `
		SELECT purpose, prefix, generation, marker, last_key, last_etag, scanned_count, status, updated_at
		FROM oss_scan_checkpoints WHERE purpose = ? AND prefix = ?;`,
		strings.TrimSpace(purpose), strings.TrimSpace(prefix),
	).Scan(&cp.Purpose, &cp.Prefix, &cp.Generation, &cp.Marker, &cp.LastKey, &cp.LastETag, &cp.ScannedCount, &cp.Status, &cp.UpdatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return OSSScanCheckpoint{}, false, nil
	}
	if err != nil {
		return OSSScanCheckpoint{}, false, err
	}
	return cp, true, nil
}

func (s *Store) SaveOSSScanCheckpoint(ctx context.Context, cp OSSScanCheckpoint) error {
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO oss_scan_checkpoints(purpose, prefix, generation, marker, last_key, last_etag, scanned_count, status, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(purpose, prefix) DO UPDATE SET
			generation = excluded.generation,
			marker = excluded.marker,
			last_key = excluded.last_key,
			last_etag = excluded.last_etag,
			scanned_count = excluded.scanned_count,
			status = excluded.status,
			updated_at = excluded.updated_at;`,
		strings.TrimSpace(cp.Purpose), strings.TrimSpace(cp.Prefix), cp.Generation,
		cp.Marker, cp.LastKey, cp.LastETag, cp.ScannedCount, cp.Status, cp.UpdatedAt,
	)
	return err
}

// ReplaceWorkCardsWithSegmentIdentity upserts cards by stable segment_key when
// present so confirmed/dismissed decisions survive ordinal shifts during
// re-segmentation. Pending cards without a matching segment are removed cleanly;
// confirmed/dismissed cards are always retained.
func (s *Store) ReplaceWorkCardsWithSegmentIdentity(ctx context.Context, dayKey string, cards []WorkSessionCard, segmentKeys map[string]string, nowMs int64) error {
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()

	// Load existing user decisions by segment_key for this day.
	existingStatus := make(map[string]string)
	existingCreated := make(map[string]int64)
	rows, err := tx.QueryContext(ctx, `
		SELECT segment_key, status, created_at FROM work_session_cards
		WHERE day_key = ? AND segment_key != '';`, dayKey)
	if err != nil {
		return err
	}
	for rows.Next() {
		var seg, status string
		var created int64
		if err := rows.Scan(&seg, &status, &created); err != nil {
			rows.Close()
			return err
		}
		existingStatus[seg] = status
		existingCreated[seg] = created
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return err
	}
	rows.Close()

	// Delete only pending cards before reinserting the updated pending/merged set;
	// keep confirmed/dismissed cards untouched unless matched by segment_key.
	if _, err := tx.ExecContext(ctx, `
		DELETE FROM work_session_cards WHERE day_key = ? AND status = ?;`,
		dayKey, WorkCardStatusPending); err != nil {
		return err
	}

	// Find max existing ordinal held by confirmed/dismissed cards to avoid UNIQUE(day_key, ordinal) collisions.
	var maxKeptOrdinal int = -1
	_ = tx.QueryRowContext(ctx, `
		SELECT COALESCE(MAX(ordinal), -1) FROM work_session_cards WHERE day_key = ?;`, dayKey).Scan(&maxKeptOrdinal)

	for _, c := range cards {
		seg := strings.TrimSpace(segmentKeys[c.ID])
		appsJSON, _ := json.Marshal(c.MainApps)
		keysJSON, _ := json.Marshal(c.SourceKeys)
		status := c.Status
		if status == "" {
			status = WorkCardStatusPending
		}
		created := nowMs
		if prevStatus, ok := existingStatus[seg]; ok && seg != "" {
			if prevStatus == WorkCardStatusConfirmed || prevStatus == WorkCardStatusDismissed {
				// Update metadata on the existing decided card by segment_key without changing its decision or ID.
				if _, err := tx.ExecContext(ctx, `
					UPDATE work_session_cards
					SET start_at = ?, end_at = ?, main_apps_json = ?, event_count = ?,
					    type_count = ?, paste_count = ?, summary = ?, summary_status = ?,
					    source_keys_json = ?, updated_at = ?
					WHERE day_key = ? AND segment_key = ?;`,
					c.StartAt, c.EndAt, string(appsJSON), c.EventCount,
					c.TypeCount, c.PasteCount, c.Summary, c.SummaryStatus,
					string(keysJSON), nowMs, dayKey, seg,
				); err != nil {
					return err
				}
				continue
			}
			if prevCreated, ok := existingCreated[seg]; ok && prevCreated > 0 {
				created = prevCreated
			}
		}

		ordinal := c.Ordinal
		var clash int
		_ = tx.QueryRowContext(ctx, `SELECT COUNT(*) FROM work_session_cards WHERE day_key = ? AND ordinal = ?;`, dayKey, ordinal).Scan(&clash)
		if clash > 0 {
			maxKeptOrdinal++
			ordinal = maxKeptOrdinal
		}
		if ordinal > maxKeptOrdinal {
			maxKeptOrdinal = ordinal
		}
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO work_session_cards(
				id, day_key, ordinal, start_at, end_at, main_apps_json,
				event_count, type_count, paste_count, summary, summary_status,
				status, source_keys_json, created_at, updated_at, segment_key
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`,
			c.ID, dayKey, ordinal, c.StartAt, c.EndAt, string(appsJSON),
			c.EventCount, c.TypeCount, c.PasteCount, c.Summary, c.SummaryStatus,
			status, string(keysJSON), created, nowMs, seg,
		); err != nil {
			return err
		}
	}
	return tx.Commit()
}

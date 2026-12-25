package store

import (
	"context"
	"database/sql"
	"fmt"
	"strings"
)

const (
	CandidateKindContextNote   = "context_note"
	CandidateKindMissedExpense = "missed_expense"

	CandidateStatusPending     = "pending"
	CandidateStatusAccepted    = "accepted"
	CandidateStatusDismissed   = "dismissed"
	CandidateStatusInvalidated = "invalidated" // Marked invalid when Xiaoer bill-linking was disabled

	SourceTypeFootprint                    = "footprint"
	SourceTypeXiaoerTranscriptUnattributed = "xiaoer_transcript_unattributed"
)

// FinanceTxRecord mirrors lightweight transaction metadata pushed for consumption intelligence
// (strictly separated from diary_entries / daily_digests).
type FinanceTxRecord struct {
	ID          string `json:"id"`
	DayKey      string `json:"day_key"`
	TxTime      int64  `json:"tx_time"` // Unix ms
	Type        string `json:"type"`    // "支出" | "收入"
	AmountCents int    `json:"amount_cents"`
	Category    string `json:"category"`
	Merchant    string `json:"merchant"`
	Note        string `json:"note"`
	Platform    string `json:"platform"`
	Source      string `json:"source"`
}

// ConsumptionCandidate represents an unapplied suggestion for either:
//   - context_note: adding contextual note to an existing transaction
//   - missed_expense: suggesting a potentially missed payment from Xiaoer transcripts
//
// Neither kind is ever auto-applied; the user must confirm each card explicitly.
type ConsumptionCandidate struct {
	ID                   string `json:"id"`
	Kind                 string `json:"kind"` // context_note | missed_expense
	DayKey               string `json:"day_key"`
	TxID                 string `json:"tx_id,omitempty"`
	SuggestedNote        string `json:"suggested_note,omitempty"`
	SuggestedAmountCents *int   `json:"suggested_amount_cents,omitempty"`
	SuggestedCategory    string `json:"suggested_category,omitempty"`
	SuggestedMerchant    string `json:"suggested_merchant,omitempty"`
	EventTime            int64  `json:"event_time,omitempty"` // Unix ms
	SourceType           string `json:"source_type"`
	SourceKey            string `json:"source_key,omitempty"`
	EvidenceSnippet      string `json:"evidence_snippet,omitempty"`
	AttributionVerified  bool   `json:"attribution_verified"`
	AttributionWarning   string `json:"attribution_warning,omitempty"`
	Status               string `json:"status"` // pending | accepted | dismissed | invalidated
	CreatedAt            int64  `json:"created_at"`
	UpdatedAt            int64  `json:"updated_at"`
}

func (s *Store) UpsertFinanceTxs(ctx context.Context, records []FinanceTxRecord, nowMs int64) error {
	if len(records) == 0 {
		return nil
	}
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, ftx := range records {
		id := strings.ToLower(strings.TrimSpace(ftx.ID))
		dayKey := strings.TrimSpace(ftx.DayKey)
		if id == "" || dayKey == "" || ftx.AmountCents <= 0 {
			continue
		}
		txType := "支出"
		if ftx.Type == "收入" || ftx.Type == "income" {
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
			return err
		}
	}
	return tx.Commit()
}

func (s *Store) ListFinanceTxsInRange(ctx context.Context, startDay, endDay string) ([]FinanceTxRecord, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT id, day_key, tx_time, type, amount_cents, category, merchant, note, platform, source
		FROM finance_tx_index
		WHERE day_key >= ? AND day_key <= ?
		ORDER BY tx_time ASC;`, startDay, endDay)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]FinanceTxRecord, 0)
	for rows.Next() {
		var r FinanceTxRecord
		if err := rows.Scan(&r.ID, &r.DayKey, &r.TxTime, &r.Type, &r.AmountCents, &r.Category, &r.Merchant, &r.Note, &r.Platform, &r.Source); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// InsertConsumptionCandidateIfNew inserts a candidate strictly if its ID has not been seen
// (so dismissed or accepted candidates are never re-created by subsequent idle scans).
func (s *Store) InsertConsumptionCandidateIfNew(ctx context.Context, c ConsumptionCandidate) (bool, error) {
	if strings.TrimSpace(c.ID) == "" || strings.TrimSpace(c.Kind) == "" || strings.TrimSpace(c.DayKey) == "" {
		return false, fmt.Errorf("candidate requires id, kind, and day_key")
	}
	verifiedInt := 0
	if c.AttributionVerified {
		verifiedInt = 1
	}
	status := c.Status
	if status == "" {
		status = CandidateStatusPending
	}
	var amountArg any
	if c.SuggestedAmountCents != nil {
		amountArg = *c.SuggestedAmountCents
	}
	res, err := s.db.ExecContext(ctx, `
		INSERT OR IGNORE INTO consumption_candidates(
			id, kind, day_key, tx_id, suggested_note, suggested_amount_cents,
			suggested_category, suggested_merchant, event_time, source_type, source_key,
			evidence_snippet, attribution_verified, attribution_warning, status, created_at, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);`,
		c.ID, c.Kind, c.DayKey, c.TxID, c.SuggestedNote, amountArg,
		c.SuggestedCategory, c.SuggestedMerchant, c.EventTime, c.SourceType, c.SourceKey,
		c.EvidenceSnippet, verifiedInt, c.AttributionWarning, status, c.CreatedAt, c.UpdatedAt,
	)
	if err != nil {
		return false, err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return false, err
	}
	return affected > 0, nil
}

func (s *Store) ListConsumptionCandidates(ctx context.Context, status string, limit int) ([]ConsumptionCandidate, error) {
	if limit <= 0 || limit > 200 {
		limit = 100
	}
	var (
		rows *sql.Rows
		err  error
	)
	status = strings.TrimSpace(status)
	if status == "" || status == "all" {
		rows, err = s.db.QueryContext(ctx, `
			SELECT id, kind, day_key, tx_id, suggested_note, suggested_amount_cents,
			       suggested_category, suggested_merchant, event_time, source_type, source_key,
			       evidence_snippet, attribution_verified, attribution_warning, status, created_at, updated_at
			FROM consumption_candidates
			ORDER BY day_key DESC, created_at DESC
			LIMIT ?;`, limit)
	} else {
		rows, err = s.db.QueryContext(ctx, `
			SELECT id, kind, day_key, tx_id, suggested_note, suggested_amount_cents,
			       suggested_category, suggested_merchant, event_time, source_type, source_key,
			       evidence_snippet, attribution_verified, attribution_warning, status, created_at, updated_at
			FROM consumption_candidates
			WHERE status = ?
			ORDER BY day_key DESC, created_at DESC
			LIMIT ?;`, status, limit)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]ConsumptionCandidate, 0)
	for rows.Next() {
		var c ConsumptionCandidate
		var amt sql.NullInt64
		var verified int
		if err := rows.Scan(
			&c.ID, &c.Kind, &c.DayKey, &c.TxID, &c.SuggestedNote, &amt,
			&c.SuggestedCategory, &c.SuggestedMerchant, &c.EventTime, &c.SourceType, &c.SourceKey,
			&c.EvidenceSnippet, &verified, &c.AttributionWarning, &c.Status, &c.CreatedAt, &c.UpdatedAt,
		); err != nil {
			return nil, err
		}
		if amt.Valid {
			v := int(amt.Int64)
			c.SuggestedAmountCents = &v
		}
		c.AttributionVerified = verified != 0
		out = append(out, c)
	}
	return out, rows.Err()
}

func (s *Store) ResolveConsumptionCandidate(ctx context.Context, id, action string, nowMs int64) (bool, error) {
	id = strings.TrimSpace(id)
	var newStatus string
	switch strings.ToLower(strings.TrimSpace(action)) {
	case "accept", "accepted":
		newStatus = CandidateStatusAccepted
	case "dismiss", "dismissed", "ignore":
		newStatus = CandidateStatusDismissed
	default:
		return false, fmt.Errorf("invalid action %q (must be accept or dismiss)", action)
	}
	res, err := s.db.ExecContext(ctx, `
		UPDATE consumption_candidates
		SET status = ?, updated_at = ?
		WHERE id = ?;`, newStatus, nowMs, id)
	if err != nil {
		return false, err
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return false, err
	}
	return affected > 0, nil
}

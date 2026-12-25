package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

const (
	FinanceWindowKindDailySpending = "daily_spending"
	FinanceWindowKindRecentTxs     = "recent_txs"
)

// FinanceWindowMeta describes an immutable derived-finance snapshot window.
// Deletion of removed days/transactions is permitted ONLY when Complete is true,
// the window bounds are valid, and Version strictly advances for the ledger.
type FinanceWindowMeta struct {
	LedgerID      string `json:"ledger_id"`
	SourceID      string `json:"source_id"`
	Version       int64  `json:"version"`
	WindowStart   string `json:"window_start"`
	WindowEnd     string `json:"window_end"`
	Timezone      string `json:"timezone"`
	TotalCount    int    `json:"total_count"`
	IncludedCount int    `json:"included_count"`
	Complete      bool   `json:"complete"`
	CommitID      string `json:"commit_id"`
}

func validDayKeyStr(d string) bool {
	if len(d) != 10 {
		return false
	}
	_, err := time.Parse("2006-01-02", d)
	return err == nil
}

func validateWindowMeta(w FinanceWindowMeta) (FinanceWindowMeta, error) {
	w.LedgerID = strings.TrimSpace(w.LedgerID)
	w.SourceID = strings.TrimSpace(w.SourceID)
	w.WindowStart = strings.TrimSpace(w.WindowStart)
	w.WindowEnd = strings.TrimSpace(w.WindowEnd)
	w.Timezone = strings.TrimSpace(w.Timezone)
	w.CommitID = strings.TrimSpace(w.CommitID)
	if w.LedgerID == "" || w.SourceID == "" || w.CommitID == "" {
		return w, errors.New("finance window requires ledger_id, source_id, and commit_id")
	}
	if w.Version < 1 {
		return w, errors.New("finance window version must be >= 1")
	}
	if !validDayKeyStr(w.WindowStart) || !validDayKeyStr(w.WindowEnd) || w.WindowStart > w.WindowEnd {
		return w, errors.New("finance window dates are invalid")
	}
	if w.TotalCount < 0 || w.IncludedCount < 0 || w.TotalCount < w.IncludedCount {
		return w, errors.New("finance window counts are invalid")
	}
	if w.Complete && w.TotalCount != w.IncludedCount {
		return w, errors.New("finance window marked complete with mismatched counts")
	}
	if w.Timezone == "" {
		w.Timezone = "Asia/Shanghai"
	}
	return w, nil
}

func checkAndRecordWindowStateTx(ctx context.Context, tx *sql.Tx, kind string, w FinanceWindowMeta, nowMs int64) (apply bool, err error) {
	var curSource, curCommit string
	var curVersion int64
	err = tx.QueryRowContext(ctx,
		`SELECT source_id, last_version, commit_id FROM finance_sync_windows WHERE ledger_id = ? AND kind = ?`,
		w.LedgerID, kind,
	).Scan(&curSource, &curVersion, &curCommit)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	if err == nil {
		if w.Version < curVersion {
			// Stale late-arriving snapshot: ignore safely without mutating or deleting.
			return false, nil
		}
		if w.Version == curVersion {
			if w.CommitID == curCommit {
				return false, nil // idempotent retry
			}
			return false, fmt.Errorf("finance window %s version %d conflict: commit mismatch", kind, w.Version)
		}
	}

	completeInt := 0
	if w.Complete {
		completeInt = 1
	}
	if _, err := tx.ExecContext(ctx, `
		INSERT INTO finance_sync_windows(
			ledger_id, kind, source_id, last_version, window_start, window_end,
			timezone, total_count, included_count, complete, commit_id, updated_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(ledger_id, kind) DO UPDATE SET
			source_id = excluded.source_id,
			last_version = excluded.last_version,
			window_start = excluded.window_start,
			window_end = excluded.window_end,
			timezone = excluded.timezone,
			total_count = excluded.total_count,
			included_count = excluded.included_count,
			complete = excluded.complete,
			commit_id = excluded.commit_id,
			updated_at = excluded.updated_at;`,
		w.LedgerID, kind, w.SourceID, w.Version, w.WindowStart, w.WindowEnd,
		w.Timezone, w.TotalCount, w.IncludedCount, completeInt, w.CommitID, nowMs,
	); err != nil {
		return false, err
	}
	return true, nil
}

func applyDailySpendingWindowTx(ctx context.Context, tx *sql.Tx, win *FinanceWindowMeta, items []DailySpending, nowMs int64) error {
	if win == nil {
		// Legacy v1 path: never overwrite versioned rows and never delete missing days.
		for _, sp := range items {
			dayKey := strings.TrimSpace(sp.DayKey)
			if dayKey == "" {
				continue
			}
			if sp.CategoryTotals == nil {
				sp.CategoryTotals = map[string]int{}
			}
			catsJSON, err := json.Marshal(sp.CategoryTotals)
			if err != nil {
				return err
			}
			if _, err := tx.ExecContext(ctx, `
				INSERT INTO daily_spending(day_key, expense_cents, income_cents, tx_count, category_totals_json, updated_at, source_id, version)
				VALUES (?, ?, ?, ?, ?, ?, '', 0)
				ON CONFLICT(day_key) DO UPDATE SET
					expense_cents = excluded.expense_cents,
					income_cents = excluded.income_cents,
					tx_count = excluded.tx_count,
					category_totals_json = excluded.category_totals_json,
					updated_at = excluded.updated_at
				WHERE daily_spending.version = 0;`,
				dayKey, sp.ExpenseCents, sp.IncomeCents, sp.TxCount, string(catsJSON), nowMs,
			); err != nil {
				return err
			}
		}
		return nil
	}

	w, err := validateWindowMeta(*win)
	if err != nil {
		return err
	}
	if w.Complete && w.IncludedCount != len(items) {
		return errors.New("daily_spending window complete count does not match items")
	}
	apply, err := checkAndRecordWindowStateTx(ctx, tx, FinanceWindowKindDailySpending, w, nowMs)
	if err != nil || !apply {
		return err
	}

	presentDays := make(map[string]struct{}, len(items))
	for _, sp := range items {
		dayKey := strings.TrimSpace(sp.DayKey)
		if !validDayKeyStr(dayKey) || sp.ExpenseCents < 0 || sp.IncomeCents < 0 || sp.TxCount < 0 {
			return fmt.Errorf("invalid daily_spending item for day %q", dayKey)
		}
		if w.Complete && (dayKey < w.WindowStart || dayKey > w.WindowEnd) {
			return fmt.Errorf("daily_spending day %q outside window [%s, %s]", dayKey, w.WindowStart, w.WindowEnd)
		}
		presentDays[dayKey] = struct{}{}
		if sp.CategoryTotals == nil {
			sp.CategoryTotals = map[string]int{}
		}
		catsJSON, err := json.Marshal(sp.CategoryTotals)
		if err != nil {
			return err
		}
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO daily_spending(day_key, expense_cents, income_cents, tx_count, category_totals_json, updated_at, source_id, version)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(day_key) DO UPDATE SET
				expense_cents = excluded.expense_cents,
				income_cents = excluded.income_cents,
				tx_count = excluded.tx_count,
				category_totals_json = excluded.category_totals_json,
				updated_at = excluded.updated_at,
				source_id = excluded.source_id,
				version = excluded.version;`,
			dayKey, sp.ExpenseCents, sp.IncomeCents, sp.TxCount, string(catsJSON), nowMs, w.SourceID, w.Version,
		); err != nil {
			return err
		}
	}

	// Only complete snapshots may delete absent days within [window_start, window_end].
	if w.Complete {
		rows, err := tx.QueryContext(ctx, `
			SELECT day_key FROM daily_spending
			WHERE day_key >= ? AND day_key <= ? AND (source_id = ? OR source_id = '');`,
			w.WindowStart, w.WindowEnd, w.SourceID,
		)
		if err != nil {
			return err
		}
		var toDelete []string
		for rows.Next() {
			var dk string
			if err := rows.Scan(&dk); err != nil {
				rows.Close()
				return err
			}
			if _, ok := presentDays[dk]; !ok {
				toDelete = append(toDelete, dk)
			}
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		for _, dk := range toDelete {
			if _, err := tx.ExecContext(ctx, `DELETE FROM daily_spending WHERE day_key = ?;`, dk); err != nil {
				return err
			}
		}
	}
	return nil
}

func applyRecentTxsWindowTx(ctx context.Context, tx *sql.Tx, win *FinanceWindowMeta, items []FinanceTxRecord, nowMs int64) error {
	if win == nil {
		// Legacy v1 path: never overwrite versioned rows and never trigger window deletions.
		for _, ftx := range items {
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
					id, day_key, tx_time, type, amount_cents, category, merchant, note, platform, source, updated_at, source_id, version
				) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', 0)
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
					updated_at = excluded.updated_at
				WHERE finance_tx_index.version = 0;`,
				id, dayKey, ftx.TxTime, txType, ftx.AmountCents,
				strings.TrimSpace(ftx.Category), strings.TrimSpace(ftx.Merchant),
				strings.TrimSpace(ftx.Note), strings.TrimSpace(ftx.Platform),
				strings.TrimSpace(ftx.Source), nowMs,
			); err != nil {
				return err
			}
		}
		return nil
	}

	w, err := validateWindowMeta(*win)
	if err != nil {
		return err
	}
	if w.Complete && w.IncludedCount != len(items) {
		return errors.New("recent_txs window complete count does not match items")
	}
	apply, err := checkAndRecordWindowStateTx(ctx, tx, FinanceWindowKindRecentTxs, w, nowMs)
	if err != nil || !apply {
		return err
	}

	presentIDs := make(map[string]struct{}, len(items))
	for _, ftx := range items {
		id := strings.ToLower(strings.TrimSpace(ftx.ID))
		dayKey := strings.TrimSpace(ftx.DayKey)
		if id == "" || !validDayKeyStr(dayKey) || ftx.AmountCents <= 0 {
			return fmt.Errorf("invalid recent_tx item %q", id)
		}
		if w.Complete && (dayKey < w.WindowStart || dayKey > w.WindowEnd) {
			return fmt.Errorf("recent_tx %q day %q outside window [%s, %s]", id, dayKey, w.WindowStart, w.WindowEnd)
		}
		presentIDs[id] = struct{}{}
		txType := "支出"
		if ftx.Type == "收入" || ftx.Type == "income" {
			txType = "收入"
		}
		if _, err := tx.ExecContext(ctx, `
			INSERT INTO finance_tx_index(
				id, day_key, tx_time, type, amount_cents, category, merchant, note, platform, source, updated_at, source_id, version
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
				updated_at = excluded.updated_at,
				source_id = excluded.source_id,
				version = excluded.version;`,
			id, dayKey, ftx.TxTime, txType, ftx.AmountCents,
			strings.TrimSpace(ftx.Category), strings.TrimSpace(ftx.Merchant),
			strings.TrimSpace(ftx.Note), strings.TrimSpace(ftx.Platform),
			strings.TrimSpace(ftx.Source), nowMs, w.SourceID, w.Version,
		); err != nil {
			return err
		}
	}

	if w.Complete {
		rows, err := tx.QueryContext(ctx, `
			SELECT id FROM finance_tx_index
			WHERE day_key >= ? AND day_key <= ? AND (source_id = ? OR source_id = '');`,
			w.WindowStart, w.WindowEnd, w.SourceID,
		)
		if err != nil {
			return err
		}
		var toDelete []string
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return err
			}
			if _, ok := presentIDs[id]; !ok {
				toDelete = append(toDelete, id)
			}
		}
		if err := rows.Err(); err != nil {
			rows.Close()
			return err
		}
		rows.Close()
		for _, id := range toDelete {
			if _, err := tx.ExecContext(ctx, `DELETE FROM finance_tx_index WHERE id = ?;`, id); err != nil {
				return err
			}
		}
	}
	return nil
}

// PruneExpiredFinanceTxs deletes indexed transactions older than 90 days
// independently of whether a sync uploaded non-empty recent_txs.
func (s *Store) PruneExpiredFinanceTxs(ctx context.Context, nowMs int64) (int64, error) {
	cutoffMs := nowMs - int64(90*24)*int64(time.Hour/time.Millisecond)
	res, err := s.db.ExecContext(ctx, `DELETE FROM finance_tx_index WHERE tx_time > 0 AND tx_time < ?;`, cutoffMs)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

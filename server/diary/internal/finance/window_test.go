package finance

import (
	"context"
	"fmt"
	"testing"
	"time"
)

func TestSnapshotWindowBoundariesAndMidDayTruncation(t *testing.T) {
	// 3001 transactions where transaction #2999 and #3000 fall on 2026-12-10 -> server truncates mid-day
	// so 2026-12-10 MUST be excluded from CompleteStartDay (becomes 2026-12-11).
	txs := make([]LedgerSnapshotTx, 3001)
	baseMs := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC).UnixMilli()
	for i := 0; i < 2999; i++ {
		txs[i] = LedgerSnapshotTx{
			ID:          fmt.Sprintf("tx-%04d", i),
			DayKey:      "2026-12-15",
			TxTime:      baseMs - int64(i)*1000,
			Type:        "支出",
			AmountCents: 100,
		}
	}
	txs[2999] = LedgerSnapshotTx{
		ID: "tx-kept-boundary", DayKey: "2026-12-10", TxTime: baseMs - 10_000_000, Type: "支出", AmountCents: 100,
	}
	txs[3000] = LedgerSnapshotTx{
		ID: "tx-dropped-boundary", DayKey: "2026-12-10", TxTime: baseMs - 10_001_000, Type: "支出", AmountCents: 100,
	}
	total := len(txs)
	snap := normalizeSnapshot(&LedgerSnapshot{
		CycleStart:        "2026-12-01",
		CycleEnd:          "2026-12-31",
		Transactions:      txs,
		TotalTransactions: &total,
		LedgerTimezone:    "Asia/Shanghai",
	})
	if !snap.serverTruncated || len(snap.Transactions) != maxSnapshotTxs {
		t.Fatalf("expected server truncation to %d, got len=%d truncated=%v", maxSnapshotTxs, len(snap.Transactions), snap.serverTruncated)
	}
	if snap.CompleteStartDay != "2026-12-11" || snap.CompleteEndDay != "2026-12-15" {
		t.Fatalf("expected mid-day truncation to exclude 2026-12-10, got [%s, %s]", snap.CompleteStartDay, snap.CompleteEndDay)
	}

	exec := financeToolExecutor{snap: snap}
	// Closed query inside proven complete window -> complete!
	if got := exec.rangeCompleteness("ledger_snapshot", "2026-12-11", "2026-12-15"); got != "complete" {
		t.Fatalf("expected complete inside proven window, got %s", got)
	}
	// Query touching truncated day -> partial!
	if got := exec.rangeCompleteness("ledger_snapshot", "2026-12-10", "2026-12-15"); got != "partial" {
		t.Fatalf("expected partial touching excluded day, got %s", got)
	}
	// Open-ended query -> partial!
	if got := exec.rangeCompleteness("ledger_snapshot", "", "2026-12-15"); got != "partial" {
		t.Fatalf("expected partial for open-ended query, got %s", got)
	}
}

func TestAskRejectsDuplicateTransactionIDs(t *testing.T) {
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	ag := NewAgent(nil, Options{Provider: "deepseek", APIKey: "dummy-key"}, loc)
	total := 2
	resp := ag.Ask(context.Background(), AskRequest{
		Question: "花了多少",
		LedgerSnapshot: &LedgerSnapshot{
			CycleStart:        "2026-12-01",
			CycleEnd:          "2026-12-31",
			TotalTransactions: &total,
			Transactions: []LedgerSnapshotTx{
				{ID: "dup-id", DayKey: "2026-12-15", AmountCents: 100, Type: "支出"},
				{ID: "DUP-ID", DayKey: "2026-12-15", AmountCents: 200, Type: "支出"},
			},
		},
	}, time.Now())
	if resp.OK || resp.Status != "error" {
		t.Fatalf("expected duplicate transaction IDs to be rejected: %+v", resp)
	}
}

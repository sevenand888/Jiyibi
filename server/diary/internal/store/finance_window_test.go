package store

import (
	"context"
	"path/filepath"
	"testing"
	"time"
)

func TestFinanceWindowsAtomicReplaceDeleteAndVersioning(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer st.Close()

	nowMs := time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC).UnixMilli()

	// 1. Seed v1 complete window covering 2026-12-01..2026-12-20 with 2 days & 2 txs.
	_, err = st.Sync(ctx, SyncRequest{
		DailySpending: []DailySpending{
			{DayKey: "2026-12-10", ExpenseCents: 1500, TxCount: 1, CategoryTotals: map[string]int{"餐饮": 1500}},
			{DayKey: "2026-12-15", ExpenseCents: 2500, TxCount: 1, CategoryTotals: map[string]int{"交通": 2500}},
		},
		DailySpendingWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 1,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 2, IncludedCount: 2, Complete: true, CommitID: "c1-spend",
		},
		RecentTxs: []FinanceTxRecord{
			{ID: "tx-1", DayKey: "2026-12-10", TxTime: nowMs - 86400000, Type: "支出", AmountCents: 1500, Category: "餐饮"},
			{ID: "tx-2", DayKey: "2026-12-15", TxTime: nowMs - 43200000, Type: "支出", AmountCents: 2500, Category: "交通"},
		},
		RecentTxWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 1,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 2, IncludedCount: 2, Complete: true, CommitID: "c1-tx",
		},
	}, nowMs)
	if err != nil {
		t.Fatalf("v1 window sync: %v", err)
	}

	// 2. Delete last tx on 2026-12-10 via v2 complete window -> stale row MUST be deleted atomically.
	_, err = st.Sync(ctx, SyncRequest{
		DailySpending: []DailySpending{
			{DayKey: "2026-12-15", ExpenseCents: 2500, TxCount: 1, CategoryTotals: map[string]int{"交通": 2500}},
		},
		DailySpendingWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 2,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 1, IncludedCount: 1, Complete: true, CommitID: "c2-spend",
		},
		RecentTxs: []FinanceTxRecord{
			{ID: "tx-2", DayKey: "2026-12-15", TxTime: nowMs - 43200000, Type: "支出", AmountCents: 2500, Category: "交通"},
		},
		RecentTxWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 2,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 1, IncludedCount: 1, Complete: true, CommitID: "c2-tx",
		},
	}, nowMs+1000)
	if err != nil {
		t.Fatalf("v2 window sync: %v", err)
	}
	sp, err := st.ListSpendingInRange(ctx, "2026-12-01", "2026-12-20")
	if err != nil || len(sp) != 1 || sp[0].DayKey != "2026-12-15" {
		t.Fatalf("expected stale day deleted, got sp=%+v err=%v", sp, err)
	}
	txs, err := st.ListFinanceTxsInRange(ctx, "2026-12-01", "2026-12-20")
	if err != nil || len(txs) != 1 || txs[0].ID != "tx-2" {
		t.Fatalf("expected deleted tx removed, got txs=%+v err=%v", txs, err)
	}

	// 3. Stale late-arriving v1 MUST NOT resurrect deleted rows.
	_, err = st.Sync(ctx, SyncRequest{
		DailySpending: []DailySpending{
			{DayKey: "2026-12-10", ExpenseCents: 1500, TxCount: 1},
		},
		DailySpendingWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 1,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 1, IncludedCount: 1, Complete: true, CommitID: "c1-late",
		},
	}, nowMs+2000)
	if err != nil {
		t.Fatalf("stale v1 should be ignored cleanly: %v", err)
	}
	sp, _ = st.ListSpendingInRange(ctx, "2026-12-01", "2026-12-20")
	if len(sp) != 1 || sp[0].DayKey != "2026-12-15" {
		t.Fatalf("stale v1 resurrected old day: %+v", sp)
	}

	// 4. Same version + different commit_id MUST conflict and fail transaction.
	_, err = st.Sync(ctx, SyncRequest{
		DailySpending: []DailySpending{},
		DailySpendingWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 2,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 0, IncludedCount: 0, Complete: true, CommitID: "c2-mismatch",
		},
	}, nowMs+3000)
	if err == nil {
		t.Fatalf("expected commit mismatch conflict on same version")
	}

	// 5. Partial/incomplete window MUST NOT delete existing days.
	_, err = st.Sync(ctx, SyncRequest{
		DailySpending: []DailySpending{},
		DailySpendingWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 3,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 10, IncludedCount: 0, Complete: false, CommitID: "c3-partial",
		},
	}, nowMs+4000)
	if err != nil {
		t.Fatalf("partial window sync: %v", err)
	}
	sp, _ = st.ListSpendingInRange(ctx, "2026-12-01", "2026-12-20")
	if len(sp) != 1 || sp[0].DayKey != "2026-12-15" {
		t.Fatalf("partial window deleted existing day: %+v", sp)
	}

	// 6. Legacy v1 unversioned sync MUST NOT overwrite versioned row.
	_, err = st.Sync(ctx, SyncRequest{
		DailySpending: []DailySpending{
			{DayKey: "2026-12-15", ExpenseCents: 99999, TxCount: 9},
		},
	}, nowMs+5000)
	if err != nil {
		t.Fatalf("legacy unversioned sync failed: %v", err)
	}
	sp, _ = st.ListSpendingInRange(ctx, "2026-12-01", "2026-12-20")
	if len(sp) != 1 || sp[0].ExpenseCents != 2500 {
		t.Fatalf("legacy sync overwrote versioned row: %+v", sp)
	}

	// 7. Complete empty window clears all rows inside window.
	_, err = st.Sync(ctx, SyncRequest{
		DailySpending: []DailySpending{},
		DailySpendingWindow: &FinanceWindowMeta{
			LedgerID: "ledger-1", SourceID: "dev-a", Version: 4,
			WindowStart: "2026-12-01", WindowEnd: "2026-12-20",
			TotalCount: 0, IncludedCount: 0, Complete: true, CommitID: "c4-empty",
		},
	}, nowMs+6000)
	if err != nil {
		t.Fatalf("empty complete window failed: %v", err)
	}
	sp, _ = st.ListSpendingInRange(ctx, "2026-12-01", "2026-12-20")
	if len(sp) != 0 {
		t.Fatalf("empty complete window left stale rows: %+v", sp)
	}

	// 8. PruneExpiredFinanceTxs works independently of non-empty uploads.
	oldMs := nowMs - int64(120*24)*int64(time.Hour/time.Millisecond)
	_ = st.UpsertFinanceTxs(ctx, []FinanceTxRecord{
		{ID: "tx-old", DayKey: "2026-08-01", TxTime: oldMs, Type: "支出", AmountCents: 500},
	}, nowMs)
	pruned, err := st.PruneExpiredFinanceTxs(ctx, nowMs)
	if err != nil || pruned != 1 {
		t.Fatalf("expected 1 pruned tx, got (%d, %v)", pruned, err)
	}
}

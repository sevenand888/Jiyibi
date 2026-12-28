package finance

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"jiyibi-diary/internal/config"
	"jiyibi-diary/internal/store"
)

func ptr[T any](v T) *T { return &v }

type financeFixture struct {
	txs             []store.FinanceTxRecord
	daily           []store.DailySpending
	txErr, dailyErr error
}

func (f financeFixture) ListFinanceTxsInRange(context.Context, string, string) ([]store.FinanceTxRecord, error) {
	return f.txs, f.txErr
}
func (f financeFixture) ListSpendingInRange(context.Context, string, string) ([]store.DailySpending, error) {
	return f.daily, f.dailyErr
}
func (f financeFixture) ListEntriesInRange(context.Context, string, string) ([]store.DiaryEntry, error) {
	return nil, nil
}
func (f financeFixture) ListDigestsInRange(context.Context, string, string) ([]store.DailyDigest, error) {
	return nil, nil
}
func (f financeFixture) ListReports(context.Context, int64) ([]store.AnalysisReport, error) {
	return nil, nil
}
func (f financeFixture) ListWorkCardsInRange(context.Context, string, string) ([]store.WorkSessionCard, error) {
	return nil, nil
}
func (f financeFixture) ListXiaoerAssetsInRange(context.Context, string, string) ([]store.XiaoerDailyAsset, error) {
	return nil, nil
}
func result(t *testing.T, s string) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal([]byte(s), &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestSnapshotPresenceNeverFallsBackToStaleFinance(t *testing.T) {
	fixture := financeFixture{txs: []store.FinanceTxRecord{{ID: "old", AmountCents: 3000, Type: "支出"}}, daily: []store.DailySpending{{DayKey: "2026-12-21", ExpenseCents: 3000}}}
	for _, tc := range []struct {
		name, payload, source string
		unavailable           bool
		count                 float64
	}{
		{"absent", `{}`, "finance_tx_index", false, 1},
		{"null_snapshot", `{"ledger_snapshot":null}`, "finance_tx_index", false, 1},
		{"missing_array", `{"ledger_snapshot":{}}`, "ledger_snapshot", true, 0},
		{"null_array", `{"ledger_snapshot":{"transactions":null}}`, "ledger_snapshot", true, 0},
		{"empty_array", `{"ledger_snapshot":{"transactions":[]}}`, "ledger_snapshot", false, 0},
		{"empty_range", `{"ledger_snapshot":{"transactions":[{"day_key":"2026-11-01","amount_cents":100,"type":"支出"}]}}`, "ledger_snapshot", false, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var req AskRequest
			if err := json.Unmarshal([]byte(tc.payload), &req); err != nil {
				t.Fatal(err)
			}
			exec := financeToolExecutor{store: fixture, snap: normalizeSnapshot(req.LedgerSnapshot)}
			got := result(t, exec.queryTransactions(context.Background(), `{"start_day":"2026-12-01"}`))
			if got["source"] != tc.source || (got["status"] == "unavailable") != tc.unavailable {
				t.Fatalf("unexpected query: %v", got)
			}
			if !tc.unavailable && got["total_matched"] != tc.count {
				t.Fatalf("wrong matched count: %v", got)
			}
			summary := result(t, exec.summarizeSpending(context.Background(), `{"start_day":"2026-12-01"}`))
			if tc.source == "ledger_snapshot" {
				if summary["source"] != tc.source || (summary["status"] == "unavailable") != tc.unavailable {
					t.Fatalf("summary fell back: %v", summary)
				}
				if !tc.unavailable && summary["total_yuan"] != float64(0) {
					t.Fatalf("stale summary: %v", summary)
				}
			}
		})
	}
}

func TestFinanceStorageFailuresAreUnavailable(t *testing.T) {
	for _, fixture := range []financeFixture{{txErr: errors.New("failed")}, {dailyErr: errors.New("failed")}} {
		exec := financeToolExecutor{store: fixture}
		got := result(t, exec.summarizeSpending(context.Background(), `{}`))
		if got["status"] != "unavailable" || got["total_yuan"] != nil {
			t.Fatalf("failure became zero: %v", got)
		}
	}
}

func TestDailyIncomeAndUnsupportedIncomeCategories(t *testing.T) {
	exec := financeToolExecutor{store: financeFixture{daily: []store.DailySpending{{DayKey: "2026-12-21", ExpenseCents: 3000, IncomeCents: 10000, CategoryTotals: map[string]int{"餐饮": 3000}}}}}
	got := result(t, exec.summarizeSpending(context.Background(), `{"type":"收入","group_by":"day"}`))
	if got["total_yuan"] != float64(100) || got["source"] != "daily_spending" {
		t.Fatalf("income incorrect: %v", got)
	}
	got = result(t, exec.summarizeSpending(context.Background(), `{"type":"收入","group_by":"category"}`))
	if got["status"] != "unavailable" {
		t.Fatalf("income categories fabricated: %v", got)
	}
	got = result(t, exec.summarizeSpending(context.Background(), `{"group_by":"type"}`))
	if got["total_yuan"] != float64(130) {
		t.Fatalf("daily type total incorrect: %v", got)
	}
	got = result(t, exec.summarizeSpending(context.Background(), `{"group_by":"merchant"}`))
	if got["status"] != "unavailable" {
		t.Fatalf("merchant grouping fabricated: %v", got)
	}
}

func TestFinanceMatchCountBeforeLimit(t *testing.T) {
	exec := financeToolExecutor{snap: LedgerSnapshot{Transactions: []LedgerSnapshotTx{{AmountCents: 100}, {AmountCents: 200}, {AmountCents: 300}}, TotalTransactions: ptr(3)}}
	got := result(t, exec.queryTransactions(context.Background(), `{"limit":1}`))
	if got["total_matched"] != float64(3) || got["returned_count"] != float64(1) || got["sum_yuan"] != float64(6) || got["truncated"] != true {
		t.Fatalf("count/sum mismatch: %v", got)
	}
}

func TestFinanceCompletenessAndFullCycleBudget(t *testing.T) {
	for _, n := range []int{499, 500, 501, 1999, 2000, 2001, 3000, 3001} {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			txs := make([]LedgerSnapshotTx, n)
			for i := range txs {
				txs[i] = LedgerSnapshotTx{DayKey: "2026-12-21", Type: "支出", AmountCents: 1}
			}
			exec := financeToolExecutor{loc: time.UTC, now: time.Date(2026, 12, 21, 0, 0, 0, 0, time.UTC), snap: normalizeSnapshot(&LedgerSnapshot{Transactions: txs, TotalTransactions: ptr(n), CycleExpenseCents: ptr(int64(n)), CycleIncomeCents: ptr(int64(10000)), CycleStart: "2026-12-11", CycleEnd: "2027-01-10", BudgetYuan: 1000})}
			expected := "complete"
			if n > 3000 {
				expected = "partial"
			}
			got := result(t, exec.summarizeSpending(context.Background(), `{}`))
			if got["completeness"] != expected {
				t.Fatalf("wrong completeness: %v", got)
			}
			budget := result(t, exec.getBudgetStatus())
			if budget["spent_yuan"] != float64(n)/100 || budget["income_yuan"] != float64(100) || budget["remaining_days"] != float64(21) || budget["source"] != "ledger_cycle_totals" {
				t.Fatalf("budget lost full totals: %v", budget)
			}
		})
	}
	exec := financeToolExecutor{snap: LedgerSnapshot{Transactions: make([]LedgerSnapshotTx, 2000)}}
	if got := result(t, exec.getBudgetStatus()); got["status"] != "unavailable" {
		t.Fatalf("unknown legacy budget appeared exact: %v", got)
	}
	exec.snap.TotalTransactions = ptr(2001)
	if got := result(t, exec.queryTransactions(context.Background(), `{}`)); got["completeness"] != "partial" {
		t.Fatalf("App cap not detected: %v", got)
	}
}

func TestFinanceInvalidToolArguments(t *testing.T) {
	exec := financeToolExecutor{}
	for _, args := range []string{`{`, `{"group_by":"bad"}`, `{"type":"bad"}`, `{"start_day":"2026-13-01"}`, `{"start_day":"2026-12-02","end_day":"2026-12-01"}`} {
		if got := result(t, exec.summarizeSpending(context.Background(), args)); got["status"] != "unavailable" {
			t.Fatalf("invalid args accepted: %s %v", args, got)
		}
	}
	for _, args := range []string{`{`, `{"type":"bad"}`, `{"min_cents":100,"max_cents":50}`, `{"limit":-1}`} {
		if got := result(t, exec.queryTransactions(context.Background(), args)); got["status"] != "unavailable" {
			t.Fatalf("invalid args accepted: %s %v", args, got)
		}
	}
}

func TestFinanceQueueWaitUsesTotalTimeout(t *testing.T) {
	agent := NewAgent(nil, Options{Provider: config.ProviderDeepSeek, APIKey: "test", Timeout: 20 * time.Millisecond}, time.UTC)
	agent.sem <- struct{}{}
	agent.sem <- struct{}{}
	start := time.Now()
	got := agent.Ask(context.Background(), AskRequest{Question: "test"}, time.Now())
	if got.OK || time.Since(start) > time.Second || !strings.Contains(got.Error, "等待超时") {
		t.Fatalf("queue timeout failed: %+v", got)
	}
}

func TestFinanceBudgetUsesLedgerTimezoneAcrossDST(t *testing.T) {
	for _, tc := range []struct {
		name, zone, end string
		now             time.Time
		days            float64
	}{
		{"local_day", "America/Los_Angeles", "2026-12-22", time.Date(2026, 12, 22, 1, 0, 0, 0, time.UTC), 2},
		{"spring_DST", "America/New_York", "2026-03-09", time.Date(2026, 3, 7, 12, 0, 0, 0, time.UTC), 3},
	} {
		t.Run(tc.name, func(t *testing.T) {
			exec := financeToolExecutor{loc: time.UTC, now: tc.now, snap: LedgerSnapshot{CycleEnd: tc.end, LedgerTimezone: tc.zone, CycleExpenseCents: ptr(int64(10)), CycleIncomeCents: ptr(int64(0))}}
			got := result(t, exec.getBudgetStatus())
			if got["remaining_days"] != tc.days {
				t.Fatalf("ledger calendar days incorrect: %v", got)
			}
		})
	}
}

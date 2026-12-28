package finance

import (
	"context"
	"encoding/json"
	"fmt"
	"log/slog"
	"math"
	"sort"
	"strings"
	"time"

	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/store"
)

func nextDayKey(dayKey string) string {
	t, err := time.Parse("2006-01-02", dayKey)
	if err != nil {
		return ""
	}
	return t.AddDate(0, 0, 1).Format("2006-01-02")
}

func normalizeSnapshot(in *LedgerSnapshot) LedgerSnapshot {
	if in == nil {
		return LedgerSnapshot{}
	}
	out := *in
	out.provided = true
	if out.Transactions != nil {
		copied := make([]LedgerSnapshotTx, len(out.Transactions))
		copy(copied, out.Transactions)
		sort.SliceStable(copied, func(i, j int) bool {
			if copied[i].TxTime != copied[j].TxTime {
				return copied[i].TxTime > copied[j].TxTime
			}
			return strings.ToLower(copied[i].ID) < strings.ToLower(copied[j].ID)
		})
		if len(copied) > maxSnapshotTxs {
			lastKeptDay := copied[maxSnapshotTxs-1].DayKey
			firstDroppedDay := copied[maxSnapshotTxs].DayKey
			maxDay := copied[0].DayKey
			copied = copied[:maxSnapshotTxs]
			out.serverTruncated = true
			t := true
			out.Truncated = &t
			inc := len(copied)
			out.IncludedTransactions = &inc

			// Narrow complete day range when server truncates further.
			candidateStart := lastKeptDay
			if lastKeptDay == firstDroppedDay {
				candidateStart = nextDayKey(firstDroppedDay)
			}
			if candidateStart != "" && maxDay != "" && candidateStart <= maxDay {
				if out.CompleteStartDay == "" || candidateStart > out.CompleteStartDay {
					out.CompleteStartDay = candidateStart
				}
				if out.CompleteEndDay == "" || maxDay < out.CompleteEndDay {
					out.CompleteEndDay = maxDay
				}
				if out.CompleteStartDay <= out.CompleteEndDay {
					out.Completeness = "partial"
				} else {
					out.CompleteStartDay = ""
					out.CompleteEndDay = ""
					out.Completeness = "unknown"
				}
			} else {
				out.CompleteStartDay = ""
				out.CompleteEndDay = ""
				out.Completeness = "unknown"
			}
		}
		out.Transactions = copied
	}
	return out
}

type financeToolExecutor struct {
	store  financeStore
	snap   LedgerSnapshot
	viewer *analyzer.OSSViewer
	loc    *time.Location
	now    time.Time
}

type financeStore interface {
	ListFinanceTxsInRange(context.Context, string, string) ([]store.FinanceTxRecord, error)
	ListSpendingInRange(context.Context, string, string) ([]store.DailySpending, error)
	ListEntriesInRange(context.Context, string, string) ([]store.DiaryEntry, error)
	ListDigestsInRange(context.Context, string, string) ([]store.DailyDigest, error)
	ListReports(context.Context, int64) ([]store.AnalysisReport, error)
	ListWorkCardsInRange(context.Context, string, string) ([]store.WorkSessionCard, error)
	ListXiaoerAssetsInRange(context.Context, string, string) ([]store.XiaoerDailyAsset, error)
}

func (e *financeToolExecutor) execute(ctx context.Context, name, rawArgs string) (string, bool) {
	switch name {
	case "query_transactions":
		return e.queryTransactions(ctx, rawArgs), false
	case "summarize_spending":
		return e.summarizeSpending(ctx, rawArgs), false
	case "get_budget_status":
		return e.getBudgetStatus(), false
	case "query_diary":
		return e.queryDiary(ctx, rawArgs), false
	case "query_analysis_reports":
		return e.queryAnalysisReports(ctx, rawArgs), false
	case "query_work_cards":
		return e.queryWorkCards(ctx, rawArgs), false
	case "query_health_footprint":
		return e.queryHealthFootprint(ctx, rawArgs), false
	case "list_oss", "read_oss", "search_oss", "extract_json":
		if e.viewer == nil {
			return `{"error":"OSS viewer not configured"}`, false
		}
		if reason := blockedOSSRequestReason(name, rawArgs); reason != "" {
			b, _ := json.Marshal(map[string]any{"status": "unavailable", "error": reason})
			return string(b), false
		}
		return e.viewer.Execute(ctx, name, rawArgs)
	default:
		// Strictly deny get_diary_data (bundles unattributed Xiaoer summaries/conversations) or any unknown tool.
		b, _ := json.Marshal(map[string]any{"error": fmt.Sprintf("tool %q is not available in finance agent", name)})
		return string(b), false
	}
}

func (e *financeToolExecutor) resolveTxs(ctx context.Context, startDay, endDay string) ([]LedgerSnapshotTx, string, error) {
	if e.snap.provided || e.snap.Transactions != nil {
		if e.snap.Transactions == nil {
			return nil, "ledger_snapshot", fmt.Errorf("snapshot transactions are missing or null")
		}
		out := make([]LedgerSnapshotTx, 0, len(e.snap.Transactions))
		for _, tx := range e.snap.Transactions {
			if startDay != "" && tx.DayKey < startDay {
				continue
			}
			if endDay != "" && tx.DayKey > endDay {
				continue
			}
			out = append(out, tx)
		}
		return out, "ledger_snapshot", nil
	}
	// Fallback strictly to finance_tx_index (NOT diary_entries or daily_digests).
	sDay := startDay
	if sDay == "" {
		sDay = "2000-01-01"
	}
	eDay := endDay
	if eDay == "" {
		eDay = "2099-12-31"
	}
	indexed, err := e.store.ListFinanceTxsInRange(ctx, sDay, eDay)
	if err != nil {
		return nil, "finance_tx_index", err
	}
	out := make([]LedgerSnapshotTx, 0, len(indexed))
	for _, r := range indexed {
		out = append(out, LedgerSnapshotTx{
			ID: r.ID, DayKey: r.DayKey, TxTime: r.TxTime, Type: r.Type,
			AmountCents: r.AmountCents, Category: r.Category, Merchant: r.Merchant,
			Note: r.Note, Platform: r.Platform, Source: r.Source,
		})
	}
	return out, "finance_tx_index", nil
}

func toolError(source, message string) string {
	b, _ := json.Marshal(map[string]any{"source": source, "status": "unavailable", "error": message})
	return string(b)
}

func validFinanceRange(start, end, txType string) bool {
	for _, day := range []string{start, end} {
		if day != "" {
			if _, err := time.Parse("2006-01-02", day); err != nil {
				return false
			}
		}
	}
	return (start == "" || end == "" || start <= end) && (txType == "" || txType == "支出" || txType == "收入")
}

func (e *financeToolExecutor) completeness(source string) string {
	return e.rangeCompleteness(source, "", "")
}

func (e *financeToolExecutor) rangeCompleteness(source, startDay, endDay string) string {
	if source != "ledger_snapshot" {
		return "unknown"
	}
	isTruncated := e.snap.serverTruncated || (e.snap.Truncated != nil && *e.snap.Truncated) ||
		(e.snap.TotalTransactions != nil && *e.snap.TotalTransactions > len(e.snap.Transactions))
	if !isTruncated {
		if e.snap.TotalTransactions == nil {
			if e.snap.Transactions != nil && len(e.snap.Transactions) == 0 {
				return "complete"
			}
			return "unknown"
		}
		if *e.snap.TotalTransactions == len(e.snap.Transactions) {
			return "complete"
		}
	}
	// Truncated snapshot: prove range completeness ONLY when requested bounds are closed
	// and fall entirely inside [CompleteStartDay, CompleteEndDay].
	if startDay != "" && endDay != "" && e.snap.CompleteStartDay != "" && e.snap.CompleteEndDay != "" {
		if startDay >= e.snap.CompleteStartDay && endDay <= e.snap.CompleteEndDay {
			return "complete"
		}
	}
	if e.snap.Completeness == "unknown" && !e.snap.serverTruncated {
		return "unknown"
	}
	return "partial"
}

func (e *financeToolExecutor) queryTransactions(ctx context.Context, rawArgs string) string {
	var args struct {
		StartDay string `json:"start_day"`
		EndDay   string `json:"end_day"`
		Category string `json:"category"`
		Merchant string `json:"merchant"`
		Type     string `json:"type"`
		MinCents int    `json:"min_cents"`
		MaxCents int    `json:"max_cents"`
		Keyword  string `json:"keyword"`
		Limit    int    `json:"limit"`
	}
	if json.Unmarshal([]byte(rawArgs), &args) != nil || !validFinanceRange(args.StartDay, args.EndDay, args.Type) || args.MinCents < 0 || args.MaxCents < 0 || (args.MaxCents > 0 && args.MinCents > args.MaxCents) || args.Limit < 0 {
		return toolError("", "invalid query arguments")
	}
	limit := args.Limit
	if limit <= 0 {
		limit = defaultQueryLimit
	}
	if limit > maxQueryLimit {
		limit = maxQueryLimit
	}

	txs, source, err := e.resolveTxs(ctx, args.StartDay, args.EndDay)
	if err != nil {
		return toolError(source, "finance transactions unavailable")
	}
	catQ := strings.ToLower(strings.TrimSpace(args.Category))
	merQ := strings.ToLower(strings.TrimSpace(args.Merchant))
	kwQ := strings.ToLower(strings.TrimSpace(args.Keyword))
	typeFilter := strings.TrimSpace(args.Type)

	matched := make([]LedgerSnapshotTx, 0)
	var sumCents int64
	for _, tx := range txs {
		if typeFilter != "" && tx.Type != typeFilter {
			continue
		}
		if catQ != "" && !strings.Contains(strings.ToLower(tx.Category), catQ) {
			continue
		}
		if merQ != "" && !strings.Contains(strings.ToLower(tx.Merchant), merQ) {
			continue
		}
		if args.MinCents > 0 && tx.AmountCents < args.MinCents {
			continue
		}
		if args.MaxCents > 0 && tx.AmountCents > args.MaxCents {
			continue
		}
		if kwQ != "" {
			hay := strings.ToLower(tx.Merchant + " " + tx.Note + " " + tx.Category + " " + tx.Platform)
			if !strings.Contains(hay, kwQ) {
				continue
			}
		}
		sumCents += int64(tx.AmountCents)
		matched = append(matched, tx)
	}

	sort.Slice(matched, func(i, j int) bool { return matched[i].TxTime > matched[j].TxTime })
	totalMatched := len(matched)
	truncated := totalMatched > limit
	if truncated {
		matched = matched[:limit]
	}

	slog.Info("finance:query_transactions", "source", source, "matched", totalMatched, "returned", len(matched))
	b, _ := json.Marshal(map[string]any{
		"source":             source,
		"total_matched":      totalMatched,
		"returned_count":     len(matched),
		"completeness":       e.rangeCompleteness(source, args.StartDay, args.EndDay),
		"complete_start_day": e.snap.CompleteStartDay,
		"complete_end_day":   e.snap.CompleteEndDay,
		"truncated":          truncated,
		"sum_yuan":           math.Round(float64(sumCents)) / 100.0,
		"transactions":       matched,
	})
	return string(b)
}

func (e *financeToolExecutor) summarizeSpending(ctx context.Context, rawArgs string) string {
	var args struct {
		StartDay string `json:"start_day"`
		EndDay   string `json:"end_day"`
		GroupBy  string `json:"group_by"`
		Type     string `json:"type"`
	}
	if json.Unmarshal([]byte(rawArgs), &args) != nil || !validFinanceRange(args.StartDay, args.EndDay, args.Type) {
		return toolError("", "invalid summary arguments")
	}
	groupBy := strings.ToLower(strings.TrimSpace(args.GroupBy))
	if groupBy == "" {
		groupBy = "category"
	}
	if groupBy != "category" && groupBy != "day" && groupBy != "merchant" && groupBy != "type" {
		return toolError("", "invalid group_by")
	}
	txType := strings.TrimSpace(args.Type)
	if txType == "" && groupBy != "type" {
		txType = "支出"
	}

	sDay := strings.TrimSpace(args.StartDay)
	eDay := strings.TrimSpace(args.EndDay)
	txs, source, err := e.resolveTxs(ctx, sDay, eDay)
	if err != nil {
		return toolError(source, "finance transactions unavailable")
	}

	// If no granular txs exist at all, fall back strictly to daily_spending totals (no diary data).
	if source == "finance_tx_index" && len(txs) == 0 {
		if sDay == "" {
			sDay = "2000-01-01"
		}
		if eDay == "" {
			eDay = "2099-12-31"
		}
		daily, err := e.store.ListSpendingInRange(ctx, sDay, eDay)
		if err != nil {
			return toolError("daily_spending", "daily spending unavailable")
		}
		if len(daily) > 0 {
			if groupBy == "merchant" {
				return toolError("daily_spending", "merchant groups require transaction details")
			}
			if txType == "收入" && groupBy == "category" {
				return toolError("daily_spending", "income categories require transaction details")
			}
			totals := map[string]int64{}
			var grand int64
			for _, d := range daily {
				if groupBy == "type" {
					if txType == "" || txType == "支出" {
						totals["支出"] += d.ExpenseCents
						grand += d.ExpenseCents
					}
					if txType == "" || txType == "收入" {
						totals["收入"] += d.IncomeCents
						grand += d.IncomeCents
					}
					continue
				}
				cents := d.ExpenseCents
				if txType == "收入" {
					cents = d.IncomeCents
				}
				grand += cents
				if groupBy == "day" {
					totals[d.DayKey] += cents
				} else {
					for k, v := range d.CategoryTotals {
						totals[k] += int64(v)
					}
				}
			}
			rows := make([]map[string]any, 0, len(totals))
			for k, v := range totals {
				rows = append(rows, map[string]any{"key": k, "total_yuan": math.Round(float64(v)) / 100.0})
			}
			sort.Slice(rows, func(i, j int) bool { return rows[i]["total_yuan"].(float64) > rows[j]["total_yuan"].(float64) })
			b, _ := json.Marshal(map[string]any{
				"source":       "daily_spending",
				"group_by":     groupBy,
				"type":         txType,
				"completeness": "unknown",
				"total_yuan":   math.Round(float64(grand)) / 100.0,
				"groups":       rows,
			})
			return string(b)
		}
	}

	type agg struct {
		cents int64
		count int
	}
	buckets := map[string]*agg{}
	var grand int64
	var totalCount int
	for _, tx := range txs {
		if txType != "" && tx.Type != txType {
			continue
		}
		var k string
		switch groupBy {
		case "day":
			k = tx.DayKey
		case "merchant":
			k = strings.TrimSpace(tx.Merchant)
			if k == "" {
				k = "（未填商户）"
			}
		case "type":
			k = tx.Type
		default:
			k = tx.Category
			if k == "" {
				k = "其他"
			}
		}
		if buckets[k] == nil {
			buckets[k] = &agg{}
		}
		buckets[k].cents += int64(tx.AmountCents)
		buckets[k].count++
		grand += int64(tx.AmountCents)
		totalCount++
	}

	rows := make([]map[string]any, 0, len(buckets))
	for k, v := range buckets {
		pct := 0.0
		if grand > 0 {
			pct = math.Round(float64(v.cents)/float64(grand)*1000) / 10.0
		}
		rows = append(rows, map[string]any{
			"key":        k,
			"total_yuan": math.Round(float64(v.cents)) / 100.0,
			"count":      v.count,
			"percent":    pct,
		})
	}
	sort.Slice(rows, func(i, j int) bool {
		if groupBy == "day" {
			return rows[i]["key"].(string) < rows[j]["key"].(string)
		}
		return rows[i]["total_yuan"].(float64) > rows[j]["total_yuan"].(float64)
	})

	b, _ := json.Marshal(map[string]any{
		"source":             source,
		"completeness":       e.rangeCompleteness(source, sDay, eDay),
		"complete_start_day": e.snap.CompleteStartDay,
		"complete_end_day":   e.snap.CompleteEndDay,
		"group_by":           groupBy,
		"type":               txType,
		"tx_count":           totalCount,
		"total_yuan":         math.Round(float64(grand)) / 100.0,
		"groups":             rows,
	})
	return string(b)
}

func (e *financeToolExecutor) getBudgetStatus() string {
	source := "ledger_snapshot"
	if e.snap.CycleExpenseCents == nil || e.snap.CycleIncomeCents == nil {
		if e.snap.Transactions == nil {
			return toolError(source, "snapshot transactions are missing or null")
		}
		if e.completeness(source) != "complete" {
			return toolError(source, "complete cycle totals are required for budget status")
		}
	} else {
		source = "ledger_cycle_totals"
	}
	var spentCents int64
	var incomeCents int64
	for _, tx := range e.snap.Transactions {
		if e.snap.CycleStart != "" && tx.DayKey < e.snap.CycleStart {
			continue
		}
		if e.snap.CycleEnd != "" && tx.DayKey > e.snap.CycleEnd {
			continue
		}
		if tx.Type == "支出" {
			spentCents += int64(tx.AmountCents)
		} else {
			incomeCents += int64(tx.AmountCents)
		}
	}
	if source == "ledger_cycle_totals" {
		spentCents = *e.snap.CycleExpenseCents
		incomeCents = *e.snap.CycleIncomeCents
	}
	spentYuan := float64(spentCents) / 100.0
	incomeYuan := float64(incomeCents) / 100.0
	remainingDays := 1
	loc := e.loc
	if tz, err := time.LoadLocation(e.snap.LedgerTimezone); err == nil {
		loc = tz
	}
	if e.snap.CycleEnd != "" {
		if endDate, err := time.Parse("2006-01-02", e.snap.CycleEnd); err == nil {
			nowLocal := e.now.In(loc)
			todayStart := time.Date(nowLocal.Year(), nowLocal.Month(), nowLocal.Day(), 0, 0, 0, 0, time.UTC)
			days := int(endDate.Sub(todayStart).Hours()/24) + 1
			if days > 0 {
				remainingDays = days
			}
		}
	}
	remYuan := e.snap.BudgetYuan - spentYuan
	todayAllowance := 0.0
	if e.snap.BudgetYuan > 0 {
		todayAllowance = math.Round((remYuan/float64(remainingDays))*100) / 100
	}
	b, _ := json.Marshal(map[string]any{
		"source":          source,
		"completeness":    "complete",
		"cycle_start":     e.snap.CycleStart,
		"cycle_end":       e.snap.CycleEnd,
		"budget_yuan":     math.Round(e.snap.BudgetYuan*100) / 100,
		"spent_yuan":      math.Round(spentYuan*100) / 100,
		"income_yuan":     math.Round(incomeYuan*100) / 100,
		"remaining_yuan":  math.Round(remYuan*100) / 100,
		"remaining_days":  remainingDays,
		"today_allowance": todayAllowance,
		"is_overspent":    e.snap.BudgetYuan > 0 && remYuan < 0,
	})
	return string(b)
}

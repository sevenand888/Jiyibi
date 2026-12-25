package store

import (
	"context"
	"testing"
	"time"

	"jiyibi-diary/internal/aiusage"
)

func TestAIUsageLedgerAggregates(t *testing.T) {
	st := openTestStore(t)
	ctx := context.Background()
	loc, _ := time.LoadLocation("Asia/Shanghai")
	book := aiusage.DefaultPriceBook()

	record := func(e aiusage.Event) {
		t.Helper()
		micro, priced := book.CostMicroCNY(e)
		if err := st.RecordAIUsage(ctx, e, micro, priced, loc); err != nil {
			t.Fatal(err)
		}
	}
	day1 := time.Date(2026, 12, 22, 23, 30, 0, 0, loc)
	day2 := time.Date(2026, 12, 23, 2, 30, 0, 0, loc)
	record(aiusage.Event{Provider: "qwen", Model: "qwen4-max", Purpose: "irecorder-summary",
		PromptTokens: 100_000, CachedTokens: 20_000, CompletionTokens: 10_000, TotalTokens: 110_000, At: day1})
	record(aiusage.Event{Provider: "qwen", Model: "qwen4-max", Purpose: "finance-agent",
		PromptTokens: 10_000, CompletionTokens: 1_000, TotalTokens: 11_000, At: day2})
	record(aiusage.Event{Provider: "qwen", Model: "qwen-unknown", Purpose: "weekly-analysis",
		PromptTokens: 5_000, CompletionTokens: 500, TotalTokens: 5_500, At: day2})

	byDay, err := st.AIUsageByDay(ctx, "2026-12-22")
	if err != nil {
		t.Fatal(err)
	}
	if len(byDay) != 2 || byDay[0].Key != "2026-12-22" || byDay[1].Key != "2026-12-23" {
		t.Fatalf("byDay=%+v", byDay)
	}
	if byDay[0].CostMicroCNY != 1_110_000 || byDay[0].Calls != 1 {
		t.Fatalf("day1 bucket=%+v", byDay[0])
	}
	// Day2 priced: 10k*10 + 1k*30 = 130k micro; unknown model unpriced.
	if byDay[1].CostMicroCNY != 130_000 || byDay[1].UnpricedCalls != 1 || byDay[1].Calls != 2 {
		t.Fatalf("day2 bucket=%+v", byDay[1])
	}

	total, err := st.AIUsageTotal(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if total.Calls != 3 || total.TotalTokens != 126_500 || total.CostMicroCNY != 1_240_000 {
		t.Fatalf("total=%+v", total)
	}
	if total.CostCNY != 1.24 {
		t.Fatalf("total cost_cny=%v want 1.24", total.CostCNY)
	}

	byModel, err := st.AIUsageByModel(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(byModel) != 2 || byModel[0].Key != "qwen:qwen4-max" || byModel[0].Calls != 2 {
		t.Fatalf("byModel=%+v", byModel)
	}
	byPurpose, err := st.AIUsageByPurpose(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if len(byPurpose) != 3 || byPurpose[0].Key != "irecorder-summary" {
		t.Fatalf("byPurpose=%+v", byPurpose)
	}

	empty, err := st.AIUsageDay(ctx, "2026-12-24")
	if err != nil {
		t.Fatal(err)
	}
	if empty.Calls != 0 || empty.CostMicroCNY != 0 {
		t.Fatalf("empty day=%+v", empty)
	}
}

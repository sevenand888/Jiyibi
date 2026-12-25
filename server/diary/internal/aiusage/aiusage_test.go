package aiusage

import (
	"testing"
	"time"
)

func at(day string, hour, minute int) time.Time {
	loc, _ := time.LoadLocation("Asia/Shanghai")
	t, err := time.ParseInLocation("2006-01-02 15:04", day+" "+pad(hour)+":"+pad(minute), loc)
	if err != nil {
		panic(err)
	}
	return t
}

func pad(n int) string {
	if n < 10 {
		return "0" + string(rune('0'+n))
	}
	return string(rune('0'+n/10)) + string(rune('0'+n%10))
}

func TestQwenCost(t *testing.T) {
	book := DefaultPriceBook()
	// 100k prompt (20k cached) + 10k completion:
	// 80k*10 + 20k*0.5 + 10k*30 = 800k+10k+300k micro-yuan per 1M scale
	// => (800000+10000+300000)/1e6 yuan = 1.11 yuan = 1_110_000 micro.
	micro, priced := book.CostMicroCNY(Event{
		Provider: "qwen", Model: "qwen4-max",
		PromptTokens: 100_000, CachedTokens: 20_000, CompletionTokens: 10_000,
		At: at("2026-12-23", 10, 0),
	})
	if !priced || micro != 1_110_000 {
		t.Fatalf("micro=%d priced=%v, want 1110000 true", micro, priced)
	}
}

func TestDeepSeekPeakAndOffPeak(t *testing.T) {
	book := DefaultPriceBook()
	base := Event{
		Provider: "deepseek", Model: "deepseek-chat",
		PromptTokens: 100_000, CachedTokens: 50_000, CompletionTokens: 10_000,
	}
	// Off-peak (Wed 02:30): 50k*1 + 50k*0.02 + 10k*4 = 50k+1k+40k => 0.091 yuan.
	off := base
	off.At = at("2026-12-23", 2, 30) // Wednesday
	micro, priced := book.CostMicroCNY(off)
	if !priced || micro != 91_000 {
		t.Fatalf("off-peak micro=%d priced=%v, want 91000 true", micro, priced)
	}
	// Peak (Wed 10:00): double.
	peak := base
	peak.At = at("2026-12-23", 10, 0)
	micro, _ = book.CostMicroCNY(peak)
	if micro != 182_000 {
		t.Fatalf("peak micro=%d, want 182000", micro)
	}
	// Weekend daytime is off-peak (2026-12-26 is Saturday).
	weekend := base
	weekend.At = at("2026-12-26", 10, 0)
	micro, _ = book.CostMicroCNY(weekend)
	if micro != 91_000 {
		t.Fatalf("weekend micro=%d, want 91000", micro)
	}
}

func TestUnknownModelUnpriced(t *testing.T) {
	book := DefaultPriceBook()
	micro, priced := book.CostMicroCNY(Event{
		Provider: "qwen", Model: "qwen-unknown", PromptTokens: 1000, At: at("2026-12-23", 10, 0),
	})
	if priced || micro != 0 {
		t.Fatalf("micro=%d priced=%v, want 0 false", micro, priced)
	}
}

func TestOverrides(t *testing.T) {
	book := DefaultPriceBook()
	if err := book.WithOverrides(`{"qwen:qwen-plus":{"input":0.8,"output":2,"cached":0.08},"qwen:qwen4-max":{"input":5,"output":15,"cached":0.25}}`); err != nil {
		t.Fatal(err)
	}
	micro, priced := book.CostMicroCNY(Event{
		Provider: "qwen", Model: "qwen-plus", PromptTokens: 1_000_000, At: at("2026-12-23", 10, 0),
	})
	if !priced || micro != 800_000 {
		t.Fatalf("override micro=%d priced=%v, want 800000 true", micro, priced)
	}
	if err := book.WithOverrides(`{bad json`); err == nil {
		t.Fatal("expected error for invalid JSON")
	}
	if err := book.WithOverrides(`{"no-colon":{"input":1,"output":1}}`); err == nil {
		t.Fatal("expected error for key without provider:model")
	}
	if err := book.WithOverrides(""); err != nil {
		t.Fatalf("empty overrides should be no-op: %v", err)
	}
}

func TestCachedClampedToPrompt(t *testing.T) {
	book := DefaultPriceBook()
	micro, _ := book.CostMicroCNY(Event{
		Provider: "qwen", Model: "qwen4-max",
		PromptTokens: 1000, CachedTokens: 5000, At: at("2026-12-23", 10, 0),
	})
	// All 1000 prompt tokens at cached price 0.5/1M => 500 micro.
	if micro != 500 {
		t.Fatalf("micro=%d, want 500", micro)
	}
}

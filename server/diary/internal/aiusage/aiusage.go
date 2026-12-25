// Package aiusage prices server-side AI calls from the usage block every
// provider response already carries (prompt / cached / completion tokens),
// so the user can see what the diary service spends per day and in total.
//
// Prices are list prices in CNY per 1M tokens, verified 2026-12-23:
//   - Qwen qwen4-max on Alibaba Bailian (华北2·北京): input 10,
//     output 30, cache-hit input 0.5 (help.aliyun.com model-studio page).
//   - DeepSeek deepseek-flash: off-peak cache-miss input 1, output 4,
//     cache-hit input 0.02; peak (Mon-Fri 09:00-12:00 and 14:00-18:00
//     Asia/Shanghai, excluding CN public holidays) is 2x. The retired
//     deepseek-chat / deepseek-reasoner aliases are served and billed as
//     flash, so they share the flash price. Holiday calendar is not
//     modelled: a holiday weekday in peak hours is priced at peak here,
//     slightly overestimating that day.
//   - DeepSeek deepseek-v4-pro: off-peak 4.5 / 13.5 / 0.15, peak 2x.
//
// Unknown models are recorded with tokens but no cost (priced=false)
// instead of guessing. Any price can be overridden without a rebuild via
// AI_PRICE_OVERRIDES, a JSON object keyed "provider:model":
//
//	AI_PRICE_OVERRIDES={"qwen:qwen4-max":{"input":10,"output":30,"cached":0.5}}
//
// Costs are integer micro-CNY (1e-6 yuan) to keep sums exact.
package aiusage

import (
	"encoding/json"
	"fmt"
	"math"
	"strings"
	"time"
)

// Event is one completed AI call's token usage.
type Event struct {
	Provider         string
	Model            string
	Purpose          string // weekly-analysis / finance-agent / irecorder-summary
	PromptTokens     int
	CachedTokens     int // subset of PromptTokens served from cache, when reported
	CompletionTokens int
	TotalTokens      int
	At               time.Time
}

// Price is CNY per 1M tokens. Cached applies to cache-hit prompt tokens;
// when Cached is 0 the full input price is charged for them.
type Price struct {
	Input  float64 `json:"input"`
	Output float64 `json:"output"`
	Cached float64 `json:"cached,omitempty"`
	// PeakMultiplier >1 doubles (etc.) all lanes during the provider's
	// peak window. Only DeepSeek uses it today.
	PeakMultiplier float64 `json:"peak_multiplier,omitempty"`
}

// PriceBook resolves provider:model to a Price.
type PriceBook struct {
	prices map[string]Price
}

func key(provider, model string) string {
	return strings.ToLower(strings.TrimSpace(provider)) + ":" + strings.ToLower(strings.TrimSpace(model))
}

// DefaultPriceBook returns the built-in list prices above.
func DefaultPriceBook() *PriceBook {
	flash := Price{Input: 1, Output: 4, Cached: 0.02, PeakMultiplier: 2}
	return &PriceBook{prices: map[string]Price{
		"qwen:qwen4-max":   {Input: 10, Output: 30, Cached: 0.5},
		"qwen:qwen3.8-max": {Input: 12, Output: 36, Cached: 1.5},
		// Cached = implicit-cache hit at 10% of input (Bailian rule of
		// thumb; exact per-model cached price not published in sources
		// checked 2026-12-23). Override via AI_PRICE_OVERRIDES if needed.
		"qwen:qwen3.7-plus":          {Input: 2, Output: 8, Cached: 0.4},
		"qwen:qwen3.8-flash":         {Input: 0.8, Output: 2.4, Cached: 0.08},
		"deepseek:deepseek-flash":    flash,
		"deepseek:deepseek-chat":     flash,
		"deepseek:deepseek-reasoner": flash,
		"deepseek:deepseek-v4-pro":   {Input: 4.5, Output: 13.5, Cached: 0.15, PeakMultiplier: 2},
	}}
}

// WithOverrides applies AI_PRICE_OVERRIDES JSON on top of the defaults.
// Empty string is a no-op. Invalid JSON is an error so a typo is loud at
// startup instead of silently mispricing.
func (b *PriceBook) WithOverrides(raw string) error {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	var overrides map[string]Price
	if err := json.Unmarshal([]byte(raw), &overrides); err != nil {
		return fmt.Errorf("parse AI_PRICE_OVERRIDES: %w", err)
	}
	for k, p := range overrides {
		provider, model, ok := strings.Cut(k, ":")
		if !ok || strings.TrimSpace(provider) == "" || strings.TrimSpace(model) == "" {
			return fmt.Errorf("AI_PRICE_OVERRIDES key %q must be \"provider:model\"", k)
		}
		if p.Input < 0 || p.Output < 0 || p.Cached < 0 || p.PeakMultiplier < 0 {
			return fmt.Errorf("AI_PRICE_OVERRIDES %q has a negative price", k)
		}
		b.prices[key(provider, model)] = p
	}
	return nil
}

// Lookup returns the price for a provider/model, if known.
func (b *PriceBook) Lookup(provider, model string) (Price, bool) {
	p, ok := b.prices[key(provider, model)]
	return p, ok
}

// Prices returns a copy of the effective table, for display.
func (b *PriceBook) Prices() map[string]Price {
	out := make(map[string]Price, len(b.prices))
	for k, v := range b.prices {
		out[k] = v
	}
	return out
}

var shanghai = func() *time.Location {
	loc, err := time.LoadLocation("Asia/Shanghai")
	if err != nil {
		return time.FixedZone("CST", 8*3600)
	}
	return loc
}()

// IsDeepSeekPeak reports whether t falls in DeepSeek's peak window:
// Mon-Fri 09:00-12:00 and 14:00-18:00 Asia/Shanghai. CN public holidays
// are not modelled (see package comment).
func IsDeepSeekPeak(t time.Time) bool {
	local := t.In(shanghai)
	switch local.Weekday() {
	case time.Saturday, time.Sunday:
		return false
	}
	minutes := local.Hour()*60 + local.Minute()
	return (minutes >= 9*60 && minutes < 12*60) || (minutes >= 14*60 && minutes < 18*60)
}

// CostMicroCNY prices one event. priced=false means the model has no
// known price; the tokens are still worth recording.
func (b *PriceBook) CostMicroCNY(e Event) (micro int64, priced bool) {
	p, ok := b.Lookup(e.Provider, e.Model)
	if !ok {
		return 0, false
	}
	cached := e.CachedTokens
	if cached < 0 {
		cached = 0
	}
	if cached > e.PromptTokens {
		cached = e.PromptTokens
	}
	cachedPrice := p.Cached
	if cachedPrice <= 0 {
		cachedPrice = p.Input
	}
	yuan := (float64(e.PromptTokens-cached)*p.Input +
		float64(cached)*cachedPrice +
		float64(e.CompletionTokens)*p.Output) / 1e6
	if p.PeakMultiplier > 1 && strings.EqualFold(e.Provider, "deepseek") && IsDeepSeekPeak(e.At) {
		yuan *= p.PeakMultiplier
	}
	return int64(math.Round(yuan * 1e6)), true
}

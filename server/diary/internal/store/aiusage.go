package store

import (
	"context"
	"fmt"
	"time"

	"jiyibi-diary/internal/aiusage"
)

// AIUsageRow is one priced AI call in the ledger.
type AIUsageRow struct {
	DayKey           string
	CreatedAt        int64 // Unix ms
	Provider         string
	Model            string
	Purpose          string
	PromptTokens     int
	CachedTokens     int
	CompletionTokens int
	TotalTokens      int
	CostMicroCNY     int64
	Priced           bool
}

// RecordAIUsage appends one call to the ledger. day_key is taken in loc
// so "today's spend" matches the user's calendar day.
func (s *Store) RecordAIUsage(ctx context.Context, e aiusage.Event, costMicroCNY int64, priced bool, loc *time.Location) error {
	if loc == nil {
		loc = time.UTC
	}
	at := e.At
	if at.IsZero() {
		at = time.Now()
	}
	pricedInt := 0
	if priced {
		pricedInt = 1
	}
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO ai_usage (day_key, created_at, provider, model, purpose,
			prompt_tokens, cached_tokens, completion_tokens, total_tokens,
			cost_micro_cny, priced)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		at.In(loc).Format("2006-01-02"), at.UnixMilli(), e.Provider, e.Model, e.Purpose,
		e.PromptTokens, e.CachedTokens, e.CompletionTokens, e.TotalTokens,
		costMicroCNY, pricedInt)
	if err != nil {
		return fmt.Errorf("record ai usage: %w", err)
	}
	return nil
}

// AIUsageBucket is an aggregated slice of the ledger (one day, one
// model, one purpose, or the grand total).
type AIUsageBucket struct {
	Key              string  `json:"key"`
	Calls            int     `json:"calls"`
	PromptTokens     int64   `json:"prompt_tokens"`
	CachedTokens     int64   `json:"cached_tokens"`
	CompletionTokens int64   `json:"completion_tokens"`
	TotalTokens      int64   `json:"total_tokens"`
	CostMicroCNY     int64   `json:"-"`
	CostCNY          float64 `json:"cost_cny"`
	UnpricedCalls    int     `json:"unpriced_calls"`
}

func (b *AIUsageBucket) finish() {
	b.CostCNY = float64(b.CostMicroCNY) / 1e6
}

const aiUsageAggCols = `
	COUNT(*),
	COALESCE(SUM(prompt_tokens),0),
	COALESCE(SUM(cached_tokens),0),
	COALESCE(SUM(completion_tokens),0),
	COALESCE(SUM(total_tokens),0),
	COALESCE(SUM(cost_micro_cny),0),
	COALESCE(SUM(CASE WHEN priced=0 THEN 1 ELSE 0 END),0)`

func scanBucket(key string, scan func(...any) error) (AIUsageBucket, error) {
	b := AIUsageBucket{Key: key}
	err := scan(&b.Calls, &b.PromptTokens, &b.CachedTokens, &b.CompletionTokens,
		&b.TotalTokens, &b.CostMicroCNY, &b.UnpricedCalls)
	b.finish()
	return b, err
}

// AIUsageByDay returns per-day buckets for day_key >= sinceDay, oldest first.
func (s *Store) AIUsageByDay(ctx context.Context, sinceDay string) ([]AIUsageBucket, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT day_key, `+aiUsageAggCols+`
		FROM ai_usage WHERE day_key >= ?
		GROUP BY day_key ORDER BY day_key ASC`, sinceDay)
	if err != nil {
		return nil, fmt.Errorf("ai usage by day: %w", err)
	}
	defer rows.Close()
	out := []AIUsageBucket{}
	for rows.Next() {
		var day string
		b := AIUsageBucket{}
		if err := rows.Scan(&day, &b.Calls, &b.PromptTokens, &b.CachedTokens,
			&b.CompletionTokens, &b.TotalTokens, &b.CostMicroCNY, &b.UnpricedCalls); err != nil {
			return nil, err
		}
		b.Key = day
		b.finish()
		out = append(out, b)
	}
	return out, rows.Err()
}

// AIUsageByModel returns all-time buckets per provider:model, priciest first.
func (s *Store) AIUsageByModel(ctx context.Context) ([]AIUsageBucket, error) {
	return s.aiUsageGrouped(ctx, "provider || ':' || model")
}

// AIUsageByPurpose returns all-time buckets per purpose, priciest first.
func (s *Store) AIUsageByPurpose(ctx context.Context) ([]AIUsageBucket, error) {
	return s.aiUsageGrouped(ctx, "purpose")
}

func (s *Store) aiUsageGrouped(ctx context.Context, keyExpr string) ([]AIUsageBucket, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT `+keyExpr+`, `+aiUsageAggCols+`
		FROM ai_usage
		GROUP BY `+keyExpr+`
		ORDER BY SUM(cost_micro_cny) DESC, SUM(total_tokens) DESC`)
	if err != nil {
		return nil, fmt.Errorf("ai usage grouped: %w", err)
	}
	defer rows.Close()
	out := []AIUsageBucket{}
	for rows.Next() {
		b := AIUsageBucket{}
		if err := rows.Scan(&b.Key, &b.Calls, &b.PromptTokens, &b.CachedTokens,
			&b.CompletionTokens, &b.TotalTokens, &b.CostMicroCNY, &b.UnpricedCalls); err != nil {
			return nil, err
		}
		b.finish()
		out = append(out, b)
	}
	return out, rows.Err()
}

// AIUsageTotal returns the all-time grand total.
func (s *Store) AIUsageTotal(ctx context.Context) (AIUsageBucket, error) {
	row := s.db.QueryRowContext(ctx, `SELECT `+aiUsageAggCols+` FROM ai_usage`)
	return scanBucket("total", row.Scan)
}

// AIUsageDay returns one day's bucket (zero bucket when no calls).
func (s *Store) AIUsageDay(ctx context.Context, dayKey string) (AIUsageBucket, error) {
	row := s.db.QueryRowContext(ctx, `
		SELECT `+aiUsageAggCols+` FROM ai_usage WHERE day_key = ?`, dayKey)
	return scanBucket(dayKey, row.Scan)
}

package api

import (
	"net/http"
	"strconv"
)

// handleAIUsage reports server-side AI token usage and list-price cost:
// per-day buckets for the last ?days= days (default 30, max 366),
// all-time totals, and breakdowns by model and purpose. Only calls made
// by this service are counted (weekly analysis, finance agent,
// iRecorder summary); App-direct AI calls never reach this server.
func (s *Server) handleAIUsage(w http.ResponseWriter, r *http.Request) {
	days := 30
	if raw := r.URL.Query().Get("days"); raw != "" {
		if n, err := strconv.Atoi(raw); err == nil && n > 0 {
			days = n
		}
	}
	if days > 366 {
		days = 366
	}
	now := s.nowFunc().In(s.loc)
	sinceDay := now.AddDate(0, 0, -(days - 1)).Format("2006-01-02")

	ctx := r.Context()
	byDay, err := s.store.AIUsageByDay(ctx, sinceDay)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	total, err := s.store.AIUsageTotal(ctx)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	byModel, err := s.store.AIUsageByModel(ctx)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	byPurpose, err := s.store.AIUsageByPurpose(ctx)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	today, err := s.store.AIUsageDay(ctx, now.Format("2006-01-02"))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}

	resp := map[string]any{
		"ok":         true,
		"currency":   "CNY",
		"days":       days,
		"since_day":  sinceDay,
		"today":      today,
		"by_day":     byDay,
		"by_model":   byModel,
		"by_purpose": byPurpose,
		"total":      total,
		"note":       "仅统计服务端 AI 调用（周分析/财务 agent/iRecorder 归纳），按平台标价估算；App 直连千问/DeepSeek 的用量不在此账内。unpriced_calls 为无标价模型的调用，只记 token 不计费。",
	}
	if s.priceBook != nil {
		resp["prices_cny_per_1m_tokens"] = s.priceBook.Prices()
	}
	writeJSON(w, http.StatusOK, resp)
}

// aiUsageHealth is the compact today/total spend shown in /diary/health.
func (s *Server) aiUsageHealth(r *http.Request) map[string]any {
	now := s.nowFunc().In(s.loc)
	info := map[string]any{}
	if today, err := s.store.AIUsageDay(r.Context(), now.Format("2006-01-02")); err == nil {
		info["today_calls"] = today.Calls
		info["today_total_tokens"] = today.TotalTokens
		info["today_cost_cny"] = today.CostCNY
	}
	if total, err := s.store.AIUsageTotal(r.Context()); err == nil {
		info["total_calls"] = total.Calls
		info["total_tokens"] = total.TotalTokens
		info["total_cost_cny"] = total.CostCNY
		info["unpriced_calls"] = total.UnpricedCalls
	}
	return info
}

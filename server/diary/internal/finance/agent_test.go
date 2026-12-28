package finance

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"jiyibi-diary/internal/config"
	"jiyibi-diary/internal/store"
)

func TestFinanceAgentCrossDomainReadOnlyAndHardBoundaries(t *testing.T) {
	ctx := context.Background()
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	// Seed diary, Xiaoer health + blocked summary/conversations, work card, and weekly report.
	const diaryText = "今天加班改完睡眠修复，中午吃了猪脚饭"
	const xiaoerSecret = "XIAOER_UNATTRIBUTED_NEVER_LEAK"
	_, _ = st.Sync(ctx, store.SyncRequest{
		Entries: []store.DiaryEntry{
			{
				ID: "11111111-1111-1111-1111-111111111111", DayKey: "2026-12-21",
				CreatedAt: 1700000000000, UpdatedAt: 1700000000000,
				Text: diaryText, RawText: diaryText, Source: "text", Revision: 1,
			},
		},
	}, 1700000000000)
	_ = st.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
		DayKey: "2026-12-21", Kind: store.XiaoerCategoryHealth,
		SourceKey: "健康/2026/12/21/health.json", SourceETag: "e1",
		Payload: []byte(`{"sleep":{"total_minutes":420}}`), UpdatedAt: 1700000000000,
	})
	_ = st.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
		DayKey: "2026-12-21", Kind: store.XiaoerCategorySummary,
		SourceKey: "饭耳/记录/2026/12/21/饭耳总结.json", SourceETag: "e2",
		Payload: []byte(`{"summary":"` + xiaoerSecret + `"}`), UpdatedAt: 1700000000000,
	})
	_ = st.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
		DayKey: "2026-12-21", Kind: "conversations",
		SourceKey: "饭耳/记录/2026/12/21/饭耳记录.json", SourceETag: "e3",
		Payload: []byte(`{"conversations":[{"summary":"` + xiaoerSecret + `"}]}`), UpdatedAt: 1700000000000,
	})

	var round atomic.Int32
	var seenToolNames string
	var seenSystemPrompt string
	var seenToolResults []string

	llmSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Messages []chatMessage    `json:"messages"`
			Tools    []map[string]any `json:"tools"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if len(req.Tools) > 0 && seenToolNames == "" {
			rawTools, _ := json.Marshal(req.Tools)
			seenToolNames = string(rawTools)
		}
		for _, m := range req.Messages {
			if m.Role == "system" && seenSystemPrompt == "" {
				seenSystemPrompt = m.Content
			}
			if m.Role == "tool" {
				seenToolResults = append(seenToolResults, m.Content)
			}
		}

		turn := round.Add(1)
		w.Header().Set("Content-Type", "application/json")
		switch turn {
		case 1:
			_ = json.NewEncoder(w).Encode(map[string]any{
				"choices": []map[string]any{{
					"message": map[string]any{
						"role": "assistant",
						"tool_calls": []map[string]any{
							{"id": "c1", "type": "function", "function": map[string]string{"name": "summarize_spending", "arguments": `{"start_day":"2026-12-11","end_day":"2027-01-10","group_by":"category"}`}},
							{"id": "c2", "type": "function", "function": map[string]string{"name": "get_budget_status", "arguments": `{}`}},
							{"id": "c3", "type": "function", "function": map[string]string{"name": "query_diary", "arguments": `{"start_day":"2026-12-20","end_day":"2026-12-22"}`}},
							{"id": "c4", "type": "function", "function": map[string]string{"name": "query_health_footprint", "arguments": `{"start_day":"2026-12-20","end_day":"2026-12-22"}`}},
							// Attempt to call forbidden weekly analyzer combined tool — must be rejected!
							{"id": "c5", "type": "function", "function": map[string]string{"name": "get_diary_data", "arguments": `{"start_day":"2026-12-01","end_day":"2026-12-31"}`}},
						},
					},
				}},
			})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{
				"choices": []map[string]any{{
					"message": map[string]any{
						"role":    "assistant",
						"content": "2026-12-21 支出 ¥38.50，睡眠 420 分钟。",
					},
				}},
			})
		}
	}))
	defer llmSrv.Close()

	now := time.Date(2026, 12, 21, 14, 0, 0, 0, loc)
	agent := NewAgent(st, Options{
		Provider: config.ProviderQwen, APIKey: "DUMMY_KEY_123",
		BaseURL: llmSrv.URL, Model: "qwen4-max",
	}, loc)

	resp := agent.Ask(ctx, AskRequest{
		Question: "2026-12-21 花了多少、睡了多久、日记写了啥？",
		LedgerSnapshot: &LedgerSnapshot{
			TotalTransactions: ptr(2),
			CycleStart:        "2026-12-11",
			CycleEnd:          "2027-01-10",
			BudgetYuan:        3000,
			Transactions: []LedgerSnapshotTx{
				{ID: "1", DayKey: "2026-12-21", TxTime: now.UnixMilli(), Type: "支出", AmountCents: 2800, Category: "餐饮·午餐", Merchant: "猪脚饭"},
				{ID: "2", DayKey: "2026-12-21", TxTime: now.UnixMilli(), Type: "支出", AmountCents: 1050, Category: "零食", Merchant: "好想来"},
			},
		},
	}, now)

	if !resp.OK || resp.Status != "ok" || resp.ToolRounds != 2 || resp.ToolCalls != 5 {
		t.Fatalf("unexpected ask response: %+v", resp)
	}
	for _, want := range []string{"query_transactions", "summarize_spending", "get_budget_status", "query_diary", "query_analysis_reports", "query_work_cards", "query_health_footprint"} {
		if !strings.Contains(seenToolNames, `"`+want+`"`) {
			t.Fatalf("expected tool %s to be advertised: %s", want, seenToolNames)
		}
	}
	if strings.Contains(seenToolNames, "get_diary_data") {
		t.Fatalf("问一问 agent MUST NOT advertise get_diary_data tool!")
	}
	for _, wantPrompt := range []string{"问一问", "声纹未校准", "iRecorder", "原始打字不落库", "只读", "YYYY-MM-DD", "睡眠"} {
		if !strings.Contains(seenSystemPrompt, wantPrompt) {
			t.Fatalf("system prompt missing %q: %s", wantPrompt, seenSystemPrompt)
		}
	}
	joined := strings.Join(seenToolResults, "\n")
	if !strings.Contains(joined, diaryText) {
		t.Fatalf("expected query_diary to return diary entry: %s", joined)
	}
	if !strings.Contains(joined, "420") {
		t.Fatalf("expected query_health_footprint to return sleep summary: %s", joined)
	}
	if strings.Contains(joined, xiaoerSecret) {
		t.Fatalf("unattributed Xiaoer summary/conversations leaked into tool output: %s", joined)
	}
	if !strings.Contains(joined, "餐饮·午餐") || !strings.Contains(joined, "零食") {
		t.Fatalf("secondary categories missing in summarize_spending output: %s", joined)
	}
	if !strings.Contains(joined, "is not available in finance agent") {
		t.Fatalf("forbidden get_diary_data call was not rejected: %s", joined)
	}
	if !strings.Contains(joined, `"remaining_days":21`) {
		t.Fatalf("expected 21 remaining days incl today (2026-12-21..2027-01-10): %s", joined)
	}
}

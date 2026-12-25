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

func TestFinanceAgentNoDiaryAccessAndTools(t *testing.T) {
	ctx := context.Background()
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	// Seed a secret diary entry that MUST NEVER be visible to the finance agent.
	const diarySecret = "DIARY_SECRET_NEVER_LEAK_TO_FINANCE"
	_, _ = st.Sync(ctx, store.SyncRequest{
		Entries: []store.DiaryEntry{
			{
				ID: "11111111-1111-1111-1111-111111111111", DayKey: "2026-12-21",
				CreatedAt: 1700000000000, UpdatedAt: 1700000000000,
				Text: diarySecret, RawText: diarySecret, Source: "text", Revision: 1,
			},
		},
	}, 1700000000000)

	var round atomic.Int32
	var seenToolNames string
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
							// Attempt to call forbidden diary tool — must be rejected!
							{"id": "c3", "type": "function", "function": map[string]string{"name": "get_diary_data", "arguments": `{"start_day":"2026-12-01","end_day":"2026-12-31"}`}},
						},
					},
				}},
			})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{
				"choices": []map[string]any{{
					"message": map[string]any{
						"role":    "assistant",
						"content": "本周期支出 ¥38.50（餐饮·午餐 ¥28.00，零食 ¥10.50）。",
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
		Question: "本周期餐饮·午餐和零食各花了多少？",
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

	if !resp.OK || resp.Status != "ok" || resp.ToolRounds != 2 || resp.ToolCalls != 3 {
		t.Fatalf("unexpected finance ask response: %+v", resp)
	}
	if strings.Contains(seenToolNames, "get_diary_data") {
		t.Fatalf("finance agent MUST NOT advertise get_diary_data tool!")
	}
	joined := strings.Join(seenToolResults, "\n")
	if strings.Contains(joined, diarySecret) {
		t.Fatalf("diary entry leaked into finance agent tool output!")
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

package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/finance"
	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/store"
)

func TestPurposeConsentIsolationAndForgedToolRejection(t *testing.T) {
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	// Seed an entry, daily asset, and work card so we can prove analyzer skips
	// pre-reads when AllowExternalData is false.
	ctx := context.Background()
	_, err = st.Sync(ctx, store.SyncRequest{
		Entries: []store.DiaryEntry{
			{
				ID:        "11111111-1111-4111-8111-111111111111",
				DayKey:    "2026-12-15",
				CreatedAt: time.Date(2026, 12, 15, 10, 0, 0, 0, loc).UnixMilli(),
				UpdatedAt: time.Date(2026, 12, 15, 10, 0, 0, 0, loc).UnixMilli(),
				Text:      "合成日记内容",
				RawText:   "合成日记内容",
				Source:    "text",
				Revision:  1,
			},
		},
		DailySpending: []store.DailySpending{
			{DayKey: "2026-12-15", ExpenseCents: 2500, IncomeCents: 0, TxCount: 1, CategoryTotals: map[string]int{"餐饮": 2500}},
		},
	}, 1766200000000)
	if err != nil {
		t.Fatalf("seed sync: %v", err)
	}
	_ = st.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
		DayKey:     "2026-12-15",
		Kind:       store.XiaoerCategoryHealth,
		SourceKey:  "xiaoer/health/2026-12-15.json",
		SourceETag: "e1",
		Payload:    []byte(`{"steps":1234}`),
		UpdatedAt:  1766200000000,
	})
	_ = st.ReplaceWorkCardsForDay(ctx, "2026-12-15", []store.WorkSessionCard{
		{
			ID:            "card-1",
			DayKey:        "2026-12-15",
			Ordinal:       0,
			StartAt:       1766200000000,
			EndAt:         1766201800000,
			MainApps:      []string{"Xcode"},
			Summary:       "SECRET_WORK_CARD_SENTINEL",
			SummaryStatus: "done",
			Status:        "pending",
			UpdatedAt:     1766201800000,
		},
	}, 1766201800000)

	var analyzerPrompt string
	var analyzerToolsCount int
	var financeTools []string
	llmCalls := 0
	mockLLM := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		llmCalls++
		var req struct {
			Messages []struct {
				Role    string `json:"role"`
				Content string `json:"content"`
			} `json:"messages"`
			Tools []struct {
				Function struct {
					Name string `json:"name"`
				} `json:"function"`
			} `json:"tools"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		if len(req.Messages) > 0 && strings.Contains(req.Messages[0].Content, "每周生活复盘") {
			for _, m := range req.Messages {
				if m.Role == "user" {
					analyzerPrompt += m.Content
				}
			}
			analyzerToolsCount = len(req.Tools)
		} else {
			financeTools = nil
			for _, tl := range req.Tools {
				financeTools = append(financeTools, tl.Function.Name)
			}
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`))
	}))
	defer mockLLM.Close()

	ossCalled := 0
	mockOSS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ossCalled++
		w.WriteHeader(http.StatusForbidden)
	}))
	defer mockOSS.Close()

	ossCli, err := ossclient.New(ossclient.Options{
		Endpoint:        mockOSS.URL,
		Bucket:          "example-diary-bucket",
		Prefix:          "xiaoer/",
		AccessKeyID:     "TESTAK",
		AccessKeySecret: "TESTSK",
	})
	if err != nil {
		t.Fatalf("new oss client: %v", err)
	}

	falseVal := false
	an := analyzer.NewWithOptions(st, analyzer.ProviderOptions{
		Provider:          "deepseek",
		APIKey:            "dummy-key",
		BaseURL:           mockLLM.URL,
		Model:             "deepseek-chat",
		OSSClient:         ossCli,
		AllowExternalData: &falseVal,
		AllowOSS:          &falseVal,
	}, loc)
	res := an.Run(ctx, time.Date(2026, 12, 20, 3, 0, 0, 0, loc), "2026-12-19", true)
	if !res.OK {
		t.Fatalf("analyzer run failed: %+v", res)
	}
	if strings.Contains(analyzerPrompt, "SECRET_WORK_CARD_SENTINEL") || strings.Contains(analyzerPrompt, "1234") {
		t.Fatalf("unauthorized external data leaked into weekly analyzer prompt: %s", analyzerPrompt)
	}
	if analyzerToolsCount != 0 {
		t.Fatalf("expected 0 tools registered when OSS disabled, got %d", analyzerToolsCount)
	}

	// Finance agent defaults AllowOSS=false: even with OSS client wired, request asking for OSS is blocked!
	fin := finance.NewAgent(st, finance.Options{
		Provider:  "deepseek",
		APIKey:    "dummy-key",
		BaseURL:   mockLLM.URL,
		Model:     "deepseek-chat",
		OSSClient: ossCli,
		AllowOSS:  false,
	}, loc)
	srv := NewServer(st, an, "tok", loc, time.Sunday, 3, 0)
	srv.SetFinanceAgent(fin)
	h := srv.Handler()

	// Health advertises purpose_consent=true and finance_allow_oss=false
	req := httptest.NewRequest(http.MethodGet, "/diary/health", nil)
	req.Header.Set("Authorization", "Bearer tok")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var health map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &health)
	caps := health["capabilities"].(map[string]any)
	policy := health["data_policy"].(map[string]any)
	if caps["purpose_consent"] != true || policy["finance_allow_oss"] != false || policy["analyze_allow_external"] != false {
		t.Fatalf("unexpected health capabilities/policy: caps=%+v policy=%+v", caps, policy)
	}

	// Finance/问一问 ask without allow_oss registers ONLY read-only DB/snapshot tools (no OSS, no combined get_diary_data)
	body, _ := json.Marshal(map[string]any{"question": "花了多少"})
	req = httptest.NewRequest(http.MethodPost, "/diary/finance/ask", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer tok")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("finance ask failed: %d %s", rec.Code, rec.Body.String())
	}
	for _, tl := range financeTools {
		if strings.Contains(tl, "oss") || tl == "get_diary_data" || tl == "extract_json" {
			t.Fatalf("unauthorized tool registered in finance scope: %s", tl)
		}
	}

	// Finance ask explicitly requesting allow_oss=true is blocked when deployment denies it
	body, _ = json.Marshal(map[string]any{"question": "看OSS", "allow_oss": true})
	req = httptest.NewRequest(http.MethodPost, "/diary/finance/ask", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer tok")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code == http.StatusOK {
		t.Fatalf("expected finance ask with allow_oss=true to be blocked when policy denies it")
	}

	// Sync omitting daily_spending and recent_txs preserves existing server data (never clears)
	omittedSync, _ := json.Marshal(map[string]any{"cursor": 0, "entries": []any{}, "digests": []any{}})
	req = httptest.NewRequest(http.MethodPost, "/diary/sync", bytes.NewReader(omittedSync))
	req.Header.Set("Authorization", "Bearer tok")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("omitted finance sync failed: %d %s", rec.Code, rec.Body.String())
	}
	sp, err := st.ListSpendingInRange(ctx, "2026-12-01", "2026-12-31")
	if err != nil || len(sp) != 1 || sp[0].ExpenseCents != 2500 {
		t.Fatalf("omitted daily_spending wiped existing data: sp=%+v err=%v", sp, err)
	}
	if ossCalled != 0 {
		t.Fatalf("expected 0 OSS calls, got %d", ossCalled)
	}
}

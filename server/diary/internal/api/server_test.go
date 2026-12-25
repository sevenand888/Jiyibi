package api

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/config"
	"jiyibi-diary/internal/finance"
	"jiyibi-diary/internal/store"
	"jiyibi-diary/internal/xiaoer"
)

func TestAPIEndpointsAndAuth(t *testing.T) {
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	const testToken = "dummy-test-token-for-unit-tests"
	an := analyzer.New(st, "", "https://api.deepseek.com", "deepseek-chat", loc)
	srv := NewServer(st, an, testToken, loc, time.Sunday, 3, 0)
	h := srv.Handler()

	// 1) Unauthorized without token
	req := httptest.NewRequest(http.MethodGet, "/diary/health", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without token, got %d", rec.Code)
	}

	// 2) Authorized healthcheck
	req = httptest.NewRequest(http.MethodGet, "/diary/health", nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 health, got %d: %s", rec.Code, rec.Body.String())
	}
	var health map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &health)
	if health["ok"] != true || health["deepseek_configured"] != false || health["ai_provider"] != "deepseek" || health["ai_key_configured"] != false {
		t.Fatalf("unexpected health response: %+v", health)
	}

	// 3) Stripped prefix also works (/sync)
	syncBody, _ := json.Marshal(store.SyncRequest{
		Cursor: 0,
		Entries: []store.DiaryEntry{
			{
				ID:        "22222222-2222-2222-2222-222222222222",
				DayKey:    "2026-12-20",
				CreatedAt: 1700000000000,
				UpdatedAt: 1700000000000,
				Text:      "虚构测试日记。",
				RawText:   "虚构测试日记",
				Source:    "text",
				Revision:  1,
			},
		},
	})
	req = httptest.NewRequest(http.MethodPost, "/sync", bytes.NewReader(syncBody))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 sync, got %d: %s", rec.Code, rec.Body.String())
	}

	// 4) Seed report, list it, mark read
	_ = st.SaveReport(context.Background(), store.AnalysisReport{
		ID:           "week-2026-12-13_2026-12-19",
		PeriodStart:  "2026-12-13",
		PeriodEnd:    "2026-12-19",
		Title:        "这一周（12月13日–12月19日）",
		BodyMarkdown: "## 小结\n- 测试内容",
		CreatedAt:    1700000001000,
	})

	req = httptest.NewRequest(http.MethodGet, "/diary/reports?since=0", nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 reports, got %d", rec.Code)
	}
	var listResp struct {
		Reports []store.AnalysisReport `json:"reports"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &listResp)
	if len(listResp.Reports) != 1 || listResp.Reports[0].ReadAt != nil {
		t.Fatalf("unexpected reports: %+v", listResp.Reports)
	}

	req = httptest.NewRequest(http.MethodPost, "/diary/reports/week-2026-12-13_2026-12-19/read", bytes.NewReader([]byte(`{}`)))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 mark read, got %d: %s", rec.Code, rec.Body.String())
	}

	// 5) Manual analyze without key returns skipped_no_api_key
	req = httptest.NewRequest(http.MethodPost, "/diary/analyze", bytes.NewReader([]byte(`{"force":true}`)))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 analyze skip, got %d", rec.Code)
	}
	var analyzeResp analyzer.Result
	_ = json.Unmarshal(rec.Body.Bytes(), &analyzeResp)
	if analyzeResp.Status != analyzer.StatusSkippedNoKey {
		t.Fatalf("expected skipped_no_api_key, got %+v", analyzeResp)
	}
}

func TestHealthShowsQwenAndXiaoerEndpointsAuth(t *testing.T) {
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	const testToken = "dummy-token"
	const qwenSecret = "DO_NOT_LEAK_QWEN_KEY"
	an := analyzer.NewWithOptions(st, analyzer.ProviderOptions{
		Provider:           config.ProviderQwen,
		APIKey:             qwenSecret,
		BaseURL:            config.DefaultQwenBaseURL,
		Model:              config.DefaultQwenModel,
		QwenConfigured:     true,
		DeepSeekConfigured: false,
	}, loc)
	srv := NewServer(st, an, testToken, loc, time.Sunday, 3, 0)
	srv.SetXiaoerImporter(xiaoer.NewImporter(st, nil, loc), 2, 30)
	h := srv.Handler()

	// Unauthorized xiaoer status must be 401
	req := httptest.NewRequest(http.MethodGet, "/diary/xiaoer/status", nil)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for xiaoer status without token, got %d", rec.Code)
	}

	// Authorized health must report qwen ready without leaking secret
	req = httptest.NewRequest(http.MethodGet, "/diary/health", nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 health, got %d", rec.Code)
	}
	if bytes.Contains(rec.Body.Bytes(), []byte(qwenSecret)) {
		t.Fatalf("health leaked API key!")
	}
	var health map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &health)
	if health["ai_provider"] != "qwen" || health["ai_model"] != "qwen4-max" ||
		health["ai_key_configured"] != true || health["qwen_configured"] != true ||
		health["deepseek_key_configured"] != false || health["deepseek_configured"] != true {
		t.Fatalf("unexpected qwen health payload: %+v", health)
	}

	// Manual import without OSS config skips cleanly
	req = httptest.NewRequest(http.MethodPost, "/diary/xiaoer/import", bytes.NewReader([]byte(`{}`)))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 import skip, got %d", rec.Code)
	}
	var impResp xiaoer.ImportResult
	_ = json.Unmarshal(rec.Body.Bytes(), &impResp)
	if impResp.Status != "skipped_not_configured" {
		t.Fatalf("unexpected import response: %+v", impResp)
	}
}

func TestV13FinanceAskAndCandidatesEndpoints(t *testing.T) {
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	const testToken = "dummy-token"
	an := analyzer.New(st, "", "https://api.deepseek.com", "deepseek-chat", loc)
	srv := NewServer(st, an, testToken, loc, time.Sunday, 3, 0)
	srv.SetConsumptionScanner(xiaoer.NewConsumptionScanner(st, nil, loc))
	srv.SetFinanceAgent(finance.NewAgent(st, finance.Options{Provider: config.ProviderQwen}, loc))
	h := srv.Handler()

	// Auth checks
	for _, tc := range []struct {
		method string
		path   string
	}{
		{http.MethodGet, "/diary/xiaoer/candidates"},
		{http.MethodPost, "/diary/xiaoer/candidates/abc/resolve"},
		{http.MethodPost, "/diary/xiaoer/scan-consumption"},
		{http.MethodPost, "/diary/finance/ask"},
	} {
		req := httptest.NewRequest(tc.method, tc.path, bytes.NewReader([]byte(`{}`)))
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("expected 401 for %s %s, got %d", tc.method, tc.path, rec.Code)
		}
	}

	// Seed a pending candidate and list + resolve it
	_, err = st.InsertConsumptionCandidateIfNew(context.Background(), store.ConsumptionCandidate{
		ID: "cand-1", Kind: store.CandidateKindMissedExpense, DayKey: "2026-12-21",
		SourceType: store.SourceTypeXiaoerTranscriptUnattributed, AttributionVerified: false,
		AttributionWarning: "声纹未校准", Status: store.CandidateStatusPending, CreatedAt: 1, UpdatedAt: 1,
	})
	if err != nil {
		t.Fatalf("seed candidate: %v", err)
	}
	req := httptest.NewRequest(http.MethodGet, "/diary/xiaoer/candidates?status=pending", nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !bytes.Contains(rec.Body.Bytes(), []byte("cand-1")) {
		t.Fatalf("unexpected candidates resp: %d %s", rec.Code, rec.Body.String())
	}

	req = httptest.NewRequest(http.MethodPost, "/diary/xiaoer/candidates/cand-1/resolve", bytes.NewReader([]byte(`{"action":"dismiss"}`)))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("unexpected resolve resp: %d %s", rec.Code, rec.Body.String())
	}

	req = httptest.NewRequest(http.MethodPost, "/diary/xiaoer/scan-consumption", bytes.NewReader([]byte(`{}`)))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("unexpected scan-consumption resp: %d %s", rec.Code, rec.Body.String())
	}
	var scanResp xiaoer.ConsumptionScanResult
	if err := json.Unmarshal(rec.Body.Bytes(), &scanResp); err != nil {
		t.Fatalf("decode scan-consumption resp: %v", err)
	}
	if !scanResp.OK || scanResp.Status != "disabled" || scanResp.ScannedFiles != 0 || scanResp.ContextCandidates != 0 || scanResp.MissedCandidates != 0 {
		t.Fatalf("scan-consumption must report disabled with zero counts: %+v", scanResp)
	}

	// Finance ask without server key skips cleanly
	req = httptest.NewRequest(http.MethodPost, "/diary/finance/ask", bytes.NewReader([]byte(`{"question":"这个月花了多少？"}`)))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK || !bytes.Contains(rec.Body.Bytes(), []byte("skipped_no_api_key")) {
		t.Fatalf("unexpected finance ask resp: %d %s", rec.Code, rec.Body.String())
	}

	// Sync with recent_txs stores metadata cleanly in finance_tx_index
	recentMs := time.Now().UnixMilli()
	syncBody, _ := json.Marshal(store.SyncRequest{
		RecentTxs: []store.FinanceTxRecord{
			{ID: "tx-1", DayKey: "2026-12-21", TxTime: recentMs, Type: "支出", AmountCents: 1800, Category: "餐饮·午餐", Merchant: "猪脚饭"},
		},
	})
	req = httptest.NewRequest(http.MethodPost, "/diary/sync", bytes.NewReader(syncBody))
	req.Header.Set("Authorization", "Bearer "+testToken)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("sync with recent_txs failed: %d %s", rec.Code, rec.Body.String())
	}
	txs, err := st.ListFinanceTxsInRange(context.Background(), "2026-12-21", "2026-12-21")
	if err != nil || len(txs) != 1 || txs[0].Category != "餐饮·午餐" {
		t.Fatalf("recent_txs not persisted: %+v err=%v", txs, err)
	}
}

package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/finance"
	"jiyibi-diary/internal/store"
)

func TestAsyncJobEndpointAndClientRequestBudget(t *testing.T) {
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer st.Close()

	// Slow mock LLM that sleeps longer than client budget
	slowLLM := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-time.After(5 * time.Second):
			_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"too late"}}]}`))
		case <-r.Context().Done():
		}
	}))
	defer slowLLM.Close()

	an := analyzer.New(st, "", slowLLM.URL, "deepseek-chat", loc)
	fin := finance.NewAgent(st, finance.Options{
		Provider: "deepseek",
		APIKey:   "dummy-key",
		BaseURL:  slowLLM.URL,
		Model:    "deepseek-chat",
		Timeout:  30 * time.Second,
	}, loc)
	srv := NewServer(st, an, "tok", loc, time.Sunday, 3, 0)
	srv.SetFinanceAgent(fin)
	h := srv.Handler()

	// 1. Short client budget via X-Request-Budget-Sec cancels slow upstream promptly
	start := time.Now()
	body, _ := json.Marshal(map[string]any{"question": "慢查询"})
	req := httptest.NewRequest(http.MethodPost, "/diary/finance/ask", bytes.NewReader(body))
	req.Header.Set("Authorization", "Bearer tok")
	req.Header.Set("X-Request-Budget-Sec", "1")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	elapsed := time.Since(start)
	if rec.Code == http.StatusOK || elapsed > 3*time.Second {
		t.Fatalf("expected fast cancellation under 1s budget, code=%d elapsed=%v body=%s", rec.Code, elapsed, rec.Body.String())
	}

	// 2. Async analyze returns 202 Accepted with job_id and idempotent duplicate returns created=false
	aBody, _ := json.Marshal(map[string]any{"period_end": "2026-12-19", "async": true, "idempotency_key": "idem-test-1"})
	req = httptest.NewRequest(http.MethodPost, "/diary/analyze", bytes.NewReader(aBody))
	req.Header.Set("Authorization", "Bearer tok")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusAccepted {
		t.Fatalf("expected 202 Accepted, got %d: %s", rec.Code, rec.Body.String())
	}
	var enq struct {
		OK      bool   `json:"ok"`
		JobID   string `json:"job_id"`
		Created bool   `json:"created"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &enq)
	if !enq.OK || enq.JobID == "" || !enq.Created {
		t.Fatalf("unexpected async response: %+v", enq)
	}

	// Duplicate idempotency_key returns same job_id with created=false
	req = httptest.NewRequest(http.MethodPost, "/analyze", bytes.NewReader(aBody))
	req.Header.Set("Authorization", "Bearer tok")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	var enq2 struct {
		JobID   string `json:"job_id"`
		Created bool   `json:"created"`
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &enq2)
	if enq2.JobID != enq.JobID || enq2.Created {
		t.Fatalf("expected idempotent job replay, got %+v vs %+v", enq2, enq)
	}

	// Poll GET /diary/jobs/{id}
	req = httptest.NewRequest(http.MethodGet, "/diary/jobs/"+enq.JobID, nil)
	req.Header.Set("Authorization", "Bearer tok")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 job status, got %d: %s", rec.Code, rec.Body.String())
	}
}

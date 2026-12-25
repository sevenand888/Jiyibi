package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
	"time"

	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/finance"
	"jiyibi-diary/internal/store"
)

func loadContract(t *testing.T, name string) []byte {
	t.Helper()
	p := filepath.Join("..", "..", "..", "..", "contracts", name)
	data, err := os.ReadFile(p)
	if err != nil {
		t.Fatalf("read contract %s (%s): %v", name, p, err)
	}
	return data
}

func TestSharedContractsDecodeAndValidate(t *testing.T) {
	// 1. v1 health fixture has no protocol_version/capabilities.
	var v1Health map[string]any
	if err := json.Unmarshal(loadContract(t, "v1_health_response.json"), &v1Health); err != nil {
		t.Fatalf("unmarshal v1_health_response: %v", err)
	}
	if v1Health["ok"] != true {
		t.Fatalf("expected ok=true in v1_health_response, got %+v", v1Health)
	}
	if _, hasProto := v1Health["protocol_version"]; hasProto {
		t.Fatalf("v1 health fixture must omit protocol_version")
	}

	// 2. v2 health fixture ignores unknown future capability flags.
	var v2Health struct {
		OK                 bool               `json:"ok"`
		ProtocolVersion    int                `json:"protocol_version"`
		ServerInstanceID   string             `json:"server_instance_id"`
		RecoveryGeneration int64              `json:"recovery_generation"`
		Capabilities       ServerCapabilities `json:"capabilities"`
		Limits             ServerLimits       `json:"limits"`
		Paging             ServerPaging       `json:"paging"`
	}
	if err := json.Unmarshal(loadContract(t, "v2_health_response.json"), &v2Health); err != nil {
		t.Fatalf("unmarshal v2_health_response: %v", err)
	}
	if !v2Health.OK || v2Health.ProtocolVersion != 2 || v2Health.ServerInstanceID == "" || v2Health.RecoveryGeneration != 1 {
		t.Fatalf("unexpected v2_health_response: %+v", v2Health)
	}
	if !v2Health.Capabilities.PurposeConsent || !v2Health.Capabilities.SyncPagination || !v2Health.Capabilities.ReportSeq {
		t.Fatalf("expected capabilities true in v2_health_response: %+v", v2Health.Capabilities)
	}
	if v2Health.Limits.MaxBodyBytes != maxBodyBytes || v2Health.Paging.MaxPageItems <= 0 {
		t.Fatalf("unexpected limits/paging: %+v %+v", v2Health.Limits, v2Health.Paging)
	}

	// 3. v1 sync request & response fixtures match store types.
	var v1Req store.SyncRequest
	if err := json.Unmarshal(loadContract(t, "v1_sync_request.json"), &v1Req); err != nil {
		t.Fatalf("unmarshal v1_sync_request: %v", err)
	}
	if len(v1Req.Entries) != 1 || len(v1Req.DailySpending) != 1 || len(v1Req.RecentTxs) != 1 {
		t.Fatalf("unexpected v1_sync_request counts: entries=%d spending=%d recent=%d", len(v1Req.Entries), len(v1Req.DailySpending), len(v1Req.RecentTxs))
	}
	if v1Req.DailySpending[0].ExpenseCents != 3500 || v1Req.RecentTxs[0].AmountCents != 3500 {
		t.Fatalf("expected integer cents 3500 in v1_sync_request")
	}

	var v1Resp store.SyncResponse
	if err := json.Unmarshal(loadContract(t, "v1_sync_response.json"), &v1Resp); err != nil {
		t.Fatalf("unmarshal v1_sync_response: %v", err)
	}
	if v1Resp.ServerCursor != 15 || len(v1Resp.AcceptedIDs) != 1 || len(v1Resp.Conflicts) != 1 {
		t.Fatalf("unexpected v1_sync_response: %+v", v1Resp)
	}
	if v1Resp.Conflicts[0].ServerEntry.DeletedAt == nil {
		t.Fatalf("expected soft delete deleted_at in conflict server_entry")
	}

	// 4. v2 sync request & response fixtures decode cleanly (omitted finance keys allowed).
	var v2Req store.SyncRequest
	if err := json.Unmarshal(loadContract(t, "v2_sync_request.json"), &v2Req); err != nil {
		t.Fatalf("unmarshal v2_sync_request: %v", err)
	}
	if v2Req.DailySpending != nil || v2Req.RecentTxs != nil {
		t.Fatalf("expected omitted finance keys to remain nil in v2_sync_request")
	}
	var v2Resp store.SyncResponse
	if err := json.Unmarshal(loadContract(t, "v2_sync_response.json"), &v2Resp); err != nil {
		t.Fatalf("unmarshal v2_sync_response: %v", err)
	}
	if v2Resp.ServerCursor != 15 || len(v2Resp.AcceptedIDs) != 1 {
		t.Fatalf("unexpected v2_sync_response: %+v", v2Resp)
	}

	// 5. v2 invalid fixture carries negative cursor and null accepted_ids (clients must reject).
	var invalid map[string]any
	if err := json.Unmarshal(loadContract(t, "v2_sync_invalid_missing_required.json"), &invalid); err != nil {
		t.Fatalf("unmarshal v2_sync_invalid_missing_required: %v", err)
	}
	if invalid["server_cursor"] != float64(-1) || invalid["accepted_ids"] != nil {
		t.Fatalf("unexpected invalid fixture contents: %+v", invalid)
	}

	// 6. v2 finance ask fixture matches finance.AskRequest.
	var askReq finance.AskRequest
	if err := json.Unmarshal(loadContract(t, "v2_finance_ask_request.json"), &askReq); err != nil {
		t.Fatalf("unmarshal v2_finance_ask_request: %v", err)
	}
	if askReq.LedgerSnapshot == nil || askReq.LedgerSnapshot.LedgerTimezone != "Asia/Shanghai" {
		t.Fatalf("unexpected finance ask snapshot: %+v", askReq.LedgerSnapshot)
	}
	if askReq.LedgerSnapshot.BudgetYuan != 3000.0 || len(askReq.LedgerSnapshot.Transactions) != 2 {
		t.Fatalf("unexpected finance ask budget/txs: %+v", askReq.LedgerSnapshot)
	}

	// 7. error_response fixture.
	var errResp struct {
		OK    bool   `json:"ok"`
		Error string `json:"error"`
	}
	if err := json.Unmarshal(loadContract(t, "error_response.json"), &errResp); err != nil {
		t.Fatalf("unmarshal error_response: %v", err)
	}
	if errResp.OK || errResp.Error == "" {
		t.Fatalf("unexpected error_response: %+v", errResp)
	}
}

func TestHealthCapabilitiesAndInstanceIdentity(t *testing.T) {
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	dbPath := filepath.Join(t.TempDir(), "diary.sqlite")
	st, err := store.Open(dbPath)
	if err != nil {
		t.Fatalf("open store: %v", err)
	}

	const testToken = "dummy-contract-token"
	an := analyzer.New(st, "", "https://api.deepseek.com", "deepseek-chat", loc)
	srv := NewServer(st, an, testToken, loc, time.Sunday, 3, 0)
	h := srv.Handler()

	// Both /diary/health and /health return identical v2 negotiation metadata and legacy aliases.
	var firstID string
	for _, path := range []string{"/diary/health", "/health"} {
		req := httptest.NewRequest(http.MethodGet, path, nil)
		req.Header.Set("Authorization", "Bearer "+testToken)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s expected 200, got %d: %s", path, rec.Code, rec.Body.String())
		}
		var body map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
			t.Fatalf("%s decode: %v", path, err)
		}
		if body["protocol_version"] != float64(2) {
			t.Fatalf("%s expected protocol_version=2, got %v", path, body["protocol_version"])
		}
		if body["recovery_generation"] != float64(1) {
			t.Fatalf("%s expected recovery_generation=1, got %v", path, body["recovery_generation"])
		}
		id, _ := body["server_instance_id"].(string)
		if id == "" {
			t.Fatalf("%s missing server_instance_id", path)
		}
		if firstID == "" {
			firstID = id
		} else if id != firstID {
			t.Fatalf("server_instance_id changed across alias requests: %q vs %q", firstID, id)
		}
		if body["deepseek_configured"] != false || body["version"] != ServerVersion {
			t.Fatalf("%s broke legacy fields: %+v", path, body)
		}
		caps, ok := body["capabilities"].(map[string]any)
		if !ok {
			t.Fatalf("%s missing capabilities object", path)
		}
		// Only implemented & enabled capabilities may be advertised as true.
		for _, key := range []string{"purpose_consent", "finance_window", "sync_pagination", "report_seq", "async_jobs", "request_budget"} {
			if _, exists := caps[key]; !exists {
				t.Fatalf("%s missing capability key %s", path, key)
			}
		}
	}

	// Reopening preserves instance ID and recovery generation; BumpRecoveryGeneration increments it.
	if err := st.Close(); err != nil {
		t.Fatalf("close store: %v", err)
	}
	st2, err := store.Open(dbPath)
	if err != nil {
		t.Fatalf("reopen store: %v", err)
	}
	defer st2.Close()
	id2, gen2, err := st2.InstanceIdentity(context.Background())
	if err != nil {
		t.Fatalf("instance identity: %v", err)
	}
	if id2 != firstID || gen2 != 1 {
		t.Fatalf("identity changed on reopen: (%q,%d) vs (%q,1)", id2, gen2, firstID)
	}
	nextGen, err := st2.BumpRecoveryGeneration(context.Background())
	if err != nil || nextGen != 2 {
		t.Fatalf("bump recovery generation: got (%d, %v)", nextGen, err)
	}
}

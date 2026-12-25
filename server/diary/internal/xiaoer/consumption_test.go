package xiaoer

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/store"
)

func TestIsMeNotTrustedAndSummaryQuarantined(t *testing.T) {
	rawSum := []byte(`{"title":"时段总结","summary":"同事和用户聊了午饭花了50元","cards":[{"title":"午餐","summary":"同事买了猪脚饭30元"}],"periods":[{"period":"12:00-13:00","summary":"聊天"}]}`)
	sumJSON, err := ExtractSummary(rawSum, ".json", "饭耳/记录/2026/12/21/饭耳总结.json", "2026-12-21")
	if err != nil {
		t.Fatalf("extract summary: %v", err)
	}
	var sumObj map[string]any
	if err := json.Unmarshal(sumJSON, &sumObj); err != nil {
		t.Fatalf("decode summary: %v", err)
	}
	if sumObj["is_me_trusted"] != false || sumObj["excluded_from_auto_use"] != true || sumObj["attribution_status"] != UnattributedStatus {
		t.Fatalf("summary must be quarantined as unattributed: %+v", sumObj)
	}
	if sumObj["allow_auto_diary"] != false || sumObj["allow_auto_context"] != false || sumObj["allow_auto_missed_expense"] != false {
		t.Fatalf("summary auto flags must all be false: %+v", sumObj)
	}

	rawConv := []byte(`{
		"day": {
			"conversations": [
				{
					"id": "c1",
					"title": "工位聊天",
					"summary": "讨论午饭",
					"start_time": "12:10",
					"segments": [
						{"speaker": "S1", "isMe": true, "text": "secret line 1"},
						{"speaker": "S2", "isMe": false, "text": "secret line 2"}
					]
				}
			]
		}
	}`)
	convJSON, err := ExtractConversations(rawConv, "饭耳/记录/2026/12/21/饭耳记录.json", "2026-12-21")
	if err != nil {
		t.Fatalf("extract conv: %v", err)
	}
	s := string(convJSON)
	if strings.Contains(s, "secret line") {
		t.Fatalf("verbatim leaked: %s", s)
	}
	if !strings.Contains(s, `"segment_count":2`) || !strings.Contains(s, `"is_me_trusted":false`) || !strings.Contains(s, `"has_uncalibrated_speaker_labels":true`) || !strings.Contains(s, `"is_multi_speaker":true`) {
		t.Fatalf("unexpected conversation attribution metadata: %s", s)
	}
}

func TestConsumptionScannerDisabledByDefault(t *testing.T) {
	ctx := context.Background()
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	now := time.Date(2026, 12, 24, 9, 0, 0, 0, loc)
	_ = st.UpsertFinanceTxs(ctx, []store.FinanceTxRecord{
		{
			ID: "tx-1", DayKey: "2026-12-24", TxTime: now.UnixMilli(),
			Type: "支出", AmountCents: 2800, Category: "餐饮·午餐", Merchant: "猪脚饭",
		},
	}, now.UnixMilli())
	_ = st.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
		DayKey: "2026-12-24", Kind: store.XiaoerCategoryFootprint, SourceKey: "足迹/2026/12/24/fp.json",
		Payload:   json.RawMessage(`{"places":[{"name":"国金中心","start":"08:30","end":"09:30"}]}`),
		UpdatedAt: now.UnixMilli(),
	})
	_ = st.UpsertOSSObjectIndex(ctx, store.OSSObjectIndex{
		ObjectKey: "饭耳/记录/2026/12/24/饭耳记录.json", DayKey: "2026-12-24", Category: store.XiaoerCategoryTranscript,
		ETag: "E1", SizeBytes: 256, Status: "indexed",
	})

	var ossRequests int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ossRequests++
		w.WriteHeader(http.StatusInternalServerError)
	}))
	defer srv.Close()

	cli, err := ossclient.New(ossclient.Options{
		Endpoint: srv.URL, Bucket: "example-imports",
		AccessKeyID: "DUMMYAK", AccessKeySecret: "DUMMYSK",
	})
	if err != nil {
		t.Fatalf("new ossclient: %v", err)
	}

	sc := NewConsumptionScanner(st, cli, loc)
	if sc.IsEnabled() {
		t.Fatalf("consumption scanner must be disabled by default by default")
	}
	res := sc.Run(ctx, now)
	if !res.OK || res.Status != "disabled" || res.ScannedFiles != 0 || res.ContextCandidates != 0 || res.MissedCandidates != 0 {
		t.Fatalf("unexpected disabled scan result: %+v", res)
	}
	if ossRequests != 0 {
		t.Fatalf("disabled scanner must not touch OSS, got %d requests", ossRequests)
	}
	cands, err := st.ListConsumptionCandidates(ctx, "all", 50)
	if err != nil || len(cands) != 0 {
		t.Fatalf("disabled scanner must not insert candidates: err=%v cands=%+v", err, cands)
	}
}

func TestConsumptionScannerStreamingAndStrictMissedExpenses(t *testing.T) {
	ctx := context.Background()
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	now := time.Date(2026, 12, 21, 22, 0, 0, 0, loc)
	txTime := time.Date(2026, 12, 21, 12, 15, 0, 0, loc).UnixMilli()
	_ = st.UpsertFinanceTxs(ctx, []store.FinanceTxRecord{
		{
			ID: "tx-lunch-1", DayKey: "2026-12-21", TxTime: txTime,
			Type: "支出", AmountCents: 2800, Category: "餐饮·午餐", Merchant: "猪脚饭", Note: "",
		},
	}, now.UnixMilli())

	// Seed a footprint asset overlapping 12:15 (verified device GPS)
	_ = st.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
		DayKey: "2026-12-21", Kind: store.XiaoerCategoryFootprint, SourceKey: "足迹/2026/12/21/fp.json",
		Payload:   json.RawMessage(`{"places":[{"name":"国金中心","start":"12:00","end":"13:00"}]}`),
		UpdatedAt: now.UnixMilli(),
	})

	// Seed a summary asset with a fake payment statement — MUST be ignored by ConsumptionScanner!
	_ = st.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
		DayKey: "2026-12-21", Kind: store.XiaoerCategorySummary, SourceKey: "饭耳/记录/2026/12/21/饭耳总结.json",
		Payload:   json.RawMessage(`{"summary":"我刚付了 999 元买电脑","periods":[{"summary":"花了 888 元"}]}`),
		UpdatedAt: now.UnixMilli(),
	})

	// Transcript file on mock OSS: contains isMe=true AND isMe=false statements, plus noisy/hypothetical lines
	recKey := "饭耳/记录/2026/12/21/饭耳记录.json"
	recBody := `{
		"day": {
			"conversations": [
				{
					"title": "聊天",
					"summary": "我刚付了 777 元（总结字段绝不扫）",
					"start_time": "12:18",
					"segments": [
						{"isMe": true, "start_time": "12:18", "text": "刚买了猪脚饭和卤蛋"},
						{"isMe": false, "start_time": "15:10", "text": "我刚付了 35.5 元买猫粮"},
						{"isMe": true, "start_time": "12:15", "text": "刚付了 28 元午饭"},
						{"isMe": true, "start_time": "16:00", "text": "如果明天买了 200 元耳机怎么办？"},
						{"isMe": false, "start_time": "16:10", "text": "同事说他付了 120 元打车"}
					]
				}
			]
		}
	}`
	sumKey := "饭耳/记录/2026/12/21/饭耳总结.json"

	_ = st.UpsertOSSObjectIndex(ctx, store.OSSObjectIndex{
		ObjectKey: recKey, DayKey: "2026-12-21", Category: store.XiaoerCategoryTranscript,
		ETag: "E1", SizeBytes: int64(len(recBody)), Status: "indexed",
	})
	_ = st.UpsertOSSObjectIndex(ctx, store.OSSObjectIndex{
		ObjectKey: sumKey, DayKey: "2026-12-21", Category: store.XiaoerCategorySummary,
		ETag: "E2", SizeBytes: 120, Status: "indexed",
	})

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		key := strings.TrimPrefix(r.URL.Path, "/"+"example-imports"+"/")
		if key == recKey {
			_, _ = w.Write([]byte(recBody))
			return
		}
		if key == sumKey {
			t.Errorf("summary file MUST NOT be scanned for consumption candidates!")
			w.WriteHeader(http.StatusNotFound)
			return
		}
		w.WriteHeader(http.StatusNotFound)
	}))
	defer srv.Close()

	cli, err := ossclient.New(ossclient.Options{
		Endpoint: srv.URL, Bucket: "example-imports",
		AccessKeyID: "DUMMYAK", AccessKeySecret: "DUMMYSK",
	})
	if err != nil {
		t.Fatalf("new ossclient: %v", err)
	}

	sc := NewConsumptionScanner(st, cli, loc)
	sc.SetEnabled(true) // Verify preserved/recoverable scanner behavior when explicitly enabled.
	res := sc.Run(ctx, now)
	if !res.OK || res.Status != "ok" {
		t.Fatalf("scan failed: %+v", res)
	}

	cands, err := st.ListConsumptionCandidates(ctx, store.CandidateStatusPending, 50)
	if err != nil {
		t.Fatalf("list candidates: %v", err)
	}

	var gotFootprintCtx, gotTxCtx, gotCatFoodMissed int
	for _, c := range cands {
		if c.SuggestedAmountCents != nil && (*c.SuggestedAmountCents == 99900 || *c.SuggestedAmountCents == 88800 || *c.SuggestedAmountCents == 77700) {
			t.Fatalf("summary text leaked into missed-expense candidates: %+v", c)
		}
		if c.SuggestedAmountCents != nil && (*c.SuggestedAmountCents == 2800 || *c.SuggestedAmountCents == 20000 || *c.SuggestedAmountCents == 12000) {
			t.Fatalf("unexpected false-positive missed-expense candidate: %+v", c)
		}
		switch c.Kind {
		case store.CandidateKindContextNote:
			if c.SourceType == store.SourceTypeFootprint && c.AttributionVerified && strings.Contains(c.SuggestedNote, "国金中心") {
				gotFootprintCtx++
			}
			if c.SourceType == store.SourceTypeXiaoerTranscriptUnattributed && !c.AttributionVerified && strings.Contains(c.AttributionWarning, "声纹未校准") {
				gotTxCtx++
			}
		case store.CandidateKindMissedExpense:
			if c.SuggestedAmountCents != nil && *c.SuggestedAmountCents == 3550 && c.SuggestedCategory == "宠物" {
				if c.AttributionVerified || !strings.Contains(c.AttributionWarning, "isMe") {
					t.Fatalf("missed expense must carry unattributed warning: %+v", c)
				}
				// Proves isMe=false was NOT filtered out by speaker label!
				gotCatFoodMissed++
			}
		}
	}
	if gotFootprintCtx != 1 || gotTxCtx < 1 || gotCatFoodMissed != 1 {
		t.Fatalf("expected footprint=1 txCtx>=1 catFoodMissed=1, got %d/%d/%d; all=%+v",
			gotFootprintCtx, gotTxCtx, gotCatFoodMissed, cands)
	}

	// Dismiss the missed expense and re-run scanner: must NOT resurrect dismissed candidate!
	for _, c := range cands {
		if c.Kind == store.CandidateKindMissedExpense {
			if ok, err := st.ResolveConsumptionCandidate(ctx, c.ID, "dismiss", now.UnixMilli()); err != nil || !ok {
				t.Fatalf("resolve dismiss failed: ok=%v err=%v", ok, err)
			}
		}
	}
	res2 := sc.Run(ctx, now.Add(time.Minute))
	if res2.MissedCandidates != 0 {
		t.Fatalf("dismissed missed expense must not reappear on rescan: %+v", res2)
	}
}

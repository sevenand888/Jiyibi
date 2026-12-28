package finance

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/store"
)

func openTestStore(t *testing.T) *store.Store {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func TestQueryDiaryEntriesAndDigests(t *testing.T) {
	ctx := context.Background()
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st := openTestStore(t)

	_, err := st.Sync(ctx, store.SyncRequest{
		Entries: []store.DiaryEntry{
			{
				ID: "11111111-1111-4111-8111-111111111111", DayKey: "2026-12-20",
				CreatedAt: 1766200000000, UpdatedAt: 1766200000000,
				Text: "和朋友去爬山，晚饭吃了火锅", RawText: "和朋友去爬山，晚饭吃了火锅",
				Source: "text", Mood: []string{"开心"}, Topics: []string{"户外"}, People: []string{"阿明"},
				Revision: 1,
			},
			{
				ID: "22222222-2222-4222-8222-222222222222", DayKey: "2026-12-27",
				CreatedAt: 1766800000000, UpdatedAt: 1766800000000,
				Text: "写完周报早点睡", RawText: "写完周报早点睡",
				Source: "text", Revision: 1,
			},
		},
		Digests: []store.DailyDigest{
			{
				LogicalDate: "2026-12-27", Text: "整理稿：效率不错，十一点前睡觉。",
				SourceFingerprint: "fp1", UpdatedAt: 1766800000000, Revision: 1,
			},
		},
	}, 1766800000000)
	if err != nil {
		t.Fatalf("seed sync: %v", err)
	}

	exec := financeToolExecutor{
		store: st,
		loc:   loc,
		now:   time.Date(2026, 12, 28, 12, 0, 0, 0, loc),
	}

	// Default range returns both entries and digests.
	got := result(t, exec.queryDiary(ctx, `{}`))
	if got["source"] != "diary" || got["total_entries"] != float64(2) || got["total_digests"] != float64(1) {
		t.Fatalf("unexpected default query_diary: %v", got)
	}

	// Keyword searches across people/topics/text/digest.
	raw := exec.queryDiary(ctx, `{"keyword":"阿明"}`)
	if !strings.Contains(raw, "爬山") || strings.Contains(raw, "周报") {
		t.Fatalf("keyword filter failed: %s", raw)
	}

	// Date range > 180 days rejected.
	bad := result(t, exec.queryDiary(ctx, `{"start_day":"2026-01-01","end_day":"2026-12-31"}`))
	if bad["status"] != "unavailable" {
		t.Fatalf("expected >180d range rejected, got %v", bad)
	}

	// Nil store returns unavailable cleanly.
	nilExec := financeToolExecutor{}
	if res := result(t, nilExec.queryDiary(ctx, `{}`)); res["status"] != "unavailable" {
		t.Fatalf("expected nil store unavailable, got %v", res)
	}
}

func TestQueryAnalysisReports(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)

	_ = st.SaveReport(ctx, store.AnalysisReport{
		ID: "week-1", PeriodStart: "2026-12-13", PeriodEnd: "2026-12-19",
		Title: "这一周（12月13日–12月19日）", BodyMarkdown: "## 健康与足迹\n睡得一般", CreatedAt: 100,
	})
	_ = st.SaveReport(ctx, store.AnalysisReport{
		ID: "week-2", PeriodStart: "2026-12-20", PeriodEnd: "2026-12-26",
		Title: "这一周（12月20日–12月26日）", BodyMarkdown: "## 上班干了啥\n修完睡眠解析", CreatedAt: 200,
	})

	exec := financeToolExecutor{store: st}

	// Overlap filter.
	raw := exec.queryAnalysisReports(ctx, `{"start_day":"2026-12-21","end_day":"2026-12-25"}`)
	if !strings.Contains(raw, "week-2") || strings.Contains(raw, "week-1") {
		t.Fatalf("expected only week-2 overlap: %s", raw)
	}

	// Keyword filter.
	raw = exec.queryAnalysisReports(ctx, `{"keyword":"睡眠解析"}`)
	if !strings.Contains(raw, "week-2") || strings.Contains(raw, "week-1") {
		t.Fatalf("expected keyword match week-2: %s", raw)
	}

	// Limit truncation.
	got := result(t, exec.queryAnalysisReports(ctx, `{"limit":1}`))
	if got["total_matched"] != float64(2) || got["returned_count"] != float64(1) || got["truncated"] != true {
		t.Fatalf("unexpected truncation metadata: %v", got)
	}
}

func TestQueryWorkCardsExcludesDismissedAndNotesIRecorderBoundary(t *testing.T) {
	ctx := context.Background()
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st := openTestStore(t)

	_ = st.ReplaceWorkCardsForDay(ctx, "2026-12-27", []store.WorkSessionCard{
		{
			ID: "wc-1", DayKey: "2026-12-27", Ordinal: 0,
			StartAt: 1000, EndAt: 2000, MainApps: []string{"Xcode", "Terminal"},
			EventCount: 50, TypeCount: 40, PasteCount: 10,
			Summary: "开发问一问只读工具", SummaryStatus: store.WorkSummaryDone,
			Status: store.WorkCardStatusConfirmed,
		},
		{
			ID: "wc-2", DayKey: "2026-12-27", Ordinal: 1,
			StartAt: 3000, EndAt: 4000, MainApps: []string{"Safari"},
			Summary: "DISMISSED_CARD_HIDDEN", SummaryStatus: store.WorkSummaryDone,
			Status: store.WorkCardStatusDismissed,
		},
	}, 5000)

	exec := financeToolExecutor{
		store: st,
		loc:   loc,
		now:   time.Date(2026, 12, 28, 12, 0, 0, 0, loc),
	}

	raw := exec.queryWorkCards(ctx, `{"keyword":"Xcode"}`)
	if !strings.Contains(raw, "wc-1") || strings.Contains(raw, "DISMISSED_CARD_HIDDEN") {
		t.Fatalf("unexpected work cards output: %s", raw)
	}
	if !strings.Contains(raw, "原始打字不落库") || !strings.Contains(raw, "粘贴内容不默认本人观点") {
		t.Fatalf("expected iRecorder boundary note in output: %s", raw)
	}
}

func TestQueryHealthFootprintWhitelistsKindsStrictly(t *testing.T) {
	ctx := context.Background()
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	st := openTestStore(t)

	assets := []store.XiaoerDailyAsset{
		{DayKey: "2026-12-27", Kind: store.XiaoerCategoryHealth, SourceKey: "健康/2026/12/27/h.json", Payload: []byte(`{"sleep":{"total_minutes":455}}`)},
		{DayKey: "2026-12-27", Kind: store.XiaoerCategoryFootprint, SourceKey: "足迹/2026/12/27/f.json", Payload: []byte(`{"distance_km":4.2}`)},
		{DayKey: "2026-12-27", Kind: store.XiaoerCategoryManifest, SourceKey: "清单/2026/12/27/m.json", Payload: []byte(`{"recording_count":3}`)},
		{DayKey: "2026-12-27", Kind: store.XiaoerCategorySummary, SourceKey: "饭耳/记录/2026/12/27/饭耳总结.json", Payload: []byte(`{"summary":"BLOCKED_SUMMARY"}`)},
		{DayKey: "2026-12-27", Kind: "conversations", SourceKey: "饭耳/记录/2026/12/27/饭耳记录.json", Payload: []byte(`{"text":"BLOCKED_CONVERSATION"}`)},
		{DayKey: "2026-12-27", Kind: store.XiaoerCategoryTranscript, SourceKey: "饭耳/记录/2026/12/27/t.txt", Payload: []byte(`{"text":"BLOCKED_TRANSCRIPT"}`)},
		{DayKey: "2026-12-27", Kind: store.XiaoerCategoryOther, SourceKey: "other/2026/12/27/o.json", Payload: []byte(`{"text":"BLOCKED_OTHER"}`)},
	}
	for _, a := range assets {
		if err := st.UpsertXiaoerDailyAsset(ctx, a); err != nil {
			t.Fatalf("seed asset %s: %v", a.Kind, err)
		}
	}

	exec := financeToolExecutor{
		store: st,
		loc:   loc,
		now:   time.Date(2026, 12, 28, 12, 0, 0, 0, loc),
	}

	raw := exec.queryHealthFootprint(ctx, `{}`)
	for _, mustHave := range []string{"455", "4.2", "recording_count"} {
		if !strings.Contains(raw, mustHave) {
			t.Fatalf("expected allowed asset value %q in output: %s", mustHave, raw)
		}
	}
	for _, mustNotHave := range []string{"BLOCKED_SUMMARY", "BLOCKED_CONVERSATION", "BLOCKED_TRANSCRIPT", "BLOCKED_OTHER"} {
		if strings.Contains(raw, mustNotHave) {
			t.Fatalf("blocked asset leaked: %s in %s", mustNotHave, raw)
		}
	}

	// Explicit kind requests for blocked kinds must be rejected.
	for _, badKind := range []string{"summary", "conversations", "transcript", "other"} {
		got := result(t, exec.queryHealthFootprint(ctx, `{"kind":"`+badKind+`"}`))
		if got["status"] != "unavailable" {
			t.Fatalf("expected kind=%s rejected, got %v", badKind, got)
		}
	}

	// Explicit kind=health returns only health.
	rawHealth := exec.queryHealthFootprint(ctx, `{"kind":"health"}`)
	if !strings.Contains(rawHealth, "455") || strings.Contains(rawHealth, "4.2") {
		t.Fatalf("expected only health asset: %s", rawHealth)
	}
}

func TestOSSKeyFilterBlocksXiaoerTranscriptsAndIRecorderBeforeRead(t *testing.T) {
	// Direct helper checks.
	for _, allowed := range []string{
		"健康/2026/12/27/health.json",
		"足迹/2026/12/27/footprint.json",
		"清单/2026/12/27/manifest.json",
		"xiaoer/health/2026-12-27.json",
		"饭耳/记录/2026/12/27/健康汇总.json",
	} {
		if !isAllowedFinanceOSSKey(allowed) {
			t.Fatalf("expected allowed OSS key: %s", allowed)
		}
	}
	for _, blocked := range []string{
		"饭耳/记录/2026/12/27/饭耳总结.json",
		"饭耳/记录/2026/12/27/饭耳记录.json",
		"xiaoer/summary/2026-12-27.json",
		"xiaoer/conversations/2026-12-27.json",
		"xiaoer/transcript/2026-12-27.txt",
		"xiaoer/health/2026-12-27-summary.json",
		"iRecorder/2026/12/27/events.jsonl",
		"饭耳/2026/12/27/转写.txt",
		"xiaoer/2026/12/27/对话.json",
	} {
		if isAllowedFinanceOSSKey(blocked) {
			t.Fatalf("expected blocked OSS key: %s", blocked)
		}
	}

	// End-to-end OSSViewer + keyFilter check: blocked keys never hit OSS server!
	var readHits atomic.Int32
	var listXML = `<?xml version="1.0" encoding="UTF-8"?>
<ListBucketResult>
  <Name>example-diary-bucket</Name>
  <IsTruncated>false</IsTruncated>
  <Contents><Key>健康/2026/12/27/health.json</Key><Size>22</Size></Contents>
  <Contents><Key>饭耳/记录/2026/12/27/饭耳总结.json</Key><Size>30</Size></Contents>
  <Contents><Key>iRecorder/2026/12/27/events.jsonl</Key><Size>30</Size></Contents>
</ListBucketResult>`

	mockOSS := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/example-diary-bucket/" {
			w.Header().Set("Content-Type", "application/xml")
			_, _ = w.Write([]byte(listXML))
			return
		}
		path := r.URL.Path
		if strings.Contains(path, "%E6%80%BB%E7%BB%93") || strings.Contains(path, "iRecorder") || strings.Contains(path, "总结") {
			readHits.Add(1)
			t.Errorf("blocked OSS object was requested over HTTP: %s", r.URL.String())
			w.WriteHeader(http.StatusForbidden)
			return
		}
		body := `{"sleep_minutes": 440}`
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Content-Length", fmt.Sprintf("%d", len(body)))
		if r.Header.Get("Range") != "" {
			w.Header().Set("Content-Range", fmt.Sprintf("bytes 0-%d/%d", len(body)-1, len(body)))
			w.WriteHeader(http.StatusPartialContent)
		}
		_, _ = w.Write([]byte(body))
	}))
	defer mockOSS.Close()

	cli, err := ossclient.New(ossclient.Options{
		Endpoint:        mockOSS.URL,
		Bucket:          "example-diary-bucket",
		AccessKeyID:     "TESTAK",
		AccessKeySecret: "TESTSK",
	})
	if err != nil {
		t.Fatalf("new oss client: %v", err)
	}
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	viewer := analyzer.NewOSSViewer(cli, loc, 1<<20).WithKeyFilter(isAllowedFinanceOSSKey)
	exec := financeToolExecutor{viewer: viewer, loc: loc}

	// list_oss hides blocked objects.
	listOut, _ := exec.execute(context.Background(), "list_oss", `{}`)
	if !strings.Contains(listOut, "health.json") {
		t.Fatalf("expected health.json in list_oss: %s", listOut)
	}
	if strings.Contains(listOut, "饭耳总结") || strings.Contains(listOut, "iRecorder") {
		t.Fatalf("blocked objects appeared in list_oss: %s", listOut)
	}

	// read_oss and extract_json block before HTTP call.
	for _, call := range []struct{ tool, args string }{
		{"read_oss", `{"key":"饭耳/记录/2026/12/27/饭耳总结.json"}`},
		{"extract_json", `{"key":"iRecorder/2026/12/27/events.jsonl","path":"items[0]"}`},
		{"search_oss", `{"prefix":"iRecorder/","keyword":"foo"}`},
		{"search_oss", `{"prefix":"summary/","keyword":"foo"}`},
	} {
		out, _ := exec.execute(context.Background(), call.tool, call.args)
		if !strings.Contains(out, "blocked") {
			t.Fatalf("expected %s %s blocked, got %s", call.tool, call.args, out)
		}
	}

	// search_oss on empty prefix skips blocked files without requesting them over HTTP.
	searchOut, _ := exec.execute(context.Background(), "search_oss", `{"prefix":"","keyword":"440"}`)
	if !strings.Contains(searchOut, "health.json") {
		t.Fatalf("expected health.json hit in search_oss: %s", searchOut)
	}
	if readHits.Load() != 0 {
		t.Fatalf("expected 0 HTTP hits to blocked objects, got %d", readHits.Load())
	}

	// read_oss on health.json succeeds!
	readOut, _ := exec.execute(context.Background(), "read_oss", `{"key":"健康/2026/12/27/health.json"}`)
	if !strings.Contains(readOut, "440") {
		t.Fatalf("expected health.json content, got %s", readOut)
	}
}

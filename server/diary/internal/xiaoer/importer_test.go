package xiaoer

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

	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/store"
)

func TestClassifyAndExtractDropsVerbatim(t *testing.T) {
	cases := map[string]string{
		"饭耳/记录/2026/12/21/饭耳总结.json": store.XiaoerCategorySummary,
		"饭耳/记录/2026/12/21/饭耳总结.md":   store.XiaoerCategorySummary,
		"饭耳/记录/2026/12/21/饭耳记录.json": store.XiaoerCategoryTranscript,
		"饭耳/记录/2026/12/21/饭耳记录.md":   store.XiaoerCategoryTranscript,
		"饭耳/记录/2026/12/21/录音清单.json": store.XiaoerCategoryManifest,
		"饭耳/记录/2026/12/21/健康汇总.json": store.XiaoerCategoryHealth,
		"footprint/2026-12-21.json":  store.XiaoerCategoryFootprint,
	}
	for k, want := range cases {
		if got := ClassifyObject(k); got != want {
			t.Fatalf("ClassifyObject(%q) = %q, want %q", k, got, want)
		}
	}
	if d := DetectDayKey("饭耳/记录/2026/12/21/饭耳总结.json", time.Time{}, time.UTC); d != "2026-12-21" {
		t.Fatalf("unexpected day key: %q", d)
	}

	rawRec := []byte(`{
		"day": {
			"conversations": [
				{
					"id": "c1",
					"title": "午间复盘",
					"summary": "讨论周分析接入千问",
					"start_time": "12:10",
					"end_time": "12:25",
					"segments": [{"speaker":"A","text":"VERBATIM_SECRET_LINE_SHOULD_NOT_BE_STORED"}]
				}
			]
		}
	}`)
	extracted, err := ExtractConversations(rawRec, "饭耳/记录/2026/12/21/饭耳记录.json", "2026-12-21")
	if err != nil {
		t.Fatalf("extract conversations: %v", err)
	}
	s := string(extracted)
	if strings.Contains(s, "VERBATIM_SECRET_LINE_SHOULD_NOT_BE_STORED") {
		t.Fatalf("verbatim transcript leaked into extracted index: %s", s)
	}
	if !strings.Contains(s, `"title":"午间复盘"`) || !strings.Contains(s, `"segment_count":1`) {
		t.Fatalf("missing expected metadata in %s", s)
	}

	rawFP := []byte(`{
		"distance_km": 6.4,
		"places": [{"name":"咖啡馆","start":"14:00","end":"15:30"}],
		"points": [{"lat":31.2,"lng":121.4},{"lat":31.3,"lng":121.5}]
	}`)
	fp, err := ExtractFootprintSummary(rawFP, ".json", "足迹/2026/12/21/footprint.json", "2026-12-21")
	if err != nil {
		t.Fatalf("extract footprint: %v", err)
	}
	fps := string(fp)
	if strings.Contains(fps, "121.4") || !strings.Contains(fps, `"points_count":2`) || !strings.Contains(fps, `"咖啡馆"`) {
		t.Fatalf("unexpected footprint summary: %s", fps)
	}
}

func TestImporterIncrementalDedupAndNoDiaryPollution(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	defer st.Close()

	files := map[string]struct {
		etag string
		body string
	}{
		"饭耳/记录/2026/12/21/饭耳总结.json": {
			etag: "E1",
			body: `{"title":"周一日记总结","cards":[{"title":"工作","summary":"重构服务"}],"periods":[{"period":"上午","summary":"写代码"}]}`,
		},
		"饭耳/记录/2026/12/21/饭耳记录.json": {
			etag: "E2",
			body: `{"day":{"conversations":[{"title":"晨会","summary":"对进度","start":"09:30","segments":[{"text":"RAW_TRANSCRIPT_DO_NOT_SAVE"}]}]}}`,
		},
		"饭耳/记录/2026/12/21/饭耳记录.md": {
			etag: "E3",
			body: "# 原始逐句转写\n不要拉进 SQLite 正文",
		},
		"饭耳/记录/2026/12/21/录音清单.json": {
			etag: "E4",
			body: `{"recordings":[{"id":"r1","name":"morning.m4a","duration_sec":120}]}`,
		},
		"饭耳/记录/2026/12/21/饭耳总结.md": {
			etag: "E5",
			body: "# 总结\n已有 json 时不重复存 md 预览",
		},
		"饭耳/记录/2026/12/21/clip.m4a": {
			etag: "E6",
			body: "binary-audio",
		},
	}

	var downloads atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/"+"example-imports"+"/" {
			var b strings.Builder
			b.WriteString(`<?xml version="1.0"?><ListBucketResult><IsTruncated>false</IsTruncated>`)
			for k, f := range files {
				b.WriteString("<Contents><Key>" + k + "</Key><LastModified>2026-12-21T06:00:00.000Z</LastModified><ETag>\"" + f.etag + "\"</ETag><Size>")
				b.WriteString(jsonNumber(len(f.body)))
				b.WriteString("</Size></Contents>")
			}
			b.WriteString(`</ListBucketResult>`)
			w.Header().Set("Content-Type", "application/xml")
			_, _ = w.Write([]byte(b.String()))
			return
		}
		key := strings.TrimPrefix(r.URL.Path, "/"+"example-imports"+"/")
		f, ok := files[key]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		downloads.Add(1)
		w.Header().Set("ETag", `"`+f.etag+`"`)
		_, _ = w.Write([]byte(f.body))
	}))
	defer srv.Close()

	cli, err := ossclient.New(ossclient.Options{
		Endpoint:        srv.URL,
		Bucket:          "example-imports",
		AccessKeyID:     "DUMMYAK",
		AccessKeySecret: "DUMMYSK",
	})
	if err != nil {
		t.Fatalf("new ossclient: %v", err)
	}

	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	imp := NewImporter(st, cli, loc)
	now := time.Date(2026, 12, 22, 2, 30, 0, 0, loc)

	res1 := imp.Run(ctx, now, false)
	if !res1.OK || res1.Status != "ok" || res1.ImportedCount != 5 {
		t.Fatalf("unexpected first import: %+v", res1)
	}
	// Only 3 files downloaded: 总结.json, 记录.json, 录音清单.json (md transcript, md summary when json exists, and m4a skipped!)
	if got := downloads.Load(); got != 3 {
		t.Fatalf("expected 3 downloads on first run, got %d", got)
	}

	// Verify diary_entries untouched
	entries, err := st.ListEntriesInRange(ctx, "2026-01-01", "2027-01-01")
	if err != nil || len(entries) != 0 {
		t.Fatalf("xiaoer import must NOT pollute diary_entries, got %d entries err=%v", len(entries), err)
	}

	// Verify assets omit verbatim text
	assets, err := st.ListXiaoerAssetsInRange(ctx, "2026-12-21", "2026-12-21")
	if err != nil || len(assets) != 3 {
		t.Fatalf("expected 3 daily assets, got %d err=%v", len(assets), err)
	}
	for _, a := range assets {
		if strings.Contains(string(a.Payload), "RAW_TRANSCRIPT_DO_NOT_SAVE") {
			t.Fatalf("raw transcript leaked into asset %s", a.SourceKey)
		}
	}

	// Second run with unchanged ETags must download 0 files!
	downloads.Store(0)
	res2 := imp.Run(ctx, now.Add(time.Hour), false)
	if !res2.OK || res2.SkippedUnchanged != 5 || res2.ImportedCount != 0 || downloads.Load() != 0 {
		t.Fatalf("expected incremental skip on second run: %+v downloads=%d", res2, downloads.Load())
	}

	// Verify status reflects health/footprint still absent
	stInfo, err := st.XiaoerStatusStats(ctx)
	if err != nil {
		t.Fatalf("status stats: %v", err)
	}
	if stInfo.HealthDetected || stInfo.FootprintDetected || stInfo.IndexedFilesCount != 5 {
		t.Fatalf("unexpected status info: %+v", stInfo)
	}
}

func jsonNumber(n int) string {
	b, _ := json.Marshal(n)
	return string(b)
}

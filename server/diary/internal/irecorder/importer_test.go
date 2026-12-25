package irecorder

import (
	"context"
	"fmt"
	"io"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/store"
)

type fakeOSS struct {
	objects   map[string]string // key -> content
	etags     map[string]string
	reads     int
	truncated bool
}

func newFakeOSS() *fakeOSS {
	return &fakeOSS{objects: map[string]string{}, etags: map[string]string{}}
}

func (f *fakeOSS) put(key, content string) {
	f.objects[key] = content
	f.etags[key] = fmt.Sprintf("etag-%d", len(content))
}

func (f *fakeOSS) Prefix() string         { return "" }
func (f *fakeOSS) Redact(s string) string { return s }
func (f *fakeOSS) List(ctx context.Context, opts ossclient.ListOptions) (ossclient.ListResult, error) {
	res := ossclient.ListResult{Prefix: opts.Prefix, Truncated: f.truncated}
	for key, content := range f.objects {
		if !strings.HasPrefix(key, opts.Prefix) {
			continue
		}
		res.Objects = append(res.Objects, ossclient.ObjectMeta{
			Key: key, Size: int64(len(content)), ETag: f.etags[key], Readable: true,
			LastModified: time.Date(2026, 12, 22, 20, 0, 0, 0, time.UTC),
		})
	}
	return res, nil
}

func (f *fakeOSS) OpenStream(ctx context.Context, key string, maxBytes int64) (ossclient.StreamResult, error) {
	content, ok := f.objects[key]
	if !ok {
		return ossclient.StreamResult{}, fmt.Errorf("not found: %s", key)
	}
	f.reads++
	return ossclient.StreamResult{
		Key: key, Body: io.NopCloser(strings.NewReader(content)),
		TotalSize: int64(len(content)), ETag: f.etags[key],
	}, nil
}

type fakeSummarizer struct {
	configured bool
	captured   []SegmentInput
	calls      int
	err        error
}

func (f *fakeSummarizer) Configured() bool { return f.configured }
func (f *fakeSummarizer) Summarize(ctx context.Context, dayKey string, segments []SegmentInput) (map[int]string, error) {
	f.calls++
	f.captured = append(f.captured, segments...)
	if f.err != nil {
		return nil, f.err
	}
	out := make(map[int]string)
	for _, seg := range segments {
		out[seg.Ordinal] = fmt.Sprintf("时段%d在处理工作", seg.Ordinal)
	}
	return out, nil
}

func line(id, at, typ, app, text string) string {
	return fmt.Sprintf(`{"event_id":%q,"captured_at":%q,"event_type":%q,"app":%q,"text":%q,"device_id":"dev1"}`,
		id, at, typ, app, text)
}

func setup(t *testing.T) (*store.Store, *fakeOSS, *fakeSummarizer, *Importer) {
	t.Helper()
	st, err := store.Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open store: %v", err)
	}
	t.Cleanup(func() { st.Close() })
	oss := newFakeOSS()
	sum := &fakeSummarizer{configured: true}
	loc := time.FixedZone("Asia/Shanghai", 8*3600)
	return st, oss, sum, NewImporter(st, oss, sum, loc)
}

func TestImportSegmentsDedupAndRedaction(t *testing.T) {
	st, oss, sum, im := setup(t)
	// Two segments (gap > 30m), a duplicate event_id, an invalid line,
	// and a fake secret that must never reach the summarizer or the DB.
	day1 := strings.Join([]string{
		line("e1", "2026-12-22T09:42:00+08:00", "type", "ChatGPT", "帮我看 GitLab runner 为什么失败"),
		line("e2", "2026-12-22T09:50:00+08:00", "paste", "Edge", "报错日志 password=FakeSecretValue123 请排查"),
		line("e2", "2026-12-22T09:50:00+08:00", "paste", "Edge", "重复行"),
		"not json",
		line("e3", "2026-12-22T13:05:00+08:00", "type", "企业微信", "下午开会确认排期"),
		line("e4", "2026-12-22T13:20:00+08:00", "type", "Excel", "整理报表数字"),
	}, "\n")
	oss.put("iRecorder/dev1/2026/12/22/a.jsonl", day1)
	// Same event_id reappearing under another day is a cross-day duplicate.
	oss.put("iRecorder/dev1/2026/12/21/b.jsonl", strings.Join([]string{
		line("e0", "2026-12-21T17:09:00+08:00", "type", "Chrome", "傍晚装好记录工具"),
	}, "\n"))

	now := time.Date(2026, 12, 23, 2, 30, 0, 0, time.FixedZone("Asia/Shanghai", 8*3600))
	res := im.Run(context.Background(), now, false)
	if !res.OK || res.Status != "ok" {
		t.Fatalf("run failed: %+v", res)
	}
	if res.DaysProcessed != 2 || res.EventsImported != 5 || res.EventsDuplicate != 1 || res.EventsInvalid != 1 {
		t.Fatalf("unexpected counts: %+v", res)
	}
	if res.CardsWritten != 3 { // 12/21 one segment + 12/22 two segments
		t.Fatalf("cards = %d, want 3 (%+v)", res.CardsWritten, res.Days)
	}

	// Fake secret must not appear in anything sent to the summarizer.
	for _, seg := range sum.captured {
		for _, l := range seg.Lines {
			if strings.Contains(l, "FakeSecretValue123") {
				t.Fatalf("secret reached summarizer input: %q", l)
			}
		}
	}
	// Paste lines stay labelled as pasted.
	foundPaste := false
	for _, seg := range sum.captured {
		for _, l := range seg.Lines {
			if strings.Contains(l, "[粘贴]") {
				foundPaste = true
			}
		}
	}
	if !foundPaste {
		t.Fatal("paste events were not labelled [粘贴]")
	}

	cards, err := st.ListWorkCards(context.Background(), "all", "2026-12-22", 10)
	if err != nil {
		t.Fatalf("list cards: %v", err)
	}
	if len(cards) != 2 {
		t.Fatalf("12/22 cards = %d, want 2", len(cards))
	}
	if cards[0].EventCount != 2 || cards[0].TypeCount != 1 || cards[0].PasteCount != 1 {
		t.Fatalf("first segment counts wrong: %+v", cards[0])
	}
	if cards[0].SummaryStatus != store.WorkSummaryDone || cards[0].Summary == "" {
		t.Fatalf("summary missing: %+v", cards[0])
	}
	if strings.Contains(cards[0].Summary, "FakeSecretValue123") {
		t.Fatal("secret stored in card summary")
	}

	// Second run: everything unchanged, nothing downloaded, all skipped.
	readsBefore := oss.reads
	res2 := im.Run(context.Background(), now.Add(24*time.Hour), false)
	if res2.DaysSkippedUnchanged != 2 || res2.DaysProcessed != 0 || res2.EventsSkippedUnchanged != 5 {
		t.Fatalf("second run should skip all days: %+v", res2)
	}
	if oss.reads != readsBefore {
		t.Fatalf("second run downloaded objects again: reads %d -> %d", readsBefore, oss.reads)
	}
	if sum.calls != 2 {
		t.Fatalf("summarizer calls = %d, want 2 (one per day, first run only)", sum.calls)
	}
}

func TestImportSummaryRetryAndStatusPreserved(t *testing.T) {
	st, oss, sum, im := setup(t)
	oss.put("iRecorder/dev1/2026/12/22/a.jsonl",
		line("e1", "2026-12-22T09:42:00+08:00", "type", "ChatGPT", "排查流水线"))
	sum.err = fmt.Errorf("qwen unavailable")
	now := time.Date(2026, 12, 23, 2, 30, 0, 0, time.UTC)

	res := im.Run(context.Background(), now, false)
	if res.SummaryPendingDays != 1 || res.CardsWritten != 1 {
		t.Fatalf("expected pending summary card: %+v", res)
	}
	cards, _ := st.ListWorkCards(context.Background(), "all", "", 10)
	if len(cards) != 1 || cards[0].SummaryStatus != store.WorkSummaryError {
		t.Fatalf("card should await summary: %+v", cards)
	}
	// the user dismisses the card; a retry must not resurrect it.
	if _, err := st.ResolveWorkCard(context.Background(), cards[0].ID, "dismiss", now.UnixMilli()); err != nil {
		t.Fatalf("resolve: %v", err)
	}

	sum.err = nil
	res2 := im.Run(context.Background(), now.Add(time.Hour), false)
	if res2.DaysProcessed != 1 || res2.EventsNew != 0 {
		t.Fatalf("retry should reprocess day with no new events: %+v", res2)
	}
	cards, _ = st.ListWorkCards(context.Background(), "all", "", 10)
	if len(cards) != 1 || cards[0].SummaryStatus != store.WorkSummaryDone || cards[0].Status != store.WorkCardStatusDismissed {
		t.Fatalf("retry lost dismissal or summary: %+v", cards)
	}
}

func TestDayKeyFromKey(t *testing.T) {
	if day, ok := DayKeyFromKey("iRecorder/abc/2026/12/22/x.jsonl"); !ok || day != "2026-12-22" {
		t.Fatalf("got %q %v", day, ok)
	}
	if _, ok := DayKeyFromKey("iRecorder/abc/2026/13/40/x.jsonl"); ok {
		t.Fatal("invalid date accepted")
	}
	if _, ok := DayKeyFromKey("饭耳/记录/2026/12/22/x.json"); ok {
		t.Fatal("non-irecorder key accepted")
	}
}

func TestParseSummaries(t *testing.T) {
	out, err := ParseSummaries("```json\n[{\"ordinal\":0,\"summary\":\"改配置\"},{\"ordinal\":1,\"summary\":\"开会\"}]\n```", 2)
	if err != nil || out[0] != "改配置" || out[1] != "开会" {
		t.Fatalf("parse failed: %v %+v", err, out)
	}
	if _, err := ParseSummaries("no json here", 1); err == nil {
		t.Fatal("expected error for non-JSON output")
	}
}

func TestTruncatedListingPreservesExistingDays(t *testing.T) {
	st, oss, sum, im := setup(t)
	now := time.Date(2026, 12, 23, 2, 30, 0, 0, im.loc)
	oss.put("iRecorder/dev/2026/12/22/a.jsonl", line("one", "2026-12-22T09:00:00+08:00", "type", "Editor", "synthetic work"))
	first := im.Run(context.Background(), now, false)
	if !first.OK || first.CardsWritten != 1 {
		t.Fatalf("seed failed: %+v", first)
	}
	before, err := st.ListWorkCards(context.Background(), "all", "2026-12-22", 20)
	if err != nil {
		t.Fatal(err)
	}
	reads, calls := oss.reads, sum.calls
	oss.truncated = true
	got := im.Run(context.Background(), now, true)
	after, err := st.ListWorkCards(context.Background(), "all", "2026-12-22", 20)
	if err != nil {
		t.Fatal(err)
	}
	if got.OK || got.Status != "incomplete" || oss.reads != reads || sum.calls != calls || len(after) != len(before) || after[0].Summary != before[0].Summary {
		t.Fatalf("truncated listing changed day: %+v %+v", got, after)
	}
}

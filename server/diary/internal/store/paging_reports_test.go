package store

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSyncPagingHighWaterAndAllSkipAdvancement(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer st.Close()

	baseMs := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC).UnixMilli()
	entries := make([]DiaryEntry, 25)
	for i := range entries {
		entries[i] = DiaryEntry{
			ID:        fmt.Sprintf("11111111-1111-4111-8111-%012d", i+1),
			DayKey:    "2026-12-20",
			CreatedAt: baseMs + int64(i)*1000,
			UpdatedAt: baseMs + int64(i)*1000,
			Text:      strings.Repeat("中文日记", 30) + fmt.Sprintf("-%d", i),
			RawText:   "raw",
			Source:    "text",
			Revision:  1,
		}
	}
	if _, err := st.Sync(ctx, SyncRequest{Entries: entries}, baseMs); err != nil {
		t.Fatalf("seed entries: %v", err)
	}

	// Pull all 25 entries in pages of 10 with fixed high_water = 25.
	var cursor int64
	var collected []string
	pages := 0
	for {
		pages++
		if pages > 10 {
			t.Fatalf("paging did not terminate")
		}
		resp, err := st.Sync(ctx, SyncRequest{
			ProtocolVersion: 2,
			Cursor:          cursor,
			Paging:          &SyncPagingOptions{PageItems: 10, PageBytes: 512 << 10},
		}, baseMs+1000)
		if err != nil {
			t.Fatalf("page %d sync: %v", pages, err)
		}
		if resp.ProtocolVersion != 2 || resp.EntriesPage == nil {
			t.Fatalf("expected v2 paging metadata: %+v", resp)
		}
		for _, ch := range resp.Changes {
			collected = append(collected, ch.ID)
		}
		cursor = resp.EntriesPage.NextCursor
		if !resp.EntriesPage.HasMore {
			if cursor != 25 {
				t.Fatalf("expected final cursor=25, got %d", cursor)
			}
			break
		}
	}
	if pages != 3 || len(collected) != 25 {
		t.Fatalf("expected 3 pages & 25 entries, got pages=%d collected=%d", pages, len(collected))
	}

	// Byte-bounded paging: tiny page_bytes still returns at least 1 entry and sets has_more=true.
	bResp, err := st.Sync(ctx, SyncRequest{
		ProtocolVersion: 2,
		Cursor:          0,
		Paging:          &SyncPagingOptions{PageItems: 100, PageBytes: 10},
	}, baseMs+2000)
	if err != nil {
		t.Fatalf("byte-bounded sync: %v", err)
	}
	if len(bResp.Changes) != 1 || bResp.EntriesPage == nil || !bResp.EntriesPage.HasMore {
		t.Fatalf("expected 1 entry with has_more=true under tiny byte cap, got changes=%d page=%+v", len(bResp.Changes), bResp.EntriesPage)
	}

	// All-skip page: pushing an update to existing entry advances next_cursor over skipped row cleanly.
	updated := entries[0]
	updated.Revision = 2
	updated.Text = "updated text"
	updated.UpdatedAt = baseMs + 5000
	skipResp, err := st.Sync(ctx, SyncRequest{
		ProtocolVersion: 2,
		Cursor:          25,
		Entries:         []DiaryEntry{updated},
		Paging:          &SyncPagingOptions{PageItems: 10},
	}, baseMs+5000)
	if err != nil {
		t.Fatalf("all-skip sync: %v", err)
	}
	if len(skipResp.Changes) != 0 || skipResp.EntriesPage == nil || skipResp.EntriesPage.HasMore || skipResp.EntriesPage.NextCursor != 26 {
		t.Fatalf("expected all-skip page to advance to 26 without stalling: %+v", skipResp.EntriesPage)
	}
}

func TestReportSeqIdempotentReadAndSameMsOrdering(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer st.Close()

	sameMs := int64(1766200000000)
	seq1, err := st.SaveReportWithSeq(ctx, AnalysisReport{
		ID: "rep-a", PeriodStart: "2026-12-01", PeriodEnd: "2026-12-07",
		Title: "A", BodyMarkdown: "body A", CreatedAt: sameMs,
	})
	if err != nil || seq1 != 1 {
		t.Fatalf("save rep-a: seq=%d err=%v", seq1, err)
	}
	seq2, err := st.SaveReportWithSeq(ctx, AnalysisReport{
		ID: "rep-b", PeriodStart: "2026-12-08", PeriodEnd: "2026-12-14",
		Title: "B", BodyMarkdown: "body B", CreatedAt: sameMs,
	})
	if err != nil || seq2 != 2 {
		t.Fatalf("save rep-b: seq=%d err=%v", seq2, err)
	}

	// First read bumps report_seq; duplicate read preserves original read_at and seq.
	found, eff1, rseq1, err := st.MarkReportReadIdempotent(ctx, "rep-a", sameMs+1000)
	if err != nil || !found || eff1 != sameMs+1000 || rseq1 != 3 {
		t.Fatalf("first mark read: found=%v eff=%d seq=%d err=%v", found, eff1, rseq1, err)
	}
	found, eff2, rseq2, err := st.MarkReportReadIdempotent(ctx, "rep-a", sameMs+9999)
	if err != nil || !found || eff2 != sameMs+1000 || rseq2 != 3 {
		t.Fatalf("duplicate mark read did not preserve original: found=%v eff=%d seq=%d err=%v", found, eff2, rseq2, err)
	}

	// Pull reports with reports_seq_cursor = 2 -> propagates rep-a's read update even though created_at didn't change!
	var rCursor int64 = 2
	resp, err := st.Sync(ctx, SyncRequest{
		ProtocolVersion:  2,
		ReportsSeqCursor: &rCursor,
	}, sameMs+10000)
	if err != nil {
		t.Fatalf("sync reports by seq: %v", err)
	}
	if len(resp.Reports) != 1 || resp.Reports[0].ID != "rep-a" || resp.Reports[0].ReadAt == nil || *resp.Reports[0].ReadAt != sameMs+1000 {
		t.Fatalf("expected rep-a read update propagated via report_seq, got %+v", resp.Reports)
	}
	if resp.ReportsPage == nil || resp.ReportsPage.NextCursor != 3 || resp.ReportsPage.HasMore {
		t.Fatalf("unexpected reports_page: %+v", resp.ReportsPage)
	}

	// Same-ID regeneration preserves existing read_at and bumps report_seq.
	seqRegen, err := st.SaveReportWithSeq(ctx, AnalysisReport{
		ID: "rep-a", PeriodStart: "2026-12-01", PeriodEnd: "2026-12-07",
		Title: "A v2", BodyMarkdown: "body A v2", CreatedAt: sameMs,
	})
	if err != nil || seqRegen != 4 {
		t.Fatalf("regen rep-a: seq=%d err=%v", seqRegen, err)
	}
	var rCursor2 int64 = 3
	resp2, err := st.Sync(ctx, SyncRequest{
		ProtocolVersion:  2,
		ReportsSeqCursor: &rCursor2,
	}, sameMs+11000)
	if err != nil || len(resp2.Reports) != 1 || resp2.Reports[0].Title != "A v2" || resp2.Reports[0].ReadAt == nil || *resp2.Reports[0].ReadAt != sameMs+1000 {
		t.Fatalf("regen did not preserve read_at or bump seq: %+v err=%v", resp2.Reports, err)
	}
}

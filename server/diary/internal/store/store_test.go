package store

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func openTestStore(t *testing.T) *Store {
	t.Helper()
	dir := t.TempDir()
	st, err := Open(filepath.Join(dir, "diary.sqlite"))
	if err != nil {
		t.Fatalf("open test store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	return st
}

func TestSyncMergeAndConflicts(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)

	// 1) Initial push
	e1 := DiaryEntry{
		ID:        "11111111-1111-1111-1111-111111111111",
		DayKey:    "2026-12-19",
		CreatedAt: 1000,
		UpdatedAt: 1000,
		Text:      "今天调试了一个同步问题。",
		RawText:   "今天调了一个同步问题",
		Source:    "voice",
		Mood:      []string{"踏实"},
		Topics:    []string{"工作"},
		Revision:  1,
	}
	resp, err := st.Sync(ctx, SyncRequest{
		Cursor:  0,
		Entries: []DiaryEntry{e1},
		DailySpending: []DailySpending{
			{DayKey: "2026-12-19", ExpenseCents: 1550, IncomeCents: 0, TxCount: 1, CategoryTotals: map[string]int{"餐饮": 1550}},
		},
	}, 2000)
	if err != nil {
		t.Fatalf("initial sync failed: %v", err)
	}
	if len(resp.AcceptedIDs) != 1 || resp.AcceptedIDs[0] != e1.ID {
		t.Fatalf("unexpected accepted IDs: %+v", resp.AcceptedIDs)
	}
	if len(resp.Changes) != 0 {
		t.Fatalf("just-accepted entry should not echo in changes: %+v", resp.Changes)
	}
	if resp.ServerCursor != 1 {
		t.Fatalf("expected cursor 1, got %d", resp.ServerCursor)
	}

	// 2) Update to revision 2
	e1Rev2 := e1
	e1Rev2.Text = "今天调试并修复了一个同步问题。"
	e1Rev2.Revision = 2
	e1Rev2.UpdatedAt = 3000
	resp2, err := st.Sync(ctx, SyncRequest{Cursor: 1, Entries: []DiaryEntry{e1Rev2}}, 3000)
	if err != nil {
		t.Fatalf("rev2 sync failed: %v", err)
	}
	if len(resp2.AcceptedIDs) != 1 || resp2.ServerCursor != 2 {
		t.Fatalf("expected rev2 accepted & cursor 2, got %+v", resp2)
	}

	// 3) Stale revision 1 must NOT overwrite revision 2; returns conflict
	stale := e1
	stale.Text = "旧版本覆盖尝试"
	stale.Revision = 1
	stale.UpdatedAt = 4000
	resp3, err := st.Sync(ctx, SyncRequest{Cursor: 2, Entries: []DiaryEntry{stale}}, 4000)
	if err != nil {
		t.Fatalf("stale sync failed: %v", err)
	}
	if len(resp3.Conflicts) != 1 || resp3.Conflicts[0].Reason != "server_newer_revision" {
		t.Fatalf("expected server_newer_revision conflict, got %+v", resp3.Conflicts)
	}
	if resp3.Conflicts[0].ServerEntry.Text != e1Rev2.Text {
		t.Fatalf("server text was overwritten: %s", resp3.Conflicts[0].ServerEntry.Text)
	}

	// 4) Soft-delete tombstone at revision 3 hides entry from active range query
	delAt := int64(5000)
	tomb := e1Rev2
	tomb.Revision = 3
	tomb.UpdatedAt = 5000
	tomb.DeletedAt = &delAt
	if _, err := st.Sync(ctx, SyncRequest{Cursor: 2, Entries: []DiaryEntry{tomb}}, 5000); err != nil {
		t.Fatalf("tombstone sync failed: %v", err)
	}
	active, err := st.ListEntriesInRange(ctx, "2026-12-01", "2026-12-31")
	if err != nil {
		t.Fatalf("list entries failed: %v", err)
	}
	if len(active) != 0 {
		t.Fatalf("expected 0 active entries after tombstone, got %d", len(active))
	}

	// 5) Another client with cursor=0 pulls the tombstone
	pullResp, err := st.Sync(ctx, SyncRequest{Cursor: 0}, 6000)
	if err != nil {
		t.Fatalf("pull sync failed: %v", err)
	}
	if len(pullResp.Changes) != 1 || pullResp.Changes[0].DeletedAt == nil {
		t.Fatalf("expected tombstone change for fresh client, got %+v", pullResp.Changes)
	}
}

func TestBackupRetention(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)
	backupDir := filepath.Join(t.TempDir(), "backups")

	base := time.Date(2026, 12, 1, 4, 0, 0, 0, time.UTC)
	for i := 0; i < 10; i++ {
		if _, err := st.Backup(ctx, backupDir, 7, base.AddDate(0, 0, i)); err != nil {
			t.Fatalf("backup %d failed: %v", i, err)
		}
	}

	items, err := os.ReadDir(backupDir)
	if err != nil {
		t.Fatalf("readdir failed: %v", err)
	}
	var count int
	for _, it := range items {
		if strings.HasPrefix(it.Name(), "diary-") && strings.HasSuffix(it.Name(), ".sqlite.gz") {
			count++
		}
	}
	if count != 7 {
		t.Fatalf("expected 7 retained backups, got %d", count)
	}
}

func TestPhotoMetadataSyncAndTombstone(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)

	ossKey := "diary/photos/2026/12/21/sample.jpg"
	ossURL := "https://example-bucket.oss-cn-hangzhou.aliyuncs.com/" + ossKey
	e := DiaryEntry{
		ID:        "33333333-3333-3333-3333-333333333333",
		DayKey:    "2026-12-21",
		CreatedAt: 10000,
		UpdatedAt: 10000,
		Text:      "",
		RawText:   "",
		Source:    "text",
		Photos: []DiaryPhotoMeta{
			{ID: "aaaa1111-1111-1111-1111-111111111111", CreatedAt: 10000},
		},
		Revision: 1,
	}
	if _, err := st.Sync(ctx, SyncRequest{Cursor: 0, Entries: []DiaryEntry{e}}, 11000); err != nil {
		t.Fatalf("push photo-only entry: %v", err)
	}

	// Update with OSS metadata after upload
	e.Photos[0].OSSKey = &ossKey
	e.Photos[0].OSSURL = &ossURL
	e.Revision = 2
	e.UpdatedAt = 12000
	if _, err := st.Sync(ctx, SyncRequest{Cursor: 1, Entries: []DiaryEntry{e}}, 12000); err != nil {
		t.Fatalf("push oss metadata update: %v", err)
	}

	pulled, err := st.Sync(ctx, SyncRequest{Cursor: 0}, 13000)
	if err != nil {
		t.Fatalf("pull entry: %v", err)
	}
	if len(pulled.Changes) != 1 || len(pulled.Changes[0].Photos) != 1 {
		t.Fatalf("expected 1 entry with 1 photo meta, got %+v", pulled.Changes)
	}
	got := pulled.Changes[0].Photos[0]
	if got.OSSKey == nil || *got.OSSKey != ossKey || got.OSSURL == nil || *got.OSSURL != ossURL {
		t.Fatalf("unexpected photo meta: %+v", got)
	}

	// Tombstone keeps photo metadata for sync/audit
	delAt := int64(14000)
	e.DeletedAt = &delAt
	e.UpdatedAt = 14000
	e.Revision = 3
	if _, err := st.Sync(ctx, SyncRequest{Cursor: 2, Entries: []DiaryEntry{e}}, 14000); err != nil {
		t.Fatalf("push tombstone: %v", err)
	}
	tombPull, err := st.Sync(ctx, SyncRequest{Cursor: 2}, 15000)
	if err != nil {
		t.Fatalf("pull tombstone: %v", err)
	}
	if len(tombPull.Changes) != 1 || tombPull.Changes[0].DeletedAt == nil || len(tombPull.Changes[0].Photos) != 1 {
		t.Fatalf("expected tombstone preserving photo metadata, got %+v", tombPull.Changes)
	}
}

func TestDailyDigestSyncAndConflicts(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)

	genAt := int64(20000)
	d1 := DailyDigest{
		LogicalDate:       "2026-12-21",
		Text:              "上午开会，中午吃了猪肝面，下午改好了同步逻辑。",
		GeneratedAt:       &genAt,
		SourceFragmentIDs: []string{"11111111-1111-1111-1111-111111111111", "22222222-2222-2222-2222-222222222222"},
		SourceFingerprint: "v1:abc123",
		EditedManually:    false,
		UpdatedAt:         20000,
		Revision:          1,
	}
	resp, err := st.Sync(ctx, SyncRequest{DigestCursor: 0, Digests: []DailyDigest{d1}}, 21000)
	if err != nil {
		t.Fatalf("initial digest sync: %v", err)
	}
	if len(resp.DigestAcceptedIDs) != 1 || resp.DigestAcceptedIDs[0] != "2026-12-21" || resp.DigestCursor != 1 {
		t.Fatalf("unexpected digest sync response: %+v", resp)
	}
	if len(resp.DigestChanges) != 0 {
		t.Fatalf("just-accepted digest should not echo back: %+v", resp.DigestChanges)
	}

	// Update digest to manual rev 2
	d2 := d1
	d2.Text = "上午开会，中午吃面，下午把同步逻辑收尾了。"
	d2.EditedManually = true
	d2.Revision = 2
	d2.UpdatedAt = 22000
	resp2, err := st.Sync(ctx, SyncRequest{DigestCursor: 1, Digests: []DailyDigest{d2}}, 22000)
	if err != nil {
		t.Fatalf("rev2 digest sync: %v", err)
	}
	if len(resp2.DigestAcceptedIDs) != 1 || resp2.DigestCursor != 2 {
		t.Fatalf("expected rev2 accepted: %+v", resp2)
	}

	// Stale rev 1 must NOT overwrite rev 2; surfaces conflict
	stale := d1
	stale.Text = "旧整理稿"
	stale.UpdatedAt = 23000
	resp3, err := st.Sync(ctx, SyncRequest{DigestCursor: 2, Digests: []DailyDigest{stale}}, 23000)
	if err != nil {
		t.Fatalf("stale digest sync: %v", err)
	}
	if len(resp3.DigestConflicts) != 1 || resp3.DigestConflicts[0].Reason != "server_newer_revision" {
		t.Fatalf("expected digest conflict, got %+v", resp3.DigestConflicts)
	}
	if resp3.DigestConflicts[0].ServerDigest.Text != d2.Text || !resp3.DigestConflicts[0].ServerDigest.EditedManually {
		t.Fatalf("server digest was overwritten or lost edited_manually: %+v", resp3.DigestConflicts[0].ServerDigest)
	}

	// Fresh client pulls digest
	pull, err := st.Sync(ctx, SyncRequest{DigestCursor: 0}, 24000)
	if err != nil {
		t.Fatalf("pull digest: %v", err)
	}
	if len(pull.DigestChanges) != 1 || pull.DigestChanges[0].Text != d2.Text {
		t.Fatalf("expected pulled digest rev2, got %+v", pull.DigestChanges)
	}
}

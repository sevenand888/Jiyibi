package store

import (
	"context"
	"testing"
)

func TestSyncConflictsAreDeduplicatedAndExcludedFromChanges(t *testing.T) {
	for _, tombstone := range []bool{false, true} {
		t.Run(map[bool]string{false: "updated", true: "deleted"}[tombstone], func(t *testing.T) {
			st := openTestStore(t)
			ctx := context.Background()
			entry := DiaryEntry{ID: "entry", DayKey: "2026-12-21", Text: "remote", Revision: 8, UpdatedAt: 8000}
			if tombstone {
				deleted := int64(8000)
				entry.DeletedAt = &deleted
			}
			digest := DailyDigest{LogicalDate: "2026-12-21", Text: "remote digest", Revision: 8, UpdatedAt: 8000}
			if _, err := st.Sync(ctx, SyncRequest{Entries: []DiaryEntry{entry}, Digests: []DailyDigest{digest}}, 8000); err != nil {
				t.Fatal(err)
			}
			for _, revision := range []int{7, 8} {
				stale := entry
				stale.Text = "local"
				stale.Revision = revision
				stale.UpdatedAt = 7000
				stale.DeletedAt = nil
				staleDigest := digest
				staleDigest.Text = "local digest"
				staleDigest.Revision = revision
				staleDigest.UpdatedAt = 7000
				got, err := st.Sync(ctx, SyncRequest{Entries: []DiaryEntry{stale, stale}, Digests: []DailyDigest{staleDigest, staleDigest}}, 9000)
				if err != nil {
					t.Fatal(err)
				}
				if len(got.Conflicts) != 1 || len(got.DigestConflicts) != 1 || len(got.Changes) != 0 || len(got.DigestChanges) != 0 || got.ServerCursor != 1 || got.DigestCursor != 1 {
					t.Fatalf("duplicate conflict or overlapping changes: %+v", got)
				}
			}
			pulled, err := st.Sync(ctx, SyncRequest{}, 10000)
			if err != nil || len(pulled.Changes) != 1 || len(pulled.DigestChanges) != 1 {
				t.Fatalf("other clients cannot pull: %+v %v", pulled, err)
			}
		})
	}
}

package store

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
)

func TestServiceJobsLeaseFencingAndCrashRecovery(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer st.Close()

	now := int64(1766200000000)

	// 1. Idempotent enqueue by idempotency_key.
	j1, created1, err := st.EnqueueJob(ctx, ServiceJob{
		ID: "job-1", JobType: "weekly_analysis", ScopeKey: "2026-12-19",
		IdempotencyKey: "weekly:2026-12-19", MaxAttempts: 2,
	}, now)
	if err != nil || !created1 || j1.ID != "job-1" {
		t.Fatalf("enqueue 1: job=%+v created=%v err=%v", j1, created1, err)
	}
	j2, created2, err := st.EnqueueJob(ctx, ServiceJob{
		ID: "job-2", JobType: "weekly_analysis", ScopeKey: "2026-12-19",
		IdempotencyKey: "weekly:2026-12-19", MaxAttempts: 2,
	}, now+1000)
	if err != nil || created2 || j2.ID != "job-1" {
		t.Fatalf("duplicate enqueue should return existing job-1: job=%+v created=%v err=%v", j2, created2, err)
	}

	// 2. Double claim prevention.
	claimed, ok, err := st.ClaimJob(ctx, "job-1", "worker-a", 60_000*1_000_000, now)
	if err != nil || !ok || claimed.LeaseVersion != 1 {
		t.Fatalf("claim worker-a: job=%+v ok=%v err=%v", claimed, ok, err)
	}
	if _, ok2, err := st.ClaimJob(ctx, "job-1", "worker-b", 60_000*1_000_000, now+100); err != nil || ok2 {
		t.Fatalf("worker-b should not claim already-running job: ok=%v err=%v", ok2, err)
	}

	// 3. Expired lease without paid call -> transitions to retry; stale worker rejected!
	reclaimed, err := st.ReclaimExpiredLeases(ctx, now+120_000)
	if err != nil || reclaimed != 1 {
		t.Fatalf("reclaim expired: n=%d err=%v", reclaimed, err)
	}
	if err := st.CompleteJob(ctx, "job-1", "worker-a", 1, JobStatusSucceeded, "rep-1", "", "", 0, now+120_001); !errors.Is(err, ErrStaleLease) {
		t.Fatalf("stale worker-a must receive ErrStaleLease, got %v", err)
	}

	// 4. Reclaim with paid_call_started=1 -> transitions to needs_review (no double-billing!).
	jPaid, _, err := st.EnqueueJob(ctx, ServiceJob{
		ID: "job-paid", JobType: "weekly_analysis", ScopeKey: "2026-12-26",
		IdempotencyKey: "weekly:2026-12-26", MaxAttempts: 3,
	}, now)
	if err != nil {
		t.Fatalf("enqueue paid: %v", err)
	}
	cPaid, ok, err := st.ClaimJob(ctx, jPaid.ID, "worker-c", 60_000*1_000_000, now)
	if err != nil || !ok {
		t.Fatalf("claim paid: %v", err)
	}
	if err := st.MarkJobPaidCallStarted(ctx, cPaid.ID, cPaid.LeaseOwner, cPaid.LeaseVersion, now+10); err != nil {
		t.Fatalf("mark paid: %v", err)
	}
	if _, err := st.ReclaimExpiredLeases(ctx, now+120_000); err != nil {
		t.Fatalf("reclaim paid: %v", err)
	}
	gotPaid, found, err := st.GetJob(ctx, jPaid.ID)
	if err != nil || !found || gotPaid.Status != JobStatusNeedsReview {
		t.Fatalf("expected needs_review after crash during paid call, got %+v err=%v", gotPaid, err)
	}
}

func TestCheckpointsAndWorkCardSegmentIdentity(t *testing.T) {
	ctx := context.Background()
	st, err := Open(filepath.Join(t.TempDir(), "diary.sqlite"))
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	defer st.Close()

	// Checkpoint round-trip
	cp := OSSScanCheckpoint{
		Purpose: "xiaoer_import", Prefix: "xiaoer/", Generation: 2,
		Marker: "m-100", LastKey: "xiaoer/100.json", LastETag: "etag-100",
		ScannedCount: 100, Status: "scanning", UpdatedAt: 1766200000000,
	}
	if err := st.SaveOSSScanCheckpoint(ctx, cp); err != nil {
		t.Fatalf("save checkpoint: %v", err)
	}
	loaded, found, err := st.GetOSSScanCheckpoint(ctx, "xiaoer_import", "xiaoer/")
	if err != nil || !found || loaded != cp {
		t.Fatalf("checkpoint round-trip mismatch: loaded=%+v found=%v err=%v", loaded, found, err)
	}

	// Segment identity preserves confirmed decision even when ordinal shifts from 0 -> 1.
	now := int64(1766200000000)
	err = st.ReplaceWorkCardsWithSegmentIdentity(ctx, "2026-12-20", []WorkSessionCard{
		{ID: "card-a", DayKey: "2026-12-20", Ordinal: 0, StartAt: now, EndAt: now + 1800_000, Summary: "上午编码", Status: WorkCardStatusConfirmed},
	}, map[string]string{"card-a": "seg-morning"}, now)
	if err != nil {
		t.Fatalf("seed card-a: %v", err)
	}

	// New earlier segment shifts "seg-morning" to ordinal 1; its confirmed status MUST persist.
	err = st.ReplaceWorkCardsWithSegmentIdentity(ctx, "2026-12-20", []WorkSessionCard{
		{ID: "card-early", DayKey: "2026-12-20", Ordinal: 0, StartAt: now - 3600_000, EndAt: now - 1800_000, Summary: "晨会", Status: WorkCardStatusPending},
		{ID: "card-a-newid", DayKey: "2026-12-20", Ordinal: 1, StartAt: now, EndAt: now + 1800_000, Summary: "上午编码（更新）", Status: WorkCardStatusPending},
	}, map[string]string{"card-early": "seg-early", "card-a-newid": "seg-morning"}, now+1000)
	if err != nil {
		t.Fatalf("re-segment cards: %v", err)
	}
	cards, err := st.ListWorkCards(ctx, "all", "2026-12-20", 10)
	if err != nil || len(cards) != 2 {
		t.Fatalf("expected 2 cards, got %+v err=%v", cards, err)
	}
	foundConfirmed := false
	for _, c := range cards {
		if c.ID == "card-a" && c.Status == WorkCardStatusConfirmed && c.Summary == "上午编码（更新）" {
			foundConfirmed = true
		}
	}
	if !foundConfirmed {
		t.Fatalf("confirmed decision lost or misassigned during re-segmentation: %+v", cards)
	}
}

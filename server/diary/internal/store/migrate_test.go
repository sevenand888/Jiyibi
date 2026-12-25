package store

import (
	"context"
	"database/sql"
	"path/filepath"
	"testing"
)

// P1-5: goose baseline must take over a pre-goose production-shaped
// database without touching data or sync cursors, add photos_json to a
// pre-photos diary_entries table, and be idempotent on reopen.
func TestGooseBaselineTakesOverLegacyDB(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "diary.sqlite")

	// Legacy schema: diary_entries without photos_json, seq already advanced.
	legacy, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open legacy db: %v", err)
	}
	for _, q := range []string{
		`CREATE TABLE diary_entries (
			id TEXT PRIMARY KEY, day_key TEXT NOT NULL,
			created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL,
			text TEXT NOT NULL, raw_text TEXT NOT NULL, source TEXT NOT NULL,
			mood_json TEXT NOT NULL DEFAULT '[]',
			topics_json TEXT NOT NULL DEFAULT '[]',
			people_json TEXT NOT NULL DEFAULT '[]',
			linked_tx_ids_json TEXT NOT NULL DEFAULT '[]',
			revision INTEGER NOT NULL DEFAULT 1,
			deleted_at INTEGER, server_seq INTEGER NOT NULL);`,
		`CREATE TABLE server_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);`,
		`INSERT INTO server_meta(key, value) VALUES ('seq', '7'), ('digest_seq', '3');`,
		`INSERT INTO diary_entries(id, day_key, created_at, updated_at, text, raw_text, source, revision, server_seq)
		 VALUES ('e1', '2026-12-20', 1000, 1000, '旧日记', '旧日记', 'text', 2, 7);`,
	} {
		if _, err := legacy.Exec(q); err != nil {
			t.Fatalf("legacy setup %q: %v", q, err)
		}
	}
	if err := legacy.Close(); err != nil {
		t.Fatalf("close legacy db: %v", err)
	}

	st, err := Open(dbPath)
	if err != nil {
		t.Fatalf("open with goose baseline: %v", err)
	}

	var version int64
	if err := st.db.QueryRowContext(ctx,
		`SELECT MAX(version_id) FROM goose_db_version WHERE is_applied = 1`).Scan(&version); err != nil {
		t.Fatalf("read goose version: %v", err)
	}
	// Baseline (1) + iRecorder (2) + AI usage ledger (3) + disable Xiaoer bill candidates (4).
	if version != 4 {
		t.Fatalf("expected goose version 4, got %d", version)
	}
	for _, table := range []string{"work_session_cards", "ai_usage"} {
		var n int
		if err := st.db.QueryRowContext(ctx,
			`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?`, table).Scan(&n); err != nil || n != 1 {
			t.Fatalf("%s table missing after migration: count=%d err=%v", table, n, err)
		}
	}
	if got := st.GetMeta(ctx, "seq"); got != "7" {
		t.Fatalf("sync cursor must survive baseline, seq=%q", got)
	}
	if got := st.GetMeta(ctx, "digest_seq"); got != "3" {
		t.Fatalf("digest cursor must survive baseline, digest_seq=%q", got)
	}
	var photos string
	if err := st.db.QueryRowContext(ctx,
		`SELECT photos_json FROM diary_entries WHERE id = 'e1'`).Scan(&photos); err != nil {
		t.Fatalf("photos_json must be added to legacy table: %v", err)
	}
	if photos != "[]" {
		t.Fatalf("expected photos_json default '[]', got %q", photos)
	}
	// sqlc pilot round-trip on the taken-over database.
	if err := st.SetMeta(ctx, "pilot", "ok"); err != nil {
		t.Fatalf("set meta: %v", err)
	}
	if got := st.GetMeta(ctx, "pilot"); got != "ok" {
		t.Fatalf("get meta = %q", got)
	}
	if err := st.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	// Reopen: baseline already applied, must be a no-op.
	st2, err := Open(dbPath)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer st2.Close()
	if got := st2.GetMeta(ctx, "seq"); got != "7" {
		t.Fatalf("seq after reopen = %q", got)
	}
}

func TestGooseBaselineFreshDB(t *testing.T) {
	st := openTestStore(t)
	ctx := context.Background()
	if got := st.GetMeta(ctx, "seq"); got != "0" {
		t.Fatalf("fresh seq = %q, want 0", got)
	}
	exists, err := st.ReportExistsForPeriod(ctx, "2026-12-14", "2026-12-20")
	if err != nil || exists {
		t.Fatalf("fresh report exists = %v, err = %v", exists, err)
	}
}

func TestGooseMigrationInvalidatesPendingCandidatesOnly(t *testing.T) {
	ctx := context.Background()
	dbPath := filepath.Join(t.TempDir(), "diary.sqlite")

	// Bring DB up to schema v3-equivalent with seeded consumption_candidates.
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		t.Fatalf("open db: %v", err)
	}
	for _, q := range []string{
		`CREATE TABLE consumption_candidates (
			id TEXT PRIMARY KEY, kind TEXT NOT NULL, day_key TEXT NOT NULL,
			tx_id TEXT NOT NULL DEFAULT '', suggested_note TEXT NOT NULL DEFAULT '',
			suggested_amount_cents INTEGER, suggested_category TEXT NOT NULL DEFAULT '',
			suggested_merchant TEXT NOT NULL DEFAULT '', event_time INTEGER NOT NULL DEFAULT 0,
			source_type TEXT NOT NULL, source_key TEXT NOT NULL DEFAULT '',
			evidence_snippet TEXT NOT NULL DEFAULT '', attribution_verified INTEGER NOT NULL DEFAULT 0,
			attribution_warning TEXT NOT NULL DEFAULT '', status TEXT NOT NULL DEFAULT 'pending',
			created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL);`,
		`INSERT INTO consumption_candidates(id, kind, day_key, source_type, status, created_at, updated_at) VALUES
			('p-audio', 'missed_expense', '2026-12-23', 'xiaoer_transcript_unattributed', 'pending', 100, 100),
			('p-fp', 'context_note', '2026-12-23', 'footprint', 'pending', 100, 100),
			('a-audio', 'missed_expense', '2026-12-22', 'xiaoer_transcript_unattributed', 'accepted', 90, 90),
			('d-audio', 'context_note', '2026-12-22', 'xiaoer_transcript_unattributed', 'dismissed', 80, 80);`,
	} {
		if _, err := db.Exec(q); err != nil {
			t.Fatalf("seed %q: %v", q, err)
		}
	}
	if err := db.Close(); err != nil {
		t.Fatalf("close seed db: %v", err)
	}

	st, err := Open(dbPath)
	if err != nil {
		t.Fatalf("open migrated store: %v", err)
	}
	defer st.Close()

	pending, err := st.ListConsumptionCandidates(ctx, CandidateStatusPending, 50)
	if err != nil || len(pending) != 0 {
		t.Fatalf("expected 0 pending candidates after migration 00004, got %+v err=%v", pending, err)
	}
	all, err := st.ListConsumptionCandidates(ctx, "all", 50)
	if err != nil || len(all) != 4 {
		t.Fatalf("expected all 4 rows preserved, got %+v err=%v", all, err)
	}
	gotStatus := map[string]string{}
	gotUpdated := map[string]int64{}
	for _, c := range all {
		gotStatus[c.ID] = c.Status
		gotUpdated[c.ID] = c.UpdatedAt
	}
	if gotStatus["p-audio"] != CandidateStatusInvalidated || gotUpdated["p-audio"] <= 100 {
		t.Fatalf("pending audio candidate must be invalidated: status=%s updated=%d", gotStatus["p-audio"], gotUpdated["p-audio"])
	}
	if gotStatus["p-fp"] != CandidateStatusInvalidated || gotUpdated["p-fp"] <= 100 {
		t.Fatalf("pending footprint candidate must be invalidated: status=%s updated=%d", gotStatus["p-fp"], gotUpdated["p-fp"])
	}
	if gotStatus["a-audio"] != CandidateStatusAccepted || gotUpdated["a-audio"] != 90 {
		t.Fatalf("accepted candidate must be untouched: status=%s updated=%d", gotStatus["a-audio"], gotUpdated["a-audio"])
	}
	if gotStatus["d-audio"] != CandidateStatusDismissed || gotUpdated["d-audio"] != 80 {
		t.Fatalf("dismissed candidate must be untouched: status=%s updated=%d", gotStatus["d-audio"], gotUpdated["d-audio"])
	}
}

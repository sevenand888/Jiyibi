package store

import (
	"context"
	"encoding/json"
	"testing"
)

func TestXiaoerAssetsCompressionAndStatus(t *testing.T) {
	ctx := context.Background()
	st := openTestStore(t)

	if err := st.UpsertOSSObjectIndex(ctx, OSSObjectIndex{
		ObjectKey:    "饭耳/记录/2026/12/21/饭耳总结.json",
		DayKey:       "2026-12-21",
		Category:     XiaoerCategorySummary,
		ETag:         "etag-sum-1",
		LastModified: 1766290000000,
		SizeBytes:    2048,
		ExtractedAt:  1766290001000,
		Status:       "indexed",
	}); err != nil {
		t.Fatalf("upsert summary index: %v", err)
	}
	if err := st.UpsertOSSObjectIndex(ctx, OSSObjectIndex{
		ObjectKey:    "饭耳/健康/2026/12/21/health.json",
		DayKey:       "2026-12-21",
		Category:     XiaoerCategoryHealth,
		ETag:         "etag-hp-1",
		LastModified: 1766290002000,
		SizeBytes:    512,
		ExtractedAt:  1766290003000,
		Status:       "indexed",
	}); err != nil {
		t.Fatalf("upsert health index: %v", err)
	}

	payload := json.RawMessage(`{"cards":[{"title":"上午讨论","summary":"确定了周分析切千问"}]}`)
	if err := st.UpsertXiaoerDailyAsset(ctx, XiaoerDailyAsset{
		DayKey:     "2026-12-21",
		Kind:       XiaoerCategorySummary,
		SourceKey:  "饭耳/记录/2026/12/21/饭耳总结.json",
		SourceETag: "etag-sum-1",
		Payload:    payload,
		UpdatedAt:  1766290001000,
	}); err != nil {
		t.Fatalf("upsert asset: %v", err)
	}

	assets, err := st.ListXiaoerAssetsInRange(ctx, "2026-12-20", "2026-12-22")
	if err != nil {
		t.Fatalf("list assets: %v", err)
	}
	if len(assets) != 1 || string(assets[0].Payload) != string(payload) {
		t.Fatalf("unexpected roundtrip assets: %+v", assets)
	}

	st.RecordXiaoerImportMeta(ctx, 1766290005000, "2026-12-21", "ok", "", 5, 2)
	status, err := st.XiaoerStatusStats(ctx)
	if err != nil {
		t.Fatalf("status stats: %v", err)
	}
	if status.IndexedFilesCount != 2 || status.DailyAssetsCount != 1 {
		t.Fatalf("unexpected counts: %+v", status)
	}
	if !status.HealthDetected || status.FootprintDetected {
		t.Fatalf("unexpected flags: health=%v footprint=%v", status.HealthDetected, status.FootprintDetected)
	}
	if status.LatestDayKey != "2026-12-21" || status.LatestHealthDay != "2026-12-21" {
		t.Fatalf("unexpected latest days: %+v", status)
	}
}

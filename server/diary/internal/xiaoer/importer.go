package xiaoer

import (
	"context"
	"encoding/json"
	"log/slog"
	"path"
	"strings"
	"sync"
	"time"

	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/store"
)

const (
	maxImportFileBytes = 4 << 20 // 4 MiB in-memory cap per file; never written to disk
	maxListObjects     = 20000
)

type ImportResult struct {
	OK                bool   `json:"ok"`
	Status            string `json:"status"` // ok, skipped_not_configured, already_running, error
	Message           string `json:"message,omitempty"`
	Error             string `json:"error,omitempty"`
	ScannedObjects    int    `json:"scanned_objects"`
	SkippedUnchanged  int    `json:"skipped_unchanged"`
	ImportedCount     int    `json:"imported_count"`
	ErrorCount        int    `json:"error_count"`
	HealthDetected    bool   `json:"health_detected"`
	FootprintDetected bool   `json:"footprint_detected"`
	LatestDayKey      string `json:"latest_day_key,omitempty"`
	BytesDownloaded   int64  `json:"bytes_downloaded"`
	DurationMs        int64  `json:"duration_ms"`
}

type Importer struct {
	store  *store.Store
	client *ossclient.Client
	loc    *time.Location
	mu     sync.Mutex
}

func NewImporter(st *store.Store, client *ossclient.Client, loc *time.Location) *Importer {
	if loc == nil {
		loc = time.UTC
	}
	return &Importer{
		store:  st,
		client: client,
		loc:    loc,
	}
}

func (im *Importer) IsConfigured() bool {
	return im != nil && im.client != nil
}

func (im *Importer) Bucket() string {
	if !im.IsConfigured() {
		return ""
	}
	return im.client.Bucket()
}

func (im *Importer) Prefix() string {
	if !im.IsConfigured() {
		return ""
	}
	return im.client.Prefix()
}

func (im *Importer) Run(ctx context.Context, now time.Time, fullRescan bool) ImportResult {
	start := time.Now()
	if !im.IsConfigured() {
		im.store.RecordXiaoerImportMeta(ctx, now.UnixMilli(), now.In(im.loc).Format("2006-01-02"), "skipped_not_configured", "", 0, 0)
		return ImportResult{
			OK:      false,
			Status:  "skipped_not_configured",
			Message: "XIAOER_OSS_* 未配置，跳过小耳导入",
		}
	}
	if !im.mu.TryLock() {
		return ImportResult{
			OK:      false,
			Status:  "already_running",
			Message: "小耳导入任务正在执行中",
		}
	}
	defer im.mu.Unlock()

	runDate := now.In(im.loc).Format("2006-01-02")
	existing, err := im.store.GetOSSObjectIndexMap(ctx)
	if err != nil {
		msg := im.client.Redact(err.Error())
		im.store.RecordXiaoerImportMeta(ctx, now.UnixMilli(), runDate, "error", msg, 0, 0)
		return ImportResult{OK: false, Status: "error", Error: msg}
	}

	listed, err := im.client.List(ctx, ossclient.ListOptions{
		Prefix:    im.client.Prefix(),
		Recursive: true,
		MaxItems:  maxListObjects,
	})
	if err != nil {
		msg := im.client.Redact(err.Error())
		im.store.RecordXiaoerImportMeta(ctx, now.UnixMilli(), runDate, "error", msg, 0, 0)
		return ImportResult{OK: false, Status: "error", Error: msg}
	}

	res := ImportResult{
		OK:             true,
		Status:         "ok",
		ScannedObjects: len(listed.Objects),
	}

	if listed.Truncated {
		const msg = "OSS listing is incomplete; import deferred"
		im.store.RecordXiaoerImportMeta(ctx, now.UnixMilli(), runDate, "incomplete", msg, 0, 0)
		return ImportResult{OK: false, Status: "incomplete", ScannedObjects: len(listed.Objects), Error: msg}
	}
	// Track which days already have a summary JSON so we avoid storing redundant summary MD previews.
	summaryJSONDays := make(map[string]bool)
	for _, obj := range listed.Objects {
		if !obj.Readable {
			continue
		}
		if ClassifyObject(obj.Key) == store.XiaoerCategorySummary && strings.EqualFold(path.Ext(obj.Key), ".json") {
			summaryJSONDays[DetectDayKey(obj.Key, obj.LastModified, im.loc)] = true
		}
	}

	for _, obj := range listed.Objects {
		if !obj.Readable {
			continue
		}
		// iRecorder keyboard records are owned by the irecorder importer;
		// never classify or index them as Xiaoer transcripts ("record").
		if strings.HasPrefix(obj.Key, "iRecorder/") {
			continue
		}
		lmMs := int64(0)
		if !obj.LastModified.IsZero() {
			lmMs = obj.LastModified.UnixMilli()
		}
		if !fullRescan {
			if prev, ok := existing[obj.Key]; ok && prev.Status == "indexed" {
				sameETag := obj.ETag != "" && prev.ETag == obj.ETag
				sameMod := obj.ETag == "" && prev.LastModified == lmMs
				if (sameETag || sameMod) && prev.SizeBytes == obj.Size {
					res.SkippedUnchanged++
					continue
				}
			}
		}

		dayKey := DetectDayKey(obj.Key, obj.LastModified, im.loc)
		cat := ClassifyObject(obj.Key)
		ext := strings.ToLower(path.Ext(obj.Key))

		rec := store.OSSObjectIndex{
			ObjectKey:    obj.Key,
			DayKey:       dayKey,
			Category:     cat,
			ETag:         obj.ETag,
			LastModified: lmMs,
			SizeBytes:    obj.Size,
			ExtractedAt:  now.UnixMilli(),
			Status:       "indexed",
		}

		shouldExtract := false
		assetKind := cat
		switch cat {
		case store.XiaoerCategorySummary:
			if ext == ".json" {
				shouldExtract = true
			} else if !summaryJSONDays[dayKey] {
				shouldExtract = true
			}
		case store.XiaoerCategoryTranscript:
			// Only parse structured JSON metadata (title/summary/time window); NEVER download full .md/.txt transcripts.
			if ext == ".json" {
				shouldExtract = true
				assetKind = "conversations"
			}
		case store.XiaoerCategoryManifest:
			if ext == ".json" {
				shouldExtract = true
			}
		case store.XiaoerCategoryHealth, store.XiaoerCategoryFootprint:
			shouldExtract = true
		}

		if shouldExtract {
			if obj.Size > maxImportFileBytes {
				rec.Status = "indexed_index_only"
				rec.ErrorMsg = "exceeds 4MB importer cap; kept index only for on-demand OSS viewer"
			} else {
				raw, _, readErr := im.client.ReadAllLimited(ctx, obj.Key, maxImportFileBytes)
				if readErr != nil {
					rec.Status = "error"
					rec.ErrorMsg = im.client.Redact(readErr.Error())
					res.ErrorCount++
					_ = im.store.UpsertOSSObjectIndex(ctx, rec)
					continue
				}
				res.BytesDownloaded += int64(len(raw))
				slog.Info("xiaoer-import read", "key", obj.Key, "bytes", len(raw), "cat", cat)

				var payload json.RawMessage
				var exErr error
				switch cat {
				case store.XiaoerCategorySummary:
					payload, exErr = ExtractSummary(raw, ext, obj.Key, dayKey)
				case store.XiaoerCategoryTranscript:
					payload, exErr = ExtractConversations(raw, obj.Key, dayKey)
				case store.XiaoerCategoryManifest:
					payload, exErr = ExtractManifest(raw, obj.Key, dayKey)
				case store.XiaoerCategoryHealth:
					payload, exErr = ExtractHealthSummary(raw, ext, obj.Key, dayKey)
				case store.XiaoerCategoryFootprint:
					payload, exErr = ExtractFootprintSummary(raw, ext, obj.Key, dayKey)
				}
				if exErr != nil {
					rec.Status = "error"
					rec.ErrorMsg = im.client.Redact(exErr.Error())
					res.ErrorCount++
					_ = im.store.UpsertOSSObjectIndex(ctx, rec)
					continue
				}
				if err := im.store.UpsertXiaoerDailyAsset(ctx, store.XiaoerDailyAsset{
					DayKey:     dayKey,
					Kind:       assetKind,
					SourceKey:  obj.Key,
					SourceETag: obj.ETag,
					Payload:    payload,
					UpdatedAt:  now.UnixMilli(),
				}); err != nil {
					rec.Status = "error"
					rec.ErrorMsg = im.client.Redact(err.Error())
					res.ErrorCount++
					_ = im.store.UpsertOSSObjectIndex(ctx, rec)
					continue
				}
			}
		}

		if err := im.store.UpsertOSSObjectIndex(ctx, rec); err != nil {
			res.ErrorCount++
			continue
		}
		res.ImportedCount++
	}

	statusMeta, err := im.store.XiaoerStatusStats(ctx)
	if err == nil {
		res.HealthDetected = statusMeta.HealthDetected
		res.FootprintDetected = statusMeta.FootprintDetected
		res.LatestDayKey = statusMeta.LatestDayKey
	}

	finalErr := ""
	if res.ErrorCount > 0 && res.ImportedCount == 0 && res.SkippedUnchanged == 0 {
		res.OK = false
		res.Status = "error"
		finalErr = "all changed objects failed to import"
	} else if res.ErrorCount > 0 {
		res.OK = false
		res.Status = "incomplete"
		finalErr = "partial import errors; see object index"
	}
	res.Error = finalErr
	res.DurationMs = time.Since(start).Milliseconds()
	im.store.RecordXiaoerImportMeta(ctx, now.UnixMilli(), runDate, res.Status, finalErr, res.ScannedObjects, res.ImportedCount)
	return res
}

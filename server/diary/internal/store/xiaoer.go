package store

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"strings"
)

const (
	XiaoerCategorySummary    = "summary"
	XiaoerCategoryTranscript = "transcript"
	XiaoerCategoryManifest   = "manifest"
	XiaoerCategoryHealth     = "health"
	XiaoerCategoryFootprint  = "footprint"
	XiaoerCategoryOther      = "other"
)

// OSSObjectIndex tracks objects discovered in example-imports for incremental dedup
// and lazy lookup by weekly analysis tools. No raw file bytes are stored locally.
type OSSObjectIndex struct {
	ObjectKey    string `json:"object_key"`
	DayKey       string `json:"day_key"`
	Category     string `json:"category"`
	ETag         string `json:"etag"`
	LastModified int64  `json:"last_modified"`
	SizeBytes    int64  `json:"size_bytes"`
	ExtractedAt  int64  `json:"extracted_at"`
	Status       string `json:"status"`
	ErrorMsg     string `json:"error_msg,omitempty"`
}

// XiaoerDailyAsset stores compact structured summaries extracted from Xiaoer OSS files.
// Payload is gzip-compressed JSON in SQLite to minimize local disk footprint.
type XiaoerDailyAsset struct {
	DayKey     string          `json:"day_key"`
	Kind       string          `json:"kind"`
	SourceKey  string          `json:"source_key"`
	SourceETag string          `json:"source_etag"`
	Payload    json.RawMessage `json:"payload"`
	UpdatedAt  int64           `json:"updated_at"`
}

type XiaoerStatus struct {
	LastImportAt       int64          `json:"last_import_at"`
	LastImportRunDate  string         `json:"last_import_run_date"`
	LastImportStatus   string         `json:"last_import_status"`
	LastImportError    string         `json:"last_import_error,omitempty"`
	LastScannedCount   int            `json:"last_scanned_count"`
	LastImportedCount  int            `json:"last_imported_count"`
	LatestDayKey       string         `json:"latest_day_key"`
	IndexedFilesCount  int            `json:"indexed_files_count"`
	DailyAssetsCount   int            `json:"daily_assets_count"`
	CategoryCounts     map[string]int `json:"category_counts"`
	HealthDetected     bool           `json:"health_detected"`
	FootprintDetected  bool           `json:"footprint_detected"`
	LatestHealthDay    string         `json:"latest_health_day,omitempty"`
	LatestFootprintDay string         `json:"latest_footprint_day,omitempty"`
}

func (s *Store) GetOSSObjectIndexMap(ctx context.Context) (map[string]OSSObjectIndex, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT object_key, day_key, category, etag, last_modified, size_bytes, extracted_at, status, error_msg
		FROM oss_object_index;`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[string]OSSObjectIndex)
	for rows.Next() {
		var rec OSSObjectIndex
		if err := rows.Scan(
			&rec.ObjectKey, &rec.DayKey, &rec.Category, &rec.ETag,
			&rec.LastModified, &rec.SizeBytes, &rec.ExtractedAt, &rec.Status, &rec.ErrorMsg,
		); err != nil {
			return nil, err
		}
		out[rec.ObjectKey] = rec
	}
	return out, rows.Err()
}

func (s *Store) UpsertOSSObjectIndex(ctx context.Context, rec OSSObjectIndex) error {
	_, err := s.db.ExecContext(ctx, `
		INSERT INTO oss_object_index(
			object_key, day_key, category, etag, last_modified, size_bytes, extracted_at, status, error_msg
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(object_key) DO UPDATE SET
			day_key = excluded.day_key,
			category = excluded.category,
			etag = excluded.etag,
			last_modified = excluded.last_modified,
			size_bytes = excluded.size_bytes,
			extracted_at = excluded.extracted_at,
			status = excluded.status,
			error_msg = excluded.error_msg;`,
		rec.ObjectKey, rec.DayKey, rec.Category, rec.ETag,
		rec.LastModified, rec.SizeBytes, rec.ExtractedAt, rec.Status, rec.ErrorMsg,
	)
	return err
}

func (s *Store) UpsertXiaoerDailyAsset(ctx context.Context, asset XiaoerDailyAsset) error {
	if strings.TrimSpace(asset.DayKey) == "" || strings.TrimSpace(asset.Kind) == "" || strings.TrimSpace(asset.SourceKey) == "" {
		return fmt.Errorf("xiaoer asset requires day_key, kind, and source_key")
	}
	raw := []byte(asset.Payload)
	if len(raw) == 0 {
		raw = []byte("{}")
	}
	compressed, err := gzipBytes(raw)
	if err != nil {
		return fmt.Errorf("compress xiaoer asset: %w", err)
	}
	_, err = s.db.ExecContext(ctx, `
		INSERT INTO xiaoer_daily_assets(
			day_key, kind, source_key, source_etag, compressed, payload, updated_at
		) VALUES (?, ?, ?, ?, 1, ?, ?)
		ON CONFLICT(day_key, kind, source_key) DO UPDATE SET
			source_etag = excluded.source_etag,
			compressed = excluded.compressed,
			payload = excluded.payload,
			updated_at = excluded.updated_at;`,
		asset.DayKey, asset.Kind, asset.SourceKey, asset.SourceETag, compressed, asset.UpdatedAt,
	)
	return err
}

func (s *Store) ListOSSObjectIndexInRange(ctx context.Context, startDay, endDay string) ([]OSSObjectIndex, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT object_key, day_key, category, etag, last_modified, size_bytes, extracted_at, status, error_msg
		FROM oss_object_index
		WHERE day_key >= ? AND day_key <= ?
		ORDER BY day_key ASC, category ASC, object_key ASC;`, startDay, endDay)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]OSSObjectIndex, 0)
	for rows.Next() {
		var rec OSSObjectIndex
		if err := rows.Scan(
			&rec.ObjectKey, &rec.DayKey, &rec.Category, &rec.ETag,
			&rec.LastModified, &rec.SizeBytes, &rec.ExtractedAt, &rec.Status, &rec.ErrorMsg,
		); err != nil {
			return nil, err
		}
		out = append(out, rec)
	}
	return out, rows.Err()
}

func (s *Store) ListXiaoerAssetsInRange(ctx context.Context, startDay, endDay string) ([]XiaoerDailyAsset, error) {
	rows, err := s.db.QueryContext(ctx, `
		SELECT day_key, kind, source_key, source_etag, compressed, payload, updated_at
		FROM xiaoer_daily_assets
		WHERE day_key >= ? AND day_key <= ?
		ORDER BY day_key ASC, kind ASC, source_key ASC;`, startDay, endDay)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]XiaoerDailyAsset, 0)
	for rows.Next() {
		var a XiaoerDailyAsset
		var compressed int
		var blob []byte
		if err := rows.Scan(&a.DayKey, &a.Kind, &a.SourceKey, &a.SourceETag, &compressed, &blob, &a.UpdatedAt); err != nil {
			return nil, err
		}
		if compressed != 0 {
			plain, err := gunzipBytes(blob)
			if err != nil {
				return nil, fmt.Errorf("decompress xiaoer asset %s: %w", a.SourceKey, err)
			}
			a.Payload = json.RawMessage(plain)
		} else {
			a.Payload = json.RawMessage(blob)
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

func (s *Store) XiaoerStatusStats(ctx context.Context) (XiaoerStatus, error) {
	st := XiaoerStatus{
		CategoryCounts: map[string]int{},
	}
	_, _ = fmt.Sscanf(s.GetMeta(ctx, "xiaoer_last_import_at"), "%d", &st.LastImportAt)
	st.LastImportRunDate = s.GetMeta(ctx, "xiaoer_last_import_date")
	st.LastImportStatus = s.GetMeta(ctx, "xiaoer_last_import_status")
	st.LastImportError = s.GetMeta(ctx, "xiaoer_last_import_error")
	_, _ = fmt.Sscanf(s.GetMeta(ctx, "xiaoer_last_scanned_count"), "%d", &st.LastScannedCount)
	_, _ = fmt.Sscanf(s.GetMeta(ctx, "xiaoer_last_imported_count"), "%d", &st.LastImportedCount)

	rows, err := s.db.QueryContext(ctx, `SELECT category, COUNT(*) FROM oss_object_index GROUP BY category;`)
	if err != nil {
		return st, err
	}
	for rows.Next() {
		var cat string
		var cnt int
		if err := rows.Scan(&cat, &cnt); err != nil {
			rows.Close()
			return st, err
		}
		st.CategoryCounts[cat] = cnt
		st.IndexedFilesCount += cnt
	}
	if err := rows.Close(); err != nil {
		return st, err
	}

	if err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM xiaoer_daily_assets;`).Scan(&st.DailyAssetsCount); err != nil {
		return st, err
	}
	_ = s.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(day_key), '') FROM oss_object_index WHERE day_key != '';`).Scan(&st.LatestDayKey)
	_ = s.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(day_key), '') FROM oss_object_index WHERE category = ?;`, XiaoerCategoryHealth).Scan(&st.LatestHealthDay)
	_ = s.db.QueryRowContext(ctx, `SELECT COALESCE(MAX(day_key), '') FROM oss_object_index WHERE category = ?;`, XiaoerCategoryFootprint).Scan(&st.LatestFootprintDay)
	st.HealthDetected = st.CategoryCounts[XiaoerCategoryHealth] > 0
	st.FootprintDetected = st.CategoryCounts[XiaoerCategoryFootprint] > 0
	return st, nil
}

func (s *Store) RecordXiaoerImportMeta(ctx context.Context, runAtMs int64, runDate, status, errMsg string, scanned, imported int) {
	_ = s.SetMeta(ctx, "xiaoer_last_import_at", fmt.Sprintf("%d", runAtMs))
	_ = s.SetMeta(ctx, "xiaoer_last_import_date", runDate)
	_ = s.SetMeta(ctx, "xiaoer_last_import_status", status)
	_ = s.SetMeta(ctx, "xiaoer_last_import_error", errMsg)
	_ = s.SetMeta(ctx, "xiaoer_last_scanned_count", fmt.Sprintf("%d", scanned))
	_ = s.SetMeta(ctx, "xiaoer_last_imported_count", fmt.Sprintf("%d", imported))
}

func gzipBytes(raw []byte) ([]byte, error) {
	var buf bytes.Buffer
	gz, err := gzip.NewWriterLevel(&buf, gzip.BestSpeed)
	if err != nil {
		return nil, err
	}
	if _, err := gz.Write(raw); err != nil {
		_ = gz.Close()
		return nil, err
	}
	if err := gz.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

func gunzipBytes(blob []byte) ([]byte, error) {
	gr, err := gzip.NewReader(bytes.NewReader(blob))
	if err != nil {
		return nil, err
	}
	defer gr.Close()
	return io.ReadAll(io.LimitReader(gr, 4<<20))
}

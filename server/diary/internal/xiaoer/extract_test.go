package xiaoer

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
)

func TestExtractHealthSummaryPreservesSeriesAndSleep(t *testing.T) {
	// Build a realistic 22-series Xiaoer health export (previously collapsed when len(series) > 20).
	var series []map[string]any
	series = append(series, map[string]any{
		"name":       "睡眠",
		"identifier": "HKCategoryTypeIdentifierSleepAnalysis",
		"kind":       "category",
		"samples": []map[string]any{
			// Intentionally out of order to verify chronological onset/wake calculation.
			{"start": "2026-12-21T02:00:00+08:00", "end": "2026-12-21T03:00:00+08:00", "label": "深睡", "value": "asleepDeep"},
			{"start": "2026-12-20T23:30:00+08:00", "end": "2026-12-21T00:00:00+08:00", "label": "在床", "value": "inBed"},
			{"start": "2026-12-21T00:00:00+08:00", "end": "2026-12-21T02:00:00+08:00", "label": "核心睡眠", "value": "asleepCore"},
			{"start": "2026-12-21T03:00:00+08:00", "end": "2026-12-21T03:15:00+08:00", "label": "清醒", "value": "awake"},
			{"start": "2026-12-21T03:15:00+08:00", "end": "2026-12-21T05:15:00+08:00", "label": "核心睡眠", "value": "asleepCore"},
			{"start": "2026-12-21T05:15:00+08:00", "end": "2026-12-21T06:45:00+08:00", "label": "REM", "value": "asleepREM"},
			{"start": "2026-12-21T06:45:00+08:00", "end": "2026-12-21T07:00:00+08:00", "label": "清醒", "value": "awake"},
		},
	})
	series = append(series, map[string]any{
		"name":        "步数",
		"identifier":  "HKQuantityTypeIdentifierStepCount",
		"kind":        "quantity",
		"unit":        "count",
		"aggregation": "sum",
		"samples": []map[string]any{
			{"start": "2026-12-21T08:00:00+08:00", "end": "2026-12-21T09:00:00+08:00", "value": 1200},
			{"start": "2026-12-21T12:00:00+08:00", "end": "2026-12-21T13:00:00+08:00", "value": 3450},
			{"start": "2026-12-21T18:00:00+08:00", "end": "2026-12-21T19:00:00+08:00", "value": 2100},
		},
	})
	series = append(series, map[string]any{
		"name":        "心率",
		"identifier":  "HKQuantityTypeIdentifierHeartRate",
		"kind":        "quantity",
		"unit":        "count/min",
		"aggregation": "average",
		"samples": []map[string]any{
			{"start": "2026-12-21T08:00:00+08:00", "value": 60},
			{"start": "2026-12-21T12:00:00+08:00", "value": 90},
			{"start": "2026-12-21T18:00:00+08:00", "value": 75},
		},
	})
	series = append(series, map[string]any{
		"name":        "体重",
		"identifier":  "HKQuantityTypeIdentifierBodyMass",
		"kind":        "quantity",
		"unit":        "kg",
		"aggregation": "latest",
		"samples": []map[string]any{
			{"start": "2026-12-21T07:30:00+08:00", "value": 70.2},
			{"start": "2026-12-21T21:00:00+08:00", "value": 70.8},
		},
	})
	series = append(series, map[string]any{
		"name":        "静息心率",
		"identifier":  "HKQuantityTypeIdentifierRestingHeartRate",
		"kind":        "quantity",
		"unit":        "count/min",
		"aggregation": "min",
		"samples": []map[string]any{
			{"start": "2026-12-21T04:00:00+08:00", "value": 54},
			{"start": "2026-12-21T06:00:00+08:00", "value": 58},
		},
	})
	series = append(series, map[string]any{
		"name":        "峰值功率",
		"identifier":  "HKQuantityTypeIdentifierRunningPower",
		"kind":        "quantity",
		"unit":        "W",
		"aggregation": "max",
		"samples": []map[string]any{
			{"start": "2026-12-21T19:00:00+08:00", "value": 180},
			{"start": "2026-12-21T19:10:00+08:00", "value": 240},
		},
	})
	// Unknown aggregation should fall back to sum + count.
	series = append(series, map[string]any{
		"name":        "神秘指标",
		"identifier":  "HKQuantityTypeIdentifierMystery",
		"kind":        "quantity",
		"unit":        "pt",
		"aggregation": "custom_unknown",
		"samples": []map[string]any{
			{"value": 1.5},
			{"value": 2.5},
		},
	})
	// Pad to 22 series items to exceed the old >20 compactValue cap.
	for i := len(series); i < 22; i++ {
		series = append(series, map[string]any{
			"name":        fmt.Sprintf("指标%02d", i+1),
			"identifier":  fmt.Sprintf("HKQuantityTypeIdentifierMetric%02d", i+1),
			"kind":        "quantity",
			"unit":        "kcal",
			"aggregation": "sum",
			"samples": []map[string]any{
				{"start": "2026-12-21T09:00:00+08:00", "value": i + 10},
				{"start": "2026-12-21T10:00:00+08:00", "value": i + 20},
			},
		})
	}

	raw, err := json.Marshal(map[string]any{
		"date":     "2026-12-21",
		"timezone": "Asia/Shanghai",
		"series":   series,
	})
	if err != nil {
		t.Fatalf("marshal input: %v", err)
	}

	gotRaw, err := ExtractHealthSummary(raw, ".json", "健康/2026/12/21/health.json", "2026-12-21")
	if err != nil {
		t.Fatalf("ExtractHealthSummary failed: %v", err)
	}
	gotStr := string(gotRaw)
	if strings.Contains(gotStr, `"samples"`) {
		t.Fatalf("raw samples array must not remain in health summary: %s", gotStr)
	}
	if len(gotRaw) > 6*1024 {
		t.Fatalf("health summary too large (%d bytes); expected compact <= 6KB", len(gotRaw))
	}

	var out map[string]any
	if err := json.Unmarshal(gotRaw, &out); err != nil {
		t.Fatalf("unmarshal output: %v", err)
	}

	// Verify structured sleep summary.
	sleep, ok := out["sleep"].(map[string]any)
	if !ok {
		t.Fatalf("missing top-level sleep summary: %s", gotStr)
	}
	if sleep["start"] != "2026-12-21T00:00:00+08:00" {
		t.Fatalf("sleep.start = %v, want 2026-12-21T00:00:00+08:00", sleep["start"])
	}
	if sleep["end"] != "2026-12-21T06:45:00+08:00" {
		t.Fatalf("sleep.end = %v, want 2026-12-21T06:45:00+08:00", sleep["end"])
	}
	// Core (120 + 120) + Deep (60) + REM (90) = 390 minutes; awake/inBed excluded.
	if sleep["total_minutes"] != float64(390) {
		t.Fatalf("sleep.total_minutes = %v, want 390", sleep["total_minutes"])
	}
	stages, ok := sleep["stages"].(map[string]any)
	if !ok {
		t.Fatalf("missing sleep.stages: %+v", sleep)
	}
	wantStages := map[string]float64{
		"核心睡眠": 240,
		"深睡":   60,
		"REM":  90,
		"清醒":   30,
		"在床":   30,
	}
	for label, wantMin := range wantStages {
		if stages[label] != wantMin {
			t.Fatalf("sleep.stages[%q] = %v, want %v", label, stages[label], wantMin)
		}
	}

	// Verify all 22 series entries are preserved by name (not collapsed to {count: 22}).
	outSeries, ok := out["series"].([]any)
	if !ok || len(outSeries) != 22 {
		t.Fatalf("expected 22 series items, got %T len=%d: %s", out["series"], len(outSeries), gotStr)
	}
	byName := map[string]map[string]any{}
	for _, it := range outSeries {
		m := it.(map[string]any)
		byName[m["name"].(string)] = m
	}

	if byName["睡眠"]["total_minutes"] != float64(390) || byName["睡眠"]["sample_count"] != float64(7) {
		t.Fatalf("unexpected sleep series entry: %+v", byName["睡眠"])
	}
	if byName["步数"]["sum"] != float64(6750) || byName["步数"]["count"] != float64(3) {
		t.Fatalf("unexpected steps entry: %+v", byName["步数"])
	}
	if byName["心率"]["avg"] != float64(75) || byName["心率"]["min"] != float64(60) || byName["心率"]["max"] != float64(90) || byName["心率"]["count"] != float64(3) {
		t.Fatalf("unexpected heart rate entry: %+v", byName["心率"])
	}
	if byName["体重"]["latest"] != float64(70.8) || byName["体重"]["count"] != float64(2) {
		t.Fatalf("unexpected weight entry: %+v", byName["体重"])
	}
	if byName["静息心率"]["min"] != float64(54) || byName["静息心率"]["count"] != float64(2) {
		t.Fatalf("unexpected resting HR entry: %+v", byName["静息心率"])
	}
	if byName["峰值功率"]["max"] != float64(240) || byName["峰值功率"]["count"] != float64(2) {
		t.Fatalf("unexpected peak power entry: %+v", byName["峰值功率"])
	}
	if byName["神秘指标"]["sum"] != float64(4) || byName["神秘指标"]["count"] != float64(2) {
		t.Fatalf("unexpected fallback aggregation entry: %+v", byName["神秘指标"])
	}
	if _, ok := byName["指标22"]; !ok {
		t.Fatalf("expected 22nd series item to be preserved")
	}

	t.Logf("compact health summary size=%d bytes; sleep=%v", len(gotRaw), sleep)
}

func TestExtractHealthSummaryNestedDataSeries(t *testing.T) {
	raw := []byte(`{
		"data": {
			"series": [
				{
					"name": "睡眠",
					"identifier": "HKCategoryTypeIdentifierSleepAnalysis",
					"samples": [
						{"start": "2026-12-22T01:00:00+08:00", "end": "2026-12-22T02:30:00+08:00", "label": "核心睡眠"}
					]
				}
			]
		}
	}`)
	gotRaw, err := ExtractHealthSummary(raw, ".json", "健康/2026/12/22/health.json", "2026-12-22")
	if err != nil {
		t.Fatalf("ExtractHealthSummary failed: %v", err)
	}
	var out map[string]any
	if err := json.Unmarshal(gotRaw, &out); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	sleep, ok := out["sleep"].(map[string]any)
	if !ok || sleep["total_minutes"] != float64(90) {
		t.Fatalf("expected nested sleep summary with 90 minutes, got %s", string(gotRaw))
	}
}

package xiaoer

import (
	"encoding/json"
	"math"
	"path"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"jiyibi-diary/internal/store"
)

const (
	// UnattributedStatus marks all Xiaoer audio-derived summaries/transcripts because
	// Xiaoer's speaker recognition / isMe flag is NOT calibrated (loud colleagues get mislabeled as the user).
	UnattributedStatus  = "unattributed_speaker_uncalibrated"
	UnattributedWarning = "小耳说话人声纹未校准，isMe 标记不可靠（可能是同事发言）；未经 用户 确认，不可作本人事实、日记素材或直接入账依据"
)

var (
	reSlashDate   = regexp.MustCompile(`(20\d{2})[/\-_](0[1-9]|1[0-2])[/\-_](0[1-9]|[12]\d|3[01])`)
	reCompactDate = regexp.MustCompile(`(?:^|[^0-9])(20\d{2})(0[1-9]|1[0-2])(0[1-9]|[12]\d|3[01])(?:[^0-9]|$)`)
)

// DetectDayKey extracts a validated YYYY-MM-DD date from objectKey, falling back to fallback time.
func DetectDayKey(objectKey string, fallback time.Time, loc *time.Location) string {
	if m := reSlashDate.FindStringSubmatch(objectKey); len(m) == 4 {
		cand := m[1] + "-" + m[2] + "-" + m[3]
		if _, err := time.Parse("2006-01-02", cand); err == nil {
			return cand
		}
	}
	if m := reCompactDate.FindStringSubmatch(objectKey); len(m) == 4 {
		cand := m[1] + "-" + m[2] + "-" + m[3]
		if _, err := time.Parse("2006-01-02", cand); err == nil {
			return cand
		}
	}
	if !fallback.IsZero() {
		if loc == nil {
			loc = time.UTC
		}
		return fallback.In(loc).Format("2006-01-02")
	}
	return ""
}

// ClassifyObject categorizes a Xiaoer OSS object key.
// Checks basename first so "饭耳/记录/2026/12/21/饭耳总结.json" classifies as summary, not transcript.
func ClassifyObject(objectKey string) string {
	base := strings.ToLower(path.Base(objectKey))
	if cat := matchCategory(base); cat != "" {
		return cat
	}
	full := strings.ToLower(objectKey)
	if cat := matchCategory(full); cat != "" {
		return cat
	}
	return store.XiaoerCategoryOther
}

func matchCategory(s string) string {
	if containsAny(s, "健康", "health", "sleep", "睡眠", "heart", "心率", "steps", "步数", "hrv", "workout", "体征", "vitals", "spo2", "血氧", "体重", "weight") {
		return store.XiaoerCategoryHealth
	}
	if containsAny(s, "足迹", "footprint", "location", "track", "轨迹", "行程", "地点", "gps", "定位", "checkin", "签到") {
		return store.XiaoerCategoryFootprint
	}
	if containsAny(s, "总结", "summary") {
		return store.XiaoerCategorySummary
	}
	if containsAny(s, "清单", "manifest") {
		return store.XiaoerCategoryManifest
	}
	if containsAny(s, "记录", "transcript", "record") {
		return store.XiaoerCategoryTranscript
	}
	return ""
}

func containsAny(s string, subs ...string) bool {
	for _, sub := range subs {
		if strings.Contains(s, sub) {
			return true
		}
	}
	return false
}

func truncateRunes(s string, max int) string {
	s = strings.TrimSpace(s)
	if max <= 0 || utf8.RuneCountInString(s) <= max {
		return s
	}
	r := []rune(s)
	return strings.TrimSpace(string(r[:max])) + "…"
}

func asString(v any) string {
	switch x := v.(type) {
	case string:
		return strings.TrimSpace(x)
	case json.Number:
		return x.String()
	default:
		return ""
	}
}

func firstString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if s := asString(m[k]); s != "" {
			return s
		}
	}
	return ""
}

func firstAny(m map[string]any, keys ...string) any {
	for _, k := range keys {
		if v, ok := m[k]; ok && v != nil {
			return v
		}
	}
	return nil
}

func asSlice(v any) []any {
	if s, ok := v.([]any); ok {
		return s
	}
	return nil
}

func asMap(v any) map[string]any {
	if m, ok := v.(map[string]any); ok {
		return m
	}
	return nil
}

func decodeJSONMap(raw []byte) (map[string]any, bool) {
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.UseNumber()
	var root any
	if err := dec.Decode(&root); err != nil {
		return nil, false
	}
	if m, ok := root.(map[string]any); ok {
		return m, true
	}
	if arr, ok := root.([]any); ok {
		return map[string]any{"items": arr}, true
	}
	return nil, false
}

func findList(root map[string]any, listKeys ...string) []any {
	for _, k := range listKeys {
		if s := asSlice(root[k]); len(s) > 0 {
			return s
		}
	}
	for _, wrap := range []string{"day", "data", "result", "summary"} {
		if sub := asMap(root[wrap]); sub != nil {
			for _, k := range listKeys {
				if s := asSlice(sub[k]); len(s) > 0 {
					return s
				}
			}
		}
	}
	return nil
}

func findOverviewMap(root map[string]any) map[string]any {
	for _, wrap := range []string{"day", "summary", "data", "result"} {
		if sub := asMap(root[wrap]); sub != nil {
			if firstString(sub, "title", "summary", "overview", "abstract") != "" || len(asSlice(sub["cards"])) > 0 || len(asSlice(sub["periods"])) > 0 {
				return sub
			}
		}
	}
	return root
}

// ExtractSummary extracts only structured cards/periods/overview without dumping verbatim text.
// Xiaoer speaker/isMe labels are uncalibrated and unreliable.
// Every summary/card/period is strictly tagged as unattributed and excluded from automatic diary,
// consumption-context, or missed-expense pipelines until the user explicitly confirms it.
func ExtractSummary(raw []byte, ext, objectKey, dayKey string) (json.RawMessage, error) {
	ext = strings.ToLower(ext)
	if ext != ".json" {
		// Compact markdown/text outline only (never copy full body into SQLite).
		lines := strings.Split(string(raw), "\n")
		headings := make([]string, 0, 12)
		for _, ln := range lines {
			t := strings.TrimSpace(ln)
			if strings.HasPrefix(t, "#") {
				headings = append(headings, truncateRunes(t, 120))
				if len(headings) >= 20 {
					break
				}
			}
		}
		out := map[string]any{
			"day_key":                   dayKey,
			"object_key":                objectKey,
			"format":                    strings.TrimPrefix(ext, "."),
			"headings":                  headings,
			"preview":                   truncateRunes(string(raw), 400),
			"attribution_status":        UnattributedStatus,
			"attribution_warning":       UnattributedWarning,
			"is_me_trusted":             false,
			"excluded_from_auto_use":    true,
			"allow_auto_diary":          false,
			"allow_auto_context":        false,
			"allow_auto_missed_expense": false,
		}
		return json.Marshal(out)
	}

	root, ok := decodeJSONMap(raw)
	if !ok {
		return json.Marshal(map[string]any{"day_key": dayKey, "object_key": objectKey, "parse_error": "invalid_json"})
	}
	overview := findOverviewMap(root)
	out := map[string]any{
		"day_key":                   dayKey,
		"object_key":                objectKey,
		"attribution_status":        UnattributedStatus,
		"attribution_warning":       UnattributedWarning,
		"is_me_trusted":             false,
		"excluded_from_auto_use":    true,
		"allow_auto_diary":          false,
		"allow_auto_context":        false,
		"allow_auto_missed_expense": false,
	}
	if title := firstString(overview, "title", "headline"); title != "" {
		out["title"] = truncateRunes(title, 160)
	} else if title := firstString(root, "title", "headline"); title != "" {
		out["title"] = truncateRunes(title, 160)
	}
	if sum := firstString(overview, "summary", "overview", "abstract", "brief"); sum != "" {
		out["summary"] = truncateRunes(sum, 600)
	} else if sum := firstString(root, "summary", "overview", "abstract", "brief"); sum != "" {
		out["summary"] = truncateRunes(sum, 600)
	}

	rawCards := findList(root, "cards", "highlights", "key_points")
	if len(rawCards) > 0 {
		cards := make([]map[string]any, 0, min(len(rawCards), 40))
		for _, item := range rawCards {
			if len(cards) >= 40 {
				break
			}
			if s := asString(item); s != "" {
				cards = append(cards, map[string]any{"summary": truncateRunes(s, 300)})
				continue
			}
			m := asMap(item)
			if m == nil {
				continue
			}
			card := map[string]any{}
			if v := firstString(m, "title", "label", "heading", "name"); v != "" {
				card["title"] = truncateRunes(v, 120)
			}
			if v := firstString(m, "summary", "content", "text", "body", "description", "brief"); v != "" {
				card["summary"] = truncateRunes(v, 500)
			}
			if v := firstString(m, "period", "time", "time_range", "start_time", "started_at", "start"); v != "" {
				card["time"] = truncateRunes(v, 64)
			}
			if v := firstString(m, "end_time", "ended_at", "end"); v != "" {
				card["end_time"] = truncateRunes(v, 64)
			}
			if v := firstString(m, "category", "type", "topic"); v != "" {
				card["category"] = truncateRunes(v, 40)
			}
			if tags := asSlice(m["tags"]); len(tags) > 0 {
				ts := make([]string, 0, min(len(tags), 8))
				for _, t := range tags {
					if sv := asString(t); sv != "" {
						ts = append(ts, truncateRunes(sv, 32))
					}
					if len(ts) >= 8 {
						break
					}
				}
				if len(ts) > 0 {
					card["tags"] = ts
				}
			}
			if len(card) > 0 {
				// Quarantine all Xiaoer dialogue-derived cards from auto use.
				card["attribution_status"] = UnattributedStatus
				card["is_me_trusted"] = false
				card["is_dialogue_summary"] = true
				cards = append(cards, card)
			}
		}
		if len(cards) > 0 {
			out["cards"] = cards
		}
	}

	rawPeriods := findList(root, "periods", "timeline", "time_blocks")
	if len(rawPeriods) > 0 {
		periods := make([]map[string]any, 0, min(len(rawPeriods), 48))
		for _, item := range rawPeriods {
			if len(periods) >= 48 {
				break
			}
			m := asMap(item)
			if m == nil {
				continue
			}
			p := map[string]any{}
			if v := firstString(m, "period", "label", "time", "time_range", "window", "slot"); v != "" {
				p["period"] = truncateRunes(v, 64)
			}
			if v := firstString(m, "start", "start_time", "started_at", "from"); v != "" {
				p["start"] = truncateRunes(v, 48)
			}
			if v := firstString(m, "end", "end_time", "ended_at", "to"); v != "" {
				p["end"] = truncateRunes(v, 48)
			}
			if v := firstString(m, "title", "topic", "name"); v != "" {
				p["title"] = truncateRunes(v, 120)
			}
			if v := firstString(m, "summary", "content", "description", "brief"); v != "" {
				p["summary"] = truncateRunes(v, 400)
			}
			if len(p) > 0 {
				// Quarantine all Xiaoer period summaries from auto diary/context/missed-expense use.
				p["attribution_status"] = UnattributedStatus
				p["is_me_trusted"] = false
				p["is_dialogue_summary"] = true
				periods = append(periods, p)
			}
		}
		if len(periods) > 0 {
			out["periods"] = periods
		}
	}

	return json.Marshal(out)
}

// ExtractConversations extracts only conversation index metadata (title, summary, time window, counts).
// Verbatim utterances/segments/transcripts are intentionally DROPPED.
// NEVER filter, include, or exclude records based on isMe/is_me.
// Every conversation is marked unattributed because speaker diarization/voiceprint is uncalibrated.
func ExtractConversations(raw []byte, objectKey, dayKey string) (json.RawMessage, error) {
	root, ok := decodeJSONMap(raw)
	if !ok {
		return json.Marshal(map[string]any{"day_key": dayKey, "object_key": objectKey, "parse_error": "invalid_json"})
	}
	items := findList(root, "conversations", "records", "sessions", "entries", "items")
	convs := make([]map[string]any, 0, min(len(items), 100))
	for _, it := range items {
		if len(convs) >= 100 {
			break
		}
		m := asMap(it)
		if m == nil {
			continue
		}
		c := map[string]any{
			"attribution_status":        UnattributedStatus,
			"is_me_trusted":             false,
			"excluded_from_auto_use":    true,
			"allow_auto_diary":          false,
			"allow_auto_context":        false,
			"allow_auto_missed_expense": false,
		}
		if v := firstString(m, "id", "conversation_id", "session_id", "record_id"); v != "" {
			c["id"] = truncateRunes(v, 80)
		}
		if v := firstString(m, "title", "topic", "headline", "name"); v != "" {
			c["title"] = truncateRunes(v, 160)
		}
		if v := firstString(m, "summary", "abstract", "brief", "description"); v != "" {
			c["summary"] = truncateRunes(v, 500)
		}
		if v := firstString(m, "time_range", "period", "window"); v != "" {
			c["time_range"] = truncateRunes(v, 64)
		}
		if v := firstString(m, "start_time", "started_at", "start", "begin_time"); v != "" {
			c["start"] = truncateRunes(v, 48)
		}
		if v := firstString(m, "end_time", "ended_at", "end", "finish_time"); v != "" {
			c["end"] = truncateRunes(v, 48)
		}
		if v := firstAny(m, "duration", "duration_sec", "duration_seconds", "duration_ms"); v != nil {
			c["duration"] = v
		}
		// Keep counts only — NEVER copy verbatim transcript arrays or trust isMe/speaker labels.
		sawIsMeLabel := false
		speakerSet := map[string]struct{}{}
		for _, arrKey := range []string{"segments", "utterances", "sentences", "messages", "turns", "lines"} {
			if arr := asSlice(m[arrKey]); len(arr) > 0 {
				c["segment_count"] = len(arr)
				for _, seg := range arr {
					sm := asMap(seg)
					if sm == nil {
						continue
					}
					if _, hasIsMe := sm["isMe"]; hasIsMe {
						sawIsMeLabel = true
					}
					if _, hasIsMeSnake := sm["is_me"]; hasIsMeSnake {
						sawIsMeLabel = true
					}
					if sp := firstString(sm, "speaker", "speaker_id", "role"); sp != "" {
						speakerSet[sp] = struct{}{}
					}
				}
				break
			}
		}
		if sawIsMeLabel {
			c["has_uncalibrated_speaker_labels"] = true
		}
		if len(speakerSet) > 0 {
			c["speaker_count"] = len(speakerSet)
			c["is_multi_speaker"] = len(speakerSet) > 1
		}
		if len(c) > 0 {
			convs = append(convs, c)
		}
	}
	return json.Marshal(map[string]any{
		"day_key":                   dayKey,
		"object_key":                objectKey,
		"attribution_status":        UnattributedStatus,
		"attribution_warning":       UnattributedWarning,
		"is_me_trusted":             false,
		"excluded_from_auto_use":    true,
		"allow_auto_diary":          false,
		"allow_auto_context":        false,
		"allow_auto_missed_expense": false,
		"conversation_count":        len(convs),
		"conversations":             convs,
	})
}

// ExtractManifest extracts a compact recording manifest index.
func ExtractManifest(raw []byte, objectKey, dayKey string) (json.RawMessage, error) {
	root, ok := decodeJSONMap(raw)
	if !ok {
		return json.Marshal(map[string]any{"day_key": dayKey, "object_key": objectKey, "parse_error": "invalid_json"})
	}
	items := findList(root, "recordings", "files", "items", "entries", "records")
	outItems := make([]map[string]any, 0, min(len(items), 100))
	for _, it := range items {
		if len(outItems) >= 100 {
			break
		}
		m := asMap(it)
		if m == nil {
			continue
		}
		rec := map[string]any{}
		if v := firstString(m, "id", "recording_id"); v != "" {
			rec["id"] = truncateRunes(v, 80)
		}
		if v := firstString(m, "name", "filename", "file", "title"); v != "" {
			rec["name"] = truncateRunes(v, 140)
		}
		if v := firstString(m, "start_time", "started_at", "start", "time", "created_at"); v != "" {
			rec["time"] = truncateRunes(v, 48)
		}
		if v := firstAny(m, "duration", "duration_sec", "duration_seconds", "duration_ms"); v != nil {
			rec["duration"] = v
		}
		if v := firstAny(m, "size", "size_bytes"); v != nil {
			rec["size"] = v
		}
		if len(rec) > 0 {
			outItems = append(outItems, rec)
		}
	}
	return json.Marshal(map[string]any{
		"day_key":         dayKey,
		"object_key":      objectKey,
		"recording_count": len(outItems),
		"recordings":      outItems,
	})
}

// ExtractHealthSummary extracts compact numeric/scalar health metrics and structured
// sleep analysis summaries while dropping raw sample arrays so series are never collapsed away.
func ExtractHealthSummary(raw []byte, ext, objectKey, dayKey string) (json.RawMessage, error) {
	ext = strings.ToLower(ext)
	if ext != ".json" {
		return extractCompactTextAsset(raw, ext, objectKey, dayKey)
	}
	root, ok := decodeJSONMap(raw)
	if !ok {
		return json.Marshal(map[string]any{"day_key": dayKey, "object_key": objectKey, "parse_error": "invalid_json"})
	}
	out := make(map[string]any, min(len(root)+3, 64))
	var sleepSummary map[string]any
	count := 0
	for k, v := range root {
		if k == "series" {
			if rawSeries := asSlice(v); rawSeries != nil {
				items, sleep := summarizeHealthSeries(rawSeries)
				out["series"] = items
				if sleep != nil && sleepSummary == nil {
					sleepSummary = sleep
				}
				continue
			}
		}
		if sub := asMap(v); sub != nil && (k == "data" || k == "day" || k == "result") {
			if rawSeries := asSlice(sub["series"]); rawSeries != nil {
				compacted := compactMapSkippingKey(sub, 2, "series")
				items, sleep := summarizeHealthSeries(rawSeries)
				compacted["series"] = items
				if sleep != nil && sleepSummary == nil {
					sleepSummary = sleep
				}
				out[k] = compacted
				count++
				continue
			}
		}
		if count >= 60 {
			out["_truncated_fields"] = len(root) - count
			break
		}
		out[k] = compactValue(v, 1)
		count++
	}
	if sleepSummary != nil {
		out["sleep"] = sleepSummary
	}
	out["day_key"] = dayKey
	out["object_key"] = objectKey
	return json.Marshal(out)
}

const maxHealthSeriesItems = 120

func compactMapSkippingKey(m map[string]any, depth int, skipKey string) map[string]any {
	out := make(map[string]any, min(len(m), 60))
	count := 0
	for k, val := range m {
		if k == skipKey {
			continue
		}
		if count >= 60 {
			out["_truncated_fields"] = len(m) - count
			break
		}
		out[k] = compactValue(val, depth)
		count++
	}
	return out
}

func summarizeHealthSeries(rawSeries []any) ([]map[string]any, map[string]any) {
	limit := min(len(rawSeries), maxHealthSeriesItems)
	items := make([]map[string]any, 0, limit)
	var primarySleep map[string]any
	var primarySleepSamples int

	for i := 0; i < limit; i++ {
		sm := asMap(rawSeries[i])
		if sm == nil {
			continue
		}
		name := firstString(sm, "name", "label", "title", "display_name", "displayName")
		identifier := firstString(sm, "identifier", "type", "hk_type", "hkType", "metric", "id", "key")
		kind := firstString(sm, "kind", "data_type", "dataType")
		unit := firstString(sm, "unit", "units")
		agg := firstString(sm, "aggregation", "agg", "stat", "method")
		samples := asSlice(sm["samples"])

		entry := map[string]any{}
		if name != "" {
			entry["name"] = truncateRunes(name, 80)
		}
		if identifier != "" {
			entry["identifier"] = truncateRunes(identifier, 120)
		}
		if kind != "" {
			entry["kind"] = truncateRunes(kind, 32)
		}
		if unit != "" {
			entry["unit"] = truncateRunes(unit, 32)
		}
		if agg != "" {
			entry["aggregation"] = truncateRunes(agg, 32)
		}

		// Preserve scalar summary fields if the source already provided them, never raw samples.
		for k, v := range sm {
			switch k {
			case "samples", "name", "label", "title", "display_name", "displayName",
				"identifier", "type", "hk_type", "hkType", "metric", "id", "key",
				"kind", "data_type", "dataType", "unit", "units",
				"aggregation", "agg", "stat", "method":
				continue
			}
			switch v.(type) {
			case nil, bool, json.Number, float64, int, int64:
				entry[k] = v
			case string:
				entry[k] = truncateRunes(v.(string), 120)
			}
		}

		if isSleepSeries(name, identifier) {
			sleep := summarizeSleepSamples(samples)
			if len(samples) > 0 {
				entry["sample_count"] = len(samples)
			}
			if sleep != nil {
				if v, ok := sleep["start"]; ok {
					entry["start"] = v
				}
				if v, ok := sleep["end"]; ok {
					entry["end"] = v
				}
				if v, ok := sleep["total_minutes"]; ok {
					entry["total_minutes"] = v
				}
				isExactHK := strings.EqualFold(identifier, "HKCategoryTypeIdentifierSleepAnalysis")
				if primarySleep == nil || isExactHK || len(samples) > primarySleepSamples {
					primarySleep = sleep
					primarySleepSamples = len(samples)
				}
			}
			if len(entry) > 0 {
				items = append(items, entry)
			}
			continue
		}

		if len(samples) > 0 {
			if stats := summarizeHealthSamples(samples, agg); len(stats) > 0 {
				for sk, sv := range stats {
					entry[sk] = sv
				}
			} else {
				entry["count"] = len(samples)
			}
		}
		if len(entry) > 0 {
			items = append(items, entry)
		}
	}
	return items, primarySleep
}

func isSleepSeries(name, identifier string) bool {
	li := strings.ToLower(identifier)
	ln := strings.ToLower(name)
	return strings.Contains(li, "sleep") ||
		strings.Contains(li, "睡眠") ||
		strings.Contains(ln, "sleep") ||
		strings.Contains(ln, "睡眠")
}

func summarizeSleepSamples(samples []any) map[string]any {
	if len(samples) == 0 {
		return nil
	}
	stages := make(map[string]float64)
	var totalSleepMin float64

	var (
		hasSleepWindow bool
		sleepStart     time.Time
		sleepStartRaw  string
		sleepEnd       time.Time
		sleepEndRaw    string

		hasAnyWindow bool
		anyStart     time.Time
		anyStartRaw  string
		anyEnd       time.Time
		anyEndRaw    string
	)

	for _, raw := range samples {
		sm := asMap(raw)
		if sm == nil {
			continue
		}
		label := firstString(sm, "label", "stage", "category", "name")
		valStr := asHealthValueString(sm["value"])
		stageKey := label
		if stageKey == "" {
			stageKey = valStr
		}
		if stageKey == "" {
			stageKey = "unknown"
		}
		stageKey = truncateRunes(stageKey, 40)

		startRaw := firstString(sm, "start", "start_time", "startDate", "started_at", "from")
		endRaw := firstString(sm, "end", "end_time", "endDate", "ended_at", "to")
		st, stOK := parseHealthTime(startRaw)
		et, etOK := parseHealthTime(endRaw)

		durMin := 0.0
		hasDur := false
		if stOK && etOK && et.After(st) {
			durMin = et.Sub(st).Minutes()
			hasDur = true
		} else if d, ok := extractSampleDurationMinutes(sm); ok {
			durMin = d
			hasDur = true
		}

		if hasDur {
			stages[stageKey] += durMin
		} else if _, exists := stages[stageKey]; !exists {
			stages[stageKey] = 0
		}

		nonSleep := isNonSleepStage(label, valStr)
		if hasDur && !nonSleep {
			totalSleepMin += durMin
		}

		if startRaw != "" || endRaw != "" {
			if !hasAnyWindow {
				hasAnyWindow = true
				anyStart, anyStartRaw = st, startRaw
				anyEnd, anyEndRaw = et, endRaw
			} else {
				if startRaw != "" && ((stOK && (anyStart.IsZero() || st.Before(anyStart))) || (!stOK && anyStartRaw == "")) {
					anyStart, anyStartRaw = st, startRaw
				}
				if endRaw != "" && ((etOK && (anyEnd.IsZero() || et.After(anyEnd))) || (!etOK && anyEndRaw == "")) {
					anyEnd, anyEndRaw = et, endRaw
				}
			}
			if !nonSleep {
				if !hasSleepWindow {
					hasSleepWindow = true
					sleepStart, sleepStartRaw = st, startRaw
					sleepEnd, sleepEndRaw = et, endRaw
				} else {
					if startRaw != "" && ((stOK && (sleepStart.IsZero() || st.Before(sleepStart))) || (!stOK && sleepStartRaw == "")) {
						sleepStart, sleepStartRaw = st, startRaw
					}
					if endRaw != "" && ((etOK && (sleepEnd.IsZero() || et.After(sleepEnd))) || (!etOK && sleepEndRaw == "")) {
						sleepEnd, sleepEndRaw = et, endRaw
					}
				}
			}
		}
	}

	if len(stages) == 0 && !hasAnyWindow {
		return nil
	}
	roundedStages := make(map[string]float64, len(stages))
	for k, v := range stages {
		roundedStages[k] = round1(v)
	}
	out := map[string]any{
		"total_minutes": round1(totalSleepMin),
		"stages":        roundedStages,
	}
	if hasSleepWindow {
		if sleepStartRaw != "" {
			out["start"] = sleepStartRaw
		}
		if sleepEndRaw != "" {
			out["end"] = sleepEndRaw
		}
	} else if hasAnyWindow {
		if anyStartRaw != "" {
			out["start"] = anyStartRaw
		}
		if anyEndRaw != "" {
			out["end"] = anyEndRaw
		}
	}
	return out
}

func isNonSleepStage(label, valStr string) bool {
	l := strings.ToLower(strings.TrimSpace(label))
	v := strings.ToLower(strings.TrimSpace(valStr))
	for _, s := range []string{l, v} {
		if s == "" {
			continue
		}
		if strings.Contains(s, "清醒") || strings.Contains(s, "唤醒") ||
			strings.Contains(s, "awake") ||
			strings.Contains(s, "在床") || strings.Contains(s, "卧床") ||
			strings.Contains(s, "inbed") || strings.Contains(s, "in_bed") || strings.Contains(s, "in bed") {
			return true
		}
	}
	// Apple HKCategoryValueSleepAnalysis numeric codes: 0 = inBed, 2 = awake.
	if l == "" && (v == "0" || v == "2") {
		return true
	}
	return false
}

func asHealthValueString(v any) string {
	switch x := v.(type) {
	case string:
		return strings.TrimSpace(x)
	case json.Number:
		return x.String()
	case float64:
		return strconv.FormatFloat(x, 'f', -1, 64)
	case int:
		return strconv.Itoa(x)
	case int64:
		return strconv.FormatInt(x, 10)
	default:
		return ""
	}
}

func parseHealthTime(raw string) (time.Time, bool) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return time.Time{}, false
	}
	layouts := []string{
		time.RFC3339Nano,
		time.RFC3339,
		"2006-01-02T15:04:05-0700",
		"2006-01-02 15:04:05 -0700",
		"2006-01-02 15:04:05 -0700 MST",
		"2006-01-02T15:04:05",
		"2006-01-02 15:04:05",
		"2006-01-02 15:04",
	}
	for _, layout := range layouts {
		if t, err := time.Parse(layout, raw); err == nil {
			return t, true
		}
	}
	return time.Time{}, false
}

func extractSampleDurationMinutes(sm map[string]any) (float64, bool) {
	for _, k := range []string{"duration_minutes", "duration_min", "minutes"} {
		if f, ok := asFloat(sm[k]); ok && f >= 0 {
			return f, true
		}
	}
	for _, k := range []string{"duration_sec", "duration_seconds", "seconds", "duration"} {
		if f, ok := asFloat(sm[k]); ok && f >= 0 {
			return f / 60.0, true
		}
	}
	return 0, false
}

func summarizeHealthSamples(samples []any, aggregation string) map[string]any {
	if len(samples) == 0 {
		return nil
	}
	var (
		numCount int
		sum      float64
		minV     = math.Inf(1)
		maxV     = math.Inf(-1)

		hasLatest     bool
		latestTime    time.Time
		latestVal     float64
		hasLastVal    bool
		lastVal       float64
		labelCounts   = map[string]int{}
		distinctLimit = 10
	)

	for _, raw := range samples {
		if f, ok := asFloat(raw); ok {
			numCount++
			sum += f
			if f < minV {
				minV = f
			}
			if f > maxV {
				maxV = f
			}
			hasLastVal = true
			lastVal = f
			continue
		}
		sm := asMap(raw)
		if sm == nil {
			continue
		}
		valAny := firstAny(sm, "value", "qty", "quantity", "amount", "count", "val", "numericValue")
		if f, ok := asFloat(valAny); ok {
			numCount++
			sum += f
			if f < minV {
				minV = f
			}
			if f > maxV {
				maxV = f
			}
			hasLastVal = true
			lastVal = f
			tsRaw := firstString(sm, "end", "end_time", "endDate", "start", "start_time", "startDate", "time")
			if ts, ok := parseHealthTime(tsRaw); ok {
				if !hasLatest || !ts.Before(latestTime) {
					hasLatest = true
					latestTime = ts
					latestVal = f
				}
			}
			continue
		}
		lbl := firstString(sm, "label", "category", "name")
		if lbl == "" {
			lbl = asHealthValueString(valAny)
		}
		if lbl != "" {
			lbl = truncateRunes(lbl, 40)
			if _, exists := labelCounts[lbl]; exists || len(labelCounts) < distinctLimit {
				labelCounts[lbl]++
			}
		}
	}

	if numCount == 0 {
		out := map[string]any{"count": len(samples)}
		if len(labelCounts) > 0 {
			out["label_counts"] = labelCounts
		}
		return out
	}

	agg := strings.ToLower(strings.TrimSpace(aggregation))
	switch agg {
	case "avg", "average", "mean", "discreteaverage", "discrete_average":
		return map[string]any{
			"count": numCount,
			"avg":   round2(sum / float64(numCount)),
			"min":   round2(minV),
			"max":   round2(maxV),
		}
	case "min", "minimum", "discretemin", "discrete_min":
		return map[string]any{
			"count": numCount,
			"min":   round2(minV),
		}
	case "max", "maximum", "discretemax", "discrete_max":
		return map[string]any{
			"count": numCount,
			"max":   round2(maxV),
		}
	case "latest", "last", "mostrecent", "most_recent":
		val := lastVal
		if hasLatest {
			val = latestVal
		} else if !hasLastVal {
			val = sum / float64(numCount)
		}
		return map[string]any{
			"count":  numCount,
			"latest": round2(val),
		}
	case "sum", "cumulative", "total", "cumulativesum", "cumulative_sum":
		return map[string]any{
			"count": numCount,
			"sum":   round2(sum),
		}
	default:
		// Unclear aggregation semantics: report sum + count without guessing.
		return map[string]any{
			"count": numCount,
			"sum":   round2(sum),
		}
	}
}

func asFloat(v any) (float64, bool) {
	switch n := v.(type) {
	case json.Number:
		f, err := n.Float64()
		return f, err == nil && !math.IsNaN(f) && !math.IsInf(f, 0)
	case float64:
		return n, !math.IsNaN(n) && !math.IsInf(n, 0)
	case int:
		return float64(n), true
	case int64:
		return float64(n), true
	case string:
		s := strings.TrimSpace(n)
		if s == "" {
			return 0, false
		}
		f, err := strconv.ParseFloat(s, 64)
		return f, err == nil && !math.IsNaN(f) && !math.IsInf(f, 0)
	default:
		return 0, false
	}
}

func round1(v float64) float64 {
	return math.Round(v*10) / 10
}

func round2(v float64) float64 {
	return math.Round(v*100) / 100
}

// ExtractFootprintSummary extracts compact place/distance summaries while dropping raw GPS point arrays.
func ExtractFootprintSummary(raw []byte, ext, objectKey, dayKey string) (json.RawMessage, error) {
	ext = strings.ToLower(ext)
	if ext != ".json" {
		return extractCompactTextAsset(raw, ext, objectKey, dayKey)
	}
	root, ok := decodeJSONMap(raw)
	if !ok {
		return json.Marshal(map[string]any{"day_key": dayKey, "object_key": objectKey, "parse_error": "invalid_json"})
	}
	out := map[string]any{
		"day_key":    dayKey,
		"object_key": objectKey,
	}
	for k, v := range root {
		lk := strings.ToLower(k)
		switch {
		case containsAny(lk, "points", "track", "coordinates", "polyline", "gps", "raw_path", "samples"):
			if arr := asSlice(v); arr != nil {
				out[k+"_count"] = len(arr)
			}
		case containsAny(lk, "places", "visits", "stops", "locations", "stays"):
			if arr := asSlice(v); len(arr) > 0 {
				places := make([]map[string]any, 0, min(len(arr), 50))
				for _, p := range arr {
					if len(places) >= 50 {
						break
					}
					pm := asMap(p)
					if pm == nil {
						continue
					}
					entry := map[string]any{}
					if sv := firstString(pm, "name", "place", "title", "address", "label"); sv != "" {
						entry["name"] = truncateRunes(sv, 100)
					}
					if sv := firstString(pm, "category", "type"); sv != "" {
						entry["category"] = truncateRunes(sv, 40)
					}
					if sv := firstString(pm, "start", "start_time", "arrival", "arrived_at"); sv != "" {
						entry["start"] = truncateRunes(sv, 48)
					}
					if sv := firstString(pm, "end", "end_time", "departure", "left_at"); sv != "" {
						entry["end"] = truncateRunes(sv, 48)
					}
					if dv := firstAny(pm, "duration", "duration_min", "duration_sec", "dwell_minutes"); dv != nil {
						entry["duration"] = dv
					}
					if len(entry) > 0 {
						places = append(places, entry)
					}
				}
				out[k] = places
			}
		default:
			out[k] = compactValue(v, 1)
		}
	}
	return json.Marshal(out)
}

func extractCompactTextAsset(raw []byte, ext, objectKey, dayKey string) (json.RawMessage, error) {
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if ext == ".csv" {
		header := ""
		if len(lines) > 0 {
			header = truncateRunes(lines[0], 300)
		}
		sample := make([]string, 0, 5)
		for i := 1; i < len(lines) && len(sample) < 5; i++ {
			if t := strings.TrimSpace(lines[i]); t != "" {
				sample = append(sample, truncateRunes(t, 200))
			}
		}
		dataRows := 0
		for i := 1; i < len(lines); i++ {
			if strings.TrimSpace(lines[i]) != "" {
				dataRows++
			}
		}
		return json.Marshal(map[string]any{
			"day_key":    dayKey,
			"object_key": objectKey,
			"format":     "csv",
			"header":     header,
			"row_count":  dataRows,
			"sample":     sample,
		})
	}
	return json.Marshal(map[string]any{
		"day_key":    dayKey,
		"object_key": objectKey,
		"format":     strings.TrimPrefix(ext, "."),
		"preview":    truncateRunes(string(raw), 1500),
	})
}

func compactValue(v any, depth int) any {
	switch x := v.(type) {
	case nil, bool, json.Number, float64, int, int64:
		return x
	case string:
		return truncateRunes(x, 200)
	case []any:
		if len(x) == 0 {
			return []any{}
		}
		if stats, ok := summarizeNumbers(x); ok && len(x) > 12 {
			return stats
		}
		if len(x) > 20 || depth >= 3 {
			return map[string]any{"count": len(x)}
		}
		out := make([]any, 0, len(x))
		for _, item := range x {
			out = append(out, compactValue(item, depth+1))
		}
		return out
	case map[string]any:
		if depth >= 3 {
			return map[string]any{"field_count": len(x)}
		}
		out := make(map[string]any, min(len(x), 60))
		count := 0
		for k, val := range x {
			if count >= 60 {
				out["_truncated_fields"] = len(x) - count
				break
			}
			out[k] = compactValue(val, depth+1)
			count++
		}
		return out
	default:
		return nil
	}
}

func summarizeNumbers(arr []any) (map[string]any, bool) {
	if len(arr) == 0 {
		return nil, false
	}
	var sum float64
	minV := math.Inf(1)
	maxV := math.Inf(-1)
	for _, it := range arr {
		var f float64
		switch n := it.(type) {
		case json.Number:
			v, err := n.Float64()
			if err != nil {
				return nil, false
			}
			f = v
		case float64:
			f = n
		default:
			return nil, false
		}
		sum += f
		if f < minV {
			minV = f
		}
		if f > maxV {
			maxV = f
		}
	}
	avg := math.Round((sum/float64(len(arr)))*100) / 100
	return map[string]any{
		"count": len(arr),
		"min":   minV,
		"max":   maxV,
		"avg":   avg,
	}, true
}

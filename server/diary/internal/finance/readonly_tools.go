package finance

import (
	"context"
	"encoding/json"
	"log/slog"
	"slices"
	"sort"
	"strings"
	"time"

	"jiyibi-diary/internal/store"
	"jiyibi-diary/internal/xiaoer"
)

const (
	defaultDiaryLimit      = 60
	maxDiaryLimit          = 120
	defaultReportsLimit    = 10
	maxReportsLimit        = 30
	defaultWorkCardsLimit  = 60
	maxWorkCardsLimit      = 200
	defaultAssetsLimit     = 60
	maxAssetsLimit         = 120
	maxInlineAssetPayloads = 64 << 10 // 64 KiB cap across inline health/footprint/manifest payloads
	maxQueryRangeDays      = 180
)

var allowedXiaoerAssetKinds = map[string]bool{
	store.XiaoerCategoryHealth:    true,
	store.XiaoerCategoryFootprint: true,
	store.XiaoerCategoryManifest:  true,
}

// isBlockedOSSPrefix rejects prefixes that explicitly target Xiaoer transcripts/summaries/conversations
// or raw iRecorder keystrokes. Broad prefixes (e.g. "" or "饭耳/") are still permitted in list_oss/search_oss
// because OSSViewer's keyFilter hides and skips every blocked object before any read or budget charge.
func isBlockedOSSPrefix(prefix string) bool {
	lower := strings.ToLower(strings.TrimSpace(prefix))
	if lower == "" {
		return false
	}
	for _, sub := range []string{
		"irecorder",
		"conversation",
		"transcript",
		"转写",
		"对话",
		"summary",
		"总结",
	} {
		if strings.Contains(lower, sub) {
			return true
		}
	}
	return false
}

// isAllowedFinanceOSSKey enforces the hard read-only OSS allow/deny boundary for 「问一问」:
// health, footprint, and manifest files are readable; Xiaoer transcripts/summaries/conversations
// and raw iRecorder keystrokes are strictly blocked regardless of directory nesting.
func isAllowedFinanceOSSKey(key string) bool {
	clean := strings.TrimSpace(key)
	if clean == "" {
		return false
	}
	lower := strings.ToLower(clean)
	for _, sub := range []string{
		"irecorder",
		"conversation",
		"transcript",
		"转写",
		"对话",
		"summary",
		"总结",
		"diary_entries",
		"daily_digest",
	} {
		if strings.Contains(lower, sub) {
			return false
		}
	}
	switch xiaoer.ClassifyObject(clean) {
	case store.XiaoerCategoryHealth, store.XiaoerCategoryFootprint, store.XiaoerCategoryManifest:
		return true
	case store.XiaoerCategorySummary, store.XiaoerCategoryTranscript:
		return false
	}
	for _, sub := range []string{"饭耳", "记录", "record"} {
		if strings.Contains(lower, sub) {
			return false
		}
	}
	return true
}

func blockedOSSRequestReason(toolName, rawArgs string) string {
	switch toolName {
	case "read_oss", "extract_json":
		var args struct {
			Key string `json:"key"`
		}
		if json.Unmarshal([]byte(rawArgs), &args) == nil && strings.TrimSpace(args.Key) != "" {
			if !isAllowedFinanceOSSKey(args.Key) {
				return "blocked: Xiaoer transcripts/summaries/conversations and iRecorder raw keystrokes are not accessible"
			}
		}
	case "list_oss", "search_oss":
		var args struct {
			Prefix string `json:"prefix"`
		}
		if json.Unmarshal([]byte(rawArgs), &args) == nil && isBlockedOSSPrefix(args.Prefix) {
			return "blocked: Xiaoer transcripts/summaries/conversations and iRecorder raw keystrokes are not accessible"
		}
	}
	return ""
}

func (e *financeToolExecutor) resolveReadDateRange(startDay, endDay string, defaultDays int, wideOnEmpty bool) (string, string, string) {
	s := strings.TrimSpace(startDay)
	en := strings.TrimSpace(endDay)
	if !validFinanceRange(s, en, "") {
		return "", "", "invalid date range (expected YYYY-MM-DD with start_day <= end_day)"
	}
	loc := e.loc
	if loc == nil {
		loc = time.UTC
	}
	now := e.now
	if now.IsZero() {
		now = time.Now()
	}
	if s == "" && en == "" {
		if wideOnEmpty {
			return "2000-01-01", "2099-12-31", ""
		}
		today := now.In(loc)
		endT := time.Date(today.Year(), today.Month(), today.Day(), 0, 0, 0, 0, time.UTC)
		startT := endT.AddDate(0, 0, -(defaultDays - 1))
		return startT.Format("2006-01-02"), endT.Format("2006-01-02"), ""
	}
	if s != "" && en != "" {
		st, _ := time.Parse("2006-01-02", s)
		et, _ := time.Parse("2006-01-02", en)
		if et.Sub(st) > time.Duration(maxQueryRangeDays)*24*time.Hour {
			return "", "", "date range exceeds 180 days limit"
		}
		return s, en, ""
	}
	if s != "" {
		st, _ := time.Parse("2006-01-02", s)
		et := st.AddDate(0, 0, maxQueryRangeDays)
		return s, et.Format("2006-01-02"), ""
	}
	et, _ := time.Parse("2006-01-02", en)
	st := et.AddDate(0, 0, -(defaultDays - 1))
	return st.Format("2006-01-02"), en, ""
}

func (e *financeToolExecutor) queryDiary(ctx context.Context, rawArgs string) string {
	if e.store == nil {
		return toolError("diary", "diary store unavailable")
	}
	var args struct {
		StartDay string `json:"start_day"`
		EndDay   string `json:"end_day"`
		Keyword  string `json:"keyword"`
		Limit    int    `json:"limit"`
	}
	if strings.TrimSpace(rawArgs) != "" && json.Unmarshal([]byte(rawArgs), &args) != nil {
		return toolError("diary", "invalid query_diary arguments")
	}
	if args.Limit < 0 {
		return toolError("diary", "limit must be >= 0")
	}
	limit := args.Limit
	if limit <= 0 {
		limit = defaultDiaryLimit
	}
	if limit > maxDiaryLimit {
		limit = maxDiaryLimit
	}
	kw := strings.ToLower(strings.TrimSpace(args.Keyword))
	sDay, eDay, rangeErr := e.resolveReadDateRange(args.StartDay, args.EndDay, 30, kw != "")
	if rangeErr != "" {
		return toolError("diary", rangeErr)
	}

	digests, err := e.store.ListDigestsInRange(ctx, sDay, eDay)
	if err != nil {
		return toolError("diary", "daily digests unavailable")
	}
	entries, err := e.store.ListEntriesInRange(ctx, sDay, eDay)
	if err != nil {
		return toolError("diary", "diary entries unavailable")
	}

	type digestItem struct {
		LogicalDate    string `json:"logical_date"`
		Text           string `json:"text"`
		EditedManually bool   `json:"edited_manually"`
		UpdatedAt      int64  `json:"updated_at"`
	}
	type entryItem struct {
		ID          string   `json:"id"`
		DayKey      string   `json:"day_key"`
		CreatedAt   int64    `json:"created_at"`
		Text        string   `json:"text"`
		Source      string   `json:"source"`
		Mood        []string `json:"mood,omitempty"`
		Topics      []string `json:"topics,omitempty"`
		People      []string `json:"people,omitempty"`
		LinkedTxIDs []string `json:"linked_tx_ids,omitempty"`
		PhotoCount  int      `json:"photo_count,omitempty"`
	}

	matchedDigests := make([]digestItem, 0)
	for _, d := range digests {
		if strings.TrimSpace(d.Text) == "" {
			continue
		}
		if kw != "" && !strings.Contains(strings.ToLower(d.Text), kw) {
			continue
		}
		matchedDigests = append(matchedDigests, digestItem{
			LogicalDate:    d.LogicalDate,
			Text:           d.Text,
			EditedManually: d.EditedManually,
			UpdatedAt:      d.UpdatedAt,
		})
	}
	sort.SliceStable(matchedDigests, func(i, j int) bool {
		return matchedDigests[i].LogicalDate > matchedDigests[j].LogicalDate
	})

	matchedEntries := make([]entryItem, 0)
	for _, en := range entries {
		if kw != "" {
			hay := strings.ToLower(strings.Join([]string{
				en.Text,
				en.RawText,
				strings.Join(en.Mood, " "),
				strings.Join(en.Topics, " "),
				strings.Join(en.People, " "),
			}, " "))
			if !strings.Contains(hay, kw) {
				continue
			}
		}
		matchedEntries = append(matchedEntries, entryItem{
			ID:          en.ID,
			DayKey:      en.DayKey,
			CreatedAt:   en.CreatedAt,
			Text:        en.Text,
			Source:      en.Source,
			Mood:        en.Mood,
			Topics:      en.Topics,
			People:      en.People,
			LinkedTxIDs: en.LinkedTxIDs,
			PhotoCount:  len(en.Photos),
		})
	}
	sort.SliceStable(matchedEntries, func(i, j int) bool {
		if matchedEntries[i].DayKey != matchedEntries[j].DayKey {
			return matchedEntries[i].DayKey > matchedEntries[j].DayKey
		}
		return matchedEntries[i].CreatedAt > matchedEntries[j].CreatedAt
	})

	totalDigests := len(matchedDigests)
	totalEntries := len(matchedEntries)
	truncated := false
	if len(matchedDigests) > limit {
		matchedDigests = matchedDigests[:limit]
		truncated = true
	}
	if len(matchedEntries) > limit {
		matchedEntries = matchedEntries[:limit]
		truncated = true
	}

	slog.Info("finance:query_diary", "start", sDay, "end", eDay, "digests", len(matchedDigests), "entries", len(matchedEntries))
	b, _ := json.Marshal(map[string]any{
		"source":        "diary",
		"start_day":     sDay,
		"end_day":       eDay,
		"total_digests": totalDigests,
		"digests":       matchedDigests,
		"total_entries": totalEntries,
		"entries":       matchedEntries,
		"truncated":     truncated,
	})
	return string(b)
}

func (e *financeToolExecutor) queryAnalysisReports(ctx context.Context, rawArgs string) string {
	if e.store == nil {
		return toolError("analysis_reports", "analysis reports store unavailable")
	}
	var args struct {
		StartDay string `json:"start_day"`
		EndDay   string `json:"end_day"`
		Keyword  string `json:"keyword"`
		Limit    int    `json:"limit"`
	}
	if strings.TrimSpace(rawArgs) != "" && json.Unmarshal([]byte(rawArgs), &args) != nil {
		return toolError("analysis_reports", "invalid query_analysis_reports arguments")
	}
	sDay := strings.TrimSpace(args.StartDay)
	eDay := strings.TrimSpace(args.EndDay)
	if !validFinanceRange(sDay, eDay, "") || args.Limit < 0 {
		return toolError("analysis_reports", "invalid date range or limit")
	}
	limit := args.Limit
	if limit <= 0 {
		limit = defaultReportsLimit
	}
	if limit > maxReportsLimit {
		limit = maxReportsLimit
	}
	kw := strings.ToLower(strings.TrimSpace(args.Keyword))

	reports, err := e.store.ListReports(ctx, 0)
	if err != nil {
		return toolError("analysis_reports", "analysis reports unavailable")
	}

	type reportItem struct {
		ID           string `json:"id"`
		PeriodStart  string `json:"period_start"`
		PeriodEnd    string `json:"period_end"`
		Title        string `json:"title"`
		BodyMarkdown string `json:"body_markdown"`
		CreatedAt    int64  `json:"created_at"`
	}
	matched := make([]reportItem, 0)
	for _, r := range reports {
		if sDay != "" && r.PeriodEnd < sDay {
			continue
		}
		if eDay != "" && r.PeriodStart > eDay {
			continue
		}
		if kw != "" {
			hay := strings.ToLower(r.Title + " " + r.BodyMarkdown)
			if !strings.Contains(hay, kw) {
				continue
			}
		}
		matched = append(matched, reportItem{
			ID:           r.ID,
			PeriodStart:  r.PeriodStart,
			PeriodEnd:    r.PeriodEnd,
			Title:        r.Title,
			BodyMarkdown: r.BodyMarkdown,
			CreatedAt:    r.CreatedAt,
		})
	}
	totalMatched := len(matched)
	truncated := totalMatched > limit
	if truncated {
		matched = matched[:limit]
	}

	slog.Info("finance:query_analysis_reports", "matched", totalMatched, "returned", len(matched))
	b, _ := json.Marshal(map[string]any{
		"source":         "analysis_reports",
		"total_matched":  totalMatched,
		"returned_count": len(matched),
		"truncated":      truncated,
		"reports":        matched,
	})
	return string(b)
}

func (e *financeToolExecutor) queryWorkCards(ctx context.Context, rawArgs string) string {
	if e.store == nil {
		return toolError("work_session_cards", "work cards store unavailable")
	}
	var args struct {
		StartDay string `json:"start_day"`
		EndDay   string `json:"end_day"`
		Keyword  string `json:"keyword"`
		Limit    int    `json:"limit"`
	}
	if strings.TrimSpace(rawArgs) != "" && json.Unmarshal([]byte(rawArgs), &args) != nil {
		return toolError("work_session_cards", "invalid query_work_cards arguments")
	}
	if args.Limit < 0 {
		return toolError("work_session_cards", "limit must be >= 0")
	}
	limit := args.Limit
	if limit <= 0 {
		limit = defaultWorkCardsLimit
	}
	if limit > maxWorkCardsLimit {
		limit = maxWorkCardsLimit
	}
	kw := strings.ToLower(strings.TrimSpace(args.Keyword))
	sDay, eDay, rangeErr := e.resolveReadDateRange(args.StartDay, args.EndDay, 14, kw != "")
	if rangeErr != "" {
		return toolError("work_session_cards", rangeErr)
	}

	cards, err := e.store.ListWorkCardsInRange(ctx, sDay, eDay)
	if err != nil {
		return toolError("work_session_cards", "work session cards unavailable")
	}

	type cardItem struct {
		ID            string   `json:"id"`
		DayKey        string   `json:"day_key"`
		Ordinal       int      `json:"ordinal"`
		StartAt       int64    `json:"start_at"`
		EndAt         int64    `json:"end_at"`
		MainApps      []string `json:"main_apps"`
		EventCount    int      `json:"event_count"`
		TypeCount     int      `json:"type_count"`
		PasteCount    int      `json:"paste_count"`
		Summary       string   `json:"summary"`
		SummaryStatus string   `json:"summary_status"`
		Status        string   `json:"status"`
	}
	matched := make([]cardItem, 0)
	for _, c := range cards {
		if kw != "" {
			hay := strings.ToLower(c.Summary + " " + strings.Join(c.MainApps, " "))
			if !strings.Contains(hay, kw) {
				continue
			}
		}
		matched = append(matched, cardItem{
			ID:            c.ID,
			DayKey:        c.DayKey,
			Ordinal:       c.Ordinal,
			StartAt:       c.StartAt,
			EndAt:         c.EndAt,
			MainApps:      c.MainApps,
			EventCount:    c.EventCount,
			TypeCount:     c.TypeCount,
			PasteCount:    c.PasteCount,
			Summary:       c.Summary,
			SummaryStatus: c.SummaryStatus,
			Status:        c.Status,
		})
	}
	// Newest day first when truncated.
	sort.SliceStable(matched, func(i, j int) bool {
		if matched[i].DayKey != matched[j].DayKey {
			return matched[i].DayKey > matched[j].DayKey
		}
		return matched[i].Ordinal < matched[j].Ordinal
	})

	totalMatched := len(matched)
	truncated := totalMatched > limit
	if truncated {
		matched = matched[:limit]
	}

	slog.Info("finance:query_work_cards", "start", sDay, "end", eDay, "matched", totalMatched, "returned", len(matched))
	b, _ := json.Marshal(map[string]any{
		"source":         "work_session_cards",
		"note":           "iRecorder 原始打字不落库、无此数据；仅提供工作时段卡归纳，粘贴内容不默认本人观点，[已脱敏] 处勿猜测。",
		"start_day":      sDay,
		"end_day":        eDay,
		"total_matched":  totalMatched,
		"returned_count": len(matched),
		"truncated":      truncated,
		"cards":          matched,
	})
	return string(b)
}

func (e *financeToolExecutor) queryHealthFootprint(ctx context.Context, rawArgs string) string {
	if e.store == nil {
		return toolError("xiaoer_daily_assets", "health/footprint store unavailable")
	}
	var args struct {
		StartDay string `json:"start_day"`
		EndDay   string `json:"end_day"`
		Kind     string `json:"kind"`
		Limit    int    `json:"limit"`
	}
	if strings.TrimSpace(rawArgs) != "" && json.Unmarshal([]byte(rawArgs), &args) != nil {
		return toolError("xiaoer_daily_assets", "invalid query_health_footprint arguments")
	}
	kindFilter := strings.ToLower(strings.TrimSpace(args.Kind))
	if kindFilter != "" && !allowedXiaoerAssetKinds[kindFilter] {
		return toolError("xiaoer_daily_assets", "kind is blocked or invalid: only health, footprint, and manifest are permitted; Xiaoer summary/conversations/transcript are excluded")
	}
	if args.Limit < 0 {
		return toolError("xiaoer_daily_assets", "limit must be >= 0")
	}
	limit := args.Limit
	if limit <= 0 {
		limit = defaultAssetsLimit
	}
	if limit > maxAssetsLimit {
		limit = maxAssetsLimit
	}
	sDay, eDay, rangeErr := e.resolveReadDateRange(args.StartDay, args.EndDay, 14, false)
	if rangeErr != "" {
		return toolError("xiaoer_daily_assets", rangeErr)
	}

	rawAssets, err := e.store.ListXiaoerAssetsInRange(ctx, sDay, eDay)
	if err != nil {
		return toolError("xiaoer_daily_assets", "health/footprint assets unavailable")
	}

	// Hard whitelist: NEVER emit Xiaoer summary/conversations/transcript/other rows.
	filtered := make([]store.XiaoerDailyAsset, 0, len(rawAssets))
	for _, a := range rawAssets {
		k := strings.ToLower(strings.TrimSpace(a.Kind))
		if !allowedXiaoerAssetKinds[k] {
			continue
		}
		if kindFilter != "" && k != kindFilter {
			continue
		}
		filtered = append(filtered, a)
	}
	slices.SortStableFunc(filtered, func(a, b store.XiaoerDailyAsset) int {
		if a.DayKey != b.DayKey {
			if a.DayKey > b.DayKey {
				return -1
			}
			return 1
		}
		return strings.Compare(a.Kind, b.Kind)
	})

	type assetItem struct {
		DayKey    string          `json:"day_key"`
		Kind      string          `json:"kind"`
		SourceKey string          `json:"source_key"`
		Payload   json.RawMessage `json:"payload"`
	}
	out := make([]assetItem, 0, min(len(filtered), limit))
	totalMatched := len(filtered)
	usedBytes := 0
	truncated := false
	for _, a := range filtered {
		if len(out) >= limit {
			truncated = true
			break
		}
		pLen := len(a.Payload)
		if len(out) > 0 && usedBytes+pLen > maxInlineAssetPayloads {
			truncated = true
			break
		}
		usedBytes += pLen
		payload := a.Payload
		if len(payload) == 0 {
			payload = json.RawMessage(`{}`)
		}
		out = append(out, assetItem{
			DayKey:    a.DayKey,
			Kind:      a.Kind,
			SourceKey: a.SourceKey,
			Payload:   payload,
		})
	}

	slog.Info("finance:query_health_footprint", "start", sDay, "end", eDay, "kind", kindFilter, "matched", totalMatched, "returned", len(out), "bytes", usedBytes)
	b, _ := json.Marshal(map[string]any{
		"source":         "xiaoer_daily_assets",
		"allowed_kinds":  []string{store.XiaoerCategoryHealth, store.XiaoerCategoryFootprint, store.XiaoerCategoryManifest},
		"start_day":      sDay,
		"end_day":        eDay,
		"total_matched":  totalMatched,
		"returned_count": len(out),
		"truncated":      truncated,
		"assets":         out,
	})
	return string(b)
}

// Package irecorder imports iRecorder keyboard records from OSS into
// work-session cards ("上班干了啥") for the diary.
//
// Boundaries :
//   - Source: example-imports/iRecorder/<device_id>/YYYY/MM/DD/*.jsonl,
//     read streaming with the existing XIAOER_OSS_* credentials. Raw files
//     are never written to local disk or mirrored.
//   - Raw typed/pasted text is never stored in SQLite or logs. Text is
//     redacted (internal/sensitive) immediately after parsing and only the
//     redacted form may reach the summarizer; the database keeps event IDs,
//     counts and one-line summaries.
//   - Paste events are labelled as pasted throughout: pasted content is not
//     the user's own wording or opinion.
//   - Cards land in the diary's own "上班干了啥" section and weekly
//     analysis; they never enter diary entry text or transaction notes.
package irecorder

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log/slog"
	"path"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/sensitive"
	"jiyibi-diary/internal/store"
)

const (
	// Prefix is the OSS prefix iRecorder syncs keyboard records to.
	Prefix = "iRecorder/"

	segmentGap        = 30 * time.Minute
	maxFileBytes      = 32 << 20 // per jsonl object, streamed
	maxLineBytes      = 1 << 20
	maxListObjects    = 20000
	segmentInputRunes = 3500
	typeTextRunes     = 280
	pasteTextRunes    = 160
)

var reDayPath = regexp.MustCompile(`^iRecorder/[^/]+/(\d{4})/(\d{2})/(\d{2})/`)

// ObjectStore is the read-only OSS surface the importer needs;
// *ossclient.Client satisfies it.
type ObjectStore interface {
	List(ctx context.Context, opts ossclient.ListOptions) (ossclient.ListResult, error)
	OpenStream(ctx context.Context, key string, maxBytes int64) (ossclient.StreamResult, error)
	Prefix() string
	Redact(s string) string
}

// SegmentInput is one work segment prepared for summarization. Text lines
// are already redacted and truncated; raw text never reaches this struct.
type SegmentInput struct {
	Ordinal    int
	StartAt    time.Time
	EndAt      time.Time
	MainApps   []string
	EventCount int
	TypeCount  int
	PasteCount int
	Lines      []string
	Omitted    int // events left out of Lines by the input cap
}

// Summarizer turns a day's segments into one-line summaries keyed by
// segment ordinal. Production implementation is Qwen (see summarize.go).
type Summarizer interface {
	Configured() bool
	Summarize(ctx context.Context, dayKey string, segments []SegmentInput) (map[int]string, error)
}

type DayResult struct {
	DayKey         string `json:"day_key"`
	Status         string `json:"status"` // processed | skipped_unchanged | error
	EventCount     int    `json:"event_count"`
	TypeCount      int    `json:"type_count"`
	PasteCount     int    `json:"paste_count"`
	DuplicateCount int    `json:"duplicate_count"`
	InvalidCount   int    `json:"invalid_count"`
	NewEventCount  int    `json:"new_event_count"`
	CardCount      int    `json:"card_count"`
	SummaryStatus  string `json:"summary_status,omitempty"`
	Error          string `json:"error,omitempty"`
}

type ImportResult struct {
	OK                     bool        `json:"ok"`
	Status                 string      `json:"status"` // ok | skipped_not_configured | already_running | error
	Message                string      `json:"message,omitempty"`
	Error                  string      `json:"error,omitempty"`
	ScannedObjects         int         `json:"scanned_objects"`
	DaysSeen               int         `json:"days_seen"`
	DaysProcessed          int         `json:"days_processed"`
	DaysSkippedUnchanged   int         `json:"days_skipped_unchanged"`
	EventsImported         int         `json:"events_imported"`
	EventsNew              int         `json:"events_new"`
	EventsDuplicate        int         `json:"events_duplicate"`
	EventsInvalid          int         `json:"events_invalid"`
	EventsSkippedUnchanged int         `json:"events_skipped_unchanged"`
	CardsWritten           int         `json:"cards_written"`
	SummaryPendingDays     int         `json:"summary_pending_days"`
	BytesStreamed          int64       `json:"bytes_streamed"`
	DurationMs             int64       `json:"duration_ms"`
	Days                   []DayResult `json:"days,omitempty"`
}

type Importer struct {
	store      *store.Store
	client     ObjectStore
	summarizer Summarizer
	loc        *time.Location
	mu         sync.Mutex
}

func NewImporter(st *store.Store, client ObjectStore, summarizer Summarizer, loc *time.Location) *Importer {
	if loc == nil {
		loc = time.UTC
	}
	return &Importer{store: st, client: client, summarizer: summarizer, loc: loc}
}

func (im *Importer) IsConfigured() bool {
	return im != nil && im.client != nil
}

// Run imports new/changed iRecorder days. It is meant for idle schedules
// (daily 02:30 alongside the Xiaoer import, after the ~20:00 upload) and
// manual triggers. Unchanged days whose summaries are done are skipped
// without downloading anything.
func (im *Importer) Run(ctx context.Context, now time.Time, fullRescan bool) ImportResult {
	start := time.Now()
	if !im.IsConfigured() {
		im.store.RecordIRecorderImportMeta(ctx, now.UnixMilli(), "skipped_not_configured", "")
		return ImportResult{OK: false, Status: "skipped_not_configured", Message: "XIAOER_OSS_* 未配置，跳过 iRecorder 导入"}
	}
	if prefix := im.client.Prefix(); prefix != "" && !strings.HasPrefix(Prefix, prefix) {
		msg := fmt.Sprintf("OSS 前缀 %q 不覆盖 %s，iRecorder 导入跳过", prefix, Prefix)
		im.store.RecordIRecorderImportMeta(ctx, now.UnixMilli(), "skipped_out_of_prefix", msg)
		return ImportResult{OK: false, Status: "skipped_not_configured", Message: msg}
	}
	if !im.mu.TryLock() {
		return ImportResult{OK: false, Status: "already_running", Message: "iRecorder 导入任务正在执行中"}
	}
	defer im.mu.Unlock()

	listed, err := im.client.List(ctx, ossclient.ListOptions{
		Prefix:    Prefix,
		Recursive: true,
		MaxItems:  maxListObjects,
	})
	if err != nil {
		msg := im.redactErr(err)
		im.store.RecordIRecorderImportMeta(ctx, now.UnixMilli(), "error", msg)
		return ImportResult{OK: false, Status: "error", Error: msg}
	}

	if listed.Truncated {
		const msg = "OSS listing is incomplete; no days were replaced"
		im.store.RecordIRecorderImportMeta(ctx, now.UnixMilli(), "incomplete", msg)
		return ImportResult{OK: false, Status: "incomplete", ScannedObjects: len(listed.Objects), Error: msg}
	}
	byDay := make(map[string][]ossclient.ObjectMeta)
	scanned := 0
	for _, obj := range listed.Objects {
		if !strings.EqualFold(path.Ext(obj.Key), ".jsonl") {
			continue
		}
		dayKey, ok := DayKeyFromKey(obj.Key)
		if !ok {
			continue
		}
		scanned++
		byDay[dayKey] = append(byDay[dayKey], obj)
	}
	days := make([]string, 0, len(byDay))
	for d := range byDay {
		days = append(days, d)
	}
	sort.Strings(days)

	res := ImportResult{OK: true, Status: "ok", ScannedObjects: scanned, DaysSeen: len(days)}
	var firstErr string
	for _, dayKey := range days {
		dr, bytesRead := im.importDay(ctx, now, dayKey, byDay[dayKey], fullRescan)
		res.BytesStreamed += bytesRead
		res.Days = append(res.Days, dr)
		switch dr.Status {
		case "skipped_unchanged":
			res.DaysSkippedUnchanged++
			res.EventsSkippedUnchanged += dr.EventCount
		case "processed":
			res.DaysProcessed++
			res.EventsImported += dr.EventCount
			res.EventsNew += dr.NewEventCount
			res.EventsDuplicate += dr.DuplicateCount
			res.EventsInvalid += dr.InvalidCount
			res.CardsWritten += dr.CardCount
			if dr.SummaryStatus != store.WorkSummaryDone {
				res.SummaryPendingDays++
			}
		case "error":
			if firstErr == "" {
				firstErr = dr.Error
			}
		}
	}
	if firstErr != "" {
		res.OK = false
		res.Status = "incomplete"
		if res.DaysProcessed == 0 && res.DaysSkippedUnchanged == 0 {
			res.Status = "error"
		}
		res.Error = firstErr
	}
	res.DurationMs = time.Since(start).Milliseconds()
	metaErr := firstErr
	if res.SummaryPendingDays > 0 && metaErr == "" {
		metaErr = fmt.Sprintf("%d day(s) awaiting summary", res.SummaryPendingDays)
	}
	im.store.RecordIRecorderImportMeta(ctx, now.UnixMilli(), res.Status, metaErr)
	slog.Info("irecorder-import", "status", res.Status, "days", res.DaysSeen,
		"processed", res.DaysProcessed, "skipped_days", res.DaysSkippedUnchanged,
		"events", res.EventsImported, "new_events", res.EventsNew,
		"duplicates", res.EventsDuplicate, "cards", res.CardsWritten,
		"summary_pending_days", res.SummaryPendingDays, "bytes", res.BytesStreamed)
	return res
}

func (im *Importer) importDay(ctx context.Context, now time.Time, dayKey string, objects []ossclient.ObjectMeta, fullRescan bool) (DayResult, int64) {
	sort.Slice(objects, func(i, j int) bool { return objects[i].Key < objects[j].Key })
	fingerprint := fingerprintObjects(objects)
	existing, found, err := im.store.GetIRecorderDay(ctx, dayKey)
	if err != nil {
		return DayResult{DayKey: dayKey, Status: "error", Error: im.redactErr(err)}, 0
	}
	if found && !fullRescan && existing.Fingerprint == fingerprint && existing.SummaryStatus == store.WorkSummaryDone {
		return DayResult{
			DayKey: dayKey, Status: "skipped_unchanged",
			EventCount: existing.EventCount, TypeCount: existing.TypeCount,
			PasteCount: existing.PasteCount, SummaryStatus: existing.SummaryStatus,
		}, 0
	}

	events, invalid, bytesRead, err := im.readDayEvents(ctx, objects)
	if err != nil {
		msg := im.redactErr(err)
		// Keep any previous ledger row; only record the error on it.
		if found {
			existing.LastError = msg
			existing.UpdatedAt = now.UnixMilli()
			_ = im.store.UpsertIRecorderDay(ctx, existing)
		}
		return DayResult{DayKey: dayKey, Status: "error", Error: msg}, bytesRead
	}

	// Dedup: within the day by event_id, plus IDs already imported under a
	// different day. IDs seen on this same day stay included so a summary
	// retry or full rescan rebuilds the same cards.
	ids := make([]string, 0, len(events))
	for _, ev := range events {
		ids = append(ids, ev.ID)
	}
	seenDays, err := im.store.SeenEventDays(ctx, ids)
	if err != nil {
		return DayResult{DayKey: dayKey, Status: "error", Error: im.redactErr(err)}, bytesRead
	}
	unique := make([]event, 0, len(events))
	inDay := make(map[string]bool, len(events))
	duplicates := 0
	for _, ev := range events {
		if inDay[ev.ID] {
			duplicates++
			continue
		}
		inDay[ev.ID] = true
		if seenDay, ok := seenDays[ev.ID]; ok && seenDay != dayKey {
			duplicates++
			continue
		}
		unique = append(unique, ev)
	}
	sort.SliceStable(unique, func(i, j int) bool { return unique[i].At.Before(unique[j].At) })

	segments := segmentEvents(unique)
	inputs := make([]SegmentInput, len(segments))
	for i, seg := range segments {
		inputs[i] = seg.input(i, im.loc)
	}

	summaryStatus := store.WorkSummaryDone
	summaries := map[int]string{}
	if len(segments) > 0 {
		if im.summarizer == nil || !im.summarizer.Configured() {
			summaryStatus = store.WorkSummaryNoAI
		} else {
			summaries, err = im.summarizer.Summarize(ctx, dayKey, inputs)
			if err != nil {
				summaryStatus = store.WorkSummaryError
				slog.Warn("irecorder summary failed", "day", dayKey, "err", im.redactErr(err))
				summaries = map[int]string{}
			} else {
				for i := range segments {
					if strings.TrimSpace(summaries[i]) == "" {
						summaryStatus = store.WorkSummaryError
					}
				}
			}
		}
	}

	cards := make([]store.WorkSessionCard, 0, len(segments))
	typeCount, pasteCount := 0, 0
	for i, seg := range segments {
		typeCount += seg.typeCount
		pasteCount += seg.pasteCount
		cardStatus := summaryStatus
		if strings.TrimSpace(summaries[i]) != "" {
			cardStatus = store.WorkSummaryDone
		}
		cards = append(cards, store.WorkSessionCard{
			ID:            fmt.Sprintf("irec-%s-%d", dayKey, i+1),
			DayKey:        dayKey,
			Ordinal:       i,
			StartAt:       seg.start.UnixMilli(),
			EndAt:         seg.end.UnixMilli(),
			MainApps:      seg.mainApps(),
			EventCount:    len(seg.events),
			TypeCount:     seg.typeCount,
			PasteCount:    seg.pasteCount,
			Summary:       sensitive.Redact(strings.TrimSpace(summaries[i])),
			SummaryStatus: cardStatus,
			Status:        store.WorkCardStatusPending,
			SourceKeys:    seg.sourceKeys(),
		})
	}
	if err := im.store.ReplaceWorkCardsForDay(ctx, dayKey, cards, now.UnixMilli()); err != nil {
		return DayResult{DayKey: dayKey, Status: "error", Error: im.redactErr(err)}, bytesRead
	}

	// Mark event IDs seen, grouped by source object.
	newEvents := 0
	idsBySource := make(map[string][]string)
	for _, ev := range unique {
		idsBySource[ev.SourceKey] = append(idsBySource[ev.SourceKey], ev.ID)
	}
	for sourceKey, sourceIDs := range idsBySource {
		n, err := im.store.MarkEventsSeen(ctx, dayKey, sourceKey, sourceIDs, now.UnixMilli())
		if err != nil {
			return DayResult{DayKey: dayKey, Status: "error", Error: im.redactErr(err)}, bytesRead
		}
		newEvents += n
	}

	sourceKeys := make([]string, 0, len(objects))
	for _, obj := range objects {
		sourceKeys = append(sourceKeys, obj.Key)
	}
	day := store.IRecorderDay{
		DayKey:         dayKey,
		EventCount:     len(unique),
		TypeCount:      typeCount,
		PasteCount:     pasteCount,
		DuplicateCount: duplicates,
		InvalidCount:   invalid,
		SourceKeys:     sourceKeys,
		Fingerprint:    fingerprint,
		SummaryStatus:  summaryStatus,
		UpdatedAt:      now.UnixMilli(),
	}
	if len(unique) > 0 {
		day.FirstAt = unique[0].At.UnixMilli()
		day.LastAt = unique[len(unique)-1].At.UnixMilli()
	}
	if err := im.store.UpsertIRecorderDay(ctx, day); err != nil {
		return DayResult{DayKey: dayKey, Status: "error", Error: im.redactErr(err)}, bytesRead
	}

	return DayResult{
		DayKey: dayKey, Status: "processed",
		EventCount: len(unique), TypeCount: typeCount, PasteCount: pasteCount,
		DuplicateCount: duplicates, InvalidCount: invalid,
		NewEventCount: newEvents, CardCount: len(cards),
		SummaryStatus: summaryStatus,
	}, bytesRead
}

type event struct {
	ID        string
	At        time.Time
	Type      string // type | paste
	App       string
	Text      string // already redacted
	SourceKey string
}

type rawEvent struct {
	EventID    string `json:"event_id"`
	CapturedAt string `json:"captured_at"`
	EventType  string `json:"event_type"`
	App        string `json:"app"`
	Text       string `json:"text"`
	DeviceID   string `json:"device_id"`
}

// readDayEvents streams every jsonl object of the day and parses events.
// Text is redacted at parse time; the raw line is never retained or logged.
func (im *Importer) readDayEvents(ctx context.Context, objects []ossclient.ObjectMeta) (events []event, invalid int, bytesRead int64, err error) {
	for _, obj := range objects {
		sr, err := im.client.OpenStream(ctx, obj.Key, maxFileBytes+1)
		if err != nil {
			return nil, invalid, bytesRead, err
		}
		scanner := bufio.NewScanner(sr.Body)
		scanner.Buffer(make([]byte, 64<<10), maxLineBytes)
		var fileBytes int64
		for scanner.Scan() {
			line := scanner.Bytes()
			fileBytes += int64(len(line)) + 1
			if fileBytes > maxFileBytes {
				sr.Body.Close()
				return nil, invalid, bytesRead + fileBytes, fmt.Errorf("irecorder object exceeds %d byte cap", maxFileBytes)
			}
			trimmed := strings.TrimSpace(string(line))
			if trimmed == "" {
				continue
			}
			var raw rawEvent
			if jsonErr := json.Unmarshal([]byte(trimmed), &raw); jsonErr != nil {
				invalid++
				continue
			}
			at, ok := parseCapturedAt(raw.CapturedAt, im.loc)
			if strings.TrimSpace(raw.EventID) == "" || !ok {
				invalid++
				continue
			}
			evType := strings.ToLower(strings.TrimSpace(raw.EventType))
			if evType != "paste" {
				evType = "type"
			}
			events = append(events, event{
				ID:        strings.TrimSpace(raw.EventID),
				At:        at,
				Type:      evType,
				App:       truncateRunes(strings.TrimSpace(raw.App), 60),
				Text:      sensitive.Redact(raw.Text),
				SourceKey: obj.Key,
			})
		}
		scanErr := scanner.Err()
		sr.Body.Close()
		bytesRead += fileBytes
		if scanErr != nil {
			return nil, invalid, bytesRead, fmt.Errorf("read irecorder object: %w", scanErr)
		}
	}
	return events, invalid, bytesRead, nil
}

func parseCapturedAt(s string, loc *time.Location) (time.Time, bool) {
	s = strings.TrimSpace(s)
	if s == "" {
		return time.Time{}, false
	}
	if t, err := time.Parse(time.RFC3339Nano, s); err == nil {
		return t, true
	}
	for _, layout := range []string{"2006-01-02 15:04:05", "2006-01-02T15:04:05"} {
		if t, err := time.ParseInLocation(layout, s, loc); err == nil {
			return t, true
		}
	}
	return time.Time{}, false
}

// DayKeyFromKey extracts YYYY-MM-DD from iRecorder/<device>/YYYY/MM/DD/…
func DayKeyFromKey(key string) (string, bool) {
	m := reDayPath.FindStringSubmatch(key)
	if len(m) != 4 {
		return "", false
	}
	dayKey := m[1] + "-" + m[2] + "-" + m[3]
	if _, err := time.Parse("2006-01-02", dayKey); err != nil {
		return "", false
	}
	return dayKey, true
}

func fingerprintObjects(objects []ossclient.ObjectMeta) string {
	h := sha256.New()
	for _, obj := range objects {
		fmt.Fprintf(h, "%s|%s|%d|%d\n", obj.Key, obj.ETag, obj.Size, obj.LastModified.UnixMilli())
	}
	return hex.EncodeToString(h.Sum(nil))
}

type segment struct {
	start      time.Time
	end        time.Time
	events     []event
	typeCount  int
	pasteCount int
}

// segmentEvents splits a time-sorted event stream into work segments: a
// gap over 30 minutes starts a new segment. App switches inside a segment
// do not split it — the card reports the segment's main apps instead.
func segmentEvents(events []event) []segment {
	var segments []segment
	for _, ev := range events {
		if len(segments) == 0 || ev.At.Sub(segments[len(segments)-1].end) > segmentGap {
			segments = append(segments, segment{start: ev.At, end: ev.At})
		}
		seg := &segments[len(segments)-1]
		seg.events = append(seg.events, ev)
		seg.end = ev.At
		if ev.Type == "paste" {
			seg.pasteCount++
		} else {
			seg.typeCount++
		}
	}
	return segments
}

func (seg segment) mainApps() []string {
	counts := make(map[string]int)
	firstSeen := make(map[string]int)
	for i, ev := range seg.events {
		app := ev.App
		if app == "" {
			app = "未知应用"
		}
		if _, ok := firstSeen[app]; !ok {
			firstSeen[app] = i
		}
		counts[app]++
	}
	apps := make([]string, 0, len(counts))
	for app := range counts {
		apps = append(apps, app)
	}
	sort.Slice(apps, func(i, j int) bool {
		if counts[apps[i]] != counts[apps[j]] {
			return counts[apps[i]] > counts[apps[j]]
		}
		return firstSeen[apps[i]] < firstSeen[apps[j]]
	})
	if len(apps) > 3 {
		apps = apps[:3]
	}
	return apps
}

func (seg segment) sourceKeys() []string {
	seen := make(map[string]bool)
	keys := []string{}
	for _, ev := range seg.events {
		if !seen[ev.SourceKey] {
			seen[ev.SourceKey] = true
			keys = append(keys, ev.SourceKey)
		}
	}
	sort.Strings(keys)
	return keys
}

func (seg segment) input(ordinal int, loc *time.Location) SegmentInput {
	in := SegmentInput{
		Ordinal:    ordinal,
		StartAt:    seg.start,
		EndAt:      seg.end,
		MainApps:   seg.mainApps(),
		EventCount: len(seg.events),
		TypeCount:  seg.typeCount,
		PasteCount: seg.pasteCount,
	}
	used := 0
	for _, ev := range seg.events {
		text := strings.TrimSpace(ev.Text)
		if text == "" {
			continue
		}
		kind := "打字"
		limit := typeTextRunes
		if ev.Type == "paste" {
			kind = "粘贴"
			limit = pasteTextRunes
		}
		line := fmt.Sprintf("[%s][%s][%s] %s",
			ev.At.In(loc).Format("15:04"), kind, ev.App, truncateRunes(text, limit))
		if used+utf8.RuneCountInString(line) > segmentInputRunes {
			in.Omitted++
			continue
		}
		used += utf8.RuneCountInString(line) + 1
		in.Lines = append(in.Lines, line)
	}
	return in
}

func truncateRunes(s string, max int) string {
	if max <= 0 || utf8.RuneCountInString(s) <= max {
		return s
	}
	return strings.TrimSpace(string([]rune(s)[:max])) + "…"
}

func (im *Importer) redactErr(err error) string {
	msg := err.Error()
	if im.client != nil {
		msg = im.client.Redact(msg)
	}
	return sensitive.Redact(msg)
}

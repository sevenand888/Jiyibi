package xiaoer

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"math"
	"path"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/store"
)

const (
	maxScanTranscriptBytes = 4 << 20 // 4 MiB streaming read cap per file; NEVER saved to disk
	maxScanFilesPerRun     = 20
	scanLookbackDays       = 14
)

var (
	reExplicitPaymentVerb = regexp.MustCompile(`(?:我付了|我买了|刚付了|刚买了|扫码付了|微信付了|支付宝付了|实付|支付了|付款|买单|结账|花了|付了)`)
	reContextPayKeyword   = regexp.MustCompile(`(?:付了|花了|买了|结账|刷卡|扫码|转账|下单|外卖|打车|咖啡|午饭|晚饭|早饭|奶茶|超市|猫粮|理发)`)
	reYuanAmount          = regexp.MustCompile(`(?:[¥￥]\s*(\d{1,5}(?:\.\d{1,2})?))|(?:(\d{1,5}(?:\.\d{1,2})?)\s*(?:元|块钱?))|(?:(\d{1,5})\s*块\s*(\d{1,2})(?:\s*毛)?)`)
	reClockTime           = regexp.MustCompile(`(?:^|[^0-9])([01]?\d|2[0-3]):([0-5]\d)(?::([0-5]\d))?(?:[^0-9]|$)`)
	reRejectMissedPhrase  = regexp.MustCompile(`(?:如果|要是|打算|准备|明天|下周|下次|预算|估计|大概|可能|应该|据说|听说|他说|她说|别人|同事|以前|去年|工资|涨到|报价|原价|多少钱|\?|？|优惠|满减|广告)`)
)

type ConsumptionScanResult struct {
	OK                bool   `json:"ok"`
	Status            string `json:"status"` // ok | disabled | already_running | skipped_no_oss | error
	ScannedFiles      int    `json:"scanned_files"`
	BytesStreamed     int64  `json:"bytes_streamed"`
	ContextCandidates int    `json:"context_candidates"`
	MissedCandidates  int    `json:"missed_candidates"`
	DurationMs        int64  `json:"duration_ms"`
	Message           string `json:"message,omitempty"`
	Error             string `json:"error,omitempty"`
}

// ConsumptionScanner runs on idle schedules to derive review-only candidates:
//  1. Footprint-based context_note candidates for existing transactions (device-sourced).
//  2. Streaming OSS raw-transcript scan (NEVER using colleague dialogue period summaries,
//     NEVER trusting or filtering on isMe, NEVER storing raw audio/text on disk) to emit:
//     - unattributed context_note candidates (matching timestamp within ±20 min)
//     - unattributed missed_expense candidates (strict high-precision, 宁缺毋滥)
//
// Candidates NEVER auto-modify transactions or auto-record expenses; the user must confirm each one.
type ConsumptionScanner struct {
	store   *store.Store
	client  *ossclient.Client
	loc     *time.Location
	mu      sync.Mutex
	enabled bool // Default false by default: Xiaoer audio recording is inaccurate; do not link to bills.
}

func NewConsumptionScanner(st *store.Store, client *ossclient.Client, loc *time.Location) *ConsumptionScanner {
	if loc == nil {
		loc = time.UTC
	}
	return &ConsumptionScanner{
		store:   st,
		client:  client,
		loc:     loc,
		enabled: false,
	}
}

// SetEnabled toggles consumption candidate generation. Disabled by default per
// Kept recoverable for potential future re-enablement.
func (sc *ConsumptionScanner) SetEnabled(enabled bool) {
	sc.mu.Lock()
	sc.enabled = enabled
	sc.mu.Unlock()
}

func (sc *ConsumptionScanner) IsEnabled() bool {
	sc.mu.Lock()
	enabled := sc.enabled
	sc.mu.Unlock()
	return enabled
}

func (sc *ConsumptionScanner) Run(ctx context.Context, now time.Time) ConsumptionScanResult {
	start := time.Now()
	if !sc.IsEnabled() {
		return ConsumptionScanResult{
			OK:      true,
			Status:  "disabled",
			Message: "小耳录音关联账单已关闭（不再生成消费/漏记候选；日记辅助素材及健康/足迹导入不变）",
		}
	}
	if !sc.mu.TryLock() {
		return ConsumptionScanResult{OK: false, Status: "already_running", Message: "消费智能扫描正在执行中"}
	}
	defer sc.mu.Unlock()

	localNow := now.In(sc.loc)
	startDay := localNow.AddDate(0, 0, -(scanLookbackDays - 1)).Format("2006-01-02")
	endDay := localNow.Format("2006-01-02")

	txs, err := sc.store.ListFinanceTxsInRange(ctx, startDay, endDay)
	if err != nil {
		return ConsumptionScanResult{OK: false, Status: "error", Error: err.Error()}
	}

	res := ConsumptionScanResult{OK: true, Status: "ok"}
	nowMs := now.UnixMilli()

	// 1) Footprint-based context note candidates (device GPS; NOT voice-attributed).
	assets, _ := sc.store.ListXiaoerAssetsInRange(ctx, startDay, endDay)
	for _, asset := range assets {
		if asset.Kind != store.XiaoerCategoryFootprint {
			continue
		}
		inserted := sc.generateFootprintContextCandidates(ctx, asset, txs, nowMs)
		res.ContextCandidates += inserted
	}

	// 2) Streaming raw-transcript scan from OSS (strictly ignoring isMe, strictly skipping summary/period assets!).
	if sc.client == nil {
		res.Message = "未配置 OSS，仅执行足迹上下文检查"
		res.DurationMs = time.Since(start).Milliseconds()
		return res
	}

	indexItems, err := sc.store.ListOSSObjectIndexInRange(ctx, startDay, endDay)
	if err != nil {
		res.Status = "error"
		res.OK = false
		res.Error = sc.client.Redact(err.Error())
		return res
	}

	scanned := 0
	for _, idx := range indexItems {
		if scanned >= maxScanFilesPerRun {
			break
		}
		// ONLY inspect raw transcript objects; NEVER inspect summary/period/dialogue-summary objects!
		if idx.Category != store.XiaoerCategoryTranscript {
			continue
		}
		ext := strings.ToLower(path.Ext(idx.ObjectKey))
		if ext != ".json" && ext != ".md" && ext != ".txt" {
			continue
		}
		if idx.SizeBytes <= 0 || idx.SizeBytes > maxScanTranscriptBytes {
			continue
		}

		sr, err := sc.client.OpenStream(ctx, idx.ObjectKey, maxScanTranscriptBytes)
		if err != nil {
			slog.Warn("xiaoer-consumption stream open skipped", "key", idx.ObjectKey, "err", sc.client.Redact(err.Error()))
			continue
		}
		lines, bytesRead := extractRawUnattributedLines(sr.Body, ext, idx.DayKey, sc.loc)
		_ = sr.Body.Close()
		scanned++
		res.ScannedFiles++
		res.BytesStreamed += bytesRead
		slog.Info("xiaoer-consumption streamed", "key", idx.ObjectKey, "bytes", bytesRead, "lines", len(lines))

		// Build day-local expense lookup (plus +/- 1 day margin for midnight boundary).
		for _, ln := range lines {
			text := strings.TrimSpace(ln.Text)
			if text == "" {
				continue
			}

			// A) Context note candidate (tight ±20m match against existing transaction)
			if ln.EventTimeMs > 0 && reContextPayKeyword.MatchString(text) {
				if matchedTx := findClosestTx(txs, ln.EventTimeMs, 20*60*1000); matchedTx != nil {
					snippet := truncateRunes(text, 80)
					if !strings.Contains(matchedTx.Note, snippet) {
						id := candidateID("ctx_tx", matchedTx.ID, idx.ObjectKey, snippet)
						ok, err := sc.store.InsertConsumptionCandidateIfNew(ctx, store.ConsumptionCandidate{
							ID:                  id,
							Kind:                store.CandidateKindContextNote,
							DayKey:              matchedTx.DayKey,
							TxID:                matchedTx.ID,
							SuggestedNote:       truncateRunes(text, 48),
							EventTime:           ln.EventTimeMs,
							SourceType:          store.SourceTypeXiaoerTranscriptUnattributed,
							SourceKey:           idx.ObjectKey,
							EvidenceSnippet:     snippet,
							AttributionVerified: false,
							AttributionWarning:  UnattributedWarning,
							Status:              store.CandidateStatusPending,
							CreatedAt:           nowMs,
							UpdatedAt:           nowMs,
						})
						if err == nil && ok {
							res.ContextCandidates++
						}
					}
				}
			}

			// B) Missed expense candidate (strict 宁缺毋滥; NEVER auto-recorded!)
			if amountCents, ok := parseStrictMissedExpenseAmount(text); ok {
				if !hasMatchingExpense(txs, idx.DayKey, ln.EventTimeMs, amountCents) {
					snippet := truncateRunes(text, 100)
					cat := guessBasicCategory(text)
					id := candidateID("missed", idx.DayKey, strconv.Itoa(amountCents), snippet)
					inserted, err := sc.store.InsertConsumptionCandidateIfNew(ctx, store.ConsumptionCandidate{
						ID:                   id,
						Kind:                 store.CandidateKindMissedExpense,
						DayKey:               idx.DayKey,
						SuggestedAmountCents: &amountCents,
						SuggestedCategory:    cat,
						EventTime:            ln.EventTimeMs,
						SourceType:           store.SourceTypeXiaoerTranscriptUnattributed,
						SourceKey:            idx.ObjectKey,
						EvidenceSnippet:      snippet,
						AttributionVerified:  false,
						AttributionWarning:   UnattributedWarning,
						Status:               store.CandidateStatusPending,
						CreatedAt:            nowMs,
						UpdatedAt:            nowMs,
					})
					if err == nil && inserted {
						res.MissedCandidates++
					}
				}
			}
		}
	}

	res.DurationMs = time.Since(start).Milliseconds()
	res.Message = fmt.Sprintf("扫描 %d 个转写文件，新增备注候选 %d 条、漏记候选 %d 条",
		res.ScannedFiles, res.ContextCandidates, res.MissedCandidates)
	return res
}

func (sc *ConsumptionScanner) generateFootprintContextCandidates(
	ctx context.Context,
	asset store.XiaoerDailyAsset,
	txs []store.FinanceTxRecord,
	nowMs int64,
) int {
	root, ok := decodeJSONMap(asset.Payload)
	if !ok {
		return 0
	}
	var visits []map[string]any
	for _, k := range []string{"places", "visits", "stops", "locations", "stays"} {
		if arr := asSlice(root[k]); len(arr) > 0 {
			for _, it := range arr {
				if m := asMap(it); m != nil {
					visits = append(visits, m)
				}
			}
		}
	}
	if len(visits) == 0 {
		return 0
	}

	inserted := 0
	for _, ftx := range txs {
		if ftx.DayKey != asset.DayKey || ftx.Type != "支出" || ftx.TxTime <= 0 {
			continue
		}
		for _, v := range visits {
			placeName := firstString(v, "name", "place", "title", "address", "label")
			if placeName == "" {
				continue
			}
			if strings.Contains(ftx.Note, placeName) || strings.Contains(ftx.Merchant, placeName) {
				continue
			}
			startMs := parseFlexibleTimeMs(asset.DayKey, firstString(v, "start", "start_time", "arrival", "arrived_at"), sc.loc)
			endMs := parseFlexibleTimeMs(asset.DayKey, firstString(v, "end", "end_time", "departure", "left_at"), sc.loc)
			if startMs == 0 && endMs == 0 {
				continue
			}
			if endMs == 0 {
				endMs = startMs
			}
			if startMs == 0 {
				startMs = endMs
			}
			const graceMs = 30 * 60 * 1000
			if ftx.TxTime < startMs-graceMs || ftx.TxTime > endMs+graceMs {
				continue
			}
			note := fmt.Sprintf("足迹：%s", truncateRunes(placeName, 36))
			id := candidateID("ctx_fp", ftx.ID, placeName)
			ok, err := sc.store.InsertConsumptionCandidateIfNew(ctx, store.ConsumptionCandidate{
				ID:                  id,
				Kind:                store.CandidateKindContextNote,
				DayKey:              ftx.DayKey,
				TxID:                ftx.ID,
				SuggestedNote:       note,
				EventTime:           ftx.TxTime,
				SourceType:          store.SourceTypeFootprint,
				SourceKey:           asset.SourceKey,
				EvidenceSnippet:     truncateRunes(fmt.Sprintf("%s（足迹时段重叠）", placeName), 80),
				AttributionVerified: true,
				AttributionWarning:  "",
				Status:              store.CandidateStatusPending,
				CreatedAt:           nowMs,
				UpdatedAt:           nowMs,
			})
			if err == nil && ok {
				inserted++
			}
			break
		}
	}
	return inserted
}

type rawUtteranceLine struct {
	Text        string
	EventTimeMs int64
}

// extractRawUnattributedLines streams transcript content WITHOUT reading or trusting `isMe`.
// For JSON transcripts, ONLY raw segment/utterance arrays are read — NEVER conversation/period summaries!
func extractRawUnattributedLines(r io.Reader, ext, dayKey string, loc *time.Location) ([]rawUtteranceLine, int64) {
	if ext == ".json" {
		raw, err := io.ReadAll(io.LimitReader(r, maxScanTranscriptBytes))
		if err != nil {
			return nil, int64(len(raw))
		}
		root, ok := decodeJSONMap(raw)
		if !ok {
			return nil, int64(len(raw))
		}
		var out []rawUtteranceLine
		// Extract ONLY raw segments/utterances/lines — deliberately ignoring `summary`, `cards`, `periods`, and `isMe`!
		convs := findList(root, "conversations", "records", "sessions", "entries", "items")
		if len(convs) == 0 {
			// Single-level segments array?
			convs = []any{root}
		}
		for _, conv := range convs {
			cm := asMap(conv)
			if cm == nil {
				continue
			}
			convStartMs := parseFlexibleTimeMs(dayKey, firstString(cm, "start_time", "started_at", "start", "begin_time"), loc)
			for _, arrKey := range []string{"segments", "utterances", "sentences", "messages", "turns", "lines"} {
				segs := asSlice(cm[arrKey])
				if len(segs) == 0 {
					continue
				}
				for _, seg := range segs {
					sm := asMap(seg)
					if sm == nil {
						if s := asString(seg); s != "" {
							out = append(out, rawUtteranceLine{Text: s, EventTimeMs: convStartMs})
						}
						continue
					}
					// Intentionally DO NOT check or filter by sm["isMe"] / sm["is_me"]!
					txt := firstString(sm, "text", "content", "sentence", "utterance")
					if txt == "" {
						continue
					}
					evMs := parseFlexibleTimeMs(dayKey, firstString(sm, "start_time", "timestamp", "time", "start"), loc)
					if evMs == 0 {
						evMs = convStartMs
					}
					out = append(out, rawUtteranceLine{Text: txt, EventTimeMs: evMs})
				}
				break
			}
		}
		return out, int64(len(raw))
	}

	// Stream plain .md / .txt line by line using bounded buffer (low memory on 128m VPS).
	// Skip markdown headings / summary sections.
	var out []rawUtteranceLine
	var totalBytes int64
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 0, 16<<10), 128<<10)
	inSummarySection := false
	for scanner.Scan() {
		line := scanner.Text()
		totalBytes += int64(len(line)) + 1
		if totalBytes > maxScanTranscriptBytes {
			break
		}
		t := strings.TrimSpace(line)
		if t == "" {
			continue
		}
		if strings.HasPrefix(t, "#") {
			lower := strings.ToLower(t)
			inSummarySection = strings.Contains(lower, "总结") || strings.Contains(lower, "summary") || strings.Contains(lower, "时段")
			continue
		}
		if inSummarySection {
			continue
		}
		evMs := parseFlexibleTimeMs(dayKey, t, loc)
		out = append(out, rawUtteranceLine{Text: t, EventTimeMs: evMs})
	}
	return out, totalBytes
}

func parseStrictMissedExpenseAmount(text string) (int, bool) {
	if !reExplicitPaymentVerb.MatchString(text) {
		return 0, false
	}
	if reRejectMissedPhrase.MatchString(text) {
		return 0, false
	}
	m := reYuanAmount.FindStringSubmatch(text)
	if len(m) == 0 {
		return 0, false
	}
	var yuan float64
	switch {
	case m[1] != "":
		yuan, _ = strconv.ParseFloat(m[1], 64)
	case m[2] != "":
		yuan, _ = strconv.ParseFloat(m[2], 64)
	case m[3] != "":
		whole, _ := strconv.Atoi(m[3])
		jiao, _ := strconv.Atoi(m[4])
		yuan = float64(whole) + float64(jiao)/10.0
	}
	if math.IsNaN(yuan) || math.IsInf(yuan, 0) || yuan < 0.5 || yuan > 50000 {
		return 0, false
	}
	cents := int(math.Round(yuan * 100))
	if cents <= 0 {
		return 0, false
	}
	return cents, true
}

func hasMatchingExpense(txs []store.FinanceTxRecord, dayKey string, eventTimeMs int64, amountCents int) bool {
	for _, tx := range txs {
		if tx.Type != "支出" {
			continue
		}
		if tx.AmountCents != amountCents {
			continue
		}
		if eventTimeMs > 0 && tx.TxTime > 0 {
			diff := tx.TxTime - eventTimeMs
			if diff < 0 {
				diff = -diff
			}
			if diff <= 2*60*60*1000 {
				return true
			}
		}
		if tx.DayKey == dayKey {
			return true
		}
	}
	return false
}

func findClosestTx(txs []store.FinanceTxRecord, eventTimeMs int64, maxWindowMs int64) *store.FinanceTxRecord {
	var best *store.FinanceTxRecord
	bestDiff := maxWindowMs + 1
	for i := range txs {
		tx := &txs[i]
		if tx.Type != "支出" || tx.TxTime <= 0 {
			continue
		}
		diff := tx.TxTime - eventTimeMs
		if diff < 0 {
			diff = -diff
		}
		if diff <= maxWindowMs && diff < bestDiff {
			bestDiff = diff
			best = tx
		}
	}
	return best
}

func parseFlexibleTimeMs(dayKey, raw string, loc *time.Location) int64 {
	s := strings.TrimSpace(raw)
	if s == "" {
		return 0
	}
	if loc == nil {
		loc = time.UTC
	}
	for _, layout := range []string{time.RFC3339Nano, time.RFC3339, "2006-01-02 15:04:05", "2006-01-02 15:04"} {
		if t, err := time.ParseInLocation(layout, s, loc); err == nil {
			return t.UnixMilli()
		}
	}
	if m := reClockTime.FindStringSubmatch(s); len(m) >= 3 && dayKey != "" {
		base, err := time.ParseInLocation("2006-01-02", dayKey, loc)
		if err == nil {
			hh, _ := strconv.Atoi(m[1])
			mm, _ := strconv.Atoi(m[2])
			ss := 0
			if len(m) >= 4 && m[3] != "" {
				ss, _ = strconv.Atoi(m[3])
			}
			return time.Date(base.Year(), base.Month(), base.Day(), hh, mm, ss, 0, loc).UnixMilli()
		}
	}
	return 0
}

func guessBasicCategory(text string) string {
	switch {
	case containsAny(text, "地铁", "记次卡"):
		return "交通·地铁"
	case containsAny(text, "充电", "电动车"):
		return "交通·充电"
	case containsAny(text, "打车", "滴滴", "公交"):
		return "交通"
	case containsAny(text, "奥乐齐", "盒马", "超市", "山姆"):
		return "购物"
	case containsAny(text, "好想来", "零食", "冰激淋", "冰淇淋"):
		return "零食"
	case containsAny(text, "水果"):
		return "水果"
	case containsAny(text, "烟", "酒", "电子烟"):
		return "烟酒"
	case containsAny(text, "猫", "宠物", "疫苗"):
		return "宠物"
	case containsAny(text, "早饭", "早餐"):
		return "餐饮·早餐"
	case containsAny(text, "午饭", "午餐"):
		return "餐饮·午餐"
	case containsAny(text, "晚饭", "晚餐"):
		return "餐饮·晚餐"
	case containsAny(text, "咖啡", "奶茶", "吃饭", "外卖", "烤鸭", "火锅", "麻辣烫", "猪脚饭", "胖哥俩"):
		return "餐饮"
	default:
		return "其他"
	}
}

func candidateID(parts ...string) string {
	h := sha256.Sum256([]byte(strings.Join(parts, "|")))
	return hex.EncodeToString(h[:16])
}

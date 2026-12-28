package analyzer

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/sensitive"
	"jiyibi-diary/internal/store"
)

const (
	defaultReadLength    = 256 << 10 // 256 KiB
	maxSingleReadBytes   = 1 << 20   // 1 MiB
	maxExtractFileBytes  = 4 << 20   // 4 MiB
	maxExtractOutBytes   = 256 << 10 // 256 KiB
	maxSearchFileBytes   = 8 << 20   // 8 MiB
	maxSearchFilesPerRun = 500
	defaultSearchMatches = 20
	maxSearchMatches     = 50
	maxListToolItems     = 500
	maxDiaryToolDays     = 60
	maxParallelToolCalls = 4
)

type byteBudget struct {
	mu    sync.Mutex
	used  int64
	limit int64
}

type ByteBudget = byteBudget

func NewByteBudget(limit int64) *ByteBudget {
	return newByteBudget(limit)
}

func (b *byteBudget) Snapshot() (used, limit int64) { return b.snapshot() }

// OSSViewer exposes the exact read-only OSS viewer tool definitions and executors
// (with shared byte-budget circuit breaker and parallel-safe guards) for reuse by
// other server agents such as the finance Q&A agent — without exposing diary DB tools.
type OSSViewer struct {
	exec *toolExecutor
}

func NewOSSViewer(oss *ossclient.Client, loc *time.Location, maxBytes int64) *OSSViewer {
	if loc == nil {
		loc = time.UTC
	}
	return &OSSViewer{
		exec: &toolExecutor{
			oss:    oss,
			loc:    loc,
			budget: newByteBudget(maxBytes),
		},
	}
}

// WithKeyFilter restricts OSS viewer access to objects for which allow(key) returns true.
// Filtered objects are hidden from list_oss and blocked before any OSS read/head/budget charge.
func (v *OSSViewer) WithKeyFilter(allow func(key string) bool) *OSSViewer {
	if v != nil && v.exec != nil {
		v.exec.keyFilter = allow
	}
	return v
}

func (v *OSSViewer) ToolDefs() []map[string]any {
	all := openAIToolDefs()
	out := make([]map[string]any, 0, len(all))
	for _, d := range all {
		if fn, ok := d["function"].(map[string]any); ok {
			if name, _ := fn["name"].(string); name == "get_diary_data" {
				continue
			}
		}
		out = append(out, d)
	}
	return out
}

func (v *OSSViewer) Execute(ctx context.Context, name, rawArgs string) (content string, budgetExhausted bool) {
	switch name {
	case "list_oss", "read_oss", "search_oss", "extract_json":
		res := v.exec.execute(ctx, name, rawArgs)
		return res.content, res.budgetExhausted
	default:
		res := jsonResult(map[string]any{"error": fmt.Sprintf("tool %q is not permitted in finance scope", name)}, false)
		return res.content, false
	}
}

func (v *OSSViewer) CallCount() int64 { return v.exec.callCount.Load() }

func (v *OSSViewer) BytesRead() (used, limit int64) { return v.exec.budget.snapshot() }

func newByteBudget(limit int64) *byteBudget {
	if limit <= 0 {
		limit = 20 << 20
	}
	return &byteBudget{limit: limit}
}

func (b *byteBudget) reserve(want int64) (granted int64, exhausted bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	rem := b.limit - b.used
	if rem <= 0 {
		return 0, true
	}
	if want > rem {
		granted = rem
	} else {
		granted = want
	}
	b.used += granted
	return granted, false
}

func (b *byteBudget) refund(unused int64) {
	if unused <= 0 {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.used -= unused
	if b.used < 0 {
		b.used = 0
	}
}

func (b *byteBudget) snapshot() (used, limit int64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.used, b.limit
}

type toolExecutor struct {
	store     *store.Store
	oss       *ossclient.Client
	loc       *time.Location
	budget    *byteBudget
	keyFilter func(key string) bool
	callCount atomic.Int64
}

type toolExecResult struct {
	content         string
	budgetExhausted bool
}

func openAIToolDefs() []map[string]any {
	return []map[string]any{
		{
			"type": "function",
			"function": map[string]any{
				"name":        "list_oss",
				"description": "列举阿里云 OSS 部署配置的专用桶（只读）中的对象与子目录，返回 key/大小/修改时间/是否可读。",
				"parameters": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"prefix": map[string]any{
							"type":        "string",
							"description": "对象前缀，例如 \"饭耳/记录/2026/12/\"；留空列根目录。",
						},
						"recursive": map[string]any{
							"type":        "boolean",
							"description": "是否递归列举子目录，默认 false。",
						},
					},
				},
			},
		},
		{
			"type": "function",
			"function": map[string]any{
				"name":        "read_oss",
				"description": "从 部署配置的专用桶 分段读取文本文件（仅允许 .json/.jsonl/.md/.txt/.csv），单次上限 1MB，可按 next_offset 多次续读。iRecorder/ 下的键盘记录原文返回前会脱敏。",
				"parameters": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"key": map[string]any{
							"type":        "string",
							"description": "完整的 OSS 对象 key。",
						},
						"offset": map[string]any{
							"type":        "integer",
							"description": "起始字节偏移，默认 0。",
						},
						"length": map[string]any{
							"type":        "integer",
							"description": "读取字节数，默认 262144（256KB），最大 1048576（1MB）。",
						},
					},
					"required": []string{"key"},
				},
			},
		},
		{
			"type": "function",
			"function": map[string]any{
				"name":        "search_oss",
				"description": "在 部署配置的专用桶 指定前缀下的文本对象（.json/.jsonl/.md/.txt/.csv）中流式搜索关键词（不区分大小写），返回命中片段。iRecorder/ 命中片段会脱敏。",
				"parameters": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"prefix": map[string]any{
							"type":        "string",
							"description": "搜索范围前缀，例如 \"饭耳/记录/2026/12/\"。",
						},
						"keyword": map[string]any{
							"type":        "string",
							"description": "要搜索的关键词。",
						},
						"max_matches": map[string]any{
							"type":        "integer",
							"description": "最多返回命中条数，默认 20，上限 50。",
						},
					},
					"required": []string{"keyword"},
				},
			},
		},
		{
			"type": "function",
			"function": map[string]any{
				"name":        "extract_json",
				"description": "从 部署配置的专用桶 的 .json 对象按简化 JSON 路径抽取字段（如 day.conversations[*].summary），省 token。",
				"parameters": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"key": map[string]any{
							"type":        "string",
							"description": "完整的 .json 对象 key。",
						},
						"path": map[string]any{
							"type":        "string",
							"description": "JSON 路径，支持点号、数组下标与通配符，如 day.conversations[*].summary、cards[0].title。",
						},
					},
					"required": []string{"key", "path"},
				},
			},
		},
		{
			"type": "function",
			"function": map[string]any{
				"name":        "get_diary_data",
				"description": "通过日记服务内部只读接口获取指定日期范围的每日整理稿、日记原稿碎片、消费汇总和小耳结构化索引/摘要（单次最多 60 天）。",
				"parameters": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"start_day": map[string]any{
							"type":        "string",
							"description": "起始日期 YYYY-MM-DD。",
						},
						"end_day": map[string]any{
							"type":        "string",
							"description": "结束日期 YYYY-MM-DD。",
						},
					},
					"required": []string{"start_day", "end_day"},
				},
			},
		},
	}
}

func (te *toolExecutor) execute(ctx context.Context, name, rawArgs string) toolExecResult {
	te.callCount.Add(1)
	switch name {
	case "list_oss":
		return te.listOSS(ctx, rawArgs)
	case "read_oss":
		return te.readOSS(ctx, rawArgs)
	case "search_oss":
		return te.searchOSS(ctx, rawArgs)
	case "extract_json":
		return te.extractJSON(ctx, rawArgs)
	case "get_diary_data":
		return te.getDiaryData(ctx, rawArgs)
	default:
		return jsonResult(map[string]any{"error": fmt.Sprintf("unknown tool %q", name)}, false)
	}
}

func (te *toolExecutor) listOSS(ctx context.Context, rawArgs string) toolExecResult {
	var args struct {
		Prefix    string `json:"prefix"`
		Recursive bool   `json:"recursive"`
	}
	if strings.TrimSpace(rawArgs) != "" {
		if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
			return jsonResult(map[string]any{"error": "invalid arguments"}, false)
		}
	}
	res, err := te.oss.List(ctx, ossclient.ListOptions{
		Prefix:    args.Prefix,
		Recursive: args.Recursive,
		MaxItems:  maxListToolItems,
	})
	if err != nil {
		return jsonResult(map[string]any{"error": te.oss.Redact(err.Error())}, false)
	}
	slog.Info("tool:list_oss", "prefix", res.Prefix, "dirs", len(res.Dirs), "objects", len(res.Objects))
	type item struct {
		Key          string `json:"key"`
		Size         int64  `json:"size"`
		LastModified string `json:"last_modified,omitempty"`
		Readable     bool   `json:"readable"`
	}
	objs := make([]item, 0, len(res.Objects))
	for _, o := range res.Objects {
		if te.keyFilter != nil && !te.keyFilter(o.Key) {
			continue
		}
		lm := ""
		if !o.LastModified.IsZero() {
			lm = o.LastModified.In(te.loc).Format(time.RFC3339)
		}
		objs = append(objs, item{
			Key:          o.Key,
			Size:         o.Size,
			LastModified: lm,
			Readable:     o.Readable,
		})
	}
	return jsonResult(map[string]any{
		"bucket":    res.Bucket,
		"prefix":    res.Prefix,
		"recursive": res.Recursive,
		"dirs":      res.Dirs,
		"objects":   objs,
		"truncated": res.Truncated,
	}, false)
}

func (te *toolExecutor) readOSS(ctx context.Context, rawArgs string) toolExecResult {
	var args struct {
		Key    string `json:"key"`
		Offset int64  `json:"offset"`
		Length int64  `json:"length"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil || strings.TrimSpace(args.Key) == "" {
		return jsonResult(map[string]any{"error": "invalid arguments: key is required"}, false)
	}
	if te.keyFilter != nil && !te.keyFilter(args.Key) {
		return jsonResult(map[string]any{"error": "access to this OSS object is blocked"}, false)
	}
	if args.Offset < 0 {
		return jsonResult(map[string]any{"error": "offset must be >= 0"}, false)
	}
	reqLen := args.Length
	if reqLen <= 0 {
		reqLen = defaultReadLength
	}
	if reqLen > maxSingleReadBytes {
		reqLen = maxSingleReadBytes
	}

	granted, exhausted := te.budget.reserve(reqLen)
	if exhausted {
		used, limit := te.budget.snapshot()
		return jsonResult(map[string]any{
			"error":              fmt.Sprintf("已达到本次周分析的 OSS 读取字节上限（%d 字节 / %.1f MB），请停止继续读取并基于已有素材完成报告。", limit, float64(limit)/(1<<20)),
			"budget_exhausted":   true,
			"budget_used_bytes":  used,
			"budget_limit_bytes": limit,
		}, true)
	}

	rr, err := te.oss.GetRange(ctx, args.Key, args.Offset, granted)
	if err != nil {
		te.budget.refund(granted)
		return jsonResult(map[string]any{"error": te.oss.Redact(err.Error())}, false)
	}
	actual := int64(len(rr.Data))
	te.budget.refund(granted - actual)

	validData := rr.Data
	if !rr.EOF {
		trimmed := trimTrailingIncompleteUTF8(validData)
		if len(trimmed) > 0 {
			validData = trimmed
		}
	}
	nextOffset := args.Offset + int64(len(validData))
	used, limit := te.budget.snapshot()
	hitLimit := used >= limit

	slog.Info("tool:read_oss", "key", rr.Key, "offset", args.Offset, "bytes", actual, "total_bytes", used, "limit", limit)

	content := string(validData)
	redacted := false
	if strings.HasPrefix(rr.Key, "iRecorder/") {
		// Keyboard-record originals may contain passwords/keys/codes;
		// the model only ever sees the redacted form.
		content = sensitive.Redact(content)
		redacted = true
	}
	payload := map[string]any{
		"key":                rr.Key,
		"offset":             args.Offset,
		"returned_bytes":     len(validData),
		"next_offset":        nextOffset,
		"total_size":         rr.TotalSize,
		"eof":                rr.EOF,
		"content":            content,
		"redacted":           redacted,
		"budget_used_bytes":  used,
		"budget_limit_bytes": limit,
	}
	if hitLimit && !rr.EOF {
		payload["budget_exhausted"] = true
		payload["note"] = "本次读取后已触达 OSS 读取字节上限，请基于已有素材收尾。"
	}
	return jsonResult(payload, hitLimit && !rr.EOF)
}

func (te *toolExecutor) searchOSS(ctx context.Context, rawArgs string) toolExecResult {
	var args struct {
		Prefix     string `json:"prefix"`
		Keyword    string `json:"keyword"`
		MaxMatches int    `json:"max_matches"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil || strings.TrimSpace(args.Keyword) == "" {
		return jsonResult(map[string]any{"error": "invalid arguments: keyword is required"}, false)
	}
	kw := strings.ToLower(strings.TrimSpace(args.Keyword))
	maxMatches := args.MaxMatches
	if maxMatches <= 0 {
		maxMatches = defaultSearchMatches
	}
	if maxMatches > maxSearchMatches {
		maxMatches = maxSearchMatches
	}

	if used, limit := te.budget.snapshot(); used >= limit {
		return jsonResult(map[string]any{
			"error":              fmt.Sprintf("已达到本次周分析的 OSS 读取字节上限（%d 字节），无法继续搜索，请基于已有素材完成报告。", limit),
			"budget_exhausted":   true,
			"budget_used_bytes":  used,
			"budget_limit_bytes": limit,
		}, true)
	}

	listed, err := te.oss.List(ctx, ossclient.ListOptions{
		Prefix:    args.Prefix,
		Recursive: true,
		MaxItems:  maxSearchFilesPerRun,
	})
	if err != nil {
		return jsonResult(map[string]any{"error": te.oss.Redact(err.Error())}, false)
	}

	type hit struct {
		Key        string `json:"key"`
		ByteOffset int64  `json:"byte_offset"`
		Snippet    string `json:"snippet"`
	}
	hits := make([]hit, 0)
	var filesScanned, skippedLarge int
	var totalScanned int64
	budgetExhausted := false

	for _, obj := range listed.Objects {
		if len(hits) >= maxMatches {
			break
		}
		if !obj.Readable || obj.Size == 0 {
			continue
		}
		if te.keyFilter != nil && !te.keyFilter(obj.Key) {
			continue
		}
		if obj.Size > maxSearchFileBytes {
			skippedLarge++
			continue
		}
		want := obj.Size
		if want <= 0 {
			want = maxSearchFileBytes
		}
		granted, exhausted := te.budget.reserve(want)
		if exhausted {
			budgetExhausted = true
			break
		}

		sr, err := te.oss.OpenStream(ctx, obj.Key, granted)
		if err != nil {
			te.budget.refund(granted)
			continue
		}
		fileHits, scanned, scanErr := streamSearchObject(sr.Body, obj.Key, kw, maxMatches-len(hits))
		_ = sr.Body.Close()
		te.budget.refund(granted - scanned)
		totalScanned += scanned
		filesScanned++
		if scanErr != nil {
			continue
		}
		for _, fh := range fileHits {
			snippet := fh.snippet
			if strings.HasPrefix(fh.key, "iRecorder/") {
				snippet = sensitive.Redact(snippet)
			}
			hits = append(hits, hit{Key: fh.key, ByteOffset: fh.offset, Snippet: snippet})
		}
		if scanned >= granted && obj.Size > granted {
			budgetExhausted = true
			break
		}
	}

	used, limit := te.budget.snapshot()
	slog.Info("tool:search_oss", "prefix", listed.Prefix, "files", filesScanned, "bytes", totalScanned, "matches", len(hits), "total_bytes", used, "limit", limit)

	out := map[string]any{
		"prefix":             listed.Prefix,
		"files_scanned":      filesScanned,
		"skipped_large":      skippedLarge,
		"scanned_bytes":      totalScanned,
		"matches":            hits,
		"budget_used_bytes":  used,
		"budget_limit_bytes": limit,
		"list_truncated":     listed.Truncated,
	}
	if budgetExhausted {
		out["budget_exhausted"] = true
		out["note"] = "搜索过程中触达本次周分析 OSS 读取字节上限（已返回触顶前的命中），请停止读取并完成报告。"
	}
	return jsonResult(out, budgetExhausted)
}

type rawHit struct {
	key     string
	offset  int64
	snippet string
}

// streamSearchObject scans an object in small chunks (64 KiB) to stay safely inside the 128m RAM limit.
func streamSearchObject(r io.Reader, key, lowerKeyword string, limit int) ([]rawHit, int64, error) {
	const chunkSize = 64 << 10
	kwLen := len(lowerKeyword)
	overlapMax := kwLen + 300
	if overlapMax < 512 {
		overlapMax = 512
	}
	buf := make([]byte, chunkSize)
	var carry []byte
	var carryStart int64
	var totalRead int64
	var hits []rawHit
	var lastHitGlobal int64 = -1

	for len(hits) < limit {
		n, err := r.Read(buf)
		if n > 0 {
			chunkStart := carryStart
			data := make([]byte, len(carry)+n)
			copy(data, carry)
			copy(data[len(carry):], buf[:n])
			totalRead += int64(n)

			lowerData := strings.ToLower(string(data))
			searchFrom := 0
			for len(hits) < limit {
				idx := strings.Index(lowerData[searchFrom:], lowerKeyword)
				if idx < 0 {
					break
				}
				pos := searchFrom + idx
				globalPos := chunkStart + int64(pos)
				searchFrom = pos + len(lowerKeyword)
				if lastHitGlobal >= 0 && globalPos-lastHitGlobal < 80 {
					continue
				}
				lastHitGlobal = globalPos

				// Extract valid UTF-8 snippet around match using byte window then rune trim.
				sStart := pos - 180
				if sStart < 0 {
					sStart = 0
				}
				sEnd := pos + len(lowerKeyword) + 240
				if sEnd > len(lowerData) {
					sEnd = len(lowerData)
				}
				snippet := strings.TrimSpace(string([]byte(lowerData[sStart:sEnd])))
				// Prefer original casing from data when lengths match (ASCII/CJK).
				if len(lowerData) == len(data) {
					snippet = strings.TrimSpace(string(data[sStart:sEnd]))
				}
				snippet = trimValidUTF8Edges(snippet)
				hits = append(hits, rawHit{
					key:     key,
					offset:  globalPos,
					snippet: snippet,
				})
			}

			if len(data) > overlapMax {
				keep := overlapMax
				carry = append([]byte(nil), data[len(data)-keep:]...)
				carryStart = chunkStart + int64(len(data)-keep)
			} else {
				carry = data
				carryStart = chunkStart
			}
		}
		if err == io.EOF {
			break
		}
		if err != nil {
			return hits, totalRead, err
		}
	}
	return hits, totalRead, nil
}

func (te *toolExecutor) extractJSON(ctx context.Context, rawArgs string) toolExecResult {
	var args struct {
		Key  string `json:"key"`
		Path string `json:"path"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil || strings.TrimSpace(args.Key) == "" {
		return jsonResult(map[string]any{"error": "invalid arguments: key and path are required"}, false)
	}
	if te.keyFilter != nil && !te.keyFilter(args.Key) {
		return jsonResult(map[string]any{"error": "access to this OSS object is blocked"}, false)
	}
	if !ossclient.IsJSONKey(args.Key) {
		return jsonResult(map[string]any{"error": "extract_json only supports .json objects"}, false)
	}

	used, limit := te.budget.snapshot()
	if used >= limit {
		return jsonResult(map[string]any{
			"error":              fmt.Sprintf("已达到本次周分析的 OSS 读取字节上限（%d 字节），请基于已有素材完成报告。", limit),
			"budget_exhausted":   true,
			"budget_used_bytes":  used,
			"budget_limit_bytes": limit,
		}, true)
	}

	meta, headErr := te.oss.Head(ctx, args.Key)
	if headErr != nil {
		return jsonResult(map[string]any{"error": te.oss.Redact(headErr.Error())}, false)
	}
	if meta.Size > maxExtractFileBytes {
		return jsonResult(map[string]any{
			"error":      fmt.Sprintf("JSON 文件超过 extract_json 单文件上限（%d bytes > %d bytes），请改用 read_oss 分段读取或 search_oss 搜索。", meta.Size, maxExtractFileBytes),
			"total_size": meta.Size,
		}, false)
	}
	want := meta.Size
	if want <= 0 {
		want = maxExtractFileBytes
	}
	granted, exhausted := te.budget.reserve(want)
	if exhausted {
		u, l := te.budget.snapshot()
		return jsonResult(map[string]any{
			"error":              fmt.Sprintf("已达到本次周分析的 OSS 读取字节上限（%d 字节），请基于已有素材完成报告。", l),
			"budget_exhausted":   true,
			"budget_used_bytes":  u,
			"budget_limit_bytes": l,
		}, true)
	}
	if meta.Size > 0 && meta.Size > granted {
		te.budget.refund(granted)
		u, l := te.budget.snapshot()
		return jsonResult(map[string]any{
			"error":              fmt.Sprintf("剩余 OSS 读取预算（%d bytes）不足以读取该 JSON（%d bytes），请改用 read_oss 或直接完成报告。", l-u, meta.Size),
			"budget_exhausted":   true,
			"budget_used_bytes":  u,
			"budget_limit_bytes": l,
		}, true)
	}

	raw, _, err := te.oss.ReadAllLimited(ctx, args.Key, granted)
	if err != nil {
		te.budget.refund(granted)
		return jsonResult(map[string]any{"error": te.oss.Redact(err.Error())}, false)
	}
	te.budget.refund(granted - int64(len(raw)))

	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var root any
	if err := dec.Decode(&root); err != nil {
		return jsonResult(map[string]any{"error": "invalid json content"}, false)
	}
	val, matchCount, err := evalJSONPath(root, args.Path)
	if err != nil {
		return jsonResult(map[string]any{"error": err.Error()}, false)
	}
	encoded, err := json.Marshal(val)
	if err != nil {
		return jsonResult(map[string]any{"error": "encode extracted value failed"}, false)
	}
	truncated := false
	var resultField any = json.RawMessage(encoded)
	if len(encoded) > maxExtractOutBytes {
		truncated = true
		cut := trimTrailingIncompleteUTF8(encoded[:maxExtractOutBytes])
		resultField = string(cut)
	}

	used, limit = te.budget.snapshot()
	slog.Info("tool:extract_json", "key", meta.Key, "read_bytes", len(raw), "out_bytes", len(encoded), "total_bytes", used, "limit", limit)

	out := map[string]any{
		"key":                meta.Key,
		"path":               args.Path,
		"match_count":        matchCount,
		"truncated":          truncated,
		"result":             resultField,
		"budget_used_bytes":  used,
		"budget_limit_bytes": limit,
	}
	if truncated {
		out["note"] = "抽取结果超过 256KB，已截断；请缩小 JSON 路径或用 read_oss 分段读取。"
	}
	return jsonResult(out, false)
}

// getDiaryData reads diary service data strictly through Store interface methods (no raw DB path or SQL).
func (te *toolExecutor) getDiaryData(ctx context.Context, rawArgs string) toolExecResult {
	var args struct {
		StartDay string `json:"start_day"`
		EndDay   string `json:"end_day"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		return jsonResult(map[string]any{"error": "invalid arguments"}, false)
	}
	sDate, err1 := time.ParseInLocation("2006-01-02", strings.TrimSpace(args.StartDay), te.loc)
	eDate, err2 := time.ParseInLocation("2006-01-02", strings.TrimSpace(args.EndDay), te.loc)
	if err1 != nil || err2 != nil || eDate.Before(sDate) {
		return jsonResult(map[string]any{"error": "start_day and end_day must be valid YYYY-MM-DD with end_day >= start_day"}, false)
	}
	if eDate.Sub(sDate) > time.Duration(maxDiaryToolDays)*24*time.Hour {
		return jsonResult(map[string]any{"error": fmt.Sprintf("date range exceeds %d days limit", maxDiaryToolDays)}, false)
	}
	startDay := sDate.Format("2006-01-02")
	endDay := eDate.Format("2006-01-02")

	digests, err := te.store.ListDigestsInRange(ctx, startDay, endDay)
	if err != nil {
		return jsonResult(map[string]any{"error": err.Error()}, false)
	}
	entries, err := te.store.ListEntriesInRange(ctx, startDay, endDay)
	if err != nil {
		return jsonResult(map[string]any{"error": err.Error()}, false)
	}
	spending, err := te.store.ListSpendingInRange(ctx, startDay, endDay)
	if err != nil {
		return jsonResult(map[string]any{"error": err.Error()}, false)
	}
	xIndex, _ := te.store.ListOSSObjectIndexInRange(ctx, startDay, endDay)
	xAssets, _ := te.store.ListXiaoerAssetsInRange(ctx, startDay, endDay)
	workCards, _ := te.store.ListWorkCardsInRange(ctx, startDay, endDay)

	res := jsonResult(map[string]any{
		"start_day":     startDay,
		"end_day":       endDay,
		"digests":       digests,
		"entries":       entries,
		"spending":      spending,
		"xiaoer_index":  xIndex,
		"xiaoer_assets": xAssets,
		"work_cards":    workCards,
	}, false)
	slog.Info("tool:get_diary_data", "start", startDay, "end", endDay, "out_bytes", len(res.content))
	return res
}

func jsonResult(v any, budgetExhausted bool) toolExecResult {
	b, err := json.Marshal(v)
	if err != nil {
		return toolExecResult{content: `{"error":"marshal tool result failed"}`, budgetExhausted: budgetExhausted}
	}
	return toolExecResult{content: string(b), budgetExhausted: budgetExhausted}
}

func trimTrailingIncompleteUTF8(b []byte) []byte {
	for len(b) > 0 && !utf8.Valid(b) {
		// Strip up to 3 trailing bytes of a split multi-byte UTF-8 rune.
		n := len(b)
		if n > 0 && (b[n-1]&0xC0) == 0x80 {
			b = b[:n-1]
			continue
		}
		if n > 0 && (b[n-1]&0xC0) == 0xC0 {
			b = b[:n-1]
			break
		}
		break
	}
	return b
}

func trimValidUTF8Edges(s string) string {
	b := []byte(s)
	for len(b) > 0 && (b[0]&0xC0) == 0x80 {
		b = b[1:]
	}
	b = trimTrailingIncompleteUTF8(b)
	return strings.TrimSpace(string(b))
}

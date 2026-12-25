package api

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"jiyibi-diary/internal/aiusage"
	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/finance"
	"jiyibi-diary/internal/irecorder"
	"jiyibi-diary/internal/scheduler"
	"jiyibi-diary/internal/store"
	"jiyibi-diary/internal/xiaoer"
)

const (
	ServerVersion = "1.5.3"
	maxBodyBytes  = 4 << 20 // 4 MiB
)

type Server struct {
	store          *store.Store
	analyzer       *analyzer.Analyzer
	importer       *xiaoer.Importer
	irecorder      *irecorder.Importer
	consumption    *xiaoer.ConsumptionScanner
	financeAgent   *finance.Agent
	priceBook      *aiusage.PriceBook
	token          string
	loc            *time.Location
	analyzeWeekday time.Weekday
	analyzeHour    int
	analyzeMinute  int
	importHour     int
	importMinute   int
	startedAt      time.Time
	nowFunc        func() time.Time
}

func NewServer(
	st *store.Store,
	an *analyzer.Analyzer,
	token string,
	loc *time.Location,
	analyzeWeekday time.Weekday,
	analyzeHour int,
	analyzeMinute int,
) *Server {
	return &Server{
		store:          st,
		analyzer:       an,
		token:          token,
		loc:            loc,
		analyzeWeekday: analyzeWeekday,
		analyzeHour:    analyzeHour,
		analyzeMinute:  analyzeMinute,
		importHour:     2,
		importMinute:   30,
		startedAt:      time.Now(),
		nowFunc:        time.Now,
	}
}

func (s *Server) SetXiaoerImporter(im *xiaoer.Importer, importHour, importMinute int) {
	s.importer = im
	s.importHour = importHour
	s.importMinute = importMinute
}

func (s *Server) SetIRecorderImporter(im *irecorder.Importer) {
	s.irecorder = im
}

func (s *Server) SetConsumptionScanner(sc *xiaoer.ConsumptionScanner) {
	s.consumption = sc
}

func (s *Server) SetFinanceAgent(fa *finance.Agent) {
	s.financeAgent = fa
}

// SetPriceBook exposes the effective AI list prices in /diary/ai-usage.
func (s *Server) SetPriceBook(pb *aiusage.PriceBook) {
	s.priceBook = pb
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	// Register both /diary/... and root-stripped paths so nginx works with either proxy_pass style.
	mux.HandleFunc("GET /diary/health", s.auth(s.handleHealth))
	mux.HandleFunc("GET /health", s.auth(s.handleHealth))

	mux.HandleFunc("POST /diary/sync", s.auth(s.handleSync))
	mux.HandleFunc("POST /sync", s.auth(s.handleSync))

	mux.HandleFunc("GET /diary/reports", s.auth(s.handleListReports))
	mux.HandleFunc("GET /reports", s.auth(s.handleListReports))

	mux.HandleFunc("POST /diary/reports/{id}/read", s.auth(s.handleMarkReportRead))
	mux.HandleFunc("POST /reports/{id}/read", s.auth(s.handleMarkReportRead))

	mux.HandleFunc("POST /diary/analyze", s.auth(s.handleAnalyze))
	mux.HandleFunc("POST /analyze", s.auth(s.handleAnalyze))

	mux.HandleFunc("GET /diary/xiaoer/status", s.auth(s.handleXiaoerStatus))
	mux.HandleFunc("GET /xiaoer/status", s.auth(s.handleXiaoerStatus))

	mux.HandleFunc("POST /diary/xiaoer/import", s.auth(s.handleXiaoerImport))
	mux.HandleFunc("POST /xiaoer/import", s.auth(s.handleXiaoerImport))

	mux.HandleFunc("GET /diary/xiaoer/candidates", s.auth(s.handleListCandidates))
	mux.HandleFunc("GET /xiaoer/candidates", s.auth(s.handleListCandidates))

	mux.HandleFunc("POST /diary/xiaoer/candidates/{id}/resolve", s.auth(s.handleResolveCandidate))
	mux.HandleFunc("POST /xiaoer/candidates/{id}/resolve", s.auth(s.handleResolveCandidate))

	mux.HandleFunc("POST /diary/xiaoer/scan-consumption", s.auth(s.handleScanConsumption))
	mux.HandleFunc("POST /xiaoer/scan-consumption", s.auth(s.handleScanConsumption))

	mux.HandleFunc("POST /diary/irecorder/import", s.auth(s.handleIRecorderImport))
	mux.HandleFunc("POST /irecorder/import", s.auth(s.handleIRecorderImport))

	mux.HandleFunc("GET /diary/irecorder/cards", s.auth(s.handleListWorkCards))
	mux.HandleFunc("GET /irecorder/cards", s.auth(s.handleListWorkCards))

	mux.HandleFunc("POST /diary/irecorder/cards/{id}/resolve", s.auth(s.handleResolveWorkCard))
	mux.HandleFunc("POST /irecorder/cards/{id}/resolve", s.auth(s.handleResolveWorkCard))

	mux.HandleFunc("GET /diary/irecorder/status", s.auth(s.handleIRecorderStatus))
	mux.HandleFunc("GET /irecorder/status", s.auth(s.handleIRecorderStatus))

	mux.HandleFunc("POST /diary/finance/ask", s.auth(s.handleFinanceAsk))
	mux.HandleFunc("POST /finance/ask", s.auth(s.handleFinanceAsk))

	mux.HandleFunc("GET /diary/ai-usage", s.auth(s.handleAIUsage))
	mux.HandleFunc("GET /ai-usage", s.auth(s.handleAIUsage))

	mux.HandleFunc("GET /diary/jobs/{id}", s.auth(s.handleGetJob))
	mux.HandleFunc("GET /jobs/{id}", s.auth(s.handleGetJob))

	return mux
}

func (s *Server) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		authHeader := strings.TrimSpace(r.Header.Get("Authorization"))
		const prefix = "Bearer "
		if !strings.HasPrefix(authHeader, prefix) {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "missing bearer token"})
			return
		}
		provided := strings.TrimSpace(strings.TrimPrefix(authHeader, prefix))
		if len(provided) != len(s.token) || subtle.ConstantTimeCompare([]byte(provided), []byte(s.token)) != 1 {
			writeJSON(w, http.StatusUnauthorized, map[string]any{"ok": false, "error": "invalid token"})
			return
		}
		next(w, r)
	}
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	now := s.nowFunc()
	stats, err := s.store.HealthStats(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	status := stats.LastAnalyzeStatus
	if status == "" && !s.analyzer.IsConfigured() {
		status = string(analyzer.StatusSkippedNoKey)
	}
	nextAnalyze := scheduler.NextWeeklyRun(now, s.loc, s.analyzeWeekday, s.analyzeHour, s.analyzeMinute)
	nextImport := scheduler.NextDailyRun(now, s.loc, s.importHour, s.importMinute)

	xiaoerInfo := map[string]any{
		"configured":     s.importer != nil && s.importer.IsConfigured(),
		"next_import_at": nextImport.UnixMilli(),
	}
	if s.importer != nil && s.importer.IsConfigured() {
		xiaoerInfo["bucket"] = s.importer.Bucket()
	}
	if xs, xErr := s.store.XiaoerStatusStats(r.Context()); xErr == nil {
		xiaoerInfo["last_import_at"] = xs.LastImportAt
		xiaoerInfo["last_import_run_date"] = xs.LastImportRunDate
		xiaoerInfo["last_import_status"] = xs.LastImportStatus
		xiaoerInfo["latest_day_key"] = xs.LatestDayKey
		xiaoerInfo["indexed_files_count"] = xs.IndexedFilesCount
		xiaoerInfo["daily_assets_count"] = xs.DailyAssetsCount
		xiaoerInfo["health_detected"] = xs.HealthDetected
		xiaoerInfo["footprint_detected"] = xs.FootprintDetected
	}

	irecorderInfo := map[string]any{
		"configured": s.irecorder != nil && s.irecorder.IsConfigured(),
	}
	if is, iErr := s.store.IRecorderStats(r.Context()); iErr == nil {
		irecorderInfo["days_count"] = is.DaysCount
		irecorderInfo["cards_count"] = is.CardsCount
		irecorderInfo["pending_cards"] = is.PendingCards
		irecorderInfo["events_seen"] = is.EventsSeen
		irecorderInfo["latest_day_key"] = is.LatestDayKey
		irecorderInfo["last_import_at"] = is.LastImportAt
		irecorderInfo["last_import_status"] = is.LastImportState
	}

	instanceID, recoveryGen, err := s.store.InstanceIdentity(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":                  true,
		"version":             ServerVersion,
		"protocol_version":    ProtocolVersion,
		"server_instance_id":  instanceID,
		"recovery_generation": recoveryGen,
		"capabilities":        s.capabilities(),
		"data_policy": DataPolicy{
			XiaoerImportEnabled:      s.importer != nil && s.importer.IsConfigured(),
			IRecorderImportEnabled:   s.irecorder != nil && s.irecorder.IsConfigured(),
			AnalyzeAllowExternalData: s.analyzer != nil && s.analyzer.ExternalDataEnabled(),
			FinanceAllowOSS:          s.financeAgent != nil && s.financeAgent.OSSAllowed(),
		},
		"limits":                  s.limits(),
		"paging":                  s.pagingLimits(),
		"uptime_sec":              int64(time.Since(s.startedAt).Seconds()),
		"entries_count":           stats.EntriesCount,
		"digests_count":           stats.DigestsCount,
		"reports_count":           stats.ReportsCount,
		"spending_days_count":     stats.SpendingDaysCount,
		"ai_provider":             s.analyzer.Provider(),
		"ai_model":                s.analyzer.Model(),
		"ai_key_configured":       s.analyzer.IsConfigured(),
		"qwen_configured":         s.analyzer.QwenConfigured(),
		"deepseek_key_configured": s.analyzer.DeepSeekConfigured(),
		// Legacy alias kept so existing iOS App UI displays accurate analyzer readiness.
		"deepseek_configured": s.analyzer.IsConfigured(),
		"oss_viewer_enabled":  s.analyzer.OSSViewerEnabled(),
		"oss_max_read_bytes":  s.analyzer.MaxOSSBytes(),
		"last_analyze_at":     stats.LastAnalyzeAt,
		"last_analyze_status": status,
		"last_analyze_error":  stats.LastAnalyzeError,
		"next_analyze_at":     nextAnalyze.UnixMilli(),
		"last_backup_at":      stats.LastBackupAt,
		"xiaoer_import":       xiaoerInfo,
		"irecorder_import":    irecorderInfo,
		"ai_usage":            s.aiUsageHealth(r),
	})
}

func (s *Server) handleSync(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(io.LimitReader(r.Body, maxBodyBytes+1))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "read body failed"})
		return
	}
	if len(body) > maxBodyBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"ok": false, "error": "payload too large"})
		return
	}
	var req store.SyncRequest
	if err := json.Unmarshal(body, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid json"})
		return
	}
	resp, err := s.store.Sync(r.Context(), req, s.nowFunc().UnixMilli())
	if err != nil {
		slog.Error("sync", "err", err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	slog.Info("sync", "pushed", len(req.Entries), "accepted", len(resp.AcceptedIDs), "conflicts", len(resp.Conflicts), "changes", len(resp.Changes), "digests_pushed", len(req.Digests), "digests_accepted", len(resp.DigestAcceptedIDs), "digests_conflicts", len(resp.DigestConflicts), "digests_changes", len(resp.DigestChanges), "reports", len(resp.Reports), "spending", len(req.DailySpending))
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleListReports(w http.ResponseWriter, r *http.Request) {
	var sinceMs int64
	if raw := strings.TrimSpace(r.URL.Query().Get("since")); raw != "" {
		if v, err := strconv.ParseInt(raw, 10, 64); err == nil && v >= 0 {
			sinceMs = v
		}
	}
	reports, err := s.store.ListReports(r.Context(), sinceMs)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"reports": reports})
}

func (s *Server) handleMarkReportRead(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "missing report id"})
		return
	}
	readAtMs := s.nowFunc().UnixMilli()
	if r.Body != nil {
		var body struct {
			ReadAt int64 `json:"read_at"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body); err == nil && body.ReadAt > 0 {
			readAtMs = body.ReadAt
		}
	}
	found, effectiveReadAt, reportSeq, err := s.store.MarkReportReadIdempotent(r.Context(), id, readAtMs)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	if !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "report not found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "read_at": effectiveReadAt, "report_seq": reportSeq})
}

func (s *Server) handleAnalyze(w http.ResponseWriter, r *http.Request) {
	// Extend write deadline so multi-round tool-calling analyses do not trip the default HTTP timeout.
	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Now().Add(16 * time.Minute))

	var body struct {
		PeriodEnd      string `json:"period_end"`
		Force          *bool  `json:"force"`
		Async          bool   `json:"async"`
		IdempotencyKey string `json:"idempotency_key"`
	}
	if r.Body != nil {
		_ = json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body)
	}
	force := true
	if body.Force != nil {
		force = *body.Force
	}
	if body.Async {
		nowMs := s.nowFunc().UnixMilli()
		idem := strings.TrimSpace(body.IdempotencyKey)
		if idem == "" {
			idem = "weekly_analysis:" + strings.TrimSpace(body.PeriodEnd) + ":" + newJobID()
		}
		job, created, err := s.store.EnqueueJob(r.Context(), store.ServiceJob{
			ID:             newJobID(),
			JobType:        "weekly_analysis",
			ScopeKey:       strings.TrimSpace(body.PeriodEnd),
			IdempotencyKey: idem,
			MaxAttempts:    2,
		}, nowMs)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
			return
		}
		if created && s.analyzer != nil {
			periodEnd := body.PeriodEnd
			go func(jobID string) {
				ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
				defer cancel()
				claimed, ok, err := s.store.ClaimJob(ctx, jobID, "api-async", 16*time.Minute, s.nowFunc().UnixMilli())
				if err != nil || !ok {
					return
				}
				_ = s.store.MarkJobPaidCallStarted(ctx, claimed.ID, claimed.LeaseOwner, claimed.LeaseVersion, s.nowFunc().UnixMilli())
				res := s.analyzer.Run(ctx, s.nowFunc(), periodEnd, force)
				status := store.JobStatusSucceeded
				resultRef := ""
				errCat := ""
				errDetail := ""
				if res.Report != nil {
					resultRef = res.Report.ID
				}
				switch res.Status {
				case analyzer.StatusSkippedExist, analyzer.StatusSkippedEmpty, analyzer.StatusSkippedNoKey:
					status = store.JobStatusSkipped
				case analyzer.StatusError:
					status = store.JobStatusFailed
					errCat = "analyze_error"
					errDetail = res.Error
				}
				_ = s.store.CompleteJob(ctx, claimed.ID, claimed.LeaseOwner, claimed.LeaseVersion, status, resultRef, errCat, errDetail, 0, s.nowFunc().UnixMilli())
			}(job.ID)
		}
		writeJSON(w, http.StatusAccepted, map[string]any{"ok": true, "job_id": job.ID, "status": job.Status, "created": created})
		return
	}
	res := s.analyzer.Run(r.Context(), s.nowFunc(), body.PeriodEnd, force)
	code := http.StatusOK
	switch res.Status {
	case analyzer.StatusError:
		code = http.StatusBadGateway
	case analyzer.StatusRunning:
		code = http.StatusConflict
	}
	slog.Info("analyze manual trigger", "provider", res.Provider, "status", res.Status, "rounds", res.ToolRounds, "tools", res.ToolCalls, "oss_bytes", res.OSSBytesRead, "period_end", body.PeriodEnd)
	writeJSON(w, code, res)
}

func (s *Server) handleXiaoerStatus(w http.ResponseWriter, r *http.Request) {
	now := s.nowFunc()
	xs, err := s.store.XiaoerStatusStats(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	configured := s.importer != nil && s.importer.IsConfigured()
	bucket := ""
	prefix := ""
	if configured {
		bucket = s.importer.Bucket()
		prefix = s.importer.Prefix()
	}
	nextImport := scheduler.NextDailyRun(now, s.loc, s.importHour, s.importMinute)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":                   true,
		"configured":           configured,
		"bucket":               bucket,
		"prefix":               prefix,
		"last_import_at":       xs.LastImportAt,
		"last_import_run_date": xs.LastImportRunDate,
		"last_import_status":   xs.LastImportStatus,
		"last_import_error":    xs.LastImportError,
		"last_scanned_count":   xs.LastScannedCount,
		"last_imported_count":  xs.LastImportedCount,
		"latest_day_key":       xs.LatestDayKey,
		"indexed_files_count":  xs.IndexedFilesCount,
		"daily_assets_count":   xs.DailyAssetsCount,
		"category_counts":      xs.CategoryCounts,
		"health_detected":      xs.HealthDetected,
		"footprint_detected":   xs.FootprintDetected,
		"latest_health_day":    xs.LatestHealthDay,
		"latest_footprint_day": xs.LatestFootprintDay,
		"next_import_at":       nextImport.UnixMilli(),
	})
}

func (s *Server) handleXiaoerImport(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 4*time.Minute)
	defer cancel()
	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Now().Add(5 * time.Minute))

	var body struct {
		FullRescan bool `json:"full_rescan"`
	}
	if r.Body != nil {
		_ = json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body)
	}
	if s.importer == nil {
		writeJSON(w, http.StatusOK, xiaoer.ImportResult{
			OK:      false,
			Status:  "skipped_not_configured",
			Message: "XIAOER_OSS_* 未配置，跳过小耳导入",
		})
		return
	}
	res := s.importer.Run(ctx, s.nowFunc(), body.FullRescan)
	code := http.StatusOK
	switch res.Status {
	case "error":
		code = http.StatusBadGateway
	case "already_running":
		code = http.StatusConflict
	}
	slog.Info("xiaoer-import manual trigger", "status", res.Status, "scanned", res.ScannedObjects, "imported", res.ImportedCount, "skipped", res.SkippedUnchanged, "errors", res.ErrorCount, "bytes", res.BytesDownloaded)
	writeJSON(w, code, res)
}

func (s *Server) handleListCandidates(w http.ResponseWriter, r *http.Request) {
	status := strings.TrimSpace(r.URL.Query().Get("status"))
	if status == "" {
		status = store.CandidateStatusPending
	}
	limit := 100
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil && v > 0 {
			limit = v
		}
	}
	items, err := s.store.ListConsumptionCandidates(r.Context(), status, limit)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "candidates": items})
}

func (s *Server) handleResolveCandidate(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "missing candidate id"})
		return
	}
	var body struct {
		Action string `json:"action"` // accept | dismiss
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid json"})
		return
	}
	found, err := s.store.ResolveConsumptionCandidate(r.Context(), id, body.Action, s.nowFunc().UnixMilli())
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	if !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "candidate not found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "action": body.Action})
}

func (s *Server) handleScanConsumption(w http.ResponseWriter, r *http.Request) {
	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Now().Add(5 * time.Minute))

	if s.consumption == nil {
		writeJSON(w, http.StatusOK, xiaoer.ConsumptionScanResult{
			OK:      false,
			Status:  "skipped_no_oss",
			Message: "消费智能扫描器未初始化",
		})
		return
	}
	res := s.consumption.Run(r.Context(), s.nowFunc())
	code := http.StatusOK
	switch res.Status {
	case "error":
		code = http.StatusBadGateway
	case "already_running":
		code = http.StatusConflict
	}
	writeJSON(w, code, res)
}

func (s *Server) handleIRecorderImport(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 4*time.Minute)
	defer cancel()
	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Now().Add(5 * time.Minute))

	var body struct {
		FullRescan bool `json:"full_rescan"`
	}
	if r.Body != nil {
		_ = json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body)
	}
	if s.irecorder == nil {
		writeJSON(w, http.StatusOK, irecorder.ImportResult{
			OK:      false,
			Status:  "skipped_not_configured",
			Message: "XIAOER_OSS_* 未配置，跳过 iRecorder 导入",
		})
		return
	}
	res := s.irecorder.Run(ctx, s.nowFunc(), body.FullRescan)
	code := http.StatusOK
	switch res.Status {
	case "error":
		code = http.StatusBadGateway
	case "already_running":
		code = http.StatusConflict
	}
	slog.Info("irecorder-import manual trigger", "status", res.Status, "days", res.DaysSeen, "processed", res.DaysProcessed, "skipped_days", res.DaysSkippedUnchanged, "events", res.EventsImported, "cards", res.CardsWritten)
	writeJSON(w, code, res)
}

func (s *Server) handleListWorkCards(w http.ResponseWriter, r *http.Request) {
	status := strings.TrimSpace(r.URL.Query().Get("status"))
	dayKey := strings.TrimSpace(r.URL.Query().Get("day"))
	limit := 200
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		if v, err := strconv.Atoi(raw); err == nil && v > 0 {
			limit = v
		}
	}
	items, err := s.store.ListWorkCards(r.Context(), status, dayKey, limit)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "cards": items})
}

func (s *Server) handleResolveWorkCard(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "missing card id"})
		return
	}
	var body struct {
		Action string `json:"action"` // confirm | dismiss | pending
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": "invalid json"})
		return
	}
	found, err := s.store.ResolveWorkCard(r.Context(), id, body.Action, s.nowFunc().UnixMilli())
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	if !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"ok": false, "error": "card not found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "action": body.Action})
}

func (s *Server) handleIRecorderStatus(w http.ResponseWriter, r *http.Request) {
	stats, err := s.store.IRecorderStats(r.Context())
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":                 true,
		"configured":         s.irecorder != nil && s.irecorder.IsConfigured(),
		"days_count":         stats.DaysCount,
		"cards_count":        stats.CardsCount,
		"pending_cards":      stats.PendingCards,
		"events_seen":        stats.EventsSeen,
		"latest_day_key":     stats.LatestDayKey,
		"last_import_at":     stats.LastImportAt,
		"last_import_status": stats.LastImportState,
		"last_import_error":  stats.LastImportError,
		"next_import_at":     scheduler.NextDailyRun(s.nowFunc(), s.loc, s.importHour, s.importMinute).UnixMilli(),
	})
}

func (s *Server) handleFinanceAsk(w http.ResponseWriter, r *http.Request) {
	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Now().Add(16 * time.Minute))

	if s.financeAgent == nil {
		writeJSON(w, http.StatusServiceUnavailable, finance.AskResponse{
			OK:     false,
			Status: "error",
			Error:  "财务问账服务未初始化",
		})
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, maxBodyBytes+1))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, finance.AskResponse{OK: false, Status: "error", Error: "读取请求体失败"})
		return
	}
	if len(body) > maxBodyBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, finance.AskResponse{OK: false, Status: "error", Error: "请求体积超过上限"})
		return
	}
	var req finance.AskRequest
	if err := json.Unmarshal(body, &req); err != nil {
		writeJSON(w, http.StatusBadRequest, finance.AskResponse{OK: false, Status: "error", Error: "JSON 格式错误"})
		return
	}
	if hdr := strings.TrimSpace(r.Header.Get("X-Request-Budget-Sec")); hdr != "" {
		if sec, err := strconv.Atoi(hdr); err == nil && sec > 0 {
			if req.BudgetSec == nil || sec < *req.BudgetSec {
				req.BudgetSec = &sec
			}
		}
	}
	resp := s.financeAgent.Ask(r.Context(), req, s.nowFunc())
	code := http.StatusOK
	if resp.Status == "error" {
		code = http.StatusBadGateway
	}
	slog.Info("finance-ask", "status", resp.Status, "provider", resp.Provider, "rounds", resp.ToolRounds, "tools", resp.ToolCalls, "oss_bytes", resp.OSSBytesRead)
	writeJSON(w, code, resp)
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

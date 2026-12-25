package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"jiyibi-diary/internal/aiusage"
	"jiyibi-diary/internal/analyzer"
	"jiyibi-diary/internal/api"
	"jiyibi-diary/internal/config"
	"jiyibi-diary/internal/finance"
	"jiyibi-diary/internal/irecorder"
	"jiyibi-diary/internal/ossclient"
	"jiyibi-diary/internal/scheduler"
	"jiyibi-diary/internal/store"
	"jiyibi-diary/internal/xiaoer"
)

func main() {
	healthcheck := flag.Bool("healthcheck", false, "run local healthcheck using DIARY_TOKEN from env")
	flag.Parse()
	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, nil)))

	if *healthcheck {
		os.Exit(runHealthcheck())
	}

	cfg, err := config.Load()
	if err != nil {
		slog.Error("config error", "err", err)
		os.Exit(1)
	}

	st, err := store.Open(cfg.DBPath)
	if err != nil {
		slog.Error("store open error", "err", err)
		os.Exit(1)
	}
	defer st.Close()

	var ossCli *ossclient.Client
	if cfg.XiaoerOSSConfigured() {
		ossCli, err = ossclient.New(ossclient.Options{
			Endpoint:        cfg.XiaoerOSSEndpoint,
			Bucket:          cfg.XiaoerOSSBucket,
			Prefix:          cfg.XiaoerOSSPrefix,
			AccessKeyID:     cfg.XiaoerOSSAccessKeyID,
			AccessKeySecret: cfg.XiaoerOSSAccessKeySecret,
		})
		if err != nil {
			slog.Error("xiaoer oss init error", "err", err)
			os.Exit(1)
		}
		slog.Info("startup: xiaoer OSS reader enabled", "bucket", ossCli.Bucket(), "prefix", ossCli.Prefix())
	} else {
		slog.Info("startup: XIAOER_OSS_* not fully set; Xiaoer importer and OSS viewer tools disabled until configured")
	}

	// AI usage ledger: every completed server-side AI call is priced at
	// list price and recorded (tokens + cost only, never text).
	priceBook := aiusage.DefaultPriceBook()
	if err := priceBook.WithOverrides(cfg.AIPriceOverrides); err != nil {
		slog.Error("ai price overrides error", "err", err)
		os.Exit(1)
	}
	recordUsage := func(e aiusage.Event) {
		micro, priced := priceBook.CostMicroCNY(e)
		if err := st.RecordAIUsage(context.Background(), e, micro, priced, cfg.Location); err != nil {
			slog.Error("ai-usage record failed", "purpose", e.Purpose, "err", err)
			return
		}
		slog.Info("ai-usage", "purpose", e.Purpose, "provider", e.Provider, "model", e.Model,
			"prompt_tokens", e.PromptTokens, "cached_tokens", e.CachedTokens,
			"completion_tokens", e.CompletionTokens, "cost_cny", float64(micro)/1e6, "priced", priced)
	}

	var xiaoerOSS, irecorderOSS, analyzeOSS, financeOSS *ossclient.Client
	if ossCli != nil {
		if cfg.XiaoerImportEnabled {
			xiaoerOSS, err = ossCli.WithScope(cfg.XiaoerImportPrefix)
			if err != nil {
				slog.Error("invalid XIAOER_IMPORT_PREFIX", "err", err)
				os.Exit(1)
			}
		}
		if cfg.IRecorderImportEnabled {
			irecorderOSS, err = ossCli.WithScope(cfg.IRecorderImportPrefix)
			if err != nil {
				slog.Error("invalid IRECORDER_IMPORT_PREFIX", "err", err)
				os.Exit(1)
			}
		}
		if cfg.AnalyzeAllowExternalData {
			analyzeOSS, err = ossCli.WithScope(cfg.AnalyzeOSSPrefix)
			if err != nil {
				slog.Error("invalid ANALYZE_OSS_PREFIX", "err", err)
				os.Exit(1)
			}
		}
		if cfg.FinanceAllowOSS {
			financeOSS, err = ossCli.WithScope(cfg.FinanceOSSPrefix)
			if err != nil {
				slog.Error("invalid FINANCE_OSS_PREFIX", "err", err)
				os.Exit(1)
			}
		}
	}

	importer := xiaoer.NewImporter(st, xiaoerOSS, cfg.Location)
	consumptionScanner := xiaoer.NewConsumptionScanner(st, nil, cfg.Location)
	// iRecorder summaries always use Qwen, independent
	// of the weekly-analysis provider switch.
	var irecorderImporter *irecorder.Importer
	if irecorderOSS != nil {
		irecorderImporter = irecorder.NewImporter(st, irecorderOSS,
			irecorder.NewQwenSummarizer(cfg.QwenAPIKey, cfg.QwenBaseURL, cfg.QwenModelIRecorder, cfg.Location).
				WithUsageHook(recordUsage),
			cfg.Location)
	} else {
		irecorderImporter = irecorder.NewImporter(st, nil, nil, cfg.Location)
	}

	prov, apiKey, baseURL, model := cfg.ActiveAI()
	// Finance agent uses the cheaper plus tier on Qwen; weekly analysis
	// keeps the main model. DeepSeek mode keeps its single model.
	financeModel := model
	if prov == config.ProviderQwen {
		financeModel = cfg.QwenModelFinance
	}
	allowAnalyzeExternal := cfg.AnalyzeAllowExternalData
	allowAnalyzeOSS := cfg.AnalyzeAllowExternalData && analyzeOSS != nil
	an := analyzer.NewWithOptions(st, analyzer.ProviderOptions{
		Provider:           prov,
		APIKey:             apiKey,
		BaseURL:            baseURL,
		Model:              model,
		QwenConfigured:     cfg.QwenAPIKey != "",
		DeepSeekConfigured: cfg.DeepSeekAPIKey != "",
		OSSClient:          analyzeOSS,
		AllowExternalData:  &allowAnalyzeExternal,
		AllowOSS:           &allowAnalyzeOSS,
		MaxOSSBytes:        cfg.AnalyzeMaxOSSBytes,
		Timeout:            time.Duration(cfg.AnalyzeTimeoutSec) * time.Second,
		UsageHook:          recordUsage,
	}, cfg.Location)
	finAgent := finance.NewAgent(st, finance.Options{
		Provider:    prov,
		APIKey:      apiKey,
		BaseURL:     baseURL,
		Model:       financeModel,
		OSSClient:   financeOSS,
		AllowOSS:    cfg.FinanceAllowOSS,
		MaxOSSBytes: cfg.AnalyzeMaxOSSBytes,
		Timeout:     time.Duration(cfg.AnalyzeTimeoutSec) * time.Second,
		UsageHook:   recordUsage,
	}, cfg.Location)
	if !an.IsConfigured() {
		slog.Info("startup: AI key not set; weekly analysis will skip cleanly until configured", "provider", prov)
	} else {
		slog.Info("startup: AI configured", "provider", prov, "model", model, "finance_model", financeModel, "irecorder_model", cfg.QwenModelIRecorder, "oss_viewer", an.OSSViewerEnabled(), "max_oss_bytes", an.MaxOSSBytes())
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	var jobs scheduler.Group

	jobs.RunDaily(ctx, "xiaoer-import", cfg.Location, cfg.XiaoerImportHour, cfg.XiaoerImportMinute,
		func(runCtx context.Context, fireAt time.Time) {
			res := importer.Run(runCtx, fireAt, false)
			if res.Error != "" {
				slog.Error("scheduler:xiaoer-import", "status", res.Status, "err", res.Error)
			} else {
				slog.Info("scheduler:xiaoer-import", "status", res.Status, "scanned", res.ScannedObjects, "imported", res.ImportedCount, "skipped", res.SkippedUnchanged, "bytes", res.BytesDownloaded)
			}
			// Consumption candidate scanner is disabled by default
			// (Xiaoer audio recordings must not be linked to bills). Diary auxiliary
			// import and health/footprint import above remain unchanged.
			cRes := consumptionScanner.Run(runCtx, fireAt)
			if cRes.Error != "" {
				slog.Error("scheduler:xiaoer-consumption", "status", cRes.Status, "err", cRes.Error)
			} else if cRes.Status == "disabled" {
				slog.Info("scheduler:xiaoer-consumption", "status", cRes.Status, "msg", cRes.Message)
			} else {
				slog.Info("scheduler:xiaoer-consumption", "status", cRes.Status, "files", cRes.ScannedFiles, "ctx", cRes.ContextCandidates, "missed", cRes.MissedCandidates, "bytes", cRes.BytesStreamed)
			}
			// iRecorder keyboard records upload ~20:00; the 02:30 idle
			// run turns yesterday's work into "上班干了啥" cards.
			iRes := irecorderImporter.Run(runCtx, fireAt, false)
			if iRes.Error != "" {
				slog.Error("scheduler:irecorder-import", "status", iRes.Status, "err", iRes.Error)
			} else {
				slog.Info("scheduler:irecorder-import", "status", iRes.Status, "days", iRes.DaysSeen, "processed", iRes.DaysProcessed, "skipped_days", iRes.DaysSkippedUnchanged, "events", iRes.EventsImported, "cards", iRes.CardsWritten, "summary_pending_days", iRes.SummaryPendingDays)
			}
		})

	jobs.RunWeekly(ctx, "weekly-analysis", cfg.Location, cfg.AnalyzeWeekday, cfg.AnalyzeHour, cfg.AnalyzeMinute,
		func(runCtx context.Context, fireAt time.Time) {
			if importer.IsConfigured() {
				impRes := importer.Run(runCtx, fireAt, false)
				slog.Info("scheduler:weekly-analysis pre-import", "status", impRes.Status, "imported", impRes.ImportedCount, "skipped", impRes.SkippedUnchanged)
			}
			if irecorderImporter.IsConfigured() {
				iRes := irecorderImporter.Run(runCtx, fireAt, false)
				slog.Info("scheduler:weekly-analysis pre-irecorder-import", "status", iRes.Status, "processed", iRes.DaysProcessed, "cards", iRes.CardsWritten)
			}
			res := an.Run(runCtx, fireAt, "", false)
			if res.Error != "" {
				slog.Error("scheduler:weekly-analysis", "provider", res.Provider, "status", res.Status, "err", res.Error)
			} else {
				slog.Info("scheduler:weekly-analysis", "provider", res.Provider, "status", res.Status, "rounds", res.ToolRounds, "tools", res.ToolCalls, "oss_bytes", res.OSSBytesRead, "msg", res.Message)
			}
		})

	jobs.RunDaily(ctx, "daily-backup", cfg.Location, cfg.BackupHour, cfg.BackupMinute,
		func(runCtx context.Context, fireAt time.Time) {
			path, err := st.Backup(runCtx, cfg.BackupDir, cfg.BackupKeep, fireAt)
			if err != nil {
				slog.Error("scheduler:daily-backup", "err", err)
			} else {
				slog.Info("scheduler:daily-backup wrote", "path", path, "keep", cfg.BackupKeep)
			}
		})

	srv := api.NewServer(st, an, cfg.Token, cfg.Location, cfg.AnalyzeWeekday, cfg.AnalyzeHour, cfg.AnalyzeMinute)
	srv.SetXiaoerImporter(importer, cfg.XiaoerImportHour, cfg.XiaoerImportMinute)
	srv.SetIRecorderImporter(irecorderImporter)
	srv.SetConsumptionScanner(consumptionScanner)
	srv.SetFinanceAgent(finAgent)
	srv.SetPriceBook(priceBook)
	httpSrv := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      90 * time.Second,
		IdleTimeout:       60 * time.Second,
		BaseContext:       func(net.Listener) context.Context { return ctx },
	}

	go func() {
		slog.Info("startup: jiyibi-diary listening", "version", api.ServerVersion, "addr", cfg.ListenAddr, "tz", cfg.TZName, "db", cfg.DBPath, "backup_keep", cfg.BackupKeep)
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			slog.Error("http server error", "err", err)
			os.Exit(1)
		}
	}()

	<-ctx.Done()
	slog.Info("shutdown: draining server")
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := httpSrv.Shutdown(shutdownCtx); err != nil {
		slog.Error("shutdown: HTTP drain deadline reached", "err", err)
		os.Exit(1)
	}
	if err := jobs.Wait(shutdownCtx); err != nil {
		slog.Error("shutdown: scheduled workers did not stop before deadline", "err", err)
		os.Exit(1)
	}
}

func runHealthcheck() int {
	token := strings.TrimSpace(os.Getenv("DIARY_TOKEN"))
	addr := strings.TrimSpace(os.Getenv("DIARY_LISTEN"))
	if addr == "" || strings.HasPrefix(addr, ":") || strings.HasPrefix(addr, "0.0.0.0:") {
		port := "18082"
		if idx := strings.LastIndex(addr, ":"); idx >= 0 && idx+1 < len(addr) {
			port = addr[idx+1:]
		}
		addr = "127.0.0.1:" + port
	}
	req, err := http.NewRequest(http.MethodGet, fmt.Sprintf("http://%s/diary/health", addr), nil)
	if err != nil {
		return 1
	}
	req.Header.Set("Authorization", "Bearer "+token)
	client := &http.Client{Timeout: 5 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return 1
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return 1
	}
	return 0
}

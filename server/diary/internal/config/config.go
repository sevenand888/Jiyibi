package config

import (
	"errors"
	"fmt"
	"reflect"
	"strconv"
	"strings"
	"time"

	"github.com/caarlos0/env/v11"
	"jiyibi-diary/internal/ossclient"
)

const (
	ProviderDeepSeek = "deepseek"
	ProviderQwen     = "qwen"

	DefaultDeepSeekBaseURL = "https://api.deepseek.com"
	DefaultDeepSeekModel   = "deepseek-chat"
	DefaultQwenBaseURL     = "https://dashscope.aliyuncs.com/compatible-mode/v1"
	DefaultQwenModel       = "qwen4-max"
	// Tiered Qwen models per purpose : weekly analysis
	// stays on QwenModel (max), finance agent drops to plus, iRecorder
	// one-line summaries drop to flash. Env vars override each tier.
	DefaultQwenModelFinance   = "qwen3.7-plus"
	DefaultQwenModelIRecorder = "qwen3.8-flash"

	DefaultAnalyzeMaxBytes = 20 << 20 // 20 MiB
	DefaultAnalyzeTimeout  = 900      // 15 min
)

type Config struct {
	ListenAddr string
	DBPath     string
	BackupDir  string
	BackupKeep int
	Token      string

	AIProvider         string
	DeepSeekAPIKey     string
	DeepSeekBaseURL    string
	DeepSeekModel      string
	QwenAPIKey         string
	QwenBaseURL        string
	QwenModel          string
	QwenModelFinance   string
	QwenModelIRecorder string
	// AIPriceOverrides is optional JSON overriding aiusage list prices,
	// keyed "provider:model" (CNY per 1M tokens). See internal/aiusage.
	AIPriceOverrides string

	XiaoerOSSEndpoint        string
	XiaoerOSSBucket          string
	XiaoerOSSPrefix          string
	XiaoerOSSAccessKeyID     string
	XiaoerOSSAccessKeySecret string

	// Purpose-scoped external data policies (Package 2).
	// FinanceAllowOSS defaults to false (explicit opt-in required).
	XiaoerImportEnabled      bool
	IRecorderImportEnabled   bool
	AnalyzeAllowExternalData bool
	FinanceAllowOSS          bool
	XiaoerImportPrefix       string
	IRecorderImportPrefix    string
	AnalyzeOSSPrefix         string
	FinanceOSSPrefix         string

	Location           *time.Location
	TZName             string
	AnalyzeWeekday     time.Weekday
	AnalyzeHour        int
	AnalyzeMinute      int
	AnalyzeMaxOSSBytes int64
	AnalyzeTimeoutSec  int
	XiaoerImportHour   int
	XiaoerImportMinute int
	BackupHour         int
	BackupMinute       int
}

func (c Config) ActiveAI() (provider, apiKey, baseURL, model string) {
	switch c.AIProvider {
	case ProviderQwen:
		return ProviderQwen, c.QwenAPIKey, c.QwenBaseURL, c.QwenModel
	default:
		return ProviderDeepSeek, c.DeepSeekAPIKey, c.DeepSeekBaseURL, c.DeepSeekModel
	}
}

func (c Config) XiaoerOSSConfigured() bool {
	return c.XiaoerOSSEndpoint != "" &&
		c.XiaoerOSSBucket != "" &&
		c.XiaoerOSSAccessKeyID != "" &&
		c.XiaoerOSSAccessKeySecret != ""
}

// rawEnv declares every environment variable the service reads. Parsing
// goes through caarlos0/env (P1-6, 2026-12-22), but the custom parsers
// below preserve the previous hand-written semantics exactly: values are
// whitespace-trimmed, empty means unset, and an unparsable integer falls
// back to its default instead of failing startup. Validation, clamping
// and defaults stay in Load.
type rawEnv struct {
	TZName     trimmedString `env:"DIARY_TZ"`
	Token      trimmedString `env:"DIARY_TOKEN"`
	AIProvider trimmedString `env:"AI_PROVIDER"`

	ListenAddr trimmedString `env:"DIARY_LISTEN"`
	DBPath     trimmedString `env:"DIARY_DB_PATH"`
	BackupDir  trimmedString `env:"DIARY_BACKUP_DIR"`
	BackupKeep optInt        `env:"DIARY_BACKUP_KEEP"`

	DeepSeekAPIKey     trimmedString `env:"DEEPSEEK_API_KEY"`
	DeepSeekBaseURL    trimmedString `env:"DEEPSEEK_BASE_URL"`
	DeepSeekModel      trimmedString `env:"DEEPSEEK_MODEL"`
	QwenAPIKey         trimmedString `env:"QWEN_API_KEY"`
	QwenBaseURL        trimmedString `env:"QWEN_BASE_URL"`
	QwenModel          trimmedString `env:"QWEN_MODEL"`
	QwenModelFinance   trimmedString `env:"QWEN_MODEL_FINANCE"`
	QwenModelIRecorder trimmedString `env:"QWEN_MODEL_IRECORDER"`

	AIPriceOverrides trimmedString `env:"AI_PRICE_OVERRIDES"`

	XiaoerOSSEndpoint        trimmedString `env:"XIAOER_OSS_ENDPOINT"`
	XiaoerOSSBucket          trimmedString `env:"XIAOER_OSS_BUCKET"`
	XiaoerOSSPrefix          trimmedString `env:"XIAOER_OSS_PREFIX"`
	XiaoerOSSAccessKeyID     trimmedString `env:"XIAOER_OSS_ACCESS_KEY_ID"`
	XiaoerOSSAccessKeySecret trimmedString `env:"XIAOER_OSS_ACCESS_KEY_SECRET"`

	XiaoerImportEnabled      optBool       `env:"XIAOER_IMPORT_ENABLED"`
	IRecorderImportEnabled   optBool       `env:"IRECORDER_IMPORT_ENABLED"`
	AnalyzeAllowExternalData optBool       `env:"ANALYZE_ALLOW_EXTERNAL_DATA"`
	FinanceAllowOSS          optBool       `env:"FINANCE_ALLOW_OSS"`
	XiaoerImportPrefix       trimmedString `env:"XIAOER_IMPORT_PREFIX"`
	IRecorderImportPrefix    trimmedString `env:"IRECORDER_IMPORT_PREFIX"`
	AnalyzeOSSPrefix         trimmedString `env:"ANALYZE_OSS_PREFIX"`
	FinanceOSSPrefix         trimmedString `env:"FINANCE_OSS_PREFIX"`

	AnalyzeWeekday     optInt   `env:"DIARY_ANALYZE_WEEKDAY"`
	AnalyzeHour        optInt   `env:"DIARY_ANALYZE_HOUR"`
	AnalyzeMinute      optInt   `env:"DIARY_ANALYZE_MINUTE"`
	AnalyzeMaxOSSBytes optInt64 `env:"DIARY_ANALYZE_MAX_OSS_BYTES"`
	AnalyzeTimeoutSec  optInt   `env:"DIARY_ANALYZE_TIMEOUT_SEC"`
	XiaoerImportHour   optInt   `env:"XIAOER_IMPORT_HOUR"`
	XiaoerImportMinute optInt   `env:"XIAOER_IMPORT_MINUTE"`
	BackupHour         optInt   `env:"DIARY_BACKUP_HOUR"`
	BackupMinute       optInt   `env:"DIARY_BACKUP_MINUTE"`
}

// trimmedString is a whitespace-trimmed env value; empty means unset.
type trimmedString string

func (t trimmedString) or(fallback string) string {
	if t == "" {
		return fallback
	}
	return string(t)
}

// optInt/optInt64 carry a parsed integer only when the raw value parsed;
// otherwise Load applies the field default, as the old getEnvInt did.
type optInt struct {
	value int
	ok    bool
}

func (o optInt) or(fallback int) int {
	if !o.ok {
		return fallback
	}
	return o.value
}

type optInt64 struct {
	value int64
	ok    bool
}

func (o optInt64) or(fallback int64) int64 {
	if !o.ok {
		return fallback
	}
	return o.value
}

type optBool struct {
	value bool
	ok    bool
}

func (o optBool) or(fallback bool) bool {
	if !o.ok {
		return fallback
	}
	return o.value
}

func parseRawEnv() (rawEnv, error) {
	var raw rawEnv
	err := env.ParseWithOptions(&raw, env.Options{
		FuncMap: map[reflect.Type]env.ParserFunc{
			reflect.TypeOf(trimmedString("")): func(v string) (any, error) {
				return trimmedString(strings.TrimSpace(v)), nil
			},
			reflect.TypeOf(optInt{}): func(v string) (any, error) {
				n, err := strconv.Atoi(strings.TrimSpace(v))
				if err != nil {
					return optInt{}, nil
				}
				return optInt{value: n, ok: true}, nil
			},
			reflect.TypeOf(optInt64{}): func(v string) (any, error) {
				n, err := strconv.ParseInt(strings.TrimSpace(v), 10, 64)
				if err != nil {
					return optInt64{}, nil
				}
				return optInt64{value: n, ok: true}, nil
			},
			reflect.TypeOf(optBool{}): func(v string) (any, error) {
				b, err := strconv.ParseBool(strings.TrimSpace(v))
				if err != nil {
					return optBool{}, nil
				}
				return optBool{value: b, ok: true}, nil
			},
		},
	})
	return raw, err
}

func Load() (Config, error) {
	raw, err := parseRawEnv()
	if err != nil {
		return Config{}, err
	}

	tzName := raw.TZName.or("Asia/Shanghai")
	loc, err := time.LoadLocation(tzName)
	if err != nil {
		// Fallback to UTC+8 if tzdata is missing on a minimal Windows dev machine.
		if tzName == "Asia/Shanghai" {
			loc = time.FixedZone("Asia/Shanghai", 8*3600)
		} else {
			return Config{}, fmt.Errorf("invalid DIARY_TZ %q: %w", tzName, err)
		}
	}

	token := string(raw.Token)
	if token == "" {
		return Config{}, errors.New("DIARY_TOKEN is required")
	}

	provider := strings.ToLower(raw.AIProvider.or(ProviderDeepSeek))
	switch provider {
	case ProviderDeepSeek, ProviderQwen:
	default:
		return Config{}, fmt.Errorf("invalid AI_PROVIDER %q (must be %q or %q)", provider, ProviderDeepSeek, ProviderQwen)
	}

	backupKeep := raw.BackupKeep.or(7)
	if backupKeep < 1 {
		backupKeep = 7
	}

	weekday := time.Weekday(raw.AnalyzeWeekday.or(int(time.Sunday)))
	if weekday < time.Sunday || weekday > time.Saturday {
		weekday = time.Sunday
	}

	analyzeHour := clampInt(raw.AnalyzeHour.or(3), 0, 23)
	analyzeMinute := clampInt(raw.AnalyzeMinute.or(0), 0, 59)
	xiaoerImportHour := clampInt(raw.XiaoerImportHour.or(2), 0, 23)
	xiaoerImportMinute := clampInt(raw.XiaoerImportMinute.or(30), 0, 59)
	backupHour := clampInt(raw.BackupHour.or(4), 0, 23)
	backupMinute := clampInt(raw.BackupMinute.or(0), 0, 59)

	maxOSSBytes := raw.AnalyzeMaxOSSBytes.or(DefaultAnalyzeMaxBytes)
	if maxOSSBytes <= 0 {
		maxOSSBytes = DefaultAnalyzeMaxBytes
	}
	analyzeTimeoutSec := raw.AnalyzeTimeoutSec.or(DefaultAnalyzeTimeout)
	if analyzeTimeoutSec < 30 {
		analyzeTimeoutSec = DefaultAnalyzeTimeout
	}

	deepSeekBaseURL := normalizeBaseURL(raw.DeepSeekBaseURL.or(DefaultDeepSeekBaseURL), DefaultDeepSeekBaseURL)
	qwenBaseURL := normalizeBaseURL(raw.QwenBaseURL.or(DefaultQwenBaseURL), DefaultQwenBaseURL)

	ossBucket := string(raw.XiaoerOSSBucket)
	if ossBucket != "" && !ossclient.ValidBucket(ossBucket) {
		return Config{}, errors.New("XIAOER_OSS_BUCKET must be a valid deployment-owned OSS bucket name")
	}

	ossEndpoint := strings.TrimRight(string(raw.XiaoerOSSEndpoint), "/")
	ossPrefix := strings.TrimLeft(string(raw.XiaoerOSSPrefix), "/")
	ossReady := ossEndpoint != "" && ossBucket != "" && string(raw.XiaoerOSSAccessKeyID) != "" && string(raw.XiaoerOSSAccessKeySecret) != ""

	return Config{
		ListenAddr:               raw.ListenAddr.or("0.0.0.0:18082"),
		DBPath:                   raw.DBPath.or("/data/diary.sqlite"),
		BackupDir:                raw.BackupDir.or("/backups"),
		BackupKeep:               backupKeep,
		Token:                    token,
		AIProvider:               provider,
		DeepSeekAPIKey:           string(raw.DeepSeekAPIKey),
		DeepSeekBaseURL:          deepSeekBaseURL,
		DeepSeekModel:            raw.DeepSeekModel.or(DefaultDeepSeekModel),
		QwenAPIKey:               string(raw.QwenAPIKey),
		QwenBaseURL:              qwenBaseURL,
		QwenModel:                raw.QwenModel.or(DefaultQwenModel),
		QwenModelFinance:         raw.QwenModelFinance.or(DefaultQwenModelFinance),
		QwenModelIRecorder:       raw.QwenModelIRecorder.or(DefaultQwenModelIRecorder),
		AIPriceOverrides:         string(raw.AIPriceOverrides),
		XiaoerOSSEndpoint:        ossEndpoint,
		XiaoerOSSBucket:          ossBucket,
		XiaoerOSSPrefix:          ossPrefix,
		XiaoerOSSAccessKeyID:     string(raw.XiaoerOSSAccessKeyID),
		XiaoerOSSAccessKeySecret: string(raw.XiaoerOSSAccessKeySecret),
		XiaoerImportEnabled:      raw.XiaoerImportEnabled.or(ossReady),
		IRecorderImportEnabled:   raw.IRecorderImportEnabled.or(ossReady),
		AnalyzeAllowExternalData: raw.AnalyzeAllowExternalData.or(ossReady),
		FinanceAllowOSS:          raw.FinanceAllowOSS.or(false),
		XiaoerImportPrefix:       strings.TrimLeft(string(raw.XiaoerImportPrefix), "/"),
		IRecorderImportPrefix:    strings.TrimLeft(string(raw.IRecorderImportPrefix), "/"),
		AnalyzeOSSPrefix:         strings.TrimLeft(string(raw.AnalyzeOSSPrefix), "/"),
		FinanceOSSPrefix:         strings.TrimLeft(string(raw.FinanceOSSPrefix), "/"),
		Location:                 loc,
		TZName:                   tzName,
		AnalyzeWeekday:           weekday,
		AnalyzeHour:              analyzeHour,
		AnalyzeMinute:            analyzeMinute,
		AnalyzeMaxOSSBytes:       maxOSSBytes,
		AnalyzeTimeoutSec:        analyzeTimeoutSec,
		XiaoerImportHour:         xiaoerImportHour,
		XiaoerImportMinute:       xiaoerImportMinute,
		BackupHour:               backupHour,
		BackupMinute:             backupMinute,
	}, nil
}

func normalizeBaseURL(raw, fallback string) string {
	v := strings.TrimRight(strings.TrimSpace(raw), "/")
	if v == "" {
		return fallback
	}
	return v
}

func clampInt(v, minV, maxV int) int {
	if v < minV {
		return minV
	}
	if v > maxV {
		return maxV
	}
	return v
}

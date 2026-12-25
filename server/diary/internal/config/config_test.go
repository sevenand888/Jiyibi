package config

import (
	"testing"
)

func clearTestEnv(t *testing.T) {
	t.Helper()
	keys := []string{
		"DIARY_TOKEN", "AI_PROVIDER",
		"DEEPSEEK_API_KEY", "DEEPSEEK_BASE_URL", "DEEPSEEK_MODEL",
		"QWEN_API_KEY", "QWEN_BASE_URL", "QWEN_MODEL", "QWEN_MODEL_FINANCE", "QWEN_MODEL_IRECORDER",
		"XIAOER_OSS_ENDPOINT", "XIAOER_OSS_BUCKET", "XIAOER_OSS_PREFIX",
		"XIAOER_OSS_ACCESS_KEY_ID", "XIAOER_OSS_ACCESS_KEY_SECRET",
		"XIAOER_IMPORT_HOUR", "XIAOER_IMPORT_MINUTE",
		"DIARY_ANALYZE_MAX_OSS_BYTES", "DIARY_ANALYZE_TIMEOUT_SEC",
	}
	for _, k := range keys {
		t.Setenv(k, "")
	}
}

func TestLoadQwenAndDeepSeekProviders(t *testing.T) {
	clearTestEnv(t)
	t.Setenv("DIARY_TOKEN", "tok")
	t.Setenv("AI_PROVIDER", "qwen")
	t.Setenv("QWEN_API_KEY", "dummy-qwen")
	t.Setenv("XIAOER_OSS_BUCKET", "example-imports")
	t.Setenv("XIAOER_OSS_ENDPOINT", "https://oss-cn-shanghai.aliyuncs.com/")
	t.Setenv("XIAOER_OSS_ACCESS_KEY_ID", "dummy-ak")
	t.Setenv("XIAOER_OSS_ACCESS_KEY_SECRET", "dummy-sk")

	cfg, err := Load()
	if err != nil {
		t.Fatalf("load failed: %v", err)
	}
	prov, key, base, model := cfg.ActiveAI()
	if prov != ProviderQwen || key != "dummy-qwen" || base != DefaultQwenBaseURL || model != DefaultQwenModel {
		t.Fatalf("unexpected active AI: %s %s %s %s", prov, key, base, model)
	}
	if cfg.QwenModelFinance != DefaultQwenModelFinance || cfg.QwenModelIRecorder != DefaultQwenModelIRecorder {
		t.Fatalf("unexpected tiered models: finance=%s irecorder=%s", cfg.QwenModelFinance, cfg.QwenModelIRecorder)
	}
	if !cfg.XiaoerOSSConfigured() {
		t.Fatalf("expected Xiaoer OSS configured")
	}
	if cfg.XiaoerImportHour != 2 || cfg.XiaoerImportMinute != 30 {
		t.Fatalf("unexpected import schedule: %02d:%02d", cfg.XiaoerImportHour, cfg.XiaoerImportMinute)
	}
	if cfg.AnalyzeMaxOSSBytes != DefaultAnalyzeMaxBytes {
		t.Fatalf("unexpected max oss bytes: %d", cfg.AnalyzeMaxOSSBytes)
	}

	// Switch back to deepseek
	t.Setenv("AI_PROVIDER", "deepseek")
	t.Setenv("DEEPSEEK_API_KEY", "dummy-ds")
	cfg2, err := Load()
	if err != nil {
		t.Fatalf("load deepseek failed: %v", err)
	}
	prov2, key2, base2, model2 := cfg2.ActiveAI()
	if prov2 != ProviderDeepSeek || key2 != "dummy-ds" || base2 != DefaultDeepSeekBaseURL || model2 != DefaultDeepSeekModel {
		t.Fatalf("unexpected deepseek active AI: %s %s %s %s", prov2, key2, base2, model2)
	}
}

func TestLoadRejectsInvalidProviderAndInvalidBuckets(t *testing.T) {
	clearTestEnv(t)
	t.Setenv("DIARY_TOKEN", "tok")
	t.Setenv("AI_PROVIDER", "unknown-vendor")
	if _, err := Load(); err == nil {
		t.Fatalf("expected error for invalid AI_PROVIDER")
	}

	for _, bad := range []string{"../other", "Uppercase", "bad_name", "a"} {
		clearTestEnv(t)
		t.Setenv("DIARY_TOKEN", "tok")
		t.Setenv("XIAOER_OSS_BUCKET", bad)
		if _, err := Load(); err == nil {
			t.Fatalf("expected error for forbidden bucket %q", bad)
		}
	}
}

func TestLoadDisablesOSSUntilConfiguredAndAcceptsDeploymentBucket(t *testing.T) {
	clearTestEnv(t)
	t.Setenv("DIARY_TOKEN", "synthetic-token")
	cfg, err := Load()
	if err != nil {
		t.Fatal(err)
	}
	if cfg.XiaoerOSSBucket != "" || cfg.XiaoerOSSConfigured() {
		t.Fatal("OSS must be disabled without explicit deployment configuration")
	}
	t.Setenv("XIAOER_OSS_BUCKET", "another-deployment-imports")
	t.Setenv("XIAOER_OSS_ENDPOINT", "https://oss-cn-shanghai.aliyuncs.com")
	t.Setenv("XIAOER_OSS_ACCESS_KEY_ID", "synthetic-id")
	t.Setenv("XIAOER_OSS_ACCESS_KEY_SECRET", "synthetic-secret")
	cfg, err = Load()
	if err != nil || !cfg.XiaoerOSSConfigured() || cfg.XiaoerOSSBucket != "another-deployment-imports" {
		t.Fatalf("explicit deployment bucket not accepted: %v", err)
	}
}

// TestLoadPreservesLegacyEnvSemantics locks the pre-caarlos0/env behavior:
// whitespace is trimmed, empty means unset, unparsable integers fall back
// to defaults, and out-of-range schedule values clamp instead of failing.
func TestLoadPreservesLegacyEnvSemantics(t *testing.T) {
	clearTestEnv(t)
	t.Setenv("DIARY_TOKEN", "  tok  ")
	t.Setenv("AI_PROVIDER", " QWEN ")
	t.Setenv("DIARY_ANALYZE_HOUR", "not-a-number")
	t.Setenv("DIARY_ANALYZE_MINUTE", " 75 ")
	t.Setenv("DIARY_ANALYZE_WEEKDAY", "9")
	t.Setenv("DIARY_ANALYZE_MAX_OSS_BYTES", "-5")
	t.Setenv("DIARY_ANALYZE_TIMEOUT_SEC", "10")
	t.Setenv("XIAOER_IMPORT_HOUR", "")
	cfg, err := Load()
	if err != nil {
		t.Fatalf("load failed: %v", err)
	}
	if cfg.Token != "tok" || cfg.AIProvider != ProviderQwen {
		t.Fatalf("trim/lower not preserved: token=%q provider=%q", cfg.Token, cfg.AIProvider)
	}
	if cfg.AnalyzeHour != 3 {
		t.Fatalf("invalid int must fall back to default 3, got %d", cfg.AnalyzeHour)
	}
	if cfg.AnalyzeMinute != 59 {
		t.Fatalf("minute must clamp to 59, got %d", cfg.AnalyzeMinute)
	}
	if cfg.AnalyzeWeekday != 0 {
		t.Fatalf("invalid weekday must fall back to Sunday, got %v", cfg.AnalyzeWeekday)
	}
	if cfg.AnalyzeMaxOSSBytes != DefaultAnalyzeMaxBytes || cfg.AnalyzeTimeoutSec != DefaultAnalyzeTimeout {
		t.Fatalf("bounds not preserved: bytes=%d timeout=%d", cfg.AnalyzeMaxOSSBytes, cfg.AnalyzeTimeoutSec)
	}
	if cfg.XiaoerImportHour != 2 {
		t.Fatalf("empty must mean unset (default 2), got %d", cfg.XiaoerImportHour)
	}
}

package aiclient

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"jiyibi-diary/internal/aiusage"
)

func redactSecret(s string) string {
	return strings.ReplaceAll(s, "SECRETKEY", "[REDACTED]")
}

func TestChatPayloadAndToolRoundTrip(t *testing.T) {
	var gotPath string
	var gotBody map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.Path
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &gotBody)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"list_oss","arguments":"{}"}}]}}]}`))
	}))
	defer srv.Close()

	// Base URL already ending in /chat/completions must not double the suffix.
	c := New("qwen", "SECRETKEY", srv.URL+"/compatible-mode/v1/chat/completions", "qwen4-max", srv.Client(), redactSecret, 500)
	tools := []map[string]any{{
		"type": "function",
		"function": map[string]any{
			"name":        "list_oss",
			"description": "list",
			"parameters":  map[string]any{"type": "object", "properties": map[string]any{}},
		},
	}}
	msg, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, tools, "auto", 0.4)
	if err != nil {
		t.Fatalf("chat: %v", err)
	}
	if gotPath != "/compatible-mode/v1/chat/completions" {
		t.Fatalf("unexpected path %s", gotPath)
	}
	if gotBody["temperature"] != 0.4 || gotBody["tool_choice"] != "auto" {
		t.Fatalf("unexpected payload: %v", gotBody)
	}
	if len(msg.ToolCalls) != 1 || msg.ToolCalls[0].Function.Name != "list_oss" {
		t.Fatalf("unexpected tool calls: %+v", msg.ToolCalls)
	}
}

func TestReasonerOmitsTemperature(t *testing.T) {
	var gotBody map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &gotBody)
		_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`))
	}))
	defer srv.Close()

	c := New("deepseek", "SECRETKEY", srv.URL, "deepseek-reasoner", srv.Client(), redactSecret, 500)
	if _, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "none", 0.4); err != nil {
		t.Fatalf("chat: %v", err)
	}
	if _, ok := gotBody["temperature"]; ok {
		t.Fatalf("reasoner payload must omit temperature: %v", gotBody)
	}
	if gotBody["tool_choice"] != "none" {
		t.Fatalf("tool_choice none must pass through: %v", gotBody)
	}
}

func TestErrorShapesRedactedAndTruncated(t *testing.T) {
	cases := []struct {
		name string
		code int
		body string
		want string
	}{
		{"string error", 401, `{"error":"bad key SECRETKEY"}`, `qwen HTTP 401: {"error":"bad key [REDACTED]"}`},
		{"structured error", 401, `{"error":{"message":"bad key SECRETKEY","type":"invalid_request_error"}}`, "qwen HTTP 401: bad key [REDACTED]"},
		{"plain text", 500, "boom SECRETKEY", "qwen HTTP 500: boom [REDACTED]"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(tc.code)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer srv.Close()
			c := New("qwen", "SECRETKEY", srv.URL, "qwen4-max", srv.Client(), redactSecret, 500)
			_, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.4)
			if err == nil || err.Error() != tc.want {
				t.Fatalf("got %v want %q", err, tc.want)
			}
		})
	}
}

func TestEmptyChoicesAndDecodeError(t *testing.T) {
	for _, body := range []string{`{"choices":[]}`, `not json`} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write([]byte(body))
		}))
		c := New("deepseek", "SECRETKEY", srv.URL, "deepseek-chat", srv.Client(), redactSecret, 500)
		_, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.4)
		srv.Close()
		if err == nil {
			t.Fatalf("body %q: expected error", body)
		}
		if body == `{"choices":[]}` && err.Error() != "deepseek returned empty choices" {
			t.Fatalf("unexpected empty-choices error: %v", err)
		}
		if body == `not json` && !strings.HasPrefix(err.Error(), "decode deepseek response:") {
			t.Fatalf("unexpected decode error: %v", err)
		}
	}
}

func TestNormalizeBaseURL(t *testing.T) {
	cases := map[string]string{
		"https://api.deepseek.com":                                           "https://api.deepseek.com",
		"https://api.deepseek.com/":                                          "https://api.deepseek.com",
		"https://dashscope.aliyuncs.com/compatible-mode/v1":                  "https://dashscope.aliyuncs.com/compatible-mode/v1",
		"https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions": "https://dashscope.aliyuncs.com/compatible-mode/v1",
		"https://example.com/Chat/Completions/":                              "https://example.com",
	}
	for in, want := range cases {
		if got := NormalizeBaseURL(in); got != want {
			t.Fatalf("NormalizeBaseURL(%q) = %q, want %q", in, got, want)
		}
		if got := ChatCompletionsURL(in); !strings.HasSuffix(strings.ToLower(got), "/chat/completions") || strings.Contains(strings.ToLower(got), "/chat/completions/chat/completions") {
			t.Fatalf("ChatCompletionsURL(%q) = %q", in, got)
		}
	}
}

func TestUsageHookReportsTokens(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":1200,"completion_tokens":300,"total_tokens":1500,"prompt_tokens_details":{"cached_tokens":400}}}`))
	}))
	defer srv.Close()

	var got []aiusage.Event
	c := New("qwen", "SECRETKEY", srv.URL, "qwen4-max", srv.Client(), redactSecret, 500).
		WithUsageHook("irecorder-summary", func(e aiusage.Event) { got = append(got, e) })
	if _, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.2); err != nil {
		t.Fatalf("chat: %v", err)
	}
	if len(got) != 1 {
		t.Fatalf("usage events=%d want 1", len(got))
	}
	e := got[0]
	if e.Provider != "qwen" || e.Model != "qwen4-max" || e.Purpose != "irecorder-summary" ||
		e.PromptTokens != 1200 || e.CachedTokens != 400 || e.CompletionTokens != 300 || e.TotalTokens != 1500 {
		t.Fatalf("unexpected usage event %+v", e)
	}
	if e.At.IsZero() {
		t.Fatal("usage event time must be set")
	}
}

func TestGPT6RawHTTPWithToolsAndNoThinking(t *testing.T) {
	var gotPath, gotAuth, gotAccept string
	var gotBody map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPath = r.URL.Path
		gotAuth = r.Header.Get("Authorization")
		gotAccept = r.Header.Get("Accept")
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &gotBody)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"","tool_calls":[{"id":"call_1","type":"function","function":{"name":"query_txs","arguments":"{\"limit\":5}"}}]}}],"usage":{"prompt_tokens":200,"completion_tokens":50,"total_tokens":250}}`))
	}))
	defer srv.Close()

	var usageEvents []aiusage.Event
	c := New("qwen", "SECRETKEY", srv.URL+"/v1/chat/completions", "gpt-6.1-sol", srv.Client(), redactSecret, 400).
		WithNoThinking().
		WithUsageHook("finance-agent", func(e aiusage.Event) { usageEvents = append(usageEvents, e) })
	tools := []map[string]any{{
		"type": "function",
		"function": map[string]any{
			"name":        "query_txs",
			"description": "query",
			"parameters":  map[string]any{"type": "object", "properties": map[string]any{}},
		},
	}}
	msg, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "spent?"}}, tools, "auto", 0.2)
	if err != nil {
		t.Fatalf("gpt-6 raw chat: %v", err)
	}
	if gotPath != "/v1/chat/completions" {
		t.Fatalf("unexpected path %q", gotPath)
	}
	if gotAuth != "Bearer SECRETKEY" || gotAccept != "application/json" {
		t.Fatalf("unexpected headers auth=%q accept=%q", gotAuth, gotAccept)
	}
	if _, hasKwargs := gotBody["chat_template_kwargs"]; hasKwargs {
		t.Fatalf("gpt-6 payload must not include chat_template_kwargs: %v", gotBody)
	}
	if gotBody["tool_choice"] != "auto" || gotBody["model"] != "gpt-6.1-sol" {
		t.Fatalf("unexpected payload: %v", gotBody)
	}
	if len(msg.ToolCalls) != 1 || msg.ToolCalls[0].Function.Name != "query_txs" {
		t.Fatalf("unexpected tool calls: %+v", msg.ToolCalls)
	}
	if len(usageEvents) != 1 || usageEvents[0].TotalTokens != 250 || usageEvents[0].Purpose != "finance-agent" {
		t.Fatalf("unexpected usage events: %+v", usageEvents)
	}
}

func TestGPT6RawHTTPEmptyKeyOmitsAuthHeader(t *testing.T) {
	gotAuthPresent := false
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, gotAuthPresent = r.Header["Authorization"]
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`))
	}))
	defer srv.Close()

	c := New("qwen", "", srv.URL, "GPT-6.1-sol", srv.Client(), redactSecret, 400)
	if _, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.2); err != nil {
		t.Fatalf("chat: %v", err)
	}
	if gotAuthPresent {
		t.Fatal("empty api key must omit Authorization header")
	}
}

func TestGPT6RawHTTPErrorParityAndLimits(t *testing.T) {
	cases := []struct {
		name string
		code int
		body string
		want string
	}{
		{"string error", 401, `{"error":"bad key SECRETKEY"}`, `qwen HTTP 401: {"error":"bad key [REDACTED]"}`},
		{"structured error", 401, `{"error":{"message":"bad key SECRETKEY","type":"invalid_request_error"}}`, "qwen HTTP 401: bad key [REDACTED]"},
		{"plain text", 500, "boom SECRETKEY", "qwen HTTP 500: boom [REDACTED]"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(tc.code)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer srv.Close()
			c := New("qwen", "SECRETKEY", srv.URL, "gpt-6.1-sol", srv.Client(), redactSecret, 400)
			_, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.2)
			if err == nil || err.Error() != tc.want {
				t.Fatalf("got %v want %q", err, tc.want)
			}
		})
	}

	t.Run("oversized response rejected", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(strings.Repeat("a", maxResponseBytes+16)))
		}))
		defer srv.Close()
		c := New("qwen", "SECRETKEY", srv.URL, "gpt-6.1-sol", srv.Client(), redactSecret, 400)
		_, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.2)
		if err == nil || !strings.Contains(err.Error(), "exceeded") {
			t.Fatalf("expected oversized error, got %v", err)
		}
	})

	t.Run("empty choices", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write([]byte(`{"choices":[]}`))
		}))
		defer srv.Close()
		c := New("qwen", "SECRETKEY", srv.URL, "gpt-6.1-sol", srv.Client(), redactSecret, 400)
		_, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.2)
		if err == nil || err.Error() != "qwen returned empty choices" {
			t.Fatalf("unexpected error: %v", err)
		}
	})

	t.Run("malformed json", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write([]byte(`not json`))
		}))
		defer srv.Close()
		c := New("qwen", "SECRETKEY", srv.URL, "gpt-6.1-sol", srv.Client(), redactSecret, 400)
		_, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.2)
		if err == nil || !strings.HasPrefix(err.Error(), "decode qwen response:") {
			t.Fatalf("unexpected error: %v", err)
		}
	})
}

func TestNoThinkingOnlySentForQwenModels(t *testing.T) {
	cases := []struct {
		provider string
		model    string
		want     bool
	}{
		{"qwen", "qwen3.7-plus", true},
		{"qwen", "gpt-6.1-sol", false},
		{"deepseek", "deepseek-chat", false},
	}
	for _, tc := range cases {
		t.Run(tc.provider+"/"+tc.model, func(t *testing.T) {
			var gotBody map[string]any
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				raw, _ := io.ReadAll(r.Body)
				_ = json.Unmarshal(raw, &gotBody)
				_, _ = w.Write([]byte(`{"choices":[{"message":{"role":"assistant","content":"ok"}}]}`))
			}))
			defer srv.Close()
			c := New(tc.provider, "SECRETKEY", srv.URL, tc.model, srv.Client(), redactSecret, 400).WithNoThinking()
			if _, err := c.Chat(context.Background(), []Message{{Role: "user", Content: "hi"}}, nil, "", 0.2); err != nil {
				t.Fatalf("chat: %v", err)
			}
			_, got := gotBody["chat_template_kwargs"]
			if got != tc.want {
				t.Fatalf("chat_template_kwargs present=%v want %v payload=%v", got, tc.want, gotBody)
			}
		})
	}
}

// Package aiclient is the diary service's single OpenAI-compatible chat
// transport, shared by the weekly analyzer and the finance agent.
//
// P1-6 (2026-12-22): the hand-written HTTP request/response handling that
// used to be duplicated in analyzer.callChat and finance.callChat now goes
// through sashabaranov/go-openai (Apache-2.0) behind this thin adapter.
// Provider policy stays here and in the callers: DeepSeek/Qwen base URLs
// (including a base URL that already ends in /chat/completions), the
// reasoner temperature omission, tool definitions, error wording and
// credential redaction are unchanged from the hand-written transport.
// The SDK adds "stream":false to the payload, which both providers accept.
package aiclient

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	openai "github.com/sashabaranov/go-openai"

	"jiyibi-diary/internal/aiusage"
)

// Message is the chat message shape both callers already used; it is kept
// as the adapter's own type so analyzer/finance do not depend on SDK types.
type Message struct {
	Role       string     `json:"role"`
	Content    string     `json:"content,omitempty"`
	ToolCalls  []ToolCall `json:"tool_calls,omitempty"`
	ToolCallID string     `json:"tool_call_id,omitempty"`
}

type ToolCall struct {
	ID       string `json:"id"`
	Type     string `json:"type"`
	Function struct {
		Name      string `json:"name"`
		Arguments string `json:"arguments"`
	} `json:"function"`
}

const maxResponseBytes = 2 << 20

type Client struct {
	provider    string
	model       string
	baseURL     string
	apiKey      string
	httpClient  *http.Client
	sdk         *openai.Client
	redact      func(string) string
	detailLimit int
	purpose     string
	onUsage     func(aiusage.Event)
	noThinking  bool
}

// WithNoThinking disables Qwen thinking mode on this client. Used by the
// finance agent and iRecorder summarizer (short tool/summary calls where
// reasoning tokens only add cost and latency); weekly analysis keeps
// thinking. No-op for other providers.
func (c *Client) WithNoThinking() *Client {
	c.noThinking = true
	return c
}

// WithUsageHook tags this client with a purpose (weekly-analysis /
// finance-agent / irecorder-summary) and reports every completed call's
// token usage to hook. The hook runs synchronously after a successful
// response; it must be fast and must not fail the call (the caller logs
// and drops recording errors). Returns the client for chaining.
func (c *Client) WithUsageHook(purpose string, hook func(aiusage.Event)) *Client {
	c.purpose = purpose
	c.onUsage = hook
	return c
}

// New builds a client for one provider. redact must strip credentials from
// error text (callers pass their existing redactor, which also covers OSS
// credentials). detailLimit caps provider error detail in returned errors,
// matching each caller's previous truncation (analyzer 500, finance 400).
func New(provider, apiKey, baseURL, model string, httpClient *http.Client, redact func(string) string, detailLimit int) *Client {
	cfg := openai.DefaultConfig(apiKey)
	cfg.BaseURL = NormalizeBaseURL(baseURL)
	if httpClient != nil {
		cfg.HTTPClient = limitedDoer{next: httpClient}
	}
	if redact == nil {
		redact = func(s string) string { return s }
	}
	if detailLimit <= 0 {
		detailLimit = 500
	}
	return &Client{
		provider:    provider,
		model:       model,
		baseURL:     cfg.BaseURL,
		apiKey:      apiKey,
		httpClient:  httpClient,
		sdk:         openai.NewClientWithConfig(cfg),
		redact:      redact,
		detailLimit: detailLimit,
	}
}

// NormalizeBaseURL converts a configured base URL to the form go-openai
// expects (it appends /chat/completions itself). A base URL that already
// ends in /chat/completions — accepted by the old transport — has the
// suffix stripped so the endpoint is not doubled.
func NormalizeBaseURL(baseURL string) string {
	trimmed := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if strings.HasSuffix(strings.ToLower(trimmed), "/chat/completions") {
		trimmed = strings.TrimRight(trimmed[:len(trimmed)-len("/chat/completions")], "/")
	}
	return trimmed
}

// ChatCompletionsURL resolves the full endpoint for a configured base URL,
// preserving the old transport's resolution rule.
func ChatCompletionsURL(baseURL string) string {
	trimmed := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if strings.HasSuffix(strings.ToLower(trimmed), "/chat/completions") {
		return trimmed
	}
	return trimmed + "/chat/completions"
}

// Chat sends one chat completion. tools are the callers' existing
// OpenAI-format tool definitions; toolChoice is "auto", "none" or "".
// temperature is omitted for reasoner models, as before.
func (c *Client) Chat(ctx context.Context, messages []Message, tools []map[string]any, toolChoice string, temperature float32) (Message, error) {
	req := openai.ChatCompletionRequest{
		Model:    c.model,
		Messages: toSDKMessages(messages),
	}
	if !strings.Contains(strings.ToLower(c.model), "reasoner") {
		req.Temperature = temperature
	}
	// enable_thinking is a Qwen-only knob. The provider slot stays "qwen"
	// even when QWEN_* points at a relay serving non-Qwen models (e.g.
	// gpt-6.1-sol), and relays translate it to reasoning_effort, which
	// GPT models reject together with tool calling on chat/completions.
	if c.noThinking && c.provider == "qwen" && strings.Contains(strings.ToLower(c.model), "qwen") {
		req.ChatTemplateKwargs = map[string]any{"enable_thinking": false}
	}
	if len(tools) > 0 {
		converted, err := toSDKTools(tools)
		if err != nil {
			return Message{}, err
		}
		req.Tools = converted
		if toolChoice != "" {
			req.ToolChoice = toolChoice
		}
	} else if toolChoice == "none" {
		req.ToolChoice = "none"
	}

	// go-openai v1.44 validates GPT-6 models client-side and rejects tool
	// calling on chat/completions before any request is sent. The relay
	// accepts it (verified by direct curl), so GPT-6 goes over raw HTTP
	// with the identical payload.
	var resp openai.ChatCompletionResponse
	var err error
	if isGPT6Model(c.model) {
		resp, err = c.chatRaw(ctx, req)
	} else {
		resp, err = c.sdk.CreateChatCompletion(ctx, req)
	}
	if err != nil {
		return Message{}, c.mapError(err)
	}
	if c.onUsage != nil {
		cached := 0
		if resp.Usage.PromptTokensDetails != nil {
			cached = resp.Usage.PromptTokensDetails.CachedTokens
		}
		c.onUsage(aiusage.Event{
			Provider:         c.provider,
			Model:            c.model,
			Purpose:          c.purpose,
			PromptTokens:     resp.Usage.PromptTokens,
			CachedTokens:     cached,
			CompletionTokens: resp.Usage.CompletionTokens,
			TotalTokens:      resp.Usage.TotalTokens,
			At:               time.Now(),
		})
	}
	if len(resp.Choices) == 0 {
		return Message{}, fmt.Errorf("%s returned empty choices", c.provider)
	}
	return fromSDKMessage(resp.Choices[0].Message), nil
}

func isGPT6Model(model string) bool {
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(model)), "gpt-6")
}

// chatRaw posts the same chat-completion payload without the SDK's
// client-side GPT-6 validation (see Chat). Errors keep the SDK shapes
// mapError already handles, including structured {"error":{"message":...}}
// extraction and response-size enforcement.
func (c *Client) chatRaw(ctx context.Context, req openai.ChatCompletionRequest) (openai.ChatCompletionResponse, error) {
	var out openai.ChatCompletionResponse
	body, err := json.Marshal(req)
	if err != nil {
		return out, err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, ChatCompletionsURL(c.baseURL), bytes.NewReader(body))
	if err != nil {
		return out, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Accept", "application/json")
	if c.apiKey != "" {
		httpReq.Header.Set("Authorization", "Bearer "+c.apiKey)
	}
	client := c.httpClient
	if client == nil {
		client = http.DefaultClient
	}
	httpResp, err := client.Do(httpReq)
	if err != nil {
		return out, err
	}
	defer httpResp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(httpResp.Body, maxResponseBytes+1))
	if err != nil {
		return out, err
	}
	truncated := len(raw) > maxResponseBytes
	if truncated {
		raw = raw[:maxResponseBytes]
	}
	if httpResp.StatusCode < 200 || httpResp.StatusCode >= 300 {
		var errResp openai.ErrorResponse
		if json.Unmarshal(raw, &errResp) == nil && errResp.Error != nil && strings.TrimSpace(errResp.Error.Message) != "" {
			errResp.Error.HTTPStatusCode = httpResp.StatusCode
			errResp.Error.HTTPStatus = httpResp.Status
			return out, errResp.Error
		}
		return out, &openai.RequestError{
			HTTPStatusCode: httpResp.StatusCode,
			HTTPStatus:     httpResp.Status,
			Body:           raw,
		}
	}
	if truncated {
		return out, fmt.Errorf("response body exceeded %d bytes", maxResponseBytes)
	}
	if err := json.Unmarshal(raw, &out); err != nil {
		return out, err
	}
	return out, nil
}

// mapError preserves the old transport's error wording and redaction:
// provider HTTP errors as "<provider> HTTP <code>: <detail>", transport
// failures as "<provider> request failed: <err>", malformed success bodies
// as "decode <provider> response: <err>".
func (c *Client) mapError(err error) error {
	// RequestError first: it wraps an empty APIError when the provider's
	// error body is not the structured {"error":{...}} shape, and it is
	// the one carrying the raw body the old transport reported.
	var reqErr *openai.RequestError
	if errors.As(err, &reqErr) && reqErr.HTTPStatusCode != 0 {
		detail := strings.TrimSpace(string(reqErr.Body))
		if detail == "" && reqErr.Err != nil {
			detail = reqErr.Err.Error()
		}
		return fmt.Errorf("%s HTTP %d: %s", c.provider, reqErr.HTTPStatusCode, c.redact(c.truncate(detail)))
	}
	var apiErr *openai.APIError
	if errors.As(err, &apiErr) && apiErr.HTTPStatusCode != 0 {
		detail := strings.TrimSpace(apiErr.Message)
		if detail == "" {
			detail = strings.TrimSpace(apiErr.HTTPStatus)
		}
		return fmt.Errorf("%s HTTP %d: %s", c.provider, apiErr.HTTPStatusCode, c.redact(c.truncate(detail)))
	}
	var syntaxErr *json.SyntaxError
	var typeErr *json.UnmarshalTypeError
	if errors.As(err, &syntaxErr) || errors.As(err, &typeErr) {
		return fmt.Errorf("decode %s response: %w", c.provider, err)
	}
	return fmt.Errorf("%s request failed: %s", c.provider, c.redact(err.Error()))
}

func (c *Client) truncate(detail string) string {
	if len(detail) > c.detailLimit {
		return detail[:c.detailLimit]
	}
	return detail
}

// limitedDoer caps response body reads at maxResponseBytes, matching the
// old transport's io.LimitReader bound on provider responses.
type limitedDoer struct {
	next *http.Client
}

func (d limitedDoer) Do(req *http.Request) (*http.Response, error) {
	resp, err := d.next.Do(req)
	if err != nil || resp == nil || resp.Body == nil {
		return resp, err
	}
	resp.Body = struct {
		io.Reader
		io.Closer
	}{Reader: io.LimitReader(resp.Body, maxResponseBytes), Closer: resp.Body}
	return resp, nil
}

func toSDKMessages(messages []Message) []openai.ChatCompletionMessage {
	out := make([]openai.ChatCompletionMessage, 0, len(messages))
	for _, m := range messages {
		sdkMsg := openai.ChatCompletionMessage{
			Role:       m.Role,
			Content:    m.Content,
			ToolCallID: m.ToolCallID,
		}
		for _, tc := range m.ToolCalls {
			sdkMsg.ToolCalls = append(sdkMsg.ToolCalls, openai.ToolCall{
				ID:   tc.ID,
				Type: openai.ToolType(tc.Type),
				Function: openai.FunctionCall{
					Name:      tc.Function.Name,
					Arguments: tc.Function.Arguments,
				},
			})
		}
		out = append(out, sdkMsg)
	}
	return out
}

func fromSDKMessage(m openai.ChatCompletionMessage) Message {
	out := Message{
		Role:       m.Role,
		Content:    m.Content,
		ToolCallID: m.ToolCallID,
	}
	for _, tc := range m.ToolCalls {
		var call ToolCall
		call.ID = tc.ID
		call.Type = string(tc.Type)
		call.Function.Name = tc.Function.Name
		call.Function.Arguments = tc.Function.Arguments
		out.ToolCalls = append(out.ToolCalls, call)
	}
	return out
}

// toSDKTools converts the callers' map-shaped tool definitions through JSON
// so parameter schemas pass through verbatim.
func toSDKTools(tools []map[string]any) ([]openai.Tool, error) {
	raw, err := json.Marshal(tools)
	if err != nil {
		return nil, err
	}
	var converted []openai.Tool
	if err := json.Unmarshal(raw, &converted); err != nil {
		return nil, err
	}
	return converted, nil
}

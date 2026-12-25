package sensitive

import (
	"encoding/base64"
	"strings"
	"testing"
)

func TestRedactSecrets(t *testing.T) {
	// Build credential-shaped fixtures from explicitly synthetic components.
	syntheticAPI := strings.Repeat("example", 3) + "123"
	syntheticAccessID := "LTAI" + strings.Repeat("A1", 10)
	syntheticSignature := strings.Repeat("s", 32)
	syntheticJWT := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"HS256","typ":"JWT"}`)) + "." +
		base64.RawURLEncoding.EncodeToString([]byte(`{"sub":"synthetic-test-user"}`)) + "." + syntheticSignature
	cases := []struct {
		name   string
		in     string
		secret string
	}{
		{"labelled password", "登录密码是 hunter2secret 记得改", "hunter2secret"},
		{"labelled token", "token=abc123def456ghi789", "abc123def456ghi789"},
		{"api key colon", "api_key: " + syntheticAPI, syntheticAPI},
		{"verification code", "验证码：482916 五分钟内有效", "482916"},
		{"bearer", "Authorization: Bearer abcdef1234567890XYZ", "abcdef1234567890XYZ"},
		{"openai style", "key 是 sk-proj1234567890abcdefghij", "sk-proj1234567890abcdefghij"},
		{"aliyun ak", syntheticAccessID, syntheticAccessID},
		{"jwt", syntheticJWT, syntheticSignature},
		{"url userinfo", "https://user:p4ssw0rdvalue@example.com/x", "p4ssw0rdvalue"},
		{"url param", "https://example.com/cb?token=supersecretvalue123&x=1", "supersecretvalue123"},
		{"long hex", "hash deadbeefcafebabe1234567890abcdef12345678 done", "deadbeefcafebabe1234567890abcdef12345678"},
		{"bank card digits", "卡号 6222021234567890123 已绑", "6222021234567890123"},
		{"random mixed", "临时串 Xk9mQ2vLp8zR4nW7tY3sB6dF 拿去用", "Xk9mQ2vLp8zR4nW7tY3sB6dF"},
		{"pem", "-----BEGIN PRIVATE KEY-----\nMIIBsecretmaterial\n-----END PRIVATE KEY-----", "MIIBsecretmaterial"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			out := Redact(tc.in)
			if strings.Contains(out, tc.secret) {
				t.Fatalf("secret survived redaction: in=%q out=%q", tc.in, out)
			}
			if !strings.Contains(out, Placeholder) {
				t.Fatalf("expected placeholder in %q", out)
			}
		})
	}
}

func TestRedactKeepsOrdinaryText(t *testing.T) {
	keep := []string{
		"下午把 GitLab 的 runner 配置改完了，明天看流水线",
		"会议改到 2026-12-24 10:30，带上上周的报表",
		"文件在 /opt/diary/data/diary.sqlite 里",
		"变量名 XIAOER_OSS_ACCESS_KEY_ID 不要写错",
		"订单号 12345678 已发货",
	}
	for _, s := range keep {
		if out := Redact(s); out != s {
			t.Fatalf("ordinary text changed: in=%q out=%q", s, out)
		}
	}
}

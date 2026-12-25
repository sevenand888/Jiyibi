// Package sensitive redacts credential-shaped text before it can reach a
// language model, the diary database, or logs.
//
// It exists for the iRecorder keyboard stream : typed and
// pasted text may contain passwords, API keys, tokens and verification
// codes. Redaction is deliberately aggressive — a mangled summary is
// acceptable, a leaked secret is not. It is a safety net, not a guarantee:
// callers must also avoid storing raw text anywhere.
package sensitive

import (
	"regexp"
	"strings"
)

// Placeholder replaces every redacted span.
const Placeholder = "[已脱敏]"

var (
	// PEM private key blocks.
	rePEM = regexp.MustCompile(`(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----`)
	// key=value / key: value / key 是 value for credential-ish labels,
	// English and Chinese. The value runs to whitespace or a quote/comma.
	reLabelled = regexp.MustCompile(`(?i)(password|passwd|pwd|passphrase|secret|token|api[_-]?key|access[_-]?key|secret[_-]?key|private[_-]?key|client[_-]?secret|auth|authorization|credential|密码|口令|密钥|令牌|验证码|校验码|动态码|安全码)(\s*[:=：]\s*|\s+is\s+|\s*是\s*)("[^"]*"|'[^']*'|[^\s,;，；]+)`)
	// Bearer / Basic credentials.
	reBearer = regexp.MustCompile(`(?i)\b(Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{8,}`)
	// Well-known token shapes.
	reKnownToken = regexp.MustCompile(`\b(sk-[A-Za-z0-9_-]{16,}|sk-ant-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16}|LTAI[0-9A-Za-z]{12,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{20,}|glpat-[A-Za-z0-9_-]{16,})\b`)
	// JWTs.
	reJWT = regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b`)
	// URL userinfo passwords and credential query parameters.
	reURLUserinfo = regexp.MustCompile(`(://[^/\s:@]+:)[^/\s@]+(@)`)
	reURLParam    = regexp.MustCompile(`(?i)([?&](?:token|access_token|api_key|apikey|key|secret|password|signature|sig)=)[^&\s]+`)
	// Long hex strings (hashes, hex keys) — 32+ chars.
	reLongHex = regexp.MustCompile(`\b[0-9a-fA-F]{32,}\b`)
	// Long digit runs (bank cards, ID numbers, phone+code concatenations).
	reLongDigits = regexp.MustCompile(`\b\d{13,}\b`)
	// Candidate long random strings; filtered by looksRandom below so
	// ordinary long words, paths and identifiers survive.
	reLongToken = regexp.MustCompile(`[A-Za-z0-9][A-Za-z0-9_+/=-]{19,}`)
)

// Redact returns s with credential-shaped spans replaced by Placeholder.
func Redact(s string) string {
	if s == "" {
		return s
	}
	out := rePEM.ReplaceAllString(s, Placeholder)
	out = reBearer.ReplaceAllString(out, "$1 "+Placeholder)
	out = reLabelled.ReplaceAllString(out, "$1$2"+Placeholder)
	out = reKnownToken.ReplaceAllString(out, Placeholder)
	out = reJWT.ReplaceAllString(out, Placeholder)
	out = reURLUserinfo.ReplaceAllString(out, "$1"+Placeholder+"$2")
	out = reURLParam.ReplaceAllString(out, "$1"+Placeholder)
	out = reLongHex.ReplaceAllString(out, Placeholder)
	out = reLongDigits.ReplaceAllString(out, Placeholder)
	out = reLongToken.ReplaceAllStringFunc(out, func(tok string) string {
		if looksRandom(tok) {
			return Placeholder
		}
		return tok
	})
	return out
}

// looksRandom reports whether a long token mixes character classes the way
// generated secrets do, as opposed to a long identifier or file path.
func looksRandom(tok string) bool {
	var hasDigit, hasUpper, hasLower, hasSymbol bool
	for _, r := range tok {
		switch {
		case r >= '0' && r <= '9':
			hasDigit = true
		case r >= 'A' && r <= 'Z':
			hasUpper = true
		case r >= 'a' && r <= 'z':
			hasLower = true
		default:
			hasSymbol = true
		}
	}
	classes := 0
	for _, b := range []bool{hasDigit, hasUpper, hasLower, hasSymbol} {
		if b {
			classes++
		}
	}
	if classes >= 3 {
		return true
	}
	// Two classes over a long span with frequent class switches also reads
	// as generated (e.g. base64-ish lower+digit mixes).
	if classes == 2 && len(tok) >= 28 && classSwitches(tok) >= 6 {
		return true
	}
	return false
}

func classSwitches(tok string) int {
	classOf := func(r rune) int {
		switch {
		case r >= '0' && r <= '9':
			return 0
		case r >= 'A' && r <= 'Z':
			return 1
		case r >= 'a' && r <= 'z':
			return 2
		default:
			return 3
		}
	}
	switches := 0
	prev := -1
	for _, r := range tok {
		c := classOf(r)
		if prev >= 0 && c != prev {
			switches++
		}
		prev = c
	}
	return switches
}

// ContainsSecretShape is a test/debug helper: true when Redact changes s.
func ContainsSecretShape(s string) bool {
	return !strings.EqualFold(Redact(s), s)
}

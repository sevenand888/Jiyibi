package analyzer

import (
	"strconv"
	"strings"

	"github.com/theory/jsonpath"
)

// evalJSONPath evaluates a JSONPath expression against decoded JSON root.
//
// P1-6 (2026-12-22): evaluation now goes through theory/jsonpath
// (RFC 9535, MIT) instead of the hand-written parser/evaluator. The
// extract_json tool's path argument comes from the model, so the loose
// syntax the old parser accepted is preserved by normalizeJSONPath:
// bare field paths ("day.conversations[*].summary"), "*" for root
// wildcard, unquoted bracket keys ("[key-with-dash]"), dashed dot fields
// and negative indexes all keep working; RFC 9535 filters/slices/
// descendant segments are now additionally accepted.
//
// Return shape is unchanged: wildcard (or filter/slice/descendant)
// expressions return a slice of matches, plain paths return the single
// matched value, and no match returns (nil, 0, nil).
func evalJSONPath(root any, expr string) (any, int, error) {
	normalized, multi, isRoot := normalizeJSONPath(expr)
	if isRoot {
		return root, 1, nil
	}
	path, err := jsonpath.Parse(normalized)
	if err != nil {
		return nil, 0, err
	}
	nodes := path.Select(root)
	if multi {
		out := make([]any, len(nodes))
		copy(out, nodes)
		return out, len(out), nil
	}
	if len(nodes) == 0 {
		return nil, 0, nil
	}
	return nodes[0], 1, nil
}

// normalizeJSONPath rewrites the loose syntax into RFC 9535 form and
// reports whether the expression can match multiple nodes.
func normalizeJSONPath(expr string) (normalized string, multi bool, isRoot bool) {
	s := strings.TrimSpace(expr)
	if s == "" || s == "$" || s == "." {
		return "", false, true
	}
	switch {
	case s == "*":
		s = "$.*"
	case strings.HasPrefix(s, "$."):
		// already rooted
	case strings.HasPrefix(s, "$["):
		// already rooted
	case strings.HasPrefix(s, "$"):
		s = "$." + s[1:]
	case strings.HasPrefix(s, "["):
		s = "$" + s
	default:
		s = "$." + s
	}

	var b strings.Builder
	i := 0
	for i < len(s) {
		switch s[i] {
		case '.':
			if i+1 < len(s) && s[i+1] == '.' {
				multi = true
				b.WriteString("..")
				i += 2
				continue
			}
			// Dot field: consume until '.' or '['.
			j := i + 1
			for j < len(s) && s[j] != '.' && s[j] != '[' {
				j++
			}
			field := strings.TrimSpace(s[i+1 : j])
			switch {
			case field == "*":
				multi = true
				b.WriteString(".*")
			case isRFCName(field):
				b.WriteByte('.')
				b.WriteString(field)
			case field != "":
				b.WriteString("['")
				b.WriteString(escapeQuotedKey(field))
				b.WriteString("']")
			}
			i = j
		case '[':
			end := bracketEnd(s, i)
			if end < 0 {
				// Unterminated: pass through and let the parser error.
				b.WriteString(s[i:])
				i = len(s)
				continue
			}
			inner := strings.TrimSpace(s[i+1 : end])
			switch {
			case inner == "*":
				multi = true
				b.WriteString("[*]")
			case isIndex(inner):
				b.WriteByte('[')
				b.WriteString(inner)
				b.WriteByte(']')
			case strings.HasPrefix(inner, "'") || strings.HasPrefix(inner, `"`):
				b.WriteByte('[')
				b.WriteString(inner)
				b.WriteByte(']')
			case strings.HasPrefix(inner, "?") || strings.Contains(inner, ":"):
				// RFC 9535 filter/slice: pass through verbatim.
				multi = true
				b.WriteByte('[')
				b.WriteString(inner)
				b.WriteByte(']')
			default:
				// Unquoted bracket key from the loose syntax.
				b.WriteString("['")
				b.WriteString(escapeQuotedKey(inner))
				b.WriteString("']")
			}
			i = end + 1
		default:
			b.WriteByte(s[i])
			i++
		}
	}
	return b.String(), multi, false
}

// bracketEnd returns the index of the ']' closing the '[' at start,
// respecting quoted strings inside (filters may contain brackets).
func bracketEnd(s string, start int) int {
	depth := 0
	var quote byte
	for i := start; i < len(s); i++ {
		c := s[i]
		if quote != 0 {
			if c == '\\' {
				i++
				continue
			}
			if c == quote {
				quote = 0
			}
			continue
		}
		switch c {
		case '\'', '"':
			quote = c
		case '[':
			depth++
		case ']':
			depth--
			if depth == 0 {
				return i
			}
		}
	}
	return -1
}

func isIndex(s string) bool {
	_, err := strconv.Atoi(s)
	return err == nil
}

// isRFCName reports whether field is a valid RFC 9535 dot-notation name
// (name-first = ALPHA / "_" / non-ASCII; then also DIGIT). Fields that
// fail (e.g. containing '-') are rewritten to bracket-quoted form.
func isRFCName(field string) bool {
	if field == "" {
		return false
	}
	for idx, r := range field {
		switch {
		case r == '_' || r >= 0x80:
		case r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z':
		case r >= '0' && r <= '9' && idx > 0:
		default:
			return false
		}
	}
	return true
}

func escapeQuotedKey(key string) string {
	key = strings.ReplaceAll(key, `\`, `\\`)
	return strings.ReplaceAll(key, `'`, `\'`)
}

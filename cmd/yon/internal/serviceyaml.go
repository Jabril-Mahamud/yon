package internal

import (
	"slices"
	"strings"
)

// service.yaml is edited as text: comments and layout are the owner's, and a
// YAML round-trip would drop them. Only the `  secrets:` list under service:
// is touched; yon add writes it as `    - KEY` lines.

// DeclaredSecrets returns the keys in service.secrets.
func DeclaredSecrets(yaml string) []string {
	var keys []string
	lines := strings.Split(yaml, "\n")
	start, end := secretsBlock(lines)
	if start < 0 {
		return nil
	}
	for _, l := range lines[start:end] {
		keys = append(keys, itemKey(l))
	}
	return keys
}

// AddSecretKeys appends keys not already declared, creating the list if needed.
func AddSecretKeys(yaml string, keys []string) string {
	have := DeclaredSecrets(yaml)
	lines := strings.Split(strings.TrimRight(yaml, "\n"), "\n")
	start, end := secretsBlock(lines)
	if start < 0 {
		lines = append(lines, "  secrets:")
		start, end = len(lines), len(lines)
	}
	var add []string
	for _, k := range keys {
		if !slices.Contains(have, k) && !slices.Contains(add, k) {
			add = append(add, "    - "+k)
		}
	}
	return strings.Join(slices.Insert(lines, end, add...), "\n") + "\n"
}

// RemoveSecretKey drops a key; an emptied list goes too, since the chart
// renders an ExternalSecret for any non-empty `secrets`.
func RemoveSecretKey(yaml, key string) string {
	lines := strings.Split(yaml, "\n")
	start, end := secretsBlock(lines)
	if start < 0 {
		return yaml
	}
	out := slices.Clone(lines[:start])
	for _, l := range lines[start:end] {
		if itemKey(l) != key {
			out = append(out, l)
		}
	}
	if len(out) == start {
		out = out[:start-1] // the `  secrets:` header
	}
	return strings.Join(append(out, lines[end:]...), "\n")
}

// secretsBlock returns the item line range after `  secrets:`, or -1, -1.
func secretsBlock(lines []string) (int, int) {
	for i, l := range lines {
		if strings.TrimRight(l, " ") != "  secrets:" {
			continue
		}
		end := i + 1
		for end < len(lines) && strings.HasPrefix(strings.TrimSpace(lines[end]), "- ") && strings.HasPrefix(lines[end], "    ") {
			end++
		}
		return i + 1, end
	}
	return -1, -1
}

func itemKey(line string) string {
	k := strings.TrimPrefix(strings.TrimSpace(line), "- ")
	k, _, _ = strings.Cut(k, "#")
	return strings.Trim(strings.TrimSpace(k), `"'`)
}

// SetServiceKey sets a scalar directly under service: (`  key: value`),
// appending it when absent. Used for postgres: true/false.
func SetServiceKey(yaml, key, value string) string {
	lines := strings.Split(strings.TrimRight(yaml, "\n"), "\n")
	for i, l := range lines {
		if strings.HasPrefix(l, "  "+key+":") {
			lines[i] = "  " + key + ": " + value
			return strings.Join(lines, "\n") + "\n"
		}
	}
	return strings.Join(append(lines, "  "+key+": "+value), "\n") + "\n"
}

// ServiceKey reads a scalar directly under service:, "" when absent.
func ServiceKey(yaml, key string) string {
	for _, l := range strings.Split(yaml, "\n") {
		if v, ok := strings.CutPrefix(l, "  "+key+":"); ok {
			v, _, _ = strings.Cut(v, "#")
			return strings.TrimSpace(v)
		}
	}
	return ""
}

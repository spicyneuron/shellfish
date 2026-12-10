package main

import (
	"regexp"
	"strings"
	"unicode"

	"github.com/charmbracelet/x/ansi"
)

var fenceMark = regexp.MustCompile("^( {0,3})(`{3,}|~{3,})[ ]*([^ ]*)")
var prose = regexp.MustCompile("^( {0,3})(#{1,6}|>|[-*+]|[0-9]+[.)]) +|\\*\\*[^*]+\\*\\*|`[^`]+`|\\[[^]]+\\]\\([^)]+\\)|\\|")
var code = regexp.MustCompile(`"[^\"]*"|'[^']*'|//.*|#.*|\b(def|class|return|if|else|for|import|package|func|var|const|let|true|false|null)\b|\b[0-9]+\b`)

func clean(text string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsControl(r) && r != '\n' {
			return -1
		}
		return r
	}, strings.ReplaceAll(ansi.Strip(text), "\t", "    "))
}

func style(text, sgr string) string {
	return "\x1b[" + sgr + "m" + text + "\x1b[0m"
}

func rowEnd(line string, width int) int {
	end, cells := 0, 0
	for end < len(line) {
		cluster, size := ansi.FirstGraphemeCluster(line[end:], ansi.WcWidth)
		if end > 0 && cells+size > width {
			break
		}
		end += len(cluster)
		cells += size
	}
	return end
}

type markdown struct {
	tail, fence, language, comment string
	continued                      bool
}

func (m *markdown) row(row string, complete bool) string {
	if !m.continued && complete {
		if mark := fenceMark.FindStringSubmatch(row); mark != nil {
			switch {
			case m.fence == "":
				m.fence, m.language = mark[2], mark[3]
				return style(row, "36")
			case strings.HasPrefix(mark[2], m.fence) && mark[3] == "" && strings.TrimSpace(row[len(mark[1])+len(mark[2]):]) == "":
				m.fence, m.language, m.comment = "", "", ""
				return style(row, "36")
			}
		}
	}
	if m.fence == "" {
		return prose.ReplaceAllStringFunc(row, func(token string) string {
			if m.continued && strings.HasSuffix(token, " ") {
				return token
			}
			return style(token, "1;36")
		})
	}
	var opener, closer string
	switch m.language {
	case "go", "js", "javascript", "ts", "typescript":
		opener, closer = "/*", "*/"
	case "py", "python":
		opener, closer = `"""`, `"""`
	}
	var result strings.Builder
	for row != "" {
		if m.comment != "" {
			end := strings.Index(row, m.comment)
			if end < 0 {
				result.WriteString(style(row, "32"))
				break
			}
			end += len(m.comment)
			result.WriteString(style(row[:end], "32"))
			row, m.comment = row[end:], ""
			continue
		}
		end := -1
		if opener != "" {
			end = strings.Index(row, opener)
		}
		part := row
		if end >= 0 {
			part = row[:end]
		}
		result.WriteString(code.ReplaceAllStringFunc(part, func(token string) string {
			if strings.ContainsAny(token[:1], "\"'#") || strings.HasPrefix(token, "//") {
				return style(token, "32")
			}
			return style(token, "35")
		}))
		if end < 0 {
			break
		}
		result.WriteString(style(opener, "32"))
		row, m.comment = row[end+len(opener):], closer
	}
	return result.String()
}

func (m *markdown) feed(text string, width int, final bool) []string {
	lines := strings.Split(m.tail+clean(text), "\n")
	m.tail = ""
	var rows []string
	for i, line := range lines {
		complete := i < len(lines)-1 || final
		for {
			end := rowEnd(line, width)
			if end == len(line) {
				if !complete {
					m.tail = line
				} else if line != "" || i < len(lines)-1 {
					rows = append(rows, m.row(line, true))
				}
				if complete {
					m.continued = false
				}
				break
			}
			if space := strings.LastIndexByte(line[:end], ' '); m.fence == "" && space > 0 && line[end] != ' ' {
				end = space + 1
			}
			rows = append(rows, m.row(line[:end], false))
			m.continued = true
			line = line[end:]
		}
	}
	return rows
}

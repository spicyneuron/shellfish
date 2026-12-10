package main

import (
	"fmt"
	"path/filepath"
	"sort"
	"strings"

	"github.com/charmbracelet/x/ansi"
)

func (m *model) lines(text string) []string {
	if text == "" {
		return nil
	}
	return strings.Split(ansi.Hardwrap(clean(text), m.width, true), "\n")
}

func (m *model) flush() []string {
	rows := m.markdown.feed("", m.width, true)
	m.markdown = markdown{}
	return rows
}

func (m *model) delta(kind, text string) []string {
	var rows []string
	if len(m.live) == 0 || m.live[len(m.live)-1].Type != kind {
		rows = m.flush()
		m.live = append(m.live, block{Type: kind})
		if kind == "reasoning" {
			rows = append(rows, "Reasoning:")
		}
	}
	m.live[len(m.live)-1].Text += text
	return append(rows, m.markdown.feed(text, m.width, false)...)
}

func (m *model) assistant(r record) []string {
	var rows []string
	if !m.opening {
		rows = append(rows, "Assistant:")
	}
	index := 0
	for _, part := range r.Content {
		if part.Type != "text" && part.Type != "reasoning" {
			continue
		}
		if index < len(m.live) {
			drawn := m.live[index]
			if part.Type != drawn.Type || !strings.HasPrefix(part.Text, drawn.Text) ||
				(index < len(m.live)-1 && part.Text != drawn.Text) {
				return m.uncertain()
			}
			if index == len(m.live)-1 {
				rows = append(rows, m.markdown.feed(part.Text[len(drawn.Text):], m.width, false)...)
			}
		} else {
			rows = append(rows, m.delta(part.Type, part.Text)...)
		}
		index++
	}
	if index < len(m.live) {
		return m.uncertain()
	}
	m.live, m.opening = nil, false
	return append(rows, m.flush()...)
}

func (m *model) uncertain() []string {
	m.live, m.opening = nil, false
	m.markdown = markdown{}
	m.switched = true
	m.switchNotice = "Live stream disagreed. Replayed durable history."
	return nil
}

func (m *model) project(r record) []string {
	switch r.Type {
	case "_session_switch":
		m.path, m.switched, m.switchDraft = r.Path, true, r.Draft
		m.live, m.opening = nil, false
		m.markdown = markdown{}
		return nil
	case "_session_load":
		m.path = r.Path
	case "_tool_permission_request":
		m.permission, m.review = &r, ""
		if r.Reviewing {
			m.review = "Reviewer: checking"
		}
	case "_tool_permission_review":
		if m.permission != nil && r.ID == m.permission.ID {
			m.review = "Reviewer: " + r.Decision + " " + r.Reason
		}
	case "_tool_permission_update":
		if m.permission != nil && r.ID == m.permission.ID {
			m.permission.Timeout = r.Timeout
			m.permission.Decision = r.Decision
		}
	case "_tool_permission_end":
		if m.permission != nil && r.ID == m.permission.ID {
			m.permission = nil
		}
	case "_notice":
		if m.switched {
			m.switchNotice = r.UserText
			return nil
		}
	}
	if m.switched {
		return nil
	}
	switch r.Type {
	case "session":
		m.commands = nil
		for _, path := range r.Profile.Commands {
			m.commands = append(m.commands, "/"+filepath.Base(path))
		}
	case "_assistant_start":
		m.opening = true
		return []string{"Assistant:"}
	case "_assistant_message_delta":
		return m.delta("text", r.Text)
	case "_assistant_reasoning_delta":
		return m.delta("reasoning", r.Text)
	case "assistant":
		return m.assistant(r)
	case "user":
		var text strings.Builder
		for _, part := range r.Content {
			if part.Type == "text" {
				text.WriteString(part.Text)
			}
		}
		prompt := text.String()
		if m.steer == prompt {
			m.steer = ""
		}
		if m.fullUser {
			var format markdown
			return append([]string{"User:"}, format.feed(prompt, m.width, true)...)
		}
		return []string{ansi.Truncate(clean("User: "+strings.ReplaceAll(prompt, "\n", " ")), m.width, "…")}
	case "_execution_start":
		m.executionID = r.ID
		m.preview = strings.ReplaceAll(executionText(r), "\n", " ")
	case "tool_result", "hook_result", "command_context", "_notice", "error":
		if m.executionID == r.ID {
			m.preview, m.executionID = "", ""
		}
		return m.lines(executionText(r))
	}
	return nil
}

func executionText(r record) string {
	text := r.UserText
	if text == "" {
		text = r.Name
	}
	if r.SandboxAccess != "" {
		text += " [sandbox access " + r.SandboxAccess + "]"
	}
	return text
}

func permissionView(p record, review string) string {
	var access []string
	if string(p.Access["unrestricted"]) == "true" {
		access = []string{"Unrestricted (this call only)"}
	} else {
		for key, value := range p.Access {
			if string(value) != "[]" && key != "unrestricted" {
				access = append(access, key+" "+string(value))
			}
		}
		sort.Strings(access)
	}
	decision := p.Decision
	if decision == "" {
		decision = "deny"
	}
	choices := "[a]pprove [d]eny [s]top"
	if string(p.Access["unrestricted"]) != "true" {
		choices += " [t]his session"
	}
	lines := []string{
		"Permission: " + p.Tool.Name,
		"Operation: " + string(p.Tool.Input),
		"Access: " + strings.Join(access, " "),
		choices,
		fmt.Sprintf("Default: %s (%d s)", decision, p.Timeout),
	}
	if review != "" || p.Reason != "" {
		lines = append(lines, review+" "+p.Reason)
	}
	return strings.Join(lines, "\n")
}

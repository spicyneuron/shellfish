package main

import (
	"context"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"slices"
	"strings"
	"syscall"

	"charm.land/bubbles/v2/textarea"
	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

type begin struct{ prompt string }
type exitSignal struct{ signal os.Signal }

type model struct {
	ctx                              context.Context
	shellfish, path, initial, status string
	op                               *operation
	draft                            textarea.Model
	width, height                    int
	markdown                         markdown
	live                             []block
	opening                          bool
	queue                            []string
	steer                            string
	cancelled, immediate, loading    bool
	quitting                         bool
	exitCode                         int
	switched                         bool
	switchDraft                      *string
	switchNotice                     string
	permission                       *record
	review, preview                  string
	executionID                      string
	fullUser                         bool
	picker                           *picker
	pickerAtLaunch                   bool
	commands, completions            []string
	completionIndex                  int
}

func (m *model) Init() tea.Cmd {
	return tea.Batch(textarea.Blink, func() tea.Msg { return begin{} })
}

func printRows(rows []string, next tea.Cmd) tea.Cmd {
	var cmds []tea.Cmd
	for _, row := range rows {
		if row == "" {
			row = " "
		}
		cmds = append(cmds, tea.Println(row))
	}
	if next != nil {
		cmds = append(cmds, next)
	}
	return tea.Sequence(cmds...)
}

func (m *model) setDraft(text string) {
	m.draft.Reset()
	m.draft.InsertString(text)
}

func (m *model) load() tea.Cmd {
	m.loading, m.status = true, "Loading session"
	m.op = replay(m.ctx, m.path)
	return printRows(m.lines("Session: "+m.path), m.op.next)
}

func (m *model) start(prompt string) tea.Cmd {
	if prompt == "/resume" {
		m.openPicker()
		return nil
	}
	name, _ := commandParts(prompt)
	if name == "/verbose" || name == "/v" {
		return m.page(prompt)
	}
	var err error
	if name == "/quit" {
		return tea.Quit
	}
	if name == "/queue" {
		return printRows(m.lines("Enter queues. Ctrl+X sends now."), nil)
	}
	m.op, err = launch(m.ctx, m.shellfish, m.path, prompt, m.path != "" && slices.Contains(m.commands, name))
	if err != nil {
		m.status = "Turn failed: " + err.Error()
		m.setDraft(prompt)
		return nil
	}
	m.cancelled, m.immediate, m.status = false, false, "Streaming"
	return m.op.next
}

func (m *model) interrupt(sig os.Signal) {
	if m.op.signal != nil && !m.cancelled {
		m.op.signal(sig)
		m.cancelled, m.status = true, "Cancelling"
	}
}

func (m *model) key(key string) (bool, tea.Cmd) {
	if key != "tab" && key != "shift+tab" {
		m.completions = nil
	}
	if key == "ctrl+c" {
		if m.op == nil || m.loading {
			m.exitCode = 130
			return true, tea.Quit
		}
		m.interrupt(syscall.SIGUSR1)
		return true, nil
	}
	if p := m.permission; p != nil {
		decision := map[string]string{"a": "approve", "t": "approve_session", "d": "deny"}[key]
		if key == "s" {
			m.interrupt(syscall.SIGUSR1)
		} else if key != "t" || string(p.Access["unrestricted"]) != "true" {
			if decision == "" {
				decision = "hold"
			}
			m.op.send(map[string]string{"type": "_tool_permission_response", "id": p.ID, "decision": decision})
		}
		return true, nil
	}
	prompt := m.draft.Value()
	switch key {
	case "tab", "shift+tab":
		if !m.loading {
			m.complete(key == "shift+tab")
		}
		return true, nil
	case "ctrl+g":
		if !m.loading {
			return true, m.edit()
		}
		return true, nil
	case "ctrl+o":
		if !m.loading {
			m.draft.InsertString("\n")
		}
		return true, nil
	case "enter":
		if prompt == "" || m.loading {
			return true, nil
		}
		m.draft.Reset()
		if m.op != nil {
			m.queue = append(m.queue, prompt)
		} else {
			return true, m.start(prompt)
		}
	case "ctrl+]":
		if m.op != nil && !m.cancelled && m.steer == "" && prompt != "" && m.op.send(user(prompt)) {
			m.steer = prompt
			m.draft.Reset()
		}
	case "ctrl+x":
		if m.loading || (prompt == "" && len(m.queue) == 0) {
			return true, nil
		}
		if prompt != "" {
			m.queue = append([]string{prompt}, m.queue...)
			m.draft.Reset()
		}
		if m.op == nil {
			return true, m.dequeue()
		}
		m.immediate = true
		m.interrupt(syscall.SIGUSR1)
	default:
		return false, nil
	}
	return true, nil
}

func (m *model) dequeue() tea.Cmd {
	if len(m.queue) == 0 {
		return nil
	}
	prompt := m.queue[0]
	m.queue = m.queue[1:]
	return m.start(prompt)
}

func (m *model) done(done turnDone) tea.Cmd {
	m.op = nil
	if m.quitting {
		return tea.Quit
	}
	var rows []string
	if done.err != nil {
		m.markdown = markdown{}
		m.queue = nil
		if !m.loading {
			m.switchNotice = "Live stream interrupted. Replayed durable history."
		}
	} else {
		rows = m.flush()
	}
	m.live, m.opening, m.permission, m.preview, m.executionID = nil, false, nil, "", ""
	if m.steer != "" {
		draft := m.steer
		if m.draft.Value() != "" {
			draft += "\n" + m.draft.Value()
		}
		m.setDraft(draft)
		m.steer = ""
	}
	m.status = "Turn finished"
	switch {
	case done.err != nil:
		m.status = "Turn failed: " + done.err.Error()
	case done.code == 130:
		m.status = "Cancelled."
	case done.code != 0:
		m.status = fmt.Sprintf("Turn failed: exit %d", done.code)
	}
	if m.switched || (done.err != nil && !m.loading && m.path != "") {
		m.switched = false
		return printRows(rows, func() tea.Msg { return begin{} })
	}
	if m.loading {
		m.loading = false
		if m.switchDraft != nil {
			m.setDraft(*m.switchDraft)
			m.switchDraft = nil
		}
		rows = append(rows, m.lines(m.switchNotice)...)
		m.switchNotice = ""
	}
	if done.err == nil && (done.code == 0 || (done.code == 130 && m.immediate)) {
		if m.initial != "" {
			prompt := m.initial
			m.initial = ""
			return printRows(rows, func() tea.Msg { return begin{prompt} })
		}
		if len(m.queue) > 0 {
			prompt := m.queue[0]
			m.queue = m.queue[1:]
			return printRows(rows, func() tea.Msg { return begin{prompt} })
		}
	}
	if done.err != nil || (done.code != 0 && done.code != 130) {
		m.queue = nil
	}
	return printRows(rows, nil)
}

func (m *model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width, m.height = max(2, msg.Width-1), msg.Height
		m.draft.SetWidth(m.width)
		m.draft.SetHeight(min(3, max(1, m.height-8)))
		if m.picker != nil {
			m.picker.pageStart = m.picker.selected / pageSize(m.height) * pageSize(m.height)
		}
	case exitSignal:
		m.exitCode = 128 + int(msg.signal.(syscall.Signal))
		if m.op == nil || m.loading {
			return m, tea.Quit
		}
		m.quitting = true
		m.interrupt(msg.signal)
		return m, nil
	case begin:
		if m.picker != nil || m.op != nil {
			return m, nil
		}
		if msg.prompt != "" {
			return m, m.start(msg.prompt)
		}
		if m.path != "" {
			return m, m.load()
		}
		if m.initial != "" {
			prompt := m.initial
			m.initial = ""
			return m, m.start(prompt)
		}
	case tea.KeyPressMsg:
		key := msg.String()
		if m.picker != nil {
			return m, m.pick(key)
		}
		if handled, cmd := m.key(key); handled {
			return m, cmd
		}
	case tea.PasteMsg:
		if m.picker != nil || m.permission != nil || m.loading {
			return m, nil
		}
		m.draft.InsertString(strings.ReplaceAll(strings.ReplaceAll(msg.Content, "\r\n", "\n"), "\r", "\n"))
		m.completions = nil
		return m, nil
	case record:
		return m, printRows(m.project(msg), m.op.next)
	case externalDone:
		if msg.draft != nil && msg.err == nil {
			m.setDraft(*msg.draft)
		}
		return m, nil
	case turnDone:
		return m, m.done(msg)
	}
	var cmd tea.Cmd
	m.draft, cmd = m.draft.Update(msg)
	return m, cmd
}

func (m *model) View() tea.View {
	if m.picker != nil {
		return tea.NewView(m.picker.view(m.width, m.height))
	}
	preview := m.preview
	if m.permission != nil {
		preview = permissionView(*m.permission, m.review)
	}
	status := m.status
	if len(m.queue) != 0 {
		status += fmt.Sprintf(" | Queued %d", len(m.queue))
	}
	lines := []string{ansi.Truncate(m.markdown.row(m.markdown.tail, false), m.width, "…"), status}
	if preview != "" {
		lines = append(lines, strings.Split(preview, "\n")...)
	}
	if len(m.completions) > 0 && m.permission == nil {
		lines = append(lines, "Completions: "+strings.Join(m.completions, " "))
	}
	for i := 1; i < len(lines); i++ {
		lines[i] = ansi.Truncate(clean(lines[i]), m.width, "…")
	}
	return tea.NewView(strings.Join(lines, "\n") + "\n" + m.draft.View())
}

func (m *model) complete(back bool) {
	if len(m.completions) == 0 {
		prefix := m.draft.Value()
		if !strings.HasPrefix(prefix, "/") || strings.ContainsAny(prefix, " \t\n") {
			return
		}
		names := append([]string{"/queue", "/quit", "/resume", "/verbose"}, m.commands...)
		slices.Sort(names)
		for _, name := range slices.Compact(names) {
			if strings.HasPrefix(name, prefix) {
				m.completions = append(m.completions, name)
			}
		}
		m.completionIndex = -1
		if len(m.completions) != 1 {
			return
		}
	}
	if back {
		if m.completionIndex < 0 {
			m.completionIndex = len(m.completions)
		}
		m.completionIndex = (m.completionIndex + len(m.completions) - 1) % len(m.completions)
	} else {
		m.completionIndex = (m.completionIndex + 1) % len(m.completions)
	}
	m.setDraft(m.completions[m.completionIndex])
}

func main() {
	args := os.Args[1:]
	var path string
	if len(args) >= 2 && args[0] == "--session" {
		path, _ = filepath.Abs(args[1])
		args = args[2:]
	}
	if len(args) < 1 || len(args) > 2 {
		fmt.Fprintln(os.Stderr, "usage: go-inline [--session FILE] SHELLFISH [--pick | PROMPT]")
		os.Exit(2)
	}
	ctx, cancel := context.WithCancel(context.Background())
	draft := textarea.New()
	draft.Prompt = "> "
	draft.ShowLineNumbers = false
	draft.SetHeight(3)
	draft.Focus()
	shellfish, _ := filepath.Abs(args[0])
	m := &model{ctx: ctx, shellfish: shellfish, path: path, draft: draft, width: 79, height: 24, status: "Ready"}
	if len(args) == 2 {
		if args[1] == "--pick" {
			m.pickerAtLaunch = true
			m.openPicker()
		} else {
			m.initial = args[1]
		}
	}
	program := tea.NewProgram(m, tea.WithoutSignalHandler())
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(signals)
	go func() {
		select {
		case sig := <-signals:
			program.Send(exitSignal{sig})
		case <-ctx.Done():
		}
	}()
	_, err := program.Run()
	cancel()
	if m.op != nil {
		<-m.op.finished
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Exit(m.exitCode)
}

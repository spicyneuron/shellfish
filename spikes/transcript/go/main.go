package main

import (
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"charm.land/bubbles/v2/textarea"
	"charm.land/bubbles/v2/viewport"
	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/glamour"
)

const draftHeight = 3

type tick time.Time

type model struct {
	history viewport.Model
	draft   textarea.Model
	source  []string
	shown   int
	step    int
	width   int
	render  *glamour.TermRenderer
	follow  bool
	manual  bool
	sent    string
	notice  string
}

func next() tea.Cmd {
	return tea.Tick(240*time.Millisecond, func(t time.Time) tea.Msg { return tick(t) })
}

func (m *model) Init() tea.Cmd {
	if m.manual {
		return textarea.Blink
	}
	return tea.Batch(textarea.Blink, next())
}

func (m *model) refresh() {
	if m.render == nil {
		return
	}
	body, err := m.render.Render(strings.Join(m.source[:m.shown], "\n"))
	if err != nil {
		m.notice = err.Error()
		return
	}
	if m.sent != "" {
		body += "\nSUBMITTED\n" + m.sent
	}
	m.history.SetContent(strings.TrimRight(body, "\n"))
	if m.follow {
		m.history.GotoBottom()
	}
}

func (m *model) advance() {
	if m.shown < len(m.source) {
		m.step++
		m.shown = min(m.shown+3, len(m.source))
		m.refresh()
	}
}

func (m *model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width = max(12, msg.Width)
		m.history.SetHeight(max(1, msg.Height-draftHeight-1))
		m.history.SetWidth(m.width)
		m.draft.SetWidth(m.width)
		m.render, _ = glamour.NewTermRenderer(glamour.WithStandardStyle("dark"),
			glamour.WithWordWrap(m.width-2))
		m.refresh()
		return m, nil
	case tick:
		m.advance()
		if m.shown < len(m.source) {
			return m, next()
		}
		return m, nil
	case tea.KeyPressMsg:
		switch msg.String() {
		case "ctrl+c", "f10":
			return m, tea.Quit
		case "pgup", "pgdown":
			var cmd tea.Cmd
			m.history, cmd = m.history.Update(msg)
			m.follow = m.history.AtBottom()
			return m, cmd
		case "f2":
			m.follow = false
			m.history.GotoTop()
			return m, nil
		case "f5":
			// This exercises code-block copy, not general viewport selection.
			_, rest, open := strings.Cut(strings.Join(m.source[:m.shown], "\n"), "\n\x60\x60\x60")
			_, rest, _ = strings.Cut(rest, "\n")
			if code, _, closed := strings.Cut(rest, "\n\x60\x60\x60"); open && closed {
				return m, tea.SetClipboard(code + "\n")
			}
			return m, nil
		case "f6":
			m.advance()
			return m, nil
		case "f7":
			m.follow = true
			m.history.GotoBottom()
			return m, nil
		case "ctrl+s":
			m.sent = m.draft.Value()
			m.draft.Reset()
			m.follow = true
			m.refresh()
			return m, nil
		}
	}
	var cmd tea.Cmd
	m.draft, cmd = m.draft.Update(msg)
	return m, cmd
}

func (m *model) View() tea.View {
	mode := fmt.Sprintf("LIVE %d", m.step)
	if m.shown == len(m.source) {
		mode = "COMPLETE"
	}
	if m.notice != "" {
		mode = m.notice
	}
	view := tea.NewView(m.history.View() + "\n" + mode + "  PgUp/PgDn Browse  F5 Copy  F7 End  ^S Send\n" + m.draft.View())
	view.AltScreen = true
	return view
}

func main() {
	step := flag.Bool("step", false, "advance only on F6")
	initial := flag.Int("initial", 26, "number of source lines already present")
	fixture := flag.String("fixture", "spikes/transcript/fixture.md", "Markdown fixture")
	flag.Parse()
	raw, err := os.ReadFile(*fixture)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	lines := strings.Split(strings.TrimRight(string(raw), "\n"), "\n")
	draft := textarea.New()
	draft.Prompt = "> "
	draft.ShowLineNumbers = false
	draft.SetHeight(draftHeight)
	draft.Focus()
	m := &model{
		history: viewport.New(), draft: draft, source: lines, shown: min(max(0, *initial), len(lines)),
		step: 1, follow: true, manual: *step,
	}
	if _, err := tea.NewProgram(m).Run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"unicode"

	"charm.land/bubbles/v2/textarea"
	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

type event struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

func runTurn(ctx context.Context, shellfish, prompt string, events chan<- tea.Msg) error {
	input, err := json.Marshal(map[string]any{
		"type":    "user",
		"content": []event{{Type: "text", Text: prompt}},
	})
	if err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, shellfish, "run", "--jsonl")
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGUSR1) }
	cmd.Stdin = bytes.NewReader(append(input, '\n'))

	out, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	if err := cmd.Start(); err != nil {
		return err
	}
	decoder := json.NewDecoder(out)
	for {
		var item event
		if err := decoder.Decode(&item); err != nil {
			if err == io.EOF {
				return cmd.Wait()
			}
			_ = cmd.Cancel()
			_ = cmd.Wait()
			return err
		}
		if item.Type == "_assistant_message_delta" {
			select {
			case events <- item:
			case <-ctx.Done():
			}
		}
	}
}

type turnDone struct{ err error }

type model struct {
	draft  textarea.Model
	events <-chan tea.Msg
	width  int
	tail   string
	status string
}

func (m model) next() tea.Msg { return <-m.events }

func (m model) Init() tea.Cmd { return tea.Batch(m.next, textarea.Blink) }

func (m model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	switch msg := msg.(type) {
	case tea.WindowSizeMsg:
		m.width = max(1, msg.Width-1)
		m.draft.SetWidth(m.width)
	case tea.KeyPressMsg:
		if msg.String() == "ctrl+c" {
			return m, tea.Quit
		}
	case event:
		text := strings.Map(func(r rune) rune {
			if unicode.IsControl(r) && r != '\n' && r != '\t' {
				return -1
			}
			return r
		}, strings.ReplaceAll(ansi.Strip(msg.Text), "\t", "    "))
		rows := strings.Split(ansi.Hardwrap(m.tail+text, m.width, true), "\n")
		m.tail = rows[len(rows)-1]
		var cmds []tea.Cmd
		for _, row := range rows[:len(rows)-1] {
			cmds = append(cmds, tea.Println(row))
		}
		// Bubble Tea owns the terminal. Order insertions before reading more.
		return m, tea.Sequence(append(cmds, m.next)...)
	case turnDone:
		m.status = "Turn finished"
		if msg.err != nil {
			m.status = "Turn failed: " + msg.err.Error()
		}
		if m.tail != "" {
			cmd := tea.Println(m.tail)
			m.tail = ""
			return m, cmd
		}
		return m, nil
	}
	var cmd tea.Cmd
	m.draft, cmd = m.draft.Update(msg)
	return m, cmd
}

func (m model) View() tea.View {
	return tea.NewView(m.tail + "\n" + m.status + " | Draft (Ctrl+C quits)\n" + m.draft.View())
}

func main() {
	if len(os.Args) != 3 {
		fmt.Fprintln(os.Stderr, "usage: go-inline /path/to/shellfish 'initial prompt'")
		os.Exit(2)
	}
	ctx, cancel := context.WithCancel(context.Background())
	events := make(chan tea.Msg)
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		defer close(events)
		err := runTurn(ctx, os.Args[1], os.Args[2], events)
		select {
		case events <- turnDone{err}:
		case <-ctx.Done():
		}
	}()

	draft := textarea.New()
	draft.Prompt = "> "
	draft.ShowLineNumbers = false
	draft.SetHeight(3)
	draft.Focus()
	_, err := tea.NewProgram(model{draft: draft, events: events, width: 79, status: "Streaming"}).Run()
	cancel()
	<-finished
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

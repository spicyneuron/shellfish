package main

import (
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
)

type externalDone struct {
	draft *string
	err   error
}

func external(command, contents string, editor bool) (tea.Cmd, error) {
	args := strings.Fields(command)
	if len(args) == 0 {
		return nil, fmt.Errorf("empty terminal command")
	}
	file, err := os.CreateTemp("", "shellfish-inline-*")
	if err != nil {
		return nil, err
	}
	path := file.Name()
	_, err = file.WriteString(contents)
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		_ = os.Remove(path)
		return nil, err
	}
	cmd := exec.Command(args[0], append(args[1:], path)...)
	return tea.ExecProcess(cmd, func(err error) tea.Msg {
		defer os.Remove(path)
		done := externalDone{err: err}
		if editor && err == nil {
			data, err := os.ReadFile(path)
			text := string(data)
			done = externalDone{&text, err}
		}
		return done
	}), nil
}

func terminalCommand(defaultValue string, names ...string) string {
	for _, name := range names {
		if value := os.Getenv(name); value != "" {
			return value
		}
	}
	return defaultValue
}

func (m *model) edit() tea.Cmd {
	cmd, err := external(terminalCommand("vi", "VISUAL", "EDITOR"), m.draft.Value(), true)
	if err != nil {
		m.status = "Editor: " + err.Error()
	}
	return cmd
}

func (m *model) page(prompt string) tea.Cmd {
	args := strings.Fields(prompt)
	target := 0
	if len(args) > 1 {
		var err error
		target, err = strconv.Atoi(args[1])
		if err != nil || len(args) > 2 || target < 1 {
			return printRows(m.lines("Usage: /verbose [record]"), nil)
		}
	}
	file, err := os.Open(m.path)
	if err != nil {
		return printRows(m.lines("Cannot view transcript"), nil)
	}
	defer file.Close()
	view := model{width: m.width, fullUser: true}
	var rows []string
	index := 0
	err = decode(file, func(msg tea.Msg) {
		index++
		if target == 0 || index == target {
			rows = append(rows, view.project(msg.(record))...)
		}
	})
	if err != nil || len(rows) == 0 {
		return printRows(m.lines("Cannot view record"), nil)
	}
	cmd, err := external(terminalCommand("less -R", "PAGER"), strings.Join(rows, "\n")+"\n", false)
	if err != nil {
		m.status = "Pager: " + err.Error()
	}
	return cmd
}

package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
)

type header struct {
	Type, Cwd, Created string
	Version            int `json:"format_version"`
	Parent             struct{ Path string }
	Model              struct {
		Provider string
		Request  struct{ Model string }
	}
}

type candidate struct {
	path string
	head header
	time time.Time
}

type picker struct {
	items     []candidate
	selected  int
	pageStart int
}

var scope = regexp.MustCompile("[^A-Za-z0-9]+")

func projectPath(path string) string {
	if path == "~" || strings.HasPrefix(path, "~/") {
		home, _ := os.UserHomeDir()
		path = filepath.Join(home, strings.TrimPrefix(path, "~"))
	}
	real, err := filepath.EvalSymlinks(path)
	if err != nil {
		return path
	}
	return real
}

func sessionRoot(cwd string) string {
	if dir := os.Getenv("SHELLFISH_DIR"); dir != "" {
		return dir
	}
	for dir := cwd; ; dir = filepath.Dir(dir) {
		path := filepath.Join(dir, ".shellfish")
		if info, err := os.Stat(path); err == nil && info.IsDir() {
			return path
		}
		if dir == filepath.Dir(dir) {
			break
		}
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".shellfish")
}

func readHeader(path string) (header, error) {
	var h header
	file, err := os.Open(path)
	if err != nil {
		return h, err
	}
	defer file.Close()
	line, err := bufio.NewReader(file).ReadBytes('\n')
	if err == nil {
		err = json.Unmarshal(line, &h)
	}
	return h, err
}

func discover(cwd string) *picker {
	dir := filepath.Join(sessionRoot(cwd), "sessions", scope.ReplaceAllString(cwd, "_"))
	entries, _ := os.ReadDir(dir)
	p := &picker{}
	parents := make(map[string]bool)
	for _, entry := range entries {
		if !entry.Type().IsRegular() || filepath.Ext(entry.Name()) != ".jsonl" {
			continue
		}
		path, _ := filepath.Abs(filepath.Join(dir, entry.Name()))
		h, err := readHeader(path)
		if err != nil {
			continue
		}
		parents[h.Parent.Path] = true
		if h.Type == "session" && h.Version == 1 && projectPath(h.Cwd) == cwd && h.Model.Request.Model != "" {
			if info, err := entry.Info(); err == nil {
				p.items = append(p.items, candidate{path, h, info.ModTime()})
			}
		}
	}
	visible := p.items[:0]
	for _, item := range p.items {
		if !parents[item.path] {
			visible = append(visible, item)
		}
	}
	p.items = visible
	sort.SliceStable(p.items, func(i, j int) bool { return p.items[i].time.After(p.items[j].time) })
	return p
}

func (c candidate) summary() string {
	file, err := os.Open(c.path)
	if err != nil {
		return "(unreadable)"
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return "(unreadable)"
	}
	buf := make([]byte, min(info.Size(), 8192))
	_, _ = file.ReadAt(buf, info.Size()-int64(len(buf)))
	line := strings.TrimRight(string(buf), "\n")
	if i := strings.LastIndexByte(line, '\n'); i >= 0 {
		line = line[i+1:]
	}
	var r record
	if json.Unmarshal([]byte(line), &r) != nil {
		return "(preview unavailable)"
	}
	for i := len(r.Content) - 1; i >= 0; i-- {
		if r.Content[i].Type == "text" {
			return r.Content[i].Text
		}
	}
	if r.UserText != "" {
		return r.UserText
	}
	if r.Type == "session" {
		return "(empty session)"
	}
	return r.Type
}

func pageSize(height int) int { return min(10, max(1, height-3)) }

func (p picker) view(width, height int) string {
	if len(p.items) == 0 {
		return "Resume session (no matches)\nEsc cancels"
	}
	start := p.pageStart
	end := min(start+pageSize(height), len(p.items))
	rows := []string{fmt.Sprintf("Resume session (%d - %d of %d)", start+1, end, len(p.items))}
	for i := start; i < end; i++ {
		item := p.items[i]
		marker := " "
		if i == p.selected {
			marker = "›"
		}
		pair := filepath.Base(item.head.Model.Provider) + "/" + item.head.Model.Request.Model
		rows = append(rows, fmt.Sprintf("%s %d %s %s %s", marker, (i-start+1)%10,
			item.head.Created[:min(len(item.head.Created), 16)], pair, item.summary()))
	}
	rows = append(rows, "↑/↓ select  ←/→ page  Enter resumes  Esc cancels")
	for i, row := range rows {
		rows[i] = ansi.Truncate(clean(strings.ReplaceAll(row, "\n", " ")), width, "…")
	}
	return strings.Join(rows, "\n")
}

func (m *model) pick(key string) tea.Cmd {
	p := m.picker
	if key == "esc" || key == "ctrl+c" || key == "ctrl+d" {
		if m.pickerAtLaunch {
			return tea.Quit
		}
		m.picker = nil
		return nil
	}
	if len(p.items) == 0 {
		return nil
	}
	size := pageSize(m.height)
	switch key {
	case "up":
		p.selected = max(p.pageStart, p.selected-1)
	case "down":
		p.selected = min(p.selected+1, p.pageStart+size-1, len(p.items)-1)
	case "left":
		p.pageStart = max(0, p.pageStart-size)
		p.selected = p.pageStart
	case "right":
		if p.pageStart+size < len(p.items) {
			p.pageStart += size
			p.selected = p.pageStart
		}
	case "enter":
		m.path, m.picker = p.items[p.selected].path, nil
		m.pickerAtLaunch = false
		return m.load()
	default:
		if len(key) == 1 && key[0] >= '0' && key[0] <= '9' {
			i := (int(key[0]-'0') + 9) % 10
			if i < size && p.pageStart+i < len(p.items) {
				p.selected = p.pageStart + i
				return m.pick("enter")
			}
		}
	}
	return nil
}

func (m *model) openPicker() {
	cwd, _ := os.Getwd()
	if h, err := readHeader(m.path); err == nil && h.Cwd != "" {
		cwd = h.Cwd
	}
	m.picker = discover(projectPath(cwd))
}

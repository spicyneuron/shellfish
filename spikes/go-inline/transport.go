package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"syscall"
	"unicode"

	tea "charm.land/bubbletea/v2"
)

type block struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

type record struct {
	Type, Text, Path, ID, Name, Reason, Decision string
	Draft                                        *string
	UserText                                     string `json:"user_text"`
	SandboxAccess                                string `json:"sandbox_access"`
	Content                                      []block
	Tool                                         struct {
		Name  string
		Input json.RawMessage
	}
	Access    map[string]json.RawMessage
	Timeout   int
	Reviewing bool
	Profile   struct{ Commands []string }
}

func user(text string) any {
	return struct {
		Type    string  `json:"type"`
		Content []block `json:"content"`
	}{"user", []block{{Type: "text", Text: text}}}
}

type turnDone struct {
	code int
	err  error
}

type operation struct {
	events   chan tea.Msg
	finished chan struct{}
	input    chan any
	signal   func(os.Signal)
}

func (o *operation) next() tea.Msg { return <-o.events }

func (o *operation) send(value any) bool {
	if o.input != nil {
		select {
		case o.input <- value:
			return true
		default:
		}
	}
	return false
}

func start(ctx context.Context, job func(func(tea.Msg)) turnDone) *operation {
	op := &operation{events: make(chan tea.Msg), finished: make(chan struct{})}
	go func() {
		defer close(op.finished)
		emit := func(msg tea.Msg) {
			select {
			case op.events <- msg:
			case <-ctx.Done():
			}
		}
		emit(job(emit))
	}()
	return op
}

func decode(out io.Reader, emit func(tea.Msg)) error {
	reader := bufio.NewReader(out)
	for {
		line, err := reader.ReadBytes('\n')
		if errors.Is(err, io.EOF) && len(line) == 0 {
			return nil
		}
		if err != nil {
			return err
		}
		var item record
		if err := json.Unmarshal(line, &item); err != nil {
			return err
		}
		if item.Type == "" {
			return fmt.Errorf("record has no type")
		}
		emit(item)
	}
}

func replay(ctx context.Context, path string) *operation {
	return start(ctx, func(emit func(tea.Msg)) turnDone {
		file, err := os.Open(path)
		if err == nil {
			defer file.Close()
			err = decode(file, emit)
		}
		return turnDone{err: err}
	})
}

func commandParts(prompt string) (string, string) {
	if end := strings.IndexFunc(prompt, unicode.IsSpace); end >= 0 {
		return prompt[:end], strings.TrimLeftFunc(prompt[end:], unicode.IsSpace)
	}
	return prompt, ""
}

func launch(ctx context.Context, shellfish, path, prompt string, command bool) (*operation, error) {
	args := []string{"run", "--jsonl"}
	if command {
		name, rest := commandParts(prompt)
		args = []string{"command", path, name[1:], rest}
	} else if path != "" {
		args = append(args, "--session", path)
	}
	cmd := exec.CommandContext(ctx, shellfish, args...)
	if h, err := readHeader(path); err == nil && h.Cwd != "" {
		cmd.Dir = projectPath(h.Cwd)
	}
	cmd.Cancel = func() error { return cmd.Process.Signal(syscall.SIGTERM) }
	var in io.WriteCloser
	if !command {
		var err error
		in, err = cmd.StdinPipe()
		if err != nil {
			return nil, err
		}
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		out.Close()
		if in != nil {
			in.Close()
		}
		return nil, err
	}
	input := make(chan any, 8)
	op := start(ctx, func(emit func(tea.Msg)) turnDone {
		written := make(chan struct{})
		stop := make(chan struct{})
		if in != nil {
			go func() {
				defer close(written)
				defer in.Close()
				encoder := json.NewEncoder(in)
				if encoder.Encode(user(prompt)) != nil {
					return
				}
				for {
					select {
					case value := <-input:
						if encoder.Encode(value) != nil {
							return
						}
					case <-stop:
						return
					}
				}
			}()
		}
		readErr := decode(out, emit)
		if readErr != nil {
			_ = cmd.Cancel()
		}
		waitErr := cmd.Wait()
		close(stop)
		if in != nil {
			<-written
		}
		var exited *exec.ExitError
		if errors.As(waitErr, &exited) {
			return turnDone{code: exited.ExitCode(), err: readErr}
		}
		return turnDone{err: errors.Join(readErr, waitErr)}
	})
	if in != nil {
		op.input = input
	}
	op.signal = func(sig os.Signal) { _ = cmd.Process.Signal(sig) }
	return op, nil
}

package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"time"
)

const agyMaxSelectionBytes = 16 << 10

const agyPluginJSON = "{\n  \"name\": \"agentmux\",\n  \"version\": \"0.1.0\"\n}\n"

const agyHooksJSON = `{
  "agentmux-editor-context": {
    "PreInvocation": [
      {
        "type": "command",
        "command": "[ -n \"$AGENTMUX_SESSION\" ] && exec agentmux agy-hook || echo '{}'",
        "timeout": 5
      }
    ]
  }
}
`

func agyConfigDir() string {
	h, _ := os.UserHomeDir()
	return filepath.Join(h, ".gemini", "config")
}

func agyPluginDir() string {
	return filepath.Join(agyConfigDir(), "plugins", "agentmux")
}

// ensureAgyPlugin installs or updates the global Antigravity CLI plugin
// (~/.gemini/config/plugins/agentmux) that forwards Neovim's active file
// and selection into agy via a PreInvocation hook. Outside an agentmux
// session ($AGENTMUX_SESSION unset), the hook is a fast no-op.
func ensureAgyPlugin() error {
	dir := agyPluginDir()
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	files := map[string][]byte{
		"plugin.json": []byte(agyPluginJSON),
		"hooks.json":  []byte(agyHooksJSON),
	}
	for name, want := range files {
		p := filepath.Join(dir, name)
		if cur, err := os.ReadFile(p); err == nil && bytes.Equal(cur, want) {
			continue
		}
		if err := writeFileAtomic(p, want); err != nil {
			return err
		}
	}
	return nil
}

type nvimSelection struct {
	FilePath  string `json:"filePath"`
	Text      string `json:"text"`
	Selection struct {
		Start struct {
			Line      int `json:"line"`
			Character int `json:"character"`
		} `json:"start"`
		End struct {
			Line      int `json:"line"`
			Character int `json:"character"`
		} `json:"end"`
		IsEmpty bool `json:"isEmpty"`
	} `json:"selection"`
}

// formatEditorContext turns nvim's selection payload into a concise system
// message for agy. Returns "" if no file is open.
func formatEditorContext(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var s nvimSelection
	if err := json.Unmarshal(raw, &s); err != nil || s.FilePath == "" {
		return ""
	}
	startLine := s.Selection.Start.Line + 1
	if s.Selection.IsEmpty {
		return fmt.Sprintf("Currently open in Neovim: %s (line %d).", s.FilePath, startLine)
	}
	// Whole-line selections from nvim end at column 0 of the following line
	// (matching VS Code), so back up one line to get the inclusive end line.
	endLine := s.Selection.End.Line + 1
	if s.Selection.End.Character == 0 && s.Selection.End.Line > s.Selection.Start.Line {
		endLine = s.Selection.End.Line
	}
	var loc string
	if startLine == endLine {
		loc = fmt.Sprintf("line %d selected", startLine)
	} else {
		loc = fmt.Sprintf("lines %d-%d selected", startLine, endLine)
	}
	text := s.Text
	if len(text) > agyMaxSelectionBytes {
		text = text[:agyMaxSelectionBytes] + "\n...(truncated)"
	}
	if text == "" {
		return fmt.Sprintf("Currently open in Neovim: %s (%s).", s.FilePath, loc)
	}
	return fmt.Sprintf("Currently open in Neovim: %s (%s):\n%s", s.FilePath, loc, text)
}

// agyContextMessage returns the editor context message to inject for convID,
// or "" if the editor state has not changed since the last injection for
// that conversation.
func (ide *ideServer) agyContextMessage(convID string) string {
	ide.mu.Lock()
	defer ide.mu.Unlock()
	var msg string
	if len(ide.editors) > 0 && len(ide.selection) > 0 {
		msg = formatEditorContext(ide.selection)
	}
	if ide.agyLast == nil {
		ide.agyLast = map[string]string{}
	}
	prev := ide.agyLast[convID]
	if msg == prev {
		return ""
	}
	ide.agyLast[convID] = msg
	if msg == "" {
		return "No file is currently open in Neovim."
	}
	return msg
}

// serveAgyContext answers a single PreInvocation hook query over the holder
// socket: receives the conversationId in a frameEditor frame and replies
// with the message to inject (or empty bytes when nothing changed).
func (ide *ideServer) serveAgyContext(conn net.Conn) {
	_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
	typ, payload, err := readFrame(conn)
	if err != nil || typ != frameEditor {
		return
	}
	msg := ide.agyContextMessage(string(payload))
	_ = writeFrame(conn, frameEditor, []byte(msg))
}

// queryAgyContext asks the session's holder for the latest editor context
// message for convID.
func queryAgyContext(s *Session, convID string) (string, error) {
	conn, err := holderLink(s, "agy-context")
	if err != nil {
		return "", err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
	if err := writeFrame(conn, frameEditor, []byte(convID)); err != nil {
		return "", err
	}
	typ, payload, err := readFrame(conn)
	if err != nil {
		return "", err
	}
	if typ != frameEditor {
		return "", fmt.Errorf("unexpected frame %q", typ)
	}
	return string(payload), nil
}

type agyHookInput struct {
	ConversationID string `json:"conversationId"`
	InvocationNum  int    `json:"invocationNum"`
}

type agyHookOutput struct {
	InjectSteps []agyInjectStep `json:"injectSteps,omitempty"`
}

type agyInjectStep struct {
	SystemMessage *agySystemMessage `json:"systemMessage,omitempty"`
}

type agySystemMessage struct {
	SystemMessage string `json:"systemMessage"`
}

// cmdAgyHook implements Antigravity CLI's PreInvocation hook contract. It
// always emits valid JSON and exits 0 (failing open) so a transient holder
// issue never blocks agy.
func cmdAgyHook(r io.Reader, w io.Writer) error {
	if os.Getenv("AGENTMUX_SESSION") == "" {
		_, err := io.WriteString(w, "{}\n")
		return err
	}
	var in agyHookInput
	if err := json.NewDecoder(r).Decode(&in); err != nil {
		_, err := io.WriteString(w, "{}\n")
		return err
	}
	// Fire only at the start of a user turn, not after every tool call.
	if in.InvocationNum != 0 {
		_, err := io.WriteString(w, "{}\n")
		return err
	}
	s, err := findSession("")
	if err != nil {
		_, err := io.WriteString(w, "{}\n")
		return err
	}
	msg, err := queryAgyContext(s, in.ConversationID)
	if err != nil || msg == "" {
		_, err := io.WriteString(w, "{}\n")
		return err
	}
	out := agyHookOutput{
		InjectSteps: []agyInjectStep{
			{SystemMessage: &agySystemMessage{SystemMessage: msg}},
		},
	}
	return json.NewEncoder(w).Encode(out)
}

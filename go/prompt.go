package main

import (
	"regexp"
	"strings"
)

// A restored program can stop at its own question (an update offer, a folder trust check).
// We only report it: answering could, for example, run an installer.
var promptPatterns = []*regexp.Regexp{
	regexp.MustCompile(`^\s*[›❯]\s*\d+\.\s`), // a numbered menu with one choice selected
	regexp.MustCompile(`(?i)\b(press )?enter( to)? (continue|confirm)\b`),
	regexp.MustCompile(`(?i)[(\[]y(es)?/n(o)?[)\]]`),
	regexp.MustCompile(`(?i)\bdo you trust\b`),
}

// waitingLine returns the screen line that looks like a question, or "".
func waitingLine(screen string) string {
	lines := strings.Split(strings.ReplaceAll(screen, "\r", ""), "\n")
	seen := 0
	for i := len(lines) - 1; i >= 0 && seen < 15; i-- {
		if strings.TrimSpace(lines[i]) == "" {
			continue
		}
		seen++
		for _, re := range promptPatterns {
			if re.MatchString(lines[i]) {
				return strings.TrimSpace(lines[i])
			}
		}
	}
	return ""
}

// Seconds after a restart at which the pane's screen is looked at.
const firstPromptCheck, lastPromptCheck = 20, 60

// checkPrompt warns once if a restored pane is still waiting for an answer.
func (en *Engine) checkPrompt(addr string, e *Entry, now int64) {
	if e.RevivedAt == 0 || now-e.RevivedAt < firstPromptCheck {
		return
	}
	screen, err := en.B.ReadScreen(addr)
	if line := waitingLine(screen); err == nil && line != "" {
		logf("WARN", "%s : restored %s is waiting at a prompt, answer it in that pane: %q", addr, display(e.Program), line)
		e.RevivedAt = 0
		return
	}
	if now-e.RevivedAt >= lastPromptCheck {
		e.RevivedAt = 0
	}
}

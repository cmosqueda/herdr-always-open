package main

import (
	"os"
	"strings"
	"testing"
)

const codexUpdate = `  Update available · 0.177.4 → 0.178.0
  Release notes:
  https://github.com/openai/codex/releases/latest

› 1. Update now (runs ...)
  2. Skip
  3. Skip until next version

  enter continue · esc skip
`

func TestWaitingLine(t *testing.T) {
	for _, s := range []string{codexUpdate, "Do you trust the files in this folder?\n", "Overwrite? (y/N)"} {
		check(t, waitingLine(s) != "", "should be seen as a prompt: "+s)
	}
	for _, s := range []string{`PS E:\proj> `, "1. first\n2. second\n> ", "❯ fix the bug\n", ""} {
		check(t, waitingLine(s) == "", "should not be seen as a prompt: "+s)
	}
}

func TestWarnsWhenRestoredPaneWaits(t *testing.T) {
	r := newRig(t)
	r.claude(650, "44444444")
	r.f.set(term("c1", 30, 650, []string{"claude.exe", "--resume"}, ""))
	r.tick(0)
	r.f.set(idle("c1", 31))
	r.tick(100)
	r.tick(6) // restarted
	r.claude(660, "44444444")
	r.f.set(term("c1", 31, 660, []string{"claude.exe", "--resume", "44444444"}, ""))
	r.f.screen = codexUpdate
	count := func() int {
		log, _ := os.ReadFile(dataDir() + "/log.txt")
		return strings.Count(string(log), "waiting at a prompt")
	}
	r.tick(5)
	check(t, count() == 0, "not checked right away")
	r.tick(30)
	r.tick(30)
	check(t, count() == 1, "warned exactly once")
	check(t, len(r.f.sent) == 1, "nothing is typed into the prompt")
}

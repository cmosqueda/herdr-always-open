package main

// Port of tests/Run-Tests.ps1. A fake backend stands in for hc, so no real pane is touched.

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

type sent struct{ addr, text string }

type fake struct {
	terms    map[string]*Terminal
	order    []string
	sent     []sent
	gets     []string
	screen   string
	sendOk   bool
	getFails bool
	start    map[int]time.Time
	oclist   []byte
	ocCalls  int
}

func (f *fake) ListPanes() ([]Row, error) {
	var rows []Row
	for _, a := range f.order {
		t := f.terms[a]
		agent := "powershell.exe"
		if t.Foreground.Pid != t.Pid && strings.HasPrefix(leaf(t.Foreground.Argv[0]), "claude") {
			agent = "claude-code"
		}
		rows = append(rows, Row{Address: a, State: "live", Agent: agent, Cwd: t.Cwd})
	}
	return rows, nil
}
func (f *fake) GetPane(a string) (*Terminal, error) {
	f.gets = append(f.gets, a)
	if f.getFails {
		return nil, errors.New("boom")
	}
	return f.terms[a], nil
}
func (f *fake) ReadScreen(string) (string, error) { return f.screen, nil }
func (f *fake) Send(a, t string) bool             { f.sent = append(f.sent, sent{a, t}); return f.sendOk }
func (f *fake) Keep(string) bool                  { return true }
func (f *fake) ProcessStart(pid int) (time.Time, error) {
	if t, ok := f.start[pid]; ok {
		return t, nil
	}
	return time.Time{}, errors.New("no such process")
}
func (f *fake) OpencodeList(string) []byte { f.ocCalls++; return f.oclist }

func (f *fake) set(terms ...*named) {
	f.terms, f.order = map[string]*Terminal{}, nil
	for _, n := range terms {
		f.terms[n.addr] = n.t
		f.order = append(f.order, n.addr)
	}
}

type named struct {
	addr string
	t    *Terminal
}

func term(addr string, shell, fg int, argv []string, cwd string) *named {
	if cwd == "" {
		cwd = `E:\proj`
	}
	f := &Foreground{Pid: fg, Argv: argv, Cwd: cwd}
	if fg == shell {
		f.Argv = []string{"powershell.exe"}
	}
	return &named{addr, &Terminal{Pid: shell, CreatedMs: 1000, Argv: []string{"powershell.exe", "-NoExit"}, Cwd: cwd, Foreground: f}}
}

func idle(addr string, shell int) *named { return term(addr, shell, shell, nil, "") }

type rig struct {
	t     *testing.T
	f     *fake
	en    *Engine
	cfg   Config
	clock int64
	s     *State
}

func newRig(t *testing.T) *rig {
	dir := t.TempDir()
	t.Setenv("HERDR_AO_HOME", filepath.Join(dir, "home"))
	cfg := defaultConfig()
	cfg.Claude.ConfigDir = filepath.Join(dir, "claude")
	cfg.Codex.Home = filepath.Join(dir, "codex")
	cfg.Antigravity.Home = filepath.Join(dir, "agy")
	cfg.StaggerMs = 0
	os.MkdirAll(filepath.Join(cfg.Claude.ConfigDir, "sessions"), 0o700)
	r := &rig{t: t, cfg: cfg, clock: 1000000, s: newState(), f: &fake{screen: `PS E:\proj> `, sendOk: true, start: map[int]time.Time{}}}
	r.en = NewEngine(r.f)
	r.en.Now = func() int64 { return r.clock }
	return r
}

func (r *rig) tick(advance int64) {
	r.clock += advance
	if _, err := r.en.Tick(r.s, r.cfg, TickOpts{}); err != nil {
		r.t.Fatal(err)
	}
}

func (r *rig) claude(pid int, id string) {
	j, _ := json.Marshal(map[string]any{"pid": pid, "sessionId": id, "kind": "interactive", "name": "n"})
	write(r.t, filepath.Join(r.cfg.Claude.ConfigDir, "sessions", itoa(pid)+".json"), string(j))
}

func (r *rig) prog(addr string) *Program { return r.s.Terminals[addr+"@1000"].Program }

func write(t *testing.T, path, text string) {
	os.MkdirAll(filepath.Dir(path), 0o700)
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

func check(t *testing.T, ok bool, name string) {
	t.Helper()
	if !ok {
		t.Error(name)
	}
}

// any file that exists; only the arguments are matched
var realExe, _ = os.Executable()

var npm = []string{realExe, `C:\Program Files\nodejs/node_modules/npm/bin/npm-cli.js`, "run", "dev"}

func TestCommandLines(t *testing.T) {
	cfg := defaultConfig()
	cfg.Claude.ConfigDir = t.TempDir() // never look at the real ~/.claude
	p := &Program{Kind: "claude", Exe: `C:\nope\claude.exe`, Cwd: `E:\it's here`, SessionID: "aaaa-bbbb",
		Argv: []string{`C:\nope\claude.exe`, "--dangerously-skip-permissions", "--model", "opus", "-resume", "oldid", "fix the bug please"}}
	got := resumeLine(p, "powershell.exe", `E:\x`, cfg)
	check(t, got == `Set-Location -LiteralPath 'E:\it''s here'; & 'claude' '--dangerously-skip-permissions' '--model' 'opus' '--resume' 'aaaa-bbbb'`, "claude line: "+got)
	p.Argv = []string{"claude.exe", "-p", "summarise"}
	check(t, resumeLine(p, "powershell.exe", "", cfg) == "", "print mode is never restarted")
	p.Argv, p.SessionID = []string{"claude.exe", "--resume"}, ""
	check(t, strings.HasSuffix(resumeLine(p, "pwsh.exe", "", cfg), "'--resume'"), "unknown session opens the picker")
	cfg.OnUnknownSession = "skip"
	check(t, resumeLine(p, "pwsh.exe", "", cfg) == "", "skip leaves a shell")

	cfg = defaultConfig()
	cfg.Claude.ConfigDir = t.TempDir()
	cx := &Program{Kind: "codex", Exe: "codex", Cwd: `E:\proj`, SessionID: "01a2-ffff",
		Argv: []string{"codex", "--model", "gpt-x", "--dangerously-bypass-approvals-and-sandbox", "do a thing"}}
	got = resumeLine(cx, "powershell.exe", "", cfg)
	check(t, strings.HasSuffix(got, "& 'codex' 'resume' '--model' 'gpt-x' '--dangerously-bypass-approvals-and-sandbox' '01a2-ffff'"), got)
	cx.Argv = []string{`C:\n\node.exe`, `C:\n\codex.js`, "--search"}
	got = resumeLine(cx, "powershell.exe", "", cfg)
	check(t, strings.HasSuffix(got, "& 'codex' 'resume' '--search' '01a2-ffff'"), "node shim: "+got)
	cx.Argv = []string{"codex", "exec", "x"}
	check(t, resumeLine(cx, "powershell.exe", "", cfg) == "", "codex exec is not restarted")
	check(t, resumeLine(p, "bash.exe", "", cfg) == "", "unknown shell: nothing typed")

	oc := &Program{Kind: "opencode", Exe: "opencode", Cwd: `E:\p`, SessionID: "ses_abc",
		Argv: []string{"opencode", "--auto", "--session", "ses_old", "--prompt", "hi", `E:\p`}}
	got = resumeLine(oc, "cmd.exe", "", cfg)
	check(t, got == `cd /d "E:\p" && "opencode" "--auto" "--session" "ses_abc"`, "opencode: "+got)
	oc.Argv = []string{"opencode", "serve"}
	check(t, resumeLine(oc, "powershell.exe", "", cfg) == "", "opencode serve is not restarted")

	ag := &Program{Kind: "antigravity", Exe: "agy", Cwd: `E:\p`, SessionID: "conv-1",
		Argv: []string{"agy", "--model", "m", "--conversation=old", "--dangerously-skip-permissions", "-i", "do it"}}
	got = resumeLine(ag, "powershell.exe", "", cfg)
	check(t, strings.HasSuffix(got, "& 'agy' '--model' 'm' '--dangerously-skip-permissions' '--conversation' 'conv-1'"), "agy: "+got)
	ag.Argv = []string{"agy", "-p", "x"}
	check(t, resumeLine(ag, "powershell.exe", "", cfg) == "", "agy print mode is not restarted")

	for argv, want := range map[string]string{"claude.exe": "claude", "codex.cmd": "codex", "opencode.exe": "opencode", "agy.exe": "antigravity", "git.exe": "generic"} {
		check(t, kindOf([]string{`C:\x\` + argv}) == want, "kind of "+argv)
	}
}

func TestGenericAllowDeny(t *testing.T) {
	cfg := defaultConfig()
	check(t, genericAllowed(npm, cfg), "npm run dev is allowed")
	check(t, genericAllowed([]string{"php", "artisan", "serve", "--port=8080"}, cfg), "artisan serve is allowed")
	for _, argv := range [][]string{{"php", "artisan", "migrate:fresh"}, {"node.exe", "npm-cli.js", "run", "deploy"},
		{"git", "push"}, {"powershell.exe", "-File", "wipe.ps1"}, {"NPM-CLI.JS", "run", "DEPLOY"}} {
		check(t, !genericAllowed(argv, cfg), "refused: "+strings.Join(argv, " "))
	}
	cfg.Generic.Deny = []string{"("}
	check(t, !genericAllowed(npm, cfg), "a broken deny rule refuses everything")
}

func TestRebootScenario(t *testing.T) {
	r := newRig(t)
	const id = "11111111-aaaa-bbbb-cccc-000000000001"
	r.claude(500, id)
	r.f.set(term("t1", 100, 500, []string{`C:\nope\claude.exe`, "--resume"}, ""), idle("t2", 101), term("t3", 102, 502, npm, `E:\web`))
	r.tick(0)
	r.tick(30)
	check(t, r.prog("t1").SessionID == id, "exact claude session id from the pid file")
	check(t, r.prog("t2") == nil, "idle shell has no program")
	check(t, r.prog("t3").Kind == "generic", "npm run dev captured")
	check(t, len(r.f.sent) == 0, "nothing typed while healthy")

	if err := saveState(r.s); err != nil {
		t.Fatal(err)
	}
	r.s = loadState()
	check(t, len(r.prog("t1").Argv) == 2, "state.json round-trips")

	r.f.set(idle("t1", 900), idle("t2", 901), term("t3", 902, 902, nil, `E:\web`))
	r.en = NewEngine(r.f) // the daemon restarts with the PC
	r.en.Now = func() int64 { return r.clock }
	r.tick(600)
	check(t, len(r.f.sent) == 0, "waits for the shell to settle")
	check(t, r.prog("t1") != nil, "program is not erased by the reboot")
	check(t, Busy(r.s), "daemon knows a restart is waiting")
	r.tick(6)
	if len(r.f.sent) != 2 {
		t.Fatalf("restarted %d panes, want 2", len(r.f.sent))
	}
	check(t, strings.Contains(r.f.sent[0].text, "'--resume' '"+id+"'"), "t1 resumes the exact session")
	check(t, strings.HasPrefix(r.f.sent[1].text, `Set-Location -LiteralPath 'E:\web'; & `) && strings.HasSuffix(r.f.sent[1].text, "'run' 'dev'"), "t3 restarts npm in its folder")
	r.tick(15)
	check(t, len(r.f.sent) == 2, "never typed twice")

	r.claude(910, id)
	r.f.set(term("t1", 900, 910, []string{`C:\nope\claude.exe`, "--resume", id}, ""), idle("t2", 901), term("t3", 902, 902, nil, `E:\web`))
	r.tick(75)
	check(t, r.prog("t1").SessionID == id, "session survives the revival")

	r.f.set(idle("t1", 900), idle("t2", 901), term("t3", 902, 902, nil, `E:\web`))
	r.tick(15) // `hc ls` row changed (agent gone), so this is noticed at once
	check(t, r.prog("t1") != nil, "a program that just vanished is kept (shutdown race)")
	r.tick(60)
	check(t, r.prog("t1") == nil, "a program gone for over 45 s is forgotten")
}

func TestShortLivedNotRestarted(t *testing.T) {
	r := newRig(t)
	r.f.set(term("a1", 10, 11, npm, ""))
	r.tick(0)
	r.f.set(idle("a1", 10))
	r.tick(3)
	r.f.set(idle("a1", 77))
	r.en.Reset()
	r.tick(20)
	r.tick(10)
	check(t, len(r.f.sent) == 0, "short-lived command is not restarted")
}

func TestProcessAgeMakesLongLived(t *testing.T) {
	r := newRig(t)
	r.f.start[11] = time.Unix(r.clock-300, 0)
	r.f.set(term("a1", 10, 11, npm, ""))
	r.tick(0)
	check(t, r.prog("a1").LongLived, "a server that already ran 5 minutes counts at first sight")
}

func TestStaysOutOfTheWay(t *testing.T) {
	r := newRig(t)
	r.claude(600, "22222222")
	r.f.set(term("b1", 20, 600, []string{"claude.exe", "--resume"}, ""))
	r.tick(0)
	r.f.set(term("b1", 21, 700, []string{"claude.exe", "--resume", "22222222"}, ""))
	r.en.Reset()
	r.tick(100)
	r.tick(20)
	check(t, len(r.f.sent) == 0, "does not type when something already runs")
}

func TestFailedSendRetried(t *testing.T) {
	r := newRig(t)
	r.claude(650, "33333333")
	r.f.set(term("c1", 30, 650, []string{"claude.exe", "--resume"}, ""))
	r.tick(0)
	r.f.set(idle("c1", 31))
	r.tick(100)
	r.f.sendOk = false
	r.tick(6)
	r.f.sendOk = true
	r.tick(15)
	check(t, len(r.f.sent) == 2, "a failed send is retried")
}

func TestPrune(t *testing.T) {
	r := newRig(t)
	r.f.set(idle("d1", 40))
	r.tick(0)
	r.f.set()
	r.tick(60)
	check(t, len(r.s.Terminals) == 1, "a vanished pane is kept at first")
	r.tick(2000)
	check(t, len(r.s.Terminals) == 0, "and pruned later")

	r.f.set(idle("j1", 21))
	r.tick(0)
	r.f.getFails = true
	r.tick(2000)
	r.tick(2000)
	check(t, len(r.s.Terminals) == 1, "a failed hc get does not get a pane pruned")
}

func TestFewerCalls(t *testing.T) {
	r := newRig(t)
	r.claude(513, "sid-cost")
	i3 := term("i3", 13, 513, []string{`C:\nope\claude.exe`, "--resume"}, "")
	r.f.set(idle("i1", 11), idle("i2", 12), i3)
	r.tick(0)
	check(t, len(r.f.gets) == 3, "first pass inspects every pane")
	r.f.gets = nil
	r.tick(30)
	check(t, len(r.f.gets) == 0, "unchanged panes are not inspected again")
	r.tick(30)
	check(t, len(r.f.gets) == 3, "until idle_check_seconds has passed")

	r.claude(712, "sid-new")
	r.f.set(idle("i1", 11), term("i2", 12, 712, []string{"claude.exe"}, ""), i3)
	r.f.gets = nil
	r.tick(10)
	check(t, slices.Equal(r.f.gets, []string{"i2"}), "only the changed pane is inspected")
	check(t, r.prog("i2").SessionID == "sid-new", "a new agent is picked up at once")

	r.f.set(term("i1", 11, 611, npm, ""), r.named("i2"), i3)
	r.tick(10)
	check(t, r.prog("i1") == nil, "a plain program is not visible in `hc ls`")
	r.tick(60)
	check(t, r.prog("i1") != nil, "and is found on the slow cycle")
	r.f.gets = nil
	r.tick(30)
	check(t, slices.Equal(r.f.gets, []string{"i1"}), "a young dev server is rechecked on the next pass")
}

func (r *rig) named(a string) *named { return &named{a, r.f.terms[a]} }

func TestOtherAgents(t *testing.T) {
	r := newRig(t)
	r.f.start[800], r.f.start[801] = time.Unix(r.clock-60, 0), time.Unix(r.clock-60, 0)
	dir := `E:\proj`
	r.f.oclist, _ = json.Marshal([]map[string]any{
		{"id": "ses_new", "directory": dir, "updated": (r.clock - 5) * 1000},
		{"id": "ses_stale", "directory": dir, "updated": (r.clock - 999) * 1000}})
	j, _ := json.Marshal(map[string]string{dir: "conv-1"})
	write(t, filepath.Join(r.cfg.Antigravity.Home, "cache", "last_conversations.json"), string(j))
	db := filepath.Join(r.cfg.Antigravity.Home, "conversations", "conv-1.db")
	write(t, db, "x")
	os.Chtimes(db, time.Unix(r.clock, 0), time.Unix(r.clock, 0))

	r.f.set(term("o1", 1, 800, []string{"opencode.exe"}, dir), term("g1", 2, 801, []string{"agy.exe"}, dir))
	r.tick(0)
	check(t, r.prog("o1").SessionID == "ses_new", "opencode session matched by folder and time")
	check(t, r.prog("g1").SessionID == "conv-1", "antigravity conversation matched by folder")

	r.f.set(idle("o1", 3), idle("g1", 4))
	r.en = NewEngine(r.f)
	r.en.Now = func() int64 { return r.clock }
	r.tick(100)
	r.tick(6)
	if len(r.f.sent) != 2 {
		t.Fatalf("restarted %d, want 2", len(r.f.sent))
	}
	check(t, strings.Contains(r.f.sent[0].text, "'--session' 'ses_new'"), r.f.sent[0].text)
	check(t, strings.Contains(r.f.sent[1].text, "'--conversation' 'conv-1'"), r.f.sent[1].text)
}

func TestTwoPanesOneFolder(t *testing.T) {
	claimed := map[string]string{}
	check(t, pick([]string{"b", "a"}, "", "p1", claimed) == "b", "newest")
	claimed["b"] = "p1"
	check(t, pick([]string{"b", "a"}, "", "p2", claimed) == "a", "not the one another pane owns")
	check(t, pick([]string{"b", "a"}, "a", "p2", claimed) == "a", "keeps what it knew")
}

func TestCodexRollout(t *testing.T) {
	r := newRig(t)
	write(t, filepath.Join(r.cfg.Codex.Home, "sessions", "2026", "12", "16", "rollout-1.jsonl"),
		`{"type":"session_meta","payload":{"cwd":"E:\\proj","id":"cx-1"}}`+"\n")
	got := codexSessions(r.cfg, `e:\proj\`, time.Now().Add(-time.Minute))
	check(t, slices.Equal(got, []string{"cx-1"}), "codex session found by folder")
}

func TestDurableQuietSaves(t *testing.T) {
	r := newRig(t)
	s := &State{Version: 1, Terminals: map[string]*Entry{"x@1": {Address: "x", ShellPid: 5, Program: &Program{Kind: "generic", Sig: "s", Argv: []string{"a"}}}}}
	var sv saver
	check(t, sv.saveIfChanged(s, r.cfg, 8000), "first save writes")
	s.Terminals["x@1"].Program.LastSeen, s.Terminals["x@1"].LastFull = 999, 999
	check(t, !sv.saveIfChanged(s, r.cfg, 8010), "bookkeeping alone does not rewrite")
	s.Terminals["x@1"].Program.SessionID = "changed"
	check(t, sv.saveIfChanged(s, r.cfg, 8010), "a real change writes")
	check(t, sv.saveIfChanged(s, r.cfg, 8311), "heartbeat writes")

	saveState(s)
	saveState(s)
	for _, broken := range []string{"", `{ "version": 1, "terminals": { "x@1": { "addr`} {
		write(t, statePath(), broken)
		check(t, loadState().Terminals["x@1"] != nil, "falls back to the backup")
	}
	_, err := os.Stat(statePath() + ".tmp")
	check(t, err != nil, "no temp file left behind")
}

func TestReadsPowerShellState(t *testing.T) {
	r := newRig(t)
	j, _ := json.Marshal(map[string]any{"version": 1, "updated": "x", "terminals": map[string]any{"o1@1000": map[string]any{
		"address": "o1", "created_ms": 1000, "shell_pid": 1, "shell_seen_at": 1, "cwd": `E:\web`, "idle_since": nil,
		"pending": false, "pending_since": nil, "missing_since": nil,
		"program": map[string]any{"kind": "generic", "exe": realExe, "argv": npm, "cwd": `E:\web`, "sig": "x", "since": 1000,
			"last_seen": 1100, "session_id": nil, "session_name": nil}}}})
	write(t, statePath(), string(j))
	r.s = loadState()
	r.f.set(term("o1", 2, 2, nil, `E:\web`))
	r.tick(0)
	r.tick(6)
	check(t, len(r.f.sent) == 1, "a state.json written by the PowerShell edition restores")
}

func TestConfig(t *testing.T) {
	newRig(t)
	// The PowerShell edition's config file (lists and keys) must load unchanged.
	raw, err := os.ReadFile(filepath.Join("..", "config.default.json"))
	if err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(dataDir(), "config.json"), "\xef\xbb\xbf"+string(raw))
	c, d := loadConfig(), defaultConfig()
	check(t, slices.Equal(c.Generic.Allow, d.Generic.Allow) && slices.Equal(c.Generic.Deny, d.Generic.Deny), "same allow and deny lists")
	check(t, c.Claude.Enabled && c.Opencode.Enabled && c.Antigravity.Enabled, "agents enabled")
	write(t, filepath.Join(dataDir(), "config.json"), `{"codex":{"enabled":false}}`)
	c = loadConfig()
	check(t, !c.Codex.Enabled && len(c.Codex.KeepFlags) > 0 && c.IntervalSeconds == 30 && c.IdleCheckSeconds == 60, "partial config keeps defaults")
}

func TestUnsavedClaudeSessionStartsFresh(t *testing.T) {
	r := newRig(t)
	write(t, filepath.Join(r.cfg.Claude.ConfigDir, "projects", "E--proj", "saved-id.jsonl"), "{}")
	p := &Program{Kind: "claude", Exe: "claude", Argv: []string{"claude", "--model", "opus"}, SessionID: "saved-id"}
	check(t, strings.HasSuffix(resumeLine(p, "powershell.exe", "", r.cfg), "'--resume' 'saved-id'"), "saved conversation is resumed")
	p.SessionID = "never-written"
	got := resumeLine(p, "powershell.exe", "", r.cfg)
	check(t, got == "& 'claude' '--model' 'opus'", "unsaved session starts fresh: "+got)
}

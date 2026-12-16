package main

import (
	"bufio"
	"encoding/json"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
)

// leaf is the lower-cased file name of a Windows or Unix path.
func leaf(p string) string {
	p = strings.ReplaceAll(p, `"`, "")
	return strings.ToLower(p[strings.LastIndexAny(p, `\/`)+1:])
}

func sameDir(a, b string) bool {
	return strings.EqualFold(strings.TrimRight(a, `\/`), strings.TrimRight(b, `\/`))
}

func homeDir(override, env string, def ...string) string {
	if override != "" {
		return override
	}
	if env != "" && os.Getenv(env) != "" {
		return os.Getenv(env)
	}
	h, _ := os.UserHomeDir()
	return filepath.Join(append([]string{h}, def...)...)
}

var kindByExe = regexp.MustCompile(`^(claude|codex|opencode|agy)(\.exe|\.cmd)?$`)
var nodeShim = regexp.MustCompile(`^(codex|opencode)(\.js)?$`)

func isNode(p string) bool { return leaf(p) == "node" || leaf(p) == "node.exe" }

func kindOf(argv []string) string {
	if m := kindByExe.FindStringSubmatch(leaf(argv[0])); m != nil {
		if m[1] == "agy" {
			return "antigravity"
		}
		return m[1]
	}
	if len(argv) > 1 && isNode(argv[0]) {
		if m := nodeShim.FindStringSubmatch(leaf(argv[1])); m != nil {
			return m[1]
		}
	}
	return "generic"
}

func claudeSession(pid int, cfg Config) (id, name string) {
	dir := homeDir(cfg.Claude.ConfigDir, "CLAUDE_CONFIG_DIR", ".claude")
	raw, err := os.ReadFile(filepath.Join(dir, "sessions", itoa(pid)+".json"))
	if err != nil {
		return
	}
	var j struct {
		Pid                   int
		SessionID, Kind, Name string
	}
	if json.Unmarshal(raw, &j) != nil || j.Pid != pid || (j.Kind != "" && j.Kind != "interactive") {
		return
	}
	return j.SessionID, j.Name
}

// claudeUnsaved reports a session Claude never wrote to disk (nothing was sent in it), which
// `claude --resume` would reject. Without a projects folder we cannot tell, so we say no.
func claudeUnsaved(id string, cfg Config) bool {
	root := filepath.Join(homeDir(cfg.Claude.ConfigDir, "CLAUDE_CONFIG_DIR", ".claude"), "projects")
	dirs, err := os.ReadDir(root)
	if err != nil {
		return false
	}
	for _, d := range dirs {
		if exists(filepath.Join(root, d.Name(), id+".jsonl")) {
			return false
		}
	}
	return true
}

// pick keeps the session we already knew, else takes the newest one no other pane owns.
func pick(cands []string, prev, pane string, claimed map[string]string) string {
	free := func(id string) bool { return claimed[id] == "" || claimed[id] == pane }
	if prev != "" && slices.Contains(cands, prev) && free(prev) {
		return prev
	}
	for _, id := range cands {
		if free(id) {
			return id
		}
	}
	return ""
}

var codexMeta = map[string][2]string{} // rollout path -> {cwd, id}

// codexSessions lists sessions in cwd written since the process started, newest first.
func codexSessions(cfg Config, cwd string, since time.Time) []string {
	root := filepath.Join(homeDir(cfg.Codex.Home, "CODEX_HOME", ".codex"), "sessions")
	type hit struct {
		id string
		at time.Time
	}
	var hits []hit
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasPrefix(d.Name(), "rollout-") || !strings.HasSuffix(d.Name(), ".jsonl") {
			return nil
		}
		info, err := d.Info()
		if err != nil || info.ModTime().Before(since) {
			return nil
		}
		m, ok := codexMeta[p]
		if !ok {
			if f, err := os.Open(p); err == nil {
				line, _ := bufio.NewReader(f).ReadBytes('\n')
				f.Close()
				var j struct {
					Type    string
					Payload struct{ Cwd, ID string }
				}
				if json.Unmarshal(line, &j) == nil && j.Type == "session_meta" {
					m = [2]string{j.Payload.Cwd, j.Payload.ID}
					codexMeta[p] = m
				}
			}
		}
		if m[1] != "" && sameDir(m[0], cwd) {
			hits = append(hits, hit{m[1], info.ModTime()})
		}
		return nil
	})
	sort.Slice(hits, func(i, j int) bool { return hits[i].at.After(hits[j].at) })
	ids := make([]string, len(hits))
	for i, h := range hits {
		ids[i] = h.id
	}
	return ids
}

// opencodeSessions parses `opencode session list --format json` (already newest first).
func opencodeSessions(raw []byte, cwd string, since time.Time) []string {
	var list []struct {
		ID, Directory string
		Updated       int64
	}
	if json.Unmarshal(raw, &list) != nil {
		return nil
	}
	var ids []string
	for _, s := range list {
		if s.Updated >= since.UnixMilli() && sameDir(s.Directory, cwd) {
			ids = append(ids, s.ID)
		}
	}
	return ids
}

// antigravitySessions reads Antigravity's folder -> last conversation map.
func antigravitySessions(cfg Config, cwd string, since time.Time) []string {
	dir := homeDir(cfg.Antigravity.Home, "", ".gemini", "antigravity-cli")
	raw, err := os.ReadFile(filepath.Join(dir, "cache", "last_conversations.json"))
	if err != nil {
		return nil
	}
	m := map[string]string{}
	if json.Unmarshal(raw, &m) != nil {
		return nil
	}
	for folder, id := range m {
		if !sameDir(folder, cwd) {
			continue
		}
		for _, suffix := range []string{".db", ".db-wal"} {
			if st, err := os.Stat(filepath.Join(dir, "conversations", id+suffix)); err == nil && !st.ModTime().Before(since) {
				return []string{id}
			}
		}
	}
	return nil
}

var sessionFlags = map[string][]string{
	"opencode":    {"--session", "-s"},
	"antigravity": {"--conversation", "--resume", "-r"},
}

// sessionFromArgv returns the session id the program was started with, if it names one.
func sessionFromArgv(kind string, argv []string) string {
	for i, a := range argv {
		name, val, inline := strings.Cut(a, "=")
		if !slices.Contains(sessionFlags[kind], strings.ToLower(name)) {
			continue
		}
		if inline {
			return val
		}
		if i+1 < len(argv) && !strings.HasPrefix(argv[i+1], "-") {
			return argv[i+1]
		}
	}
	return ""
}

// keepArgs keeps only allow-listed flags: never prompts, never old resume flags.
// ok is false for non-interactive runs, which are never restarted.
func keepArgs(tokens, keep, keepValue, dropValue, abort []string) (out []string, ok bool) {
	has := func(l []string, s string) bool {
		return slices.ContainsFunc(l, func(x string) bool { return strings.EqualFold(x, s) })
	}
	out = []string{}
	for i := 0; i < len(tokens); i++ {
		a := tokens[i]
		name, inline := a, false
		if strings.HasPrefix(a, "-") {
			name, _, inline = strings.Cut(a, "=")
		}
		next := i+1 < len(tokens)
		switch {
		case has(abort, name):
			return nil, false
		case has(dropValue, name):
			if !inline && next && !strings.HasPrefix(tokens[i+1], "-") {
				i++
			}
		case has(keep, name):
			out = append(out, a)
		case has(keepValue, name):
			if inline {
				out = append(out, a)
			} else if next {
				out = append(out, a, tokens[i+1])
				i++
			}
		}
	}
	return out, true
}

func genericAllowed(argv []string, cfg Config) bool {
	line := strings.Join(argv, " ")
	matches := func(p string) bool {
		if p == "" {
			return false
		}
		re, err := regexp.Compile("(?i)" + p)
		return err == nil && re.MatchString(line)
	}
	// An unreadable deny rule must not be skipped silently: refuse instead.
	for _, p := range cfg.Generic.Deny {
		if _, err := regexp.Compile("(?i)" + p); err != nil {
			logf("WARN", "invalid deny pattern %q, restarting no plain programs: %v", p, err)
			return false
		}
	}
	return !slices.ContainsFunc(cfg.Generic.Deny, matches) && slices.ContainsFunc(cfg.Generic.Allow, matches)
}

func psQuote(s string) string {
	// PowerShell also treats curly single quotes as quote characters.
	for _, q := range []string{"'", "‘", "’", "‚", "‛"} {
		s = strings.ReplaceAll(s, q, q+q)
	}
	return "'" + s + "'"
}

func exists(p string) bool { _, err := os.Stat(p); return err == nil }

// Subcommands and flags that mean "not an interactive session".
var (
	codexAbort    = []string{"exec", "e", "review", "mcp", "login", "logout"}
	opencodeAbort = []string{"run", "serve", "service", "acp", "api", "auth", "mcp", "session", "web", "mini", "upgrade",
		"update", "uninstall", "debug", "plugin", "models", "stats", "reload", "machine", "pair"}
	agyAbort = []string{"-p", "--print", "--prompt", "acp", "agent", "agents", "changelog", "conversations", "help",
		"install", "mcp", "mic-serve", "models", "plugin", "plugins", "remote-control", "update", "usage"}
)

// resumeLine builds the command to type, or "" when nothing safe can be typed.
func resumeLine(p *Program, shellExe, cwd string, cfg Config) string {
	dir := p.Cwd
	if dir == "" {
		dir = cwd
	}
	var tokens []string
	if len(p.Argv) > 1 {
		tokens = p.Argv[1:]
		// An agent run through node: argv[1] is its script, not an argument.
		if p.Kind != "generic" && isNode(p.Argv[0]) {
			tokens = p.Argv[2:]
		}
	}
	exe, fallback, args := p.Exe, "", []string{}
	picker := cfg.OnUnknownSession == "picker"
	ok := true
	switch p.Kind {
	case "claude":
		fallback = "claude"
		args, ok = keepArgs(tokens, cfg.Claude.KeepFlags, cfg.Claude.KeepValueFlags,
			[]string{"--resume", "-r", "-resume", "--session-id", "--fork-session"}, []string{"-p", "--print"})
		switch {
		case p.SessionID != "" && claudeUnsaved(p.SessionID, cfg):
			logf("INFO", "claude %s has no saved conversation, starting a fresh claude", p.SessionID)
		case p.SessionID != "":
			args = append(args, "--resume", p.SessionID)
		case picker:
			args = append(args, "--resume")
		default:
			return ""
		}
	case "codex":
		fallback = "codex"
		var kept []string
		kept, ok = keepArgs(tokens, cfg.Codex.KeepFlags, cfg.Codex.KeepValueFlags, nil, codexAbort)
		args = append([]string{"resume"}, kept...)
		if p.SessionID != "" {
			args = append(args, p.SessionID)
		} else if !picker {
			return ""
		}
	case "opencode":
		fallback = "opencode"
		args, ok = keepArgs(tokens, cfg.Opencode.KeepFlags, cfg.Opencode.KeepValueFlags,
			[]string{"--session", "-s", "--prompt", "-p"}, opencodeAbort)
		// No session picker flag: "picker" opens a fresh OpenCode, which lists sessions itself.
		if p.SessionID != "" {
			args = append(args, "--session", p.SessionID)
		} else if !picker {
			return ""
		}
	case "antigravity":
		fallback = "agy"
		args, ok = keepArgs(tokens, cfg.Antigravity.KeepFlags, cfg.Antigravity.KeepValueFlags,
			[]string{"--conversation", "--resume", "-r", "--prompt-interactive", "-i"}, agyAbort)
		if p.SessionID != "" {
			args = append(args, "--conversation", p.SessionID)
		} else if !picker {
			return ""
		}
	default:
		if !exists(exe) {
			return ""
		}
		args = tokens
	}
	if !ok {
		return ""
	}
	// An agent run through node, or one that has moved, is started by name.
	if fallback != "" && (isNode(exe) || !exists(exe)) {
		exe = fallback
	}
	// A newline would submit a half-built command.
	if strings.ContainsAny(exe+dir+strings.Join(args, ""), "\r\n") {
		return ""
	}
	switch leaf(shellExe) {
	case "powershell.exe", "pwsh.exe":
		parts := []string{"& " + psQuote(exe)}
		for _, a := range args {
			parts = append(parts, psQuote(a))
		}
		line := strings.Join(parts, " ")
		if dir != "" {
			line = "Set-Location -LiteralPath " + psQuote(dir) + "; " + line
		}
		return line
	case "cmd.exe":
		for _, t := range append([]string{exe, dir}, args...) {
			if strings.ContainsAny(t, `"%^&|<>`) {
				return ""
			}
		}
		line := `"` + exe + `"`
		for _, a := range args {
			line += ` "` + a + `"`
		}
		if dir != "" {
			line = `cd /d "` + dir + `" && ` + line
		}
		return line
	}
	return "" // unknown shell: do not guess
}

func display(p *Program) string {
	if p == nil {
		return ""
	}
	if p.Kind == "generic" {
		end := min(len(p.Argv), 4)
		return strings.TrimSpace(leaf(p.Exe) + " " + strings.Join(p.Argv[min(1, end):end], " "))
	}
	d := p.Kind
	if p.SessionID != "" {
		id := strings.TrimPrefix(p.SessionID, "ses_")
		d += " " + id[:min(8, len(id))]
	}
	if p.SessionName != "" {
		d += ` "` + p.SessionName + `"`
	}
	return d
}

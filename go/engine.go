package main

import (
	"fmt"
	"regexp"
	"slices"
	"strings"
	"time"
)

type Row struct {
	Address, State, Agent, Cwd string
	Turn                       int64
}

type Foreground struct {
	Pid  int
	Argv []string
	Cwd  string
}

type Terminal struct {
	Pid        int
	CreatedMs  int64 `json:"created_ms"`
	Argv       []string
	Cwd        string
	Keep       *bool
	Foreground *Foreground
}

// Backend is what the engine needs from the outside world (faked in tests).
type Backend interface {
	ListPanes() ([]Row, error)
	GetPane(addr string) (*Terminal, error)
	ReadScreen(addr string) (string, error)
	Send(addr, text string) bool
	Keep(addr string) bool
	ProcessStart(pid int) (time.Time, error)
	OpencodeList(cwd string) []byte
}

type Engine struct {
	B    Backend
	Now  func() int64
	seen map[string]string // pane address -> last `hc ls` row, to skip unchanged panes
	oc   map[string]ocCache
}

type ocCache struct {
	at  int64
	raw []byte
}

type TickOpts struct {
	DryRun, Force bool
	Only          []string
}

func NewEngine(b Backend) *Engine {
	return &Engine{B: b, Now: func() int64 { return time.Now().Unix() }, seen: map[string]string{}, oc: map[string]ocCache{}}
}

// Reset forgets what was seen, so the next pass inspects every pane (core restarted).
func (en *Engine) Reset() { clear(en.seen) }

// opencodeList caches the answer: starting OpenCode to ask is expensive.
func (en *Engine) opencodeList(cwd string, now int64) []byte {
	if c, ok := en.oc[cwd]; ok && now-c.at < 120 {
		return c.raw
	}
	raw := en.B.OpencodeList(cwd)
	en.oc[cwd] = ocCache{now, raw}
	return raw
}

// program returns nil for an idle shell or for something we must not restart.
func (en *Engine) program(t *Terminal, prev *Program, pane string, claimed map[string]string, cfg Config, now int64) *Program {
	fg := t.Foreground
	if fg == nil || fg.Pid == 0 || fg.Pid == t.Pid || len(fg.Argv) == 0 {
		return nil
	}
	kind := kindOf(fg.Argv)
	enabled := map[string]bool{"claude": cfg.Claude.Enabled, "codex": cfg.Codex.Enabled, "opencode": cfg.Opencode.Enabled,
		"antigravity": cfg.Antigravity.Enabled, "generic": cfg.Generic.Enabled}
	if !enabled[kind] || (kind == "generic" && !genericAllowed(fg.Argv, cfg)) {
		return nil
	}
	cwd := fg.Cwd
	if cwd == "" {
		cwd = t.Cwd
	}
	p := &Program{Kind: kind, Exe: fg.Argv[0], Argv: fg.Argv, Cwd: cwd, Sig: kind + "|" + strings.Join(fg.Argv, " "), Since: now, LastSeen: now}
	same := prev != nil && prev.Sig == p.Sig
	if same && prev.Since != 0 {
		p.Since = prev.Since
	}
	p.LongLived = (same && prev.LongLived) || now-p.Since >= cfg.Generic.MinUptimeSeconds

	prevID, prevName := "", ""
	if prev != nil && prev.Kind == kind {
		prevID, prevName = prev.SessionID, prev.SessionName
	}
	switch kind {
	case "generic":
		// The process may have been running long before we first looked.
		if start, err := en.B.ProcessStart(fg.Pid); err == nil && now-start.Unix() >= cfg.Generic.MinUptimeSeconds {
			p.LongLived = true
		}
		return p
	case "claude":
		p.SessionID, p.SessionName = claudeSession(fg.Pid, cfg)
		if p.SessionID == "" {
			// Right after a revival the new process has no file yet: keep what we knew.
			p.SessionID, p.SessionName = prevID, prevName
		}
		return p
	}

	if start, err := en.B.ProcessStart(fg.Pid); err == nil {
		since := start.Add(-3 * time.Second)
		var cands []string
		switch kind {
		case "codex":
			cands = codexSessions(cfg, cwd, since)
		case "opencode":
			cands = opencodeSessions(en.opencodeList(cwd, now), cwd, since)
		case "antigravity":
			cands = antigravitySessions(cfg, cwd, since)
		}
		p.SessionID = pick(cands, prevID, pane, claimed)
	}
	// Nothing written since it started: the id on its command line, else what we knew.
	if p.SessionID == "" {
		p.SessionID = sessionFromArgv(kind, fg.Argv)
	}
	if p.SessionID == "" {
		p.SessionID = prevID
	}
	if p.SessionID != "" {
		claimed[p.SessionID] = pane
	}
	return p
}

var promptEnd = regexp.MustCompile(`[>$#%]\s*$`)

func (en *Engine) shellReady(addr string) bool {
	screen, err := en.B.ReadScreen(addr)
	if err != nil {
		return true // cannot tell: do not block forever
	}
	lines := strings.Split(screen, "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		if strings.TrimSpace(lines[i]) != "" {
			return promptEnd.MatchString(strings.TrimRight(lines[i], "\r"))
		}
	}
	return false
}

func (en *Engine) revive(addr string, e *Entry, shellExe string, cfg Config, dry bool) string {
	line := resumeLine(e.Program, shellExe, e.Cwd, cfg)
	switch {
	case line == "":
		logf("WARN", "%s : nothing safe to restart for %s", addr, display(e.Program))
		return "unsafe"
	case dry:
		logf("INFO", "%s : would restart %s", addr, display(e.Program))
		return "sent"
	case en.B.Send(addr, line):
		logf("INFO", "%s : restarted %s", addr, display(e.Program))
		return "sent"
	}
	logf("WARN", "%s : hc send failed, will retry", addr)
	return "failed"
}

// Tick is one pass over every pane. It mutates s and returns the restarts it made.
func (en *Engine) Tick(s *State, cfg Config, o TickOpts) (actions []string, err error) {
	now := en.Now()
	rows, err := en.B.ListPanes()
	if err != nil {
		return nil, fmt.Errorf("could not list terminals: %w", err)
	}

	byAddr := map[string]string{} // address -> newest entry key
	claimed := map[string]string{}
	for k, e := range s.Terminals {
		if cur, ok := byAddr[e.Address]; !ok || e.CreatedMs > s.Terminals[cur].CreatedMs {
			byAddr[e.Address] = k
		}
		if e.Program != nil && e.Program.SessionID != "" {
			claimed[e.Program.SessionID] = e.Address
		}
	}
	seenKeys := map[string]bool{}
	for _, row := range rows {
		addr := row.Address
		if slices.Contains(cfg.ExcludeAddresses, addr) || (len(o.Only) > 0 && !slices.Contains(o.Only, addr)) {
			continue
		}
		if k, ok := byAddr[addr]; ok && !o.DryRun {
			en.checkPrompt(addr, s.Terminals[k], now)
		}
		// Cheap path: a pane whose `hc ls` row has not changed is only re-inspected every idle_check_seconds.
		sig := fmt.Sprintf("%s|%s|%d", row.Agent, row.Cwd, row.Turn)
		if k, ok := byAddr[addr]; ok && !o.Force && !cfg.EnsureKeep {
			e := s.Terminals[k]
			young := e.Program != nil && e.Program.Kind == "generic" && !e.Program.LongLived
			if en.seen[addr] == sig && !young && !e.Pending && e.IdleSince == 0 && now-e.LastFull < cfg.IdleCheckSeconds {
				seenKeys[k] = true
				e.MissingSince = 0
				continue
			}
		}
		g, err := en.B.GetPane(addr)
		if err != nil || g == nil {
			if k, ok := byAddr[addr]; ok {
				seenKeys[k] = true // a failed call is not a vanished pane
			}
			continue
		}
		en.seen[addr] = sig
		key := fmt.Sprintf("%s@%d", addr, g.CreatedMs)
		seenKeys[key] = true
		shellExe := "powershell.exe"
		if len(g.Argv) > 0 {
			shellExe = g.Argv[0]
		}
		if cfg.EnsureKeep && g.Keep != nil && !*g.Keep && !o.DryRun && en.B.Keep(addr) {
			logf("INFO", "%s : keep turned on", addr)
		}

		e := s.Terminals[key]
		if e == nil {
			e = &Entry{Address: addr, CreatedMs: g.CreatedMs, ShellPid: g.Pid, ShellSeenAt: now, Cwd: g.Cwd}
			s.Terminals[key] = e
		}
		e.MissingSince, e.Address, e.LastFull = 0, addr, now
		cwd := g.Cwd
		if g.Foreground != nil && g.Foreground.Cwd != "" {
			cwd = g.Foreground.Cwd
		}
		if cwd != "" {
			e.Cwd = cwd
		}

		prog := en.program(g, e.Program, addr, claimed, cfg, now)

		// The shell was recreated (reboot, core restart): this pane lost its program.
		if e.ShellPid != g.Pid {
			e.ShellPid, e.ShellSeenAt, e.IdleSince, e.Pending, e.PendingSince = g.Pid, now, 0, false, 0
			if e.Program != nil && prog == nil {
				e.Pending, e.PendingSince = true, now
				logf("INFO", "%s : shell was recreated; %s will be restarted", addr, display(e.Program))
			} else if prog != nil {
				e.Program = prog // something already runs here
			}
		}
		if o.Force && e.Program != nil && prog == nil {
			e.Pending, e.PendingSince, e.ShellSeenAt = true, now, now-cfg.SettleSeconds
		}

		if e.Pending {
			switch {
			case prog != nil:
				e.Pending, e.Program = false, prog
				logf("INFO", "%s : %s is already running, nothing to restart", addr, display(prog))
			case e.Program == nil:
				e.Pending = false
			case now-e.PendingSince > cfg.ReviveGiveUpSeconds:
				e.Pending = false
				logf("WARN", "%s : gave up restarting %s", addr, display(e.Program))
			default:
				age := now - e.ShellSeenAt
				ready := age >= cfg.SettleSeconds
				if ready && age < cfg.SettleSeconds+cfg.ReadyTimeoutSeconds {
					ready = en.shellReady(addr)
				}
				p := e.Program
				if p.Kind == "generic" && !p.LongLived && p.LastSeen-p.Since < cfg.Generic.MinUptimeSeconds {
					e.Pending = false
					logf("INFO", "%s : %s ran too briefly to be restarted", addr, display(p))
				} else if ready {
					if res := en.revive(addr, e, shellExe, cfg, o.DryRun); res != "failed" {
						e.Pending = false
						if res == "sent" {
							actions = append(actions, addr+" "+display(p))
							if !o.DryRun {
								e.RevivedAt = now
							}
							if !o.DryRun && cfg.StaggerMs > 0 {
								time.Sleep(time.Duration(cfg.StaggerMs) * time.Millisecond)
							}
						}
					}
				}
			}
			continue // never learn from a pane while it is being revived
		}

		if prog != nil {
			e.Program, e.IdleSince = prog, 0
		} else if e.Program != nil {
			if e.IdleSince == 0 {
				e.IdleSince = now
			}
			if now-e.IdleSince >= cfg.ClearGraceSeconds {
				logf("INFO", "%s : %s has ended, forgotten", addr, display(e.Program))
				e.Program, e.IdleSince = nil, 0
			}
		}
	}

	// Panes that vanished are kept for a while, then pruned.
	for k, e := range s.Terminals {
		if seenKeys[k] {
			continue
		}
		if e.MissingSince == 0 {
			e.MissingSince = now
		} else if now-e.MissingSince >= cfg.PruneAfterSeconds {
			delete(s.Terminals, k)
		}
	}
	return actions, nil
}

// Busy reports whether a restart is waiting, so the daemon should look again soon.
func Busy(s *State) bool {
	for _, e := range s.Terminals {
		if e.Pending && e.MissingSince == 0 {
			return true
		}
	}
	return false
}

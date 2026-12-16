package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// Same JSON shape as the PowerShell edition, so either can read the other's snapshot.
type Program struct {
	Kind        string   `json:"kind"`
	Exe         string   `json:"exe"`
	Argv        []string `json:"argv"`
	Cwd         string   `json:"cwd"`
	Sig         string   `json:"sig"`
	Since       int64    `json:"since"`
	LastSeen    int64    `json:"last_seen"`
	SessionID   string   `json:"session_id"`
	SessionName string   `json:"session_name"`
	LongLived   bool     `json:"long_lived"`
}

type Entry struct {
	Address      string   `json:"address"`
	CreatedMs    int64    `json:"created_ms"`
	ShellPid     int      `json:"shell_pid"`
	ShellSeenAt  int64    `json:"shell_seen_at"`
	Cwd          string   `json:"cwd"`
	Program      *Program `json:"program"`
	IdleSince    int64    `json:"idle_since"`
	Pending      bool     `json:"pending"`
	PendingSince int64    `json:"pending_since"`
	MissingSince int64    `json:"missing_since"`
	LastFull     int64    `json:"last_full"`
	RevivedAt    int64    `json:"revived_at"` // set until the restored pane has been checked for a prompt
}

type State struct {
	Version   int               `json:"version"`
	Updated   string            `json:"updated"`
	Terminals map[string]*Entry `json:"terminals"`
}

func newState() *State { return &State{Version: 1, Terminals: map[string]*Entry{}} }

func statePath() string { return filepath.Join(dataDir(), "state.json") }

func loadState() *State {
	for _, p := range []string{statePath(), statePath() + ".bak"} {
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		s := newState()
		if err := json.Unmarshal(raw, s); err != nil || s.Terminals == nil {
			logf("WARN", "could not read %s, trying the backup: %v", p, err)
			continue
		}
		return s
	}
	return newState()
}

// saveState writes to a temp file, forces it to disk, then renames over the old file.
func saveState(s *State) error {
	path := statePath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	s.Updated = time.Now().UTC().Format(time.RFC3339Nano)
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	f, err := os.Create(tmp)
	if err != nil {
		return err
	}
	_, err = f.Write(data)
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return err
	}
	if old, rerr := os.ReadFile(path); rerr == nil && json.Valid(old) {
		bak := path + ".bak"
		if st, serr := os.Stat(bak); serr != nil || time.Since(st.ModTime()) >= 5*time.Minute {
			_ = os.WriteFile(bak, old, 0o600)
		}
	}
	return os.Rename(tmp, path)
}

// fingerprint is what would be lost if the daemon died now; volatile bookkeeping is left out.
func fingerprint(s *State) string {
	keys := make([]string, 0, len(s.Terminals))
	for k := range s.Terminals {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var b strings.Builder
	for _, k := range keys {
		e := s.Terminals[k]
		fmt.Fprintf(&b, "%s|%d|%t|%d|%d|%d|%s|", k, e.ShellPid, e.Pending, e.PendingSince, e.IdleSince, e.MissingSince, e.Cwd)
		if p := e.Program; p != nil {
			fmt.Fprintf(&b, "%s|%d|%s|%s|%t|%s", p.Sig, p.Since, p.SessionID, p.SessionName, p.LongLived, p.Cwd)
		}
		b.WriteByte('\n')
	}
	return b.String()
}

type saver struct {
	last string
	at   int64
}

func (sv *saver) saveIfChanged(s *State, cfg Config, now int64) bool {
	fp := fingerprint(s)
	if fp == sv.last && now-sv.at < cfg.SaveHeartbeatSeconds {
		return false
	}
	if err := saveState(s); err != nil {
		logf("ERROR", "could not save state: %v", err)
		return false
	}
	sv.last, sv.at = fp, now
	return true
}

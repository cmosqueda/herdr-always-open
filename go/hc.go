package main

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"time"
)

func run(dir string, timeout time.Duration, exe string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, exe, args...)
	cmd.Dir = dir
	cmd.WaitDelay = 2 * time.Second
	hide(cmd)
	return cmd.Output()
}

func findHc(cfg Config) (string, error) {
	if cfg.HcPath != "" && exists(cfg.HcPath) {
		return cfg.HcPath, nil
	}
	if p, err := exec.LookPath("hc"); err == nil {
		return p, nil
	}
	p := filepath.Join(os.Getenv("LOCALAPPDATA"), "Programs", "herdr-core", "hc.exe")
	if exists(p) {
		return p, nil
	}
	return "", errors.New(`hc.exe (herdr-core) was not found. Set "hc_path" in config.json.`)
}

type hcBackend struct{ exe string }

// CorePid asks `hc server status`, which never starts a core. 0 means not running.
func (h hcBackend) CorePid() int {
	out, err := run("", 8*time.Second, h.exe, "server", "status", "--json")
	var j struct{ Pid int }
	if err != nil || json.Unmarshal(out, &j) != nil {
		return 0
	}
	return j.Pid
}

func (h hcBackend) ListPanes() ([]Row, error) {
	out, err := run("", 15*time.Second, h.exe, "ls", "--json")
	if err != nil {
		return nil, err
	}
	var j struct{ Terminals []Row }
	if err := json.Unmarshal(out, &j); err != nil {
		return nil, err
	}
	live := j.Terminals[:0]
	for _, r := range j.Terminals {
		if r.State == "live" {
			live = append(live, r)
		}
	}
	return live, nil
}

func (h hcBackend) GetPane(addr string) (*Terminal, error) {
	out, err := run("", 15*time.Second, h.exe, "get", addr, "--json")
	if err != nil {
		return nil, err
	}
	t := &Terminal{}
	return t, json.Unmarshal(out, t)
}

func (h hcBackend) ReadScreen(addr string) (string, error) {
	out, err := run("", 10*time.Second, h.exe, "read", addr, "--lines", "0")
	return string(out), err
}

func (h hcBackend) Send(addr, text string) bool {
	_, err := run("", 90*time.Second, h.exe, "send", addr, text)
	return err == nil
}

func (h hcBackend) Keep(addr string) bool {
	_, err := run("", 10*time.Second, h.exe, "keep", addr)
	return err == nil
}

func (h hcBackend) ProcessStart(pid int) (time.Time, error) { return processStart(pid) }

func (h hcBackend) OpencodeList(cwd string) []byte {
	exe, err := exec.LookPath("opencode")
	if err != nil {
		home, _ := os.UserHomeDir()
		exe = filepath.Join(home, ".opencode", "bin", "opencode.exe")
	}
	out, err := run(cwd, 30*time.Second, exe, "session", "list", "--format", "json", "-n", "20")
	if err != nil {
		logf("WARN", "opencode session list failed in %s: %v", cwd, err)
	}
	return out
}

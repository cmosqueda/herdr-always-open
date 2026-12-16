package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
)

type AgentCfg struct {
	Enabled        bool     `json:"enabled"`
	ConfigDir      string   `json:"config_dir,omitempty"` // claude
	Home           string   `json:"home,omitempty"`       // codex, antigravity
	KeepFlags      []string `json:"keep_flags"`
	KeepValueFlags []string `json:"keep_value_flags"`
}

type GenericCfg struct {
	Enabled          bool     `json:"enabled"`
	MinUptimeSeconds int64    `json:"min_uptime_seconds"`
	Allow            []string `json:"allow"`
	Deny             []string `json:"deny"`
}

type Config struct {
	IntervalSeconds      int64      `json:"interval_seconds"`
	IdleCheckSeconds     int64      `json:"idle_check_seconds"` // how often an unchanged pane is re-inspected
	SaveHeartbeatSeconds int64      `json:"save_heartbeat_seconds"`
	SettleSeconds        int64      `json:"settle_seconds"`
	ReadyTimeoutSeconds  int64      `json:"ready_timeout_seconds"`
	ClearGraceSeconds    int64      `json:"clear_grace_seconds"`
	ReviveGiveUpSeconds  int64      `json:"revive_give_up_seconds"`
	PruneAfterSeconds    int64      `json:"prune_after_seconds"`
	StaggerMs            int64      `json:"stagger_ms"`
	OnUnknownSession     string     `json:"on_unknown_session"`
	HcPath               string     `json:"hc_path"`
	HerdrAppPath         string     `json:"herdr_app_path"`
	StartApp             bool       `json:"start_app"`
	EnsureKeep           bool       `json:"ensure_keep"`
	ExcludeAddresses     []string   `json:"exclude_addresses"`
	Claude               AgentCfg   `json:"claude"`
	Codex                AgentCfg   `json:"codex"`
	Opencode             AgentCfg   `json:"opencode"`
	Antigravity          AgentCfg   `json:"antigravity"`
	Generic              GenericCfg `json:"generic"`
}

func defaultConfig() Config {
	return Config{
		IntervalSeconds: 30, IdleCheckSeconds: 60, SaveHeartbeatSeconds: 300,
		SettleSeconds: 5, ReadyTimeoutSeconds: 25, ClearGraceSeconds: 45,
		ReviveGiveUpSeconds: 600, PruneAfterSeconds: 1800, StaggerMs: 1500,
		OnUnknownSession: "picker", ExcludeAddresses: []string{},
		Claude: AgentCfg{Enabled: true,
			KeepFlags:      []string{"--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--chrome", "--ide", "--verbose"},
			KeepValueFlags: []string{"--model", "--permission-mode", "--effort", "--agent"}},
		Codex: AgentCfg{Enabled: true,
			KeepFlags:      []string{"--dangerously-bypass-approvals-and-sandbox", "--dangerously-bypass-hook-trust", "--search", "--full-auto"},
			KeepValueFlags: []string{"-m", "--model", "-s", "--sandbox", "-a", "--ask-for-approval", "-p", "--profile", "-c", "--config"}},
		Opencode: AgentCfg{Enabled: true,
			KeepFlags:      []string{"--auto", "--standalone"},
			KeepValueFlags: []string{"--server"}},
		Antigravity: AgentCfg{Enabled: true,
			KeepFlags:      []string{"--dangerously-skip-permissions", "--sandbox"},
			KeepValueFlags: []string{"--model", "--effort", "--agent", "--mode", "--add-dir", "--project"}},
		Generic: GenericCfg{Enabled: true, MinUptimeSeconds: 20,
			Allow: []string{
				`npm-cli\.js"?\s+(run(-script)?\s+)?(dev|start|serve|watch|preview|storybook)\b`,
				`\bpnpm(\.cjs|\.exe)?"?\s+(run\s+)?(dev|start|serve|watch)\b`,
				`\byarn(\.js|\.cjs)?"?\s+(run\s+)?(dev|start|serve|watch)\b`,
				`\bbun(\.exe)?"?\s+(run\s+)?(dev|start)\b`,
				`artisan"?\s+(serve|queue:work|queue:listen|horizon|reverb:start|schedule:work|pail)\b`,
				`\bvite(\.js|\.cmd)?"?(\s+(dev|serve|preview))?(\s+--\S+)*\s*$`,
				`\bcomposer(\.phar)?"?\s+(run(-script)?\s+)?dev\b`,
				`flutter_tools\.snapshot"?\s+run\b`,
				`\btail(\.exe)?\s+-[fF]\b`,
			},
			Deny: []string{`(?i)\b(migrate|db:seed|seed|fresh|drop|reset|rm|del|delete|remove|publish|deploy|push|install|uninstall|format|wipe|truncate)\b`},
		},
	}
}

func dataDir() string {
	if d := os.Getenv("HERDR_AO_HOME"); d != "" {
		return d
	}
	base := os.Getenv("APPDATA")
	if base == "" {
		base, _ = os.UserConfigDir()
	}
	return filepath.Join(base, "herdr-always-open")
}

// loadConfig overlays config.json on the defaults; keys you leave out keep their default.
func loadConfig() Config {
	cfg := defaultConfig()
	raw, err := os.ReadFile(filepath.Join(dataDir(), "config.json"))
	if err != nil {
		return cfg
	}
	raw = bytes.TrimPrefix(raw, []byte("\xef\xbb\xbf"))
	if len(bytes.TrimSpace(raw)) == 0 {
		return cfg
	}
	if err := json.Unmarshal(raw, &cfg); err != nil {
		logf("WARN", "config.json is invalid, using defaults: %v", err)
		return defaultConfig()
	}
	return cfg
}

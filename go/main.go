// herdr-always-open: restart the programs of your Herdr panes after a reboot.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"
)

var logToStdout bool

func itoa(i int) string { return strconv.Itoa(i) }

func logf(level, format string, a ...any) {
	line := fmt.Sprintf("%s %-5s %s", time.Now().Format("2006-01-02 15:04:05"), level, fmt.Sprintf(format, a...))
	if logToStdout {
		fmt.Println(line)
	}
	_ = os.MkdirAll(dataDir(), 0o700)
	p := filepath.Join(dataDir(), "log.txt")
	if st, err := os.Stat(p); err == nil && st.Size() > 1<<20 {
		_ = os.Rename(p, p+".1")
	}
	if f, err := os.OpenFile(p, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600); err == nil {
		fmt.Fprintln(f, line)
		f.Close()
	}
}

func startApp(cfg Config) {
	out, _ := run("", 10*time.Second, "tasklist", "/FI", "IMAGENAME eq herdr-app.exe", "/NH")
	if strings.Contains(string(out), "herdr-app.exe") {
		return
	}
	p := cfg.HerdrAppPath
	if p == "" {
		p = filepath.Join(os.Getenv("LOCALAPPDATA"), "Programs", "herdr-app", "herdr-app.exe")
	}
	if err := exec.Command(p).Start(); err != nil {
		logf("WARN", "start_app is on but herdr-app.exe could not start: %v", err)
		return
	}
	logf("INFO", "started the Herdr app")
}

func daemon() {
	if !singleInstance() {
		logf("INFO", "another daemon is already running; exiting")
		return
	}
	logf("INFO", "daemon started (go)")
	cfg := loadConfig()
	if cfg.StartApp {
		startApp(cfg)
	}
	var (
		h        hcBackend
		en       *Engine
		state    = loadState()
		sv       saver
		corePid  int
		warned   bool
		announce bool
	)
	for {
		cfg = loadConfig()
		if en == nil {
			exe, err := findHc(cfg)
			if err != nil {
				if !warned {
					logf("WARN", "%v Will keep looking.", err)
					warned = true
				}
				time.Sleep(30 * time.Second)
				continue
			}
			h = hcBackend{exe}
			en = NewEngine(h)
		}
		// Only ask hc for the server status again once the core process is gone.
		if corePid == 0 || !alive(corePid) {
			corePid = h.CorePid()
			en.Reset()
			if corePid == 0 {
				if !announce {
					logf("INFO", "waiting for herdr-core to start")
					announce = true
				}
				time.Sleep(5 * time.Second)
				continue
			}
			announce = false
		}
		if _, err := en.Tick(state, cfg, TickOpts{}); err != nil {
			logf("WARN", "%v", err)
			corePid = 0
		}
		sv.saveIfChanged(state, cfg, time.Now().Unix())
		wait := max(3, cfg.IntervalSeconds)
		if Busy(state) {
			wait = 5 // a restart is waiting for its prompt
		}
		time.Sleep(time.Duration(wait) * time.Second)
	}
}

func status() {
	s := loadState()
	if len(s.Terminals) == 0 {
		fmt.Println("Nothing saved yet. Run: herdr-always-open once")
		return
	}
	var es []*Entry
	for _, e := range s.Terminals {
		es = append(es, e)
	}
	sort.Slice(es, func(i, j int) bool { return es[i].Address < es[j].Address })
	w := tabwriter.NewWriter(os.Stdout, 0, 4, 2, ' ', 0)
	fmt.Fprintln(w, "Pane\tFolder\tProgram\tState")
	for _, e := range es {
		prog, st := "-", "idle"
		if e.Program != nil {
			prog, st = display(e.Program), "saved"
		}
		if e.MissingSince != 0 {
			st = "missing"
		}
		if e.Pending {
			st = "restarting"
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\n", e.Address, e.Cwd, prog, st)
	}
	w.Flush()
}

func main() {
	cmd, rest := "status", os.Args[1:]
	if len(rest) > 0 {
		cmd, rest = rest[0], rest[1:]
	}
	fl := flag.NewFlagSet(cmd, flag.ExitOnError)
	dry := fl.Bool("dry-run", false, "look, change nothing")
	all := fl.Bool("all", false, "every pane")
	addr := fl.String("address", "", "pane(s), comma separated")
	_ = fl.Parse(rest)
	var only []string
	if *addr != "" {
		only = strings.Split(*addr, ",")
	}

	switch cmd {
	case "run":
		daemon()
	case "status":
		status()
	case "config":
		j, _ := json.MarshalIndent(loadConfig(), "", "  ")
		fmt.Printf("data folder: %s\n%s\n", dataDir(), j)
	case "once", "revive":
		if cmd == "revive" && !*all && len(only) == 0 {
			fatal("give -address t1,t2 or -all")
		}
		logToStdout = true
		cfg := loadConfig()
		exe, err := findHc(cfg)
		if err != nil {
			fatal(err.Error())
		}
		h := hcBackend{exe}
		if h.CorePid() == 0 {
			fatal("herdr-core is not running")
		}
		s := loadState()
		// A dry run works on the loaded copy and never saves it.
		if _, err := NewEngine(h).Tick(s, cfg, TickOpts{DryRun: *dry, Force: cmd == "revive", Only: only}); err != nil {
			fatal(err.Error())
		}
		if !*dry {
			if err := saveState(s); err != nil {
				fatal(err.Error())
			}
			status()
			return
		}
		for k, e := range s.Terminals {
			if e.Program != nil {
				fmt.Printf("%s -> %s\n", k, display(e.Program))
			}
		}
	case "forget":
		if len(only) == 0 {
			fatal("give -address t1")
		}
		s := loadState()
		for _, e := range s.Terminals {
			for _, a := range only {
				if e.Address == a {
					e.Program, e.Pending = nil, false
				}
			}
		}
		if err := saveState(s); err != nil {
			fatal(err.Error())
		}
		fmt.Println("Note: a running daemon keeps its own copy. Quit the program in that pane to make it forget.")
	default:
		fatal("usage: herdr-always-open run|once|status|revive|forget|config [-dry-run] [-all] [-address t1,t2]")
	}
}

func fatal(msg string) {
	fmt.Fprintln(os.Stderr, msg)
	os.Exit(1)
}

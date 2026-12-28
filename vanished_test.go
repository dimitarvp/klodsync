package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The tests in this file run the whole program: the test binary started again
// with KLODSYNC_TEST_MAIN set is klodsync itself.
func TestMain(m *testing.M) {
	if os.Getenv("KLODSYNC_TEST_MAIN") != "" {
		main()
		return
	}
	os.Exit(m.Run())
}

const (
	sidA = "aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa"
	sidB = "bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb"
	sidC = "cccccccc-3333-4333-8333-cccccccccccc"

	early = "2026-08-01T10:00:00.000Z"
	later = "2026-08-02T10:00:00.000Z"
)

// machines is one test's pair: the ~/.claude of this machine and the hub's.
type machines struct {
	t         *testing.T
	here, hub string
	hubHome   string
}

func newMachines(t *testing.T) *machines {
	dir := t.TempDir()
	m := &machines{t: t, here: filepath.Join(dir, "here"), hub: filepath.Join(dir, "hub"), hubHome: "/home/me"}
	for _, root := range []string{m.here, m.hub} {
		if err := os.MkdirAll(filepath.Join(root, "projects"), 0o750); err != nil {
			t.Fatal(err)
		}
	}
	return m
}

func (m *machines) write(path, content string) {
	m.t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
		m.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		m.t.Fatal(err)
	}
}

func (m *machines) remove(path string) {
	m.t.Helper()
	if err := os.Remove(path); err != nil {
		m.t.Fatal(err)
	}
}

// has checks a file's content; "" means that the file must not exist.
func (m *machines) has(path, want string) {
	m.t.Helper()
	got, err := os.ReadFile(path)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		m.t.Fatal(err)
	}
	if string(got) != want {
		m.t.Errorf("%s holds %q, want %q", path, got, want)
	}
}

// transcript is a session file whose last activity is at ts.
func transcript(ts string) string {
	return `{"type":"user","timestamp":"` + ts + `"}` + "\n"
}

// loss makes source files or folders vanish at one rsync call: the call whose
// arguments contain during. With code 0 they are gone before rsync builds its
// list, and the real rsync decides what that means. With another code they
// vanish after the list: rsync ends with that code and, unless unnamed, prints
// its line for each.
type loss struct {
	during  string
	files   []string
	code    int
	unnamed bool
}

// moments are the two times at which a listed file can vanish.
var moments = []struct {
	name string
	code int
}{
	{"gone before rsync's list", 0},
	{"gone after rsync's list", 24},
}

// klodsync runs the program with a stand-in rsync that plays the losses and
// leaves every other file and call to the real one. It returns the exit code
// and everything printed.
func (m *machines) klodsync(verb []string, losses ...loss) (code int, printed string) {
	m.t.Helper()
	realRsync, err := exec.LookPath("rsync")
	if err != nil {
		m.t.Fatal(err)
	}
	var script strings.Builder
	script.WriteString("#!/bin/sh\ncode=0\n")
	for _, l := range losses {
		fmt.Fprintf(&script, "case \"$*\" in *%s*)\n", shellQuote(l.during))
		for _, f := range l.files {
			fmt.Fprintf(&script, "if [ -e %[1]s ]; then\n\trm -r %[1]s\n\tcode=%[2]d\n", shellQuote(f), l.code)
			if l.code != 0 && !l.unnamed {
				fmt.Fprintf(&script, "\techo %s >&2\n", shellQuote(`file has vanished: "`+f+`"`))
			}
			script.WriteString("fi\n")
		}
		script.WriteString(";;\nesac\n")
	}
	fmt.Fprintf(&script, "[ $code = 0 ] && exec %[1]s \"$@\"\n%[1]s --ignore-missing-args \"$@\" || exit\nexit $code\n", shellQuote(realRsync))

	bin := m.t.TempDir()
	if err := os.WriteFile(filepath.Join(bin, "rsync"), []byte(script.String()), 0o700); err != nil { //nolint:gosec // a program must be executable
		m.t.Fatal(err)
	}
	cmd := exec.Command(os.Args[0], append(verb, "--hub", m.hub)...)
	cmd.Env = append(os.Environ(),
		"KLODSYNC_TEST_MAIN=1",
		"PATH="+bin+string(os.PathListSeparator)+os.Getenv("PATH"),
		"CLAUDE_SYNC_LOCAL_CLAUDE="+m.here,
		"CLAUDE_SYNC_LOCAL_JSON="+m.here+".json",
		"CLAUDE_SYNC_LOCAL_HOME=/home/me",
		"CLAUDE_SYNC_HUB_HOME="+m.hubHome,
	)
	out, err := cmd.CombinedOutput()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		m.t.Fatal(err)
	}
	return cmd.ProcessState.ExitCode(), string(out)
}

// run is a real run that must end with 0.
func (m *machines) run(losses ...loss) string {
	m.t.Helper()
	code, out := m.klodsync([]string{"run"}, losses...)
	if code != 0 {
		m.t.Fatalf("exit %d, want 0; output:\n%s", code, out)
	}
	return out
}

// vanishedLines are the lines in which klodsync itself reports vanished files.
func vanishedLines(out string) []string {
	var lines []string
	for _, line := range strings.Split(out, "\n") {
		if strings.HasPrefix(line, "  vanished: ") {
			lines = append(lines, line)
		}
	}
	return lines
}

func wantLine(t *testing.T, out, line string) {
	t.Helper()
	if !strings.Contains("\n"+out, "\n"+line+"\n") {
		t.Errorf("no line %q in the output:\n%s", line, out)
	}
}

// A small file of a live session goes away on the hub between rsync's file
// list and its transfer.
func TestRunEndsWellWhenASourceFileVanishes(t *testing.T) {
	m := newMachines(t)
	m.write(m.hub+"/projects/-home-me-p/"+sidA+".jsonl", transcript(early))
	starter := m.hub + "/session-env/" + sidA + "/starter"
	m.write(starter, "x")
	m.write(m.hub+"/session-env/"+sidA+"/kept", "k")
	m.write(m.hub+"/skills/s/SKILL.md", "s")

	out := m.run(loss{during: "/pull.list", files: []string{starter}, code: 24})

	m.has(m.here+"/projects/-home-me-p/"+sidA+".jsonl", transcript(early))
	m.has(m.here+"/session-env/"+sidA+"/kept", "k")
	m.has(m.here+"/session-env/"+sidA+"/starter", "")
	m.has(m.here+"/skills/s/SKILL.md", "s") // the steps after the transfer ran
	wantLine(t, out, `  vanished: 1 source file(s) went away before their transfer: `+starter)
	wantLine(t, m.run(), "plan: 0↑ 0↓ 0✗hub 0✗local")
}

func TestRunReportsAllVanishedFilesInOneLine(t *testing.T) {
	m := newMachines(t)
	env := m.hub + "/session-env/" + sidA + "/"
	m.write(m.hub+"/projects/-home-me-p/"+sidA+".jsonl", transcript(early))
	gone := []string{env + "f0", env + "f1", env + "f2", env + "f3"}
	for _, f := range gone {
		m.write(f, "x")
	}
	skill := m.hub + "/skills/s/SKILL.md"
	m.write(skill, "s")
	m.write(m.hub+"/skills/s/other.md", "o")

	out := m.run(
		loss{during: "/pull.list", files: gone, code: 24},
		loss{during: "/hub/skills/", files: []string{skill}, code: 24},
	)

	m.has(m.here+"/skills/s/other.md", "o")
	want := "  vanished: 5 source file(s) went away before their transfer: " + strings.Join(gone[:3], ", ") + ", … and 2 more"
	if got := vanishedLines(out); len(got) != 1 || got[0] != want {
		t.Errorf("got %q\nwant one line %q", got, want)
	}
}

// What a run records about a vanished file shows in what the next run does
// with the copies that are left. The newer side's copy is the one that
// vanishes.
func TestNextRunAfterAVanishedFilePlansFromBothSides(t *testing.T) {
	cases := []struct {
		name      string
		here, hub string // each side's last activity before the run, "" for no file
		restored  bool   // the vanished file is back before the next run
		nextPlan  string
		after     string // what both sides hold after the next run
	}{
		{"new on the hub and back: pulled, not deleted on the hub", "", early, true, "plan: 0↑ 1↓ 0✗hub 0✗local", early},
		{"new here and back: pushed, not deleted here", early, "", true, "plan: 1↑ 0↓ 0✗hub 0✗local", early},
		{"an older copy here, never synced: goes to the hub", early, later, false, "plan: 1↑ 0↓ 0✗hub 0✗local", early},
		{"an older copy on the hub, never synced: comes here", later, early, false, "plan: 0↑ 1↓ 0✗hub 0✗local", early},
		{"both copies agreed before, the hub's advanced: deleted here too", "synced", later, false, "plan: 0↑ 0↓ 0✗hub 1✗local", ""},
		{"both copies agreed before, the one here advanced: deleted on the hub too", later, "synced", false, "plan: 0↑ 0↓ 1✗hub 0✗local", ""},
	}
	folders := []struct{ name, hubHome, onHub string }{
		{"one folder name", "/home/me", "-home-me-p"},
		{"two folder names", "/Users/me", "-Users-me-p"},
	}
	for _, moment := range moments {
		for _, folder := range folders {
			for _, c := range cases {
				t.Run(moment.name+"/"+folder.name+"/"+c.name, func(t *testing.T) {
					t.Parallel()
					m := newMachines(t)
					m.hubHome = folder.hubHome
					here := m.here + "/projects/-home-me-p/" + sidA + ".jsonl"
					hub := m.hub + "/projects/" + folder.onHub + "/" + sidA + ".jsonl"
					if c.here == "synced" || c.hub == "synced" {
						m.write(here, transcript(early))
						m.write(hub, transcript(early))
						m.run()
					}
					for path, ts := range map[string]string{here: c.here, hub: c.hub} {
						if ts == early || ts == later {
							m.write(path, transcript(ts))
						}
					}
					gone, ts := hub, c.hub
					if c.here == later || c.hub == "" {
						gone, ts = here, c.here
					}

					out := m.run(loss{during: ".list", files: []string{gone}, code: moment.code})
					want := "  vanished: 1 source file(s) went away before their transfer: " + gone
					if got := vanishedLines(out); len(got) != 1 || got[0] != want {
						t.Errorf("got %q\nwant one line %q", got, want)
					}

					if c.restored {
						m.write(gone, transcript(ts))
					}
					wantLine(t, m.run(), c.nextPlan)
					after := ""
					if c.after != "" {
						after = transcript(c.after)
					}
					m.has(here, after)
					m.has(hub, after)
				})
			}
		}
	}
}

// A listed session folder can be gone as a whole; the run goes on without it.
func TestRunEndsWellWhenAListedSessionFolderIsGone(t *testing.T) {
	for _, direction := range []string{"pull", "push"} {
		t.Run(direction, func(t *testing.T) {
			m := newMachines(t)
			from, to := m.hub, m.here
			if direction == "push" {
				from, to = to, from
			}
			m.write(from+"/projects/-home-me-p/"+sidA+".jsonl", transcript(early))
			m.write(from+"/session-env/"+sidA+"/starter", "x")
			m.write(from+"/tasks/"+sidA+"/t.json", "t")

			out := m.run(loss{during: "/" + direction + ".list", files: []string{from + "/session-env/" + sidA}})

			m.has(to+"/projects/-home-me-p/"+sidA+".jsonl", transcript(early))
			m.has(to+"/tasks/"+sidA+"/t.json", "t")
			wantLine(t, out, "  vanished: 1 source file(s) went away before their transfer: "+from+"/session-env/"+sidA)
			wantLine(t, m.run(), "plan: 0↑ 0↓ 0✗hub 0✗local")
		})
	}
}

// The files that did arrive beside a vanished one are recorded: deleting them
// on one side deletes them on the other, as after any good run.
func TestFilesTransferredBesideAVanishedOneAreRecorded(t *testing.T) {
	for _, moment := range moments {
		t.Run(moment.name, func(t *testing.T) {
			m := newMachines(t)
			file := func(root, sid string) string { return root + "/projects/-home-me-p/" + sid + ".jsonl" }
			m.write(file(m.hub, sidA), transcript(early))
			m.write(file(m.hub, sidB), transcript(early))
			m.write(file(m.here, sidC), transcript(early))
			m.run(loss{during: "/pull.list", files: []string{file(m.hub, sidA)}, code: moment.code})
			m.has(file(m.here, sidB), transcript(early))
			m.has(file(m.hub, sidC), transcript(early))

			m.remove(file(m.here, sidB))
			m.remove(file(m.hub, sidC))
			wantLine(t, m.run(), "plan: 0↑ 0↓ 1✗hub 1✗local")
			m.has(file(m.hub, sidB), "")
			m.has(file(m.here, sidC), "")
		})
	}
}

func TestRunThatLosesNothingReportsNoVanishedFile(t *testing.T) {
	m := newMachines(t)
	m.write(m.hub+"/projects/-home-me-p/"+sidA+".jsonl", transcript(early))
	m.write(m.hub+"/session-env/"+sidA+"/starter", "x")
	m.write(m.here+"/projects/-home-me-p/"+sidB+".jsonl", transcript(early))
	m.write(m.here+"/tasks/"+sidB+"/t.json", "t")
	if got := vanishedLines(m.run()); len(got) != 0 {
		t.Errorf("got %q", got)
	}
}

// A missing file does not hide a real failure beside it: a folder with content
// stands where the other file must go, and rsync ends with its own code 23.
func TestRunFailsOnARealErrorBesideAMissingFile(t *testing.T) {
	m := newMachines(t)
	project := "/projects/-home-me-p/"
	m.write(m.hub+project+sidA+".jsonl", transcript(early))
	m.write(m.hub+project+sidB+".jsonl", transcript(early))
	m.write(m.here+project+sidB+".jsonl/held.lock", "x")
	m.failsWithoutARecord(loss{during: "/pull.list", files: []string{m.hub + project + sidA + ".jsonl"}})
}

func TestDryRunEndsWellWhenASharedFileVanishes(t *testing.T) {
	m := newMachines(t)
	skill := m.hub + "/skills/s/SKILL.md"
	m.write(skill, "s")
	m.write(m.hub+"/skills/s/other.md", "o")
	code, out := m.klodsync([]string{"run", "--dry-run"}, loss{during: "/hub/skills/", files: []string{skill}, code: 24})
	if code != 0 {
		t.Fatalf("exit %d, want 0; output:\n%s", code, out)
	}
	wantLine(t, out, "  skills: ↓1 ↑0")
	wantLine(t, out, "  vanished: 1 source file(s) went away before their transfer: "+skill)
}

// rsync ends with 23 when files vanished and something else failed too.
func TestRunFailsOnEveryOtherRsyncCode(t *testing.T) {
	for _, during := range []string{"/pull.list", "/hub/skills/"} {
		for _, code := range []int{23, 12} {
			t.Run(fmt.Sprintf("%s code %d", during, code), func(t *testing.T) {
				m := newMachines(t)
				m.write(m.hub+"/projects/-home-me-p/"+sidA+".jsonl", transcript(early))
				starter, skill := m.hub+"/session-env/"+sidA+"/starter", m.hub+"/skills/s/SKILL.md"
				m.write(starter, "x")
				m.write(skill, "s")
				m.failsWithoutARecord(loss{during: during, files: []string{starter, skill}, code: code})
			})
		}
	}
}

// Without rsync's line klodsync cannot say what is missing: a failure.
func TestRunFailsWhenRsyncNamesNoVanishedFile(t *testing.T) {
	m := newMachines(t)
	file := m.hub + "/projects/-home-me-p/" + sidA + ".jsonl"
	m.write(file, transcript(early))
	m.failsWithoutARecord(loss{during: "/pull.list", files: []string{file}, code: 24, unnamed: true})
}

func (m *machines) failsWithoutARecord(l loss) {
	m.t.Helper()
	code, out := m.klodsync([]string{"run"}, l)
	if code != 1 {
		m.t.Errorf("exit %d, want 1; output:\n%s", code, out)
	}
	if records, _ := filepath.Glob(m.here + "/.claude-sync/base.*"); len(records) != 0 {
		m.t.Errorf("a failed run wrote %q", records)
	}
	if got := vanishedLines(out); len(got) != 0 {
		m.t.Errorf("a failed run reported %q", got)
	}
}

// A single named file that vanishes is a failure for its caller: the step
// does not report the file as synced, nor as a vanished one that is fine.
func TestVanishedSingleFileIsNotReportedAsSynced(t *testing.T) {
	const synced = "  CLAUDE.md: ← hub (missing here)"
	m := newMachines(t)
	m.write(m.hub+"/CLAUDE.md", "c")
	out := m.run(loss{during: "/hub/CLAUDE.md", files: []string{m.hub + "/CLAUDE.md"}, code: 24})
	if strings.Contains(out, synced) || len(vanishedLines(out)) != 0 {
		t.Errorf("a vanished single file was taken as done:\n%s", out)
	}
	m.has(m.here+"/CLAUDE.md", "")

	m.write(m.hub+"/CLAUDE.md", "c")
	wantLine(t, m.run(), synced)
	m.has(m.here+"/CLAUDE.md", "c")
}

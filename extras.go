package main

import (
	"bytes"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

var sharedDirs = []string{"hooks", "skills", "agents", "plugins"}

// buckets syncs the shared folders and returns what it sends to the hub, one
// item per folder that sends anything. A dry run creates no folder on either
// side and reads a missing one as empty.
func buckets(cfg *config) ([]string, error) {
	hubHas := map[string]bool{}
	if cfg.Dry {
		out, err := hubScript(cfg, `for d in `+strings.Join(sharedDirs, " ")+`; do [ -d "$HUBROOT/$d" ] && echo "$d"; done; exit 0`)
		if err != nil {
			return nil, err
		}
		for _, dir := range strings.Fields(out) {
			hubHas[dir] = true
		}
	} else {
		mkdir := "mkdir -p"
		for _, dir := range sharedDirs {
			mkdir += ` "$HUBROOT/` + dir + `"`
		}
		if _, err := hubScript(cfg, mkdir); err != nil {
			return nil, err
		}
	}
	base := []string{"--exclude=*.bak*", "--exclude=.DS_Store", "--exclude=statusline.sh"}
	// .trash/ is where Claude Code moves the old version of a replaced plugin
	pluginEx := []string{"--exclude=installed_plugins.json", "--exclude=known_marketplaces.json", "--exclude=.trash/"}
	hubWrites := make([]string, 0, len(sharedDirs))
	for _, bucket := range sharedDirs {
		src := filepath.Join(cfg.LRoot, bucket)
		hubDir := hubArg(cfg) + "/" + bucket
		ex := append([]string{}, base...)
		if bucket == "plugins" {
			ex = append(ex, pluginEx...)
		}
		rsyncArgs := func(from, to string) []string {
			args := make([]string, 0, 6+len(ex)+2+2)
			args = append(args, "-au", "-r", "--no-perms", "-E")
			if cfg.Dry {
				args = append(args, "-n", "-i")
			}
			args = append(args, ex...)
			args = append(args, rsyncE(cfg)...)
			return append(args, from+"/", to+"/")
		}
		if cfg.Dry {
			wouldTransfer := func(from, to string) ([]itemizedFile, error) {
				cmd := exec.Command("rsync", rsyncArgs(from, to)...)
				cmd.Stderr = os.Stderr
				out, err := cmd.Output()
				if err != nil {
					return nil, fmt.Errorf("bucket %s: %w", bucket, err)
				}
				return itemizedFiles(string(out)), nil
			}
			var down, up []itemizedFile
			var err error
			if hubHas[bucket] {
				if down, err = wouldTransfer(hubDir, src); err != nil {
					return nil, err
				}
			}
			if _, statErr := os.Stat(src); statErr == nil {
				if up, err = wouldTransfer(src, hubDir); err != nil {
					return nil, err
				}
			}
			lines, hubWrite := bucketPreview(bucket, down, up)
			for _, line := range lines {
				fmt.Println("  " + line)
			}
			if hubWrite != "" {
				hubWrites = append(hubWrites, hubWrite)
			}
			continue
		}
		if err := os.MkdirAll(src, 0o750); err != nil {
			return nil, err
		}
		// newest-per-file, both ways, never delete
		for _, dir := range [][2]string{{hubDir, src}, {src, hubDir}} {
			if err := runCmd("rsync", rsyncArgs(dir[0], dir[1])...); err != nil {
				return nil, fmt.Errorf("bucket %s: %w", bucket, err)
			}
		}
	}
	return hubWrites, nil
}

// itemizedFile is one regular file in rsync's --itemize-changes listing: its
// path under the transfer root, and whether the receiver lacks it.
type itemizedFile struct {
	Path          string
	NewOnReceiver bool
}

// itemizedFiles keeps the regular files a listing transfers, ">f" received and
// "<f" sent; directories, symlinks, attribute-only lines and rsync's own
// messages are left out.
func itemizedFiles(listing string) []itemizedFile {
	var files []itemizedFile
	for _, line := range strings.Split(listing, "\n") {
		code, path, ok := strings.Cut(line, " ")
		if !ok || len(code) < 3 || (code[0] != '<' && code[0] != '>') || code[1] != 'f' {
			continue
		}
		files = append(files, itemizedFile{Path: path, NewOnReceiver: strings.Trim(code[2:], "+") == ""})
	}
	return files
}

// bucketPreview words one shared folder's preview from the dry listings of
// its two steps, hub to here first and here to hub second. The second step of
// a real run finds every file the first one brought already in place, so a
// file both listings name counts as coming down only. It returns the lines to
// print and the folder's item for the hub's list, "" when it sends nothing.
func bucketPreview(bucket string, down, up []itemizedFile) (lines []string, hubWrite string) {
	comesDown := make(map[string]bool, len(down))
	for _, f := range down {
		comesDown[f.Path] = true
	}
	goesUp := 0
	var replacedOnHub []string
	for _, f := range up {
		if comesDown[f.Path] {
			continue
		}
		goesUp++
		if !f.NewOnReceiver {
			replacedOnHub = append(replacedOnHub, f.Path)
		}
	}
	if len(down) == 0 && goesUp == 0 {
		return []string{bucket + ": nothing to do"}, ""
	}
	countsLine := fmt.Sprintf("%s: ↓%d ↑%d", bucket, len(down), goesUp)
	if goesUp == 0 {
		return []string{countsLine}, ""
	}
	lines = []string{fmt.Sprintf("%s (%d of them replace a file on the hub)", countsLine, len(replacedOnHub))}
	const namesShown = 10
	for i, path := range replacedOnHub {
		if i == namesShown {
			lines = append(lines, fmt.Sprintf("    … and %d more", len(replacedOnHub)-namesShown))
			break
		}
		lines = append(lines, "    "+path)
	}
	return lines, fmt.Sprintf("%s ↑%d (%d replace a file there)", bucket, goesUp, len(replacedOnHub))
}

func localCksum(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return "missing"
	}
	defer func() { _ = f.Close() }()
	cmd := exec.Command("cksum")
	cmd.Stdin = f
	out, err := cmd.Output()
	if err != nil {
		return "missing"
	}
	fields := strings.Fields(string(out))
	if len(fields) < 2 {
		return "missing"
	}
	return fields[0] + ":" + fields[1]
}

// syncFile: single files, newest mtime wins, only when content differs; on a
// machine's first sync with the hub (firstSync) the hub's copy wins. Failures
// are reported but never abort the run (matches `|| true`). It returns rel
// when the file goes to the hub, else "".
func syncFile(cfg *config, rel string, firstSync bool) string {
	lf := filepath.Join(cfg.LRoot, rel)
	lsum := localCksum(lf)
	hline, err := hubScript(cfg, `
f="$HUBROOT/`+rel+`"
if [ -f "$f" ]; then
	printf "%s " "$(cksum < "$f" | awk "{print \$1\":\"\$2}")"
	stat -c %Y "$f" 2>/dev/null || stat -f %m "$f"
else echo "missing 0"; fi`)
	if err != nil {
		fmt.Fprintf(os.Stderr, "  %s: hub probe failed, skipped (%v)\n", rel, err)
		return ""
	}
	fields := strings.Fields(hline)
	if len(fields) < 2 {
		return ""
	}
	hsum, hmtS := fields[0], fields[len(fields)-1]
	report := func(dir string) { fmt.Printf("  %s: %s\n", rel, dir) }
	if lsum == hsum {
		if cfg.Dry {
			state := "same on both"
			if lsum == "missing" {
				state = "missing on both"
			}
			report(state)
		}
		return ""
	}
	pull, dir := false, ""
	switch {
	case lsum == "missing":
		pull, dir = true, "← hub (missing here)"
	case hsum == "missing":
		dir = "→ hub (missing there)"
	case firstSync:
		pull, dir = true, "← hub (first sync: the hub's wins)"
	default:
		st, err := os.Stat(lf)
		if err != nil {
			return ""
		}
		var hmt int64
		hmt, _ = strconv.ParseInt(strings.TrimSpace(hmtS), 10, 64) // unparsable hub mtime = 0: hub counts as older, we push (safe)
		if st.ModTime().Unix() >= hmt {
			dir = "→ hub (newer here)"
		} else {
			pull, dir = true, "← hub (newer there)"
		}
	}
	switch {
	case cfg.Dry:
		report(dir)
	case pull:
		if rsyncOne(cfg, hubArg(cfg)+"/"+rel, lf) == nil {
			report(dir)
		}
	default:
		if rsyncOne(cfg, lf, hubArg(cfg)+"/"+rel) == nil {
			report(dir)
		}
	}
	if pull {
		return ""
	}
	return rel
}

const walkRewrite = `walk(if type == "string" and startswith($from) then $to + ltrimstr($from) else . end)`

func jqTo(out *bytes.Buffer, stdin []byte, args ...string) error {
	cmd := exec.Command("jq", args...)
	if stdin != nil {
		cmd.Stdin = bytes.NewReader(stdin)
	}
	cmd.Stdout = out
	var errb bytes.Buffer
	cmd.Stderr = &errb
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("jq: %w: %s", err, strings.TrimSpace(errb.String()))
	}
	return nil
}

// pluginMetaSync compares plugin metadata AFTER normalizing $HOME prefixes
// (each side keeps its own path format), newest mtime wins, receiver rewritten;
// on a machine's first sync with the hub (firstSync) the hub's copy wins. It
// returns rel when the file goes to the hub, else "".
func pluginMetaSync(cfg *config, rel string, firstSync bool) string {
	lf := filepath.Join(cfg.LRoot, rel)
	hubRaw, err := hubScript(cfg, `cat "$HUBROOT/`+rel+`" 2>/dev/null || true`)
	if err != nil {
		return ""
	}
	var hubNorm bytes.Buffer
	if strings.TrimSpace(hubRaw) != "" && cfg.HHome != cfg.LHome {
		if jqTo(&hubNorm, []byte(hubRaw), "--arg", "from", cfg.HHome, "--arg", "to", cfg.LHome, walkRewrite) != nil {
			hubNorm.Reset()
			hubNorm.WriteString(hubRaw)
		}
	} else {
		hubNorm.WriteString(hubRaw)
	}
	lData, lErr := os.ReadFile(lf)
	hubMissing := strings.TrimSpace(hubNorm.String()) == ""
	report := func(dir string) { fmt.Printf("  %s: %s\n", rel, dir) }
	if lErr != nil && hubMissing {
		if cfg.Dry {
			report("missing on both")
		}
		return ""
	}
	// canonical-JSON equality (jq round-trips reformat; raw bytes always differ)
	if lErr == nil && !hubMissing {
		var lc, hc bytes.Buffer
		if jqTo(&lc, lData, "-S", ".") == nil && jqTo(&hc, hubNorm.Bytes(), "-S", ".") == nil && bytes.Equal(lc.Bytes(), hc.Bytes()) {
			if cfg.Dry {
				report("same on both")
			}
			return ""
		}
	}
	hubRewrite := func() {
		if cfg.HHome == cfg.LHome {
			return
		}
		_, _ = hubScript(cfg, `
f="$HUBROOT/`+rel+`"
[ -f "$f" ] || exit 0
tmp="$(mktemp)"
jq --arg from "`+cfg.LHome+`" --arg to "`+cfg.HHome+`" \
  "walk(if type == \"string\" and startswith(\$from) then \$to + ltrimstr(\$from) else . end)" \
  "$f" > "$tmp" && [ -s "$tmp" ] && mv "$tmp" "$f" || rm -f "$tmp"`)
	}
	pull, dir := false, ""
	switch {
	case lErr != nil:
		pull, dir = true, "← hub (missing here)"
	case hubMissing:
		dir = "→ hub (missing there)"
	case firstSync:
		pull, dir = true, "← hub (first sync: the hub's wins)"
	default:
		st, err := os.Stat(lf)
		if err != nil {
			return ""
		}
		hmtS, err := hubScript(cfg, `f="$HUBROOT/`+rel+`"; stat -c %Y "$f" 2>/dev/null || stat -f %m "$f"`)
		if err != nil {
			return ""
		}
		var hmt int64
		hmt, _ = strconv.ParseInt(strings.TrimSpace(hmtS), 10, 64) // unparsable hub mtime = 0: hub counts as older, we push (safe)
		if st.ModTime().Unix() >= hmt {
			dir = "→ hub (newer here)"
		} else {
			pull, dir = true, "← hub (newer there)"
		}
	}
	switch {
	case cfg.Dry:
		report(dir)
	case pull:
		if os.MkdirAll(filepath.Dir(lf), 0o750) == nil && os.WriteFile(lf, hubNorm.Bytes(), 0o600) == nil {
			report(dir)
		}
	default:
		if rsyncOne(cfg, lf, hubArg(cfg)+"/"+rel) == nil {
			hubRewrite()
			report(dir)
		}
	}
	if pull {
		return ""
	}
	return rel
}

// historyKey is what makes two prompt-history entries one entry.
const historyKey = "[.timestamp, .display, .project]"

// historyUnion merges the prompt history as a union and writes it only to a
// side that lacks an entry the other holds. It returns what it adds to the
// hub's file ("history.jsonl +N"), "" for nothing.
func historyUnion(cfg *config) (string, error) {
	histL := filepath.Join(cfg.LRoot, "history.jsonl")
	hubRaw, err := hubScript(cfg, `cat "$HUBROOT/history.jsonl" 2>/dev/null || true`)
	if err != nil {
		return "", err
	}
	if !cfg.Dry {
		if _, err := os.Stat(histL); err != nil {
			if err := os.WriteFile(histL, nil, 0o600); err != nil {
				return "", err
			}
		}
	}
	report := func(state string) { fmt.Printf("  history.jsonl: %s\n", state) }
	lData, _ := os.ReadFile(histL)
	if bytes.Equal(lData, []byte(hubRaw)) {
		if cfg.Dry {
			report("same on both")
		}
		return "", nil
	}
	localFile := filepath.Join(cfg.Work, "local.history.jsonl")
	if err := os.WriteFile(localFile, lData, 0o600); err != nil {
		return "", err
	}
	hubFile := filepath.Join(cfg.Work, "hub.history.jsonl")
	if err := os.WriteFile(hubFile, []byte(hubRaw), 0o600); err != nil {
		return "", err
	}
	// entries by key: how many only this side holds, how many only the hub
	var countsOut bytes.Buffer
	var onlyHere, onlyHub int
	err = jqTo(&countsOut, nil, "-n", "-r", "--slurpfile", "here", localFile, "--slurpfile", "hub", hubFile,
		`[($here[] | {k: `+historyKey+`, s: "here"}), ($hub[] | {k: `+historyKey+`, s: "hub"})]
		| group_by(.k) | map([.[].s] | unique)
		| "\(map(select(. == ["here"])) | length) \(map(select(. == ["hub"])) | length)"`)
	if err == nil {
		_, err = fmt.Sscan(countsOut.String(), &onlyHere, &onlyHub)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "  history.jsonl: merge failed, left both sides untouched")
		return "", nil
	}
	hubWrite := ""
	if onlyHere > 0 {
		hubWrite = fmt.Sprintf("history.jsonl +%d", onlyHere)
	}
	if cfg.Dry {
		if onlyHere == 0 && onlyHub == 0 {
			report("same on both")
		} else {
			report(fmt.Sprintf("%d entries only here, %d only on the hub", onlyHere, onlyHub))
		}
		return hubWrite, nil
	}
	if onlyHere == 0 && onlyHub == 0 {
		return "", nil
	}
	var merged bytes.Buffer
	err = jqTo(&merged, nil, "-c", "-s",
		"unique_by("+historyKey+") | sort_by(.timestamp) | .[]", localFile, hubFile)
	if err != nil || merged.Len() == 0 {
		fmt.Fprintln(os.Stderr, "  history.jsonl: merge failed, left both sides untouched")
		return "", nil
	}
	if onlyHub > 0 {
		if err := os.WriteFile(histL, merged.Bytes(), 0o600); err != nil {
			return "", err
		}
	}
	if onlyHere > 0 {
		if cfg.Remote {
			mergedFile := filepath.Join(cfg.Work, "history.merged")
			if err := os.WriteFile(mergedFile, merged.Bytes(), 0o600); err != nil {
				return "", err
			}
			if err := rsyncOne(cfg, mergedFile, hubArg(cfg)+"/history.jsonl"); err != nil {
				return "", err
			}
		} else if err := os.WriteFile(filepath.Join(cfg.HRoot, "history.jsonl"), merged.Bytes(), 0o600); err != nil {
			return "", err
		}
	}
	report(fmt.Sprintf("merged (%d entries; +%d here, +%d on the hub)", bytes.Count(merged.Bytes(), []byte("\n")), onlyHub, onlyHere))
	return hubWrite, nil
}

// ── adopt ────────────────────────────────────────────────────────

func adopt(cfg *config, target string) error {
	// target is one bare directory name under projects/; a path separator or a
	// dot-name would let a typo walk out of the tree.
	if target == "" || target == "." || target == ".." || strings.ContainsAny(target, `/\`) {
		return fmt.Errorf("adopt: target must be a bare project dir name, got %q", target)
	}
	p := filepath.Join(cfg.LRoot, "projects", target)
	if _, err := os.Lstat(p); err != nil {
		return fmt.Errorf("no such project dir: %s", p)
	}
	realPath, err := filepath.EvalSymlinks(p)
	if err != nil {
		return err
	}
	realName := filepath.Base(realPath)

	if cfg.HHome == cfg.LHome {
		fmt.Println("hub and local $HOME match — nothing to rewrite.")
	} else {
		fmt.Printf("adopting %s: rewriting \"cwd\" %s/ -> %s/ (surgical, cwd/originalPath fields only)\n",
			realName, cfg.HHome, cfg.LHome)
		n := 0
		fromCwd := []byte(`"cwd":"` + cfg.HHome + `/`)
		toCwd := []byte(`"cwd":"` + cfg.LHome + `/`)
		fromOP := []byte(`"originalPath":"` + cfg.HHome + `/`)
		toOP := []byte(`"originalPath":"` + cfg.LHome + `/`)
		// Root-scoped: every read and write stays inside the project dir even if
		// a symlink appears under it mid-walk.
		root, err := os.OpenRoot(realPath)
		if err != nil {
			return err
		}
		defer func() { _ = root.Close() }()
		err = fs.WalkDir(root.FS(), ".", func(path string, d fs.DirEntry, err error) error {
			if err != nil || d.IsDir() {
				return nil
			}
			if !strings.HasSuffix(path, ".jsonl") && !strings.HasSuffix(path, ".json") {
				return nil
			}
			info, err := d.Info()
			if err != nil {
				return nil
			}
			data, err := root.ReadFile(path)
			if err != nil {
				return nil
			}
			out := bytes.ReplaceAll(data, fromCwd, toCwd)
			out = bytes.ReplaceAll(out, fromOP, toOP)
			if !bytes.Equal(out, data) {
				if err := root.WriteFile(path, out, info.Mode()); err != nil {
					return err
				}
				n++
			}
			return nil
		})
		if err != nil {
			return err
		}
		fmt.Printf("  rewrote %d files\n", n)
	}

	if _, err := os.Stat(cfg.LJSON); err == nil && cfg.HHome != cfg.LHome {
		// The hub's entry is keyed by the hub path, whatever slug the folder
		// carries here: look it up by the project's hub-side name.
		hubName := cfg.HPrefix + canonOf(realName, cfg.LPrefix, cfg.HPrefix)
		prog := `
def m(p): p | gsub("[/.]"; "-");
(.projects // {}) as $p
| ( first($p | to_entries[] | select((.key | m(.)) == $real)) // null ) as $src
| if ($src == null) or ($src.key | startswith($hh) | not) then .
  else .projects[($lh + ($src.key | ltrimstr($hh)))] //= $src.value
  end`
		tmp := filepath.Join(cfg.Work, "adopt.json")
		err := jqFile2(cfg.LJSON, tmp, prog,
			"--arg", "hh", cfg.HHome, "--arg", "lh", cfg.LHome, "--arg", "real", hubName)
		if err == nil {
			if os.Rename(tmp, cfg.LJSON) == nil {
				fmt.Printf("  .claude.json entry cloned under %s path\n", cfg.LHome)
			}
		}
	}
	fmt.Println("adopted. --continue/--resume will now match this project here.")
	return nil
}

// jqFile2 runs `jq [opts] prog in > out`, refusing empty output.
func jqFile2(in, out, prog string, opts ...string) error {
	args := append(append([]string{}, opts...), prog, in)
	cmd := exec.Command("jq", args...)
	var buf, errb bytes.Buffer
	cmd.Stdout = &buf
	cmd.Stderr = &errb
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("jq failed: %w: %s", err, strings.TrimSpace(errb.String()))
	}
	if buf.Len() == 0 {
		return fmt.Errorf("jq produced empty output for %s", in)
	}
	return os.WriteFile(out, buf.Bytes(), 0o600)
}

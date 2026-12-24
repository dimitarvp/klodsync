#!/bin/bash
# klodsync behavior gauntlet — simulates machines A/B (Linux-like) + a hub
# with a macOS-like $HOME, all as local dirs. No ssh, no real ~/.claude.
#
# Tests the tool named in $CS. Default: build the current source and test
# that. Any other implementation of the same CLI can be tested with
# CS=/path/to/tool tests/gauntlet.sh
set -u
if [[ -z "${CS:-}" ]]; then
	REPO="$(cd "$(dirname "$0")/.." && pwd)"
	BUILDDIR="$(mktemp -d "${TMPDIR:-/tmp}/klodsync-build.XXXXXX")"
	trap 'rm -rf "$BUILDDIR"' EXIT
	(cd "$REPO" && go build -o "$BUILDDIR/klodsync" .) || {
		echo "build failed" >&2
		exit 1
	}
	CS="$BUILDDIR/klodsync"
fi
TESTROOT="$(mktemp -d "${TMPDIR:-/tmp}/cs-gauntlet.XXXXXX")"
PASS=0 FAIL=0
LHOME=/home/dimi HHOME=/Users/dimi
LPRE=-home-dimi HPRE=-Users-dimi

say() { printf '%s\n' "$*"; }
ok() {
	PASS=$((PASS + 1))
	say "  ✓ $*"
}
bad() {
	FAIL=$((FAIL + 1))
	say "  ✗ FAIL: $*"
}
check() { # check <desc> <cmd...>
	local d="$1"
	shift
	if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}
checknot() {
	local d="$1"
	shift
	if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi
}

fresh() { # fresh <name> -> sets M (machine root), CR (claude root), CJ (json)
	M="$TESTROOT/$1"
	CR="$M/claude"
	CJ="$M/claude.json"
	mkdir -p "$CR/projects"
	echo '{"oauthAccount":{"who":"'"$1"'"},"userID":"u-'"$1"'","projects":{}}' >"$CJ"
}

sess() { # sess <claude-root> <projdir> <sid> <ts1> [ts2...]  last ts = freshness
	local cr="$1" proj="$2" sid="$3"
	shift 3
	mkdir -p "$cr/projects/$proj"
	: >"$cr/projects/$proj/$sid.jsonl"
	local t
	for t in "$@"; do
		echo '{"type":"user","cwd":"'"$LHOME"'/x","timestamp":"'"$t"'"}' >>"$cr/projects/$proj/$sid.jsonl"
	done
	mkdir -p "$cr/file-history/$sid" "$cr/tasks/$sid"
	echo snap >"$cr/file-history/$sid/f1"
	echo '{"id":"1"}' >"$cr/tasks/$sid/t.json"
}

run_on() { # run_on <machine-root> <hubdir> <verb> [flags...]
	local m="$1" hub="$2" verb="$3"
	shift 3
	CLAUDE_SYNC_LOCAL_CLAUDE="$m/claude" CLAUDE_SYNC_LOCAL_JSON="$m/claude.json" \
		CLAUDE_SYNC_LOCAL_HOME="$LHOME" CLAUDE_SYNC_HUB_HOME="$HHOME" \
		"$CS" "$verb" --hub "$hub" "$@"
}

treesum() { (cd "$1" && find . -type f,l | sort | xargs -r sha256sum 2>/dev/null | sha256sum | cut -c1-16); }

# ══ T1: new-push + idempotency ═══════════════════════════════════
say "── T1 new-push lands under the hub's own slug, satellites travel, second run clean"
fresh A
HUB="$TESTROOT/hub"
mkdir -p "$HUB/projects"
echo '{"oauthAccount":{"who":"hub"},"userID":"u-hub","projects":{}}' >"$HUB.json"
sess "$CR" "$LPRE-proj1" aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa \
	2026-08-01T10:00:00.000Z 2026-08-01T11:00:00.000Z
OUT="$(run_on "$M" "$HUB" run 2>&1)"
check "transcript on hub under the hub's slug" test -f "$HUB/projects/$HPRE-proj1/aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa.jsonl"
checknot "no local-slug folder on the hub" test -e "$HUB/projects/$LPRE-proj1"
check "file-history on hub" test -f "$HUB/file-history/aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa/f1"
check "tasks on hub" test -f "$HUB/tasks/aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa/t.json"
check "verdict new-push" grep -q 'new-push' <<<"$OUT"
OUT2="$(run_on "$M" "$HUB" run 2>&1)"
check "second run clean" grep -q 'clean' <<<"$OUT2"
check "second run zero plan" grep -q 'plan: 0↑ 0↓ 0✗hub 0✗local' <<<"$OUT2"

# ══ T2: new-pull of a hub-native (foreign-prefix) project ════════
say "── T2 new-pull foreign project: real folder under the local slug + claude.json entry translated"
mkdir -p "$HUB/projects/$HPRE-proj2"
printf '%s\n' '{"type":"user","cwd":"/Users/dimi/proj2","timestamp":"2026-08-02T09:00:00.000Z"}' \
	>"$HUB/projects/$HPRE-proj2/bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb.jsonl"
jq '.projects["/Users/dimi/proj2"] = {"allowedTools":["X"],"hasTrustDialogAccepted":true,"lastSessionId":"bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb","lastCost":9.99}' \
	"$HUB.json" >"$HUB.json.t" && mv "$HUB.json.t" "$HUB.json"
OUT="$(run_on "$M" "$HUB" run 2>&1)"
check "pulled transcript under the local slug" test -f "$CR/projects/$LPRE-proj2/bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb.jsonl"
check "local-slug folder is real, not a symlink" test -d "$CR/projects/$LPRE-proj2" -a ! -L "$CR/projects/$LPRE-proj2"
checknot "no folder under the hub's slug" test -e "$CR/projects/$HPRE-proj2"
check "entry under local path" jq -e '.projects["/home/dimi/proj2"].allowedTools == ["X"]' "$CJ"
check "metrics NOT copied" jq -e '.projects["/home/dimi/proj2"] | has("lastCost") | not' "$CJ"
check "local auth untouched" jq -e '.userID == "u-A"' "$CJ"

# ══ T3: stale satellite can never clobber (the robotko scenario) ═
say "── T3 stale satellite: hub advanced, stale B syncs → pull only"
fresh B
run_on "$M" "$HUB" run >/dev/null 2>&1 # B baselines from hub (proj1+proj2)
# hub advances proj1: sid gains a line + a brand-new session appears
printf '%s\n' '{"type":"user","cwd":"/home/dimi/x","timestamp":"2026-08-10T08:00:00.000Z"}' \
	>>"$HUB/projects/$HPRE-proj1/aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa.jsonl"
printf '%s\n' '{"type":"user","cwd":"/home/dimi/x","timestamp":"2026-08-10T09:00:00.000Z"}' \
	>"$HUB/projects/$HPRE-proj1/cccccccc-3333-4333-8333-cccccccccccc.jsonl"
HUBSUM_PRE="$(treesum "$HUB")"
OUT="$(run_on "$M" "$HUB" run 2>&1)"
check "B pulled the new session" test -f "$M/claude/projects/$LPRE-proj1/cccccccc-3333-4333-8333-cccccccccccc.jsonl"
check "B's stale sid updated" grep -q '2026-08-10T08:00' "$M/claude/projects/$LPRE-proj1/aaaaaaaa-1111-4111-8111-aaaaaaaaaaaa.jsonl"
HUBSUM_POST="$(treesum "$HUB")"
check "hub untouched by stale B" test "$HUBSUM_PRE" = "$HUBSUM_POST"
checknot "no push happened" grep -qE 'plan: [1-9][0-9]*↑' <<<"$OUT"

# ══ T4: divergence → union, nothing deleted ══════════════════════
say "── T4 divergence: unique sessions both sides → union"
sess "$TESTROOT/A/claude" "$LPRE-proj1" dddddddd-4444-4444-8444-dddddddddddd 2026-08-11T10:00:00.000Z # A-only
printf '%s\n' '{"type":"user","cwd":"/home/dimi/x","timestamp":"2026-08-11T11:00:00.000Z"}' \
	>"$HUB/projects/$HPRE-proj1/eeeeeeee-5555-4555-8555-eeeeeeeeeeee.jsonl" # hub-only
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
check "union verdict announced" grep -q 'union' <<<"$OUT"
check "A got hub-only session" test -f "$TESTROOT/A/claude/projects/$LPRE-proj1/eeeeeeee-5555-4555-8555-eeeeeeeeeeee.jsonl"
check "hub got A-only session" test -f "$HUB/projects/$HPRE-proj1/dddddddd-4444-4444-8444-dddddddddddd.jsonl"
check "nothing deleted anywhere" grep -qv '✗hub:[1-9]' <<<"$OUT"

# ══ T5: deletion propagation via state, both directions ══════════
say "── T5 deletions: propagate with state; modify-beats-delete"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1 # settle: A==hub, base fresh
rm -f "$TESTROOT/A/claude/projects/$LPRE-proj1/dddddddd-4444-4444-8444-dddddddddddd.jsonl"
rm -rf "$TESTROOT/A/claude/file-history/dddddddd-4444-4444-8444-dddddddddddd" \
	"$TESTROOT/A/claude/tasks/dddddddd-4444-4444-8444-dddddddddddd"
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
check "hub transcript deleted" test ! -e "$HUB/projects/$HPRE-proj1/dddddddd-4444-4444-8444-dddddddddddd.jsonl"
check "hub file-history deleted" test ! -e "$HUB/file-history/dddddddd-4444-4444-8444-dddddddddddd"
check "delete was reported" grep -qE '✗hub:[1-9]' <<<"$OUT"
# hub-side delete propagates to A
rm -f "$HUB/projects/$HPRE-proj1/eeeeeeee-5555-4555-8555-eeeeeeeeeeee.jsonl"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "local transcript deleted" test ! -e "$TESTROOT/A/claude/projects/$LPRE-proj1/eeeeeeee-5555-4555-8555-eeeeeeeeeeee.jsonl"
# modify-beats-delete: A deletes a file the hub has since advanced
rm -f "$TESTROOT/A/claude/projects/$LPRE-proj1/cccccccc-3333-4333-8333-cccccccccccc.jsonl"
printf '%s\n' '{"type":"user","cwd":"/home/dimi/x","timestamp":"2026-08-12T09:00:00.000Z"}' \
	>>"$HUB/projects/$HPRE-proj1/cccccccc-3333-4333-8333-cccccccccccc.jsonl"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "advanced file resurrected, not deleted" grep -q '2026-08-12T09:00' \
	"$TESTROOT/A/claude/projects/$LPRE-proj1/cccccccc-3333-4333-8333-cccccccccccc.jsonl"
check "hub kept the advanced file" test -f "$HUB/projects/$HPRE-proj1/cccccccc-3333-4333-8333-cccccccccccc.jsonl"

# ══ T6: same internal ts, different bytes → stable, untouched ════
say "── T6 format-divergent but ts-equal files stay untouched"
printf '%s\n' '{"type":"user","cwd":"/home/dimi/y","timestamp":"2026-08-13T10:00:00.000Z"}' \
	>"$TESTROOT/A/claude/projects/$LPRE-proj1/ffffffff-6666-4666-8666-ffffffffffff.jsonl"
printf '%s\n' '{"type":"user","cwd":"/Users/dimi/y","timestamp":"2026-08-13T10:00:00.000Z"}' \
	>"$HUB/projects/$HPRE-proj1/ffffffff-6666-4666-8666-ffffffffffff.jsonl"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "local kept its format" grep -q '/home/dimi/y' "$TESTROOT/A/claude/projects/$LPRE-proj1/ffffffff-6666-4666-8666-ffffffffffff.jsonl"
check "hub kept its format" grep -q '/Users/dimi/y' "$HUB/projects/$HPRE-proj1/ffffffff-6666-4666-8666-ffffffffffff.jsonl"
OUT="$(run_on "$TESTROOT/A" "$HUB" status 2>&1)"
check "status stays clean" grep -q 'plan: 0↑ 0↓ 0✗hub 0✗local' <<<"$OUT"

# ══ T7: settings.json newest-wins, content-gated ═════════════════
say "── T7 settings.json: newest wins; identical content → no churn"
echo '{"hooks":{"A":1},"model":"m1"}' >"$TESTROOT/A/claude/settings.json"
echo '{"hooks":{"A":1},"model":"m2"}' >"$HUB/settings.json"
touch -d '2026-08-20 10:00' "$TESTROOT/A/claude/settings.json"
touch -d '2026-08-21 10:00' "$HUB/settings.json"
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
check "hub settings won (newer)" jq -e '.model == "m2"' "$TESTROOT/A/claude/settings.json"
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
checknot "no settings churn when identical" grep -q 'settings.json' <<<"$OUT"

# ══ T8: plugins metadata path rewrite on both sides ══════════════
say "── T8 plugins metadata: newest-wins + \$HOME rewrite per side"
mkdir -p "$TESTROOT/A/claude/plugins" "$HUB/plugins"
echo '{"plugins":{"x":[{"installPath":"/home/dimi/claude-stub/plugins/cache/x"}]}}' \
	>"$TESTROOT/A/claude/plugins/installed_plugins.json"
touch -d '2026-08-22 10:00' "$TESTROOT/A/claude/plugins/installed_plugins.json"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "hub copy rewritten to /Users" grep -q '/Users/dimi/claude-stub' "$HUB/plugins/installed_plugins.json"
check "local copy still /home" grep -q '/home/dimi/claude-stub' "$TESTROOT/A/claude/plugins/installed_plugins.json"

# ══ T9: hooks bucket newest-per-file, no delete, exclusions ══════
say "── T9 hooks bucket"
mkdir -p "$TESTROOT/A/claude/hooks" "$HUB/hooks"
echo v1 >"$TESTROOT/A/claude/hooks/h1.sh"
touch -d '2026-08-01 10:00' "$TESTROOT/A/claude/hooks/h1.sh"
echo v2 >"$HUB/hooks/h1.sh"
touch -d '2026-08-02 10:00' "$HUB/hooks/h1.sh"
echo hubonly >"$HUB/hooks/h2.sh"
echo localbak >"$TESTROOT/A/claude/hooks/h1.sh.bak-pre-x"
echo sl >"$TESTROOT/A/claude/statusline.sh"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "newer hub hook won" grep -q v2 "$TESTROOT/A/claude/hooks/h1.sh"
check "hub-only hook filled" test -f "$TESTROOT/A/claude/hooks/h2.sh"
checknot "bak not synced" test -e "$HUB/hooks/h1.sh.bak-pre-x"
checknot "statusline not synced" test -e "$HUB/statusline.sh"

# ══ T10: history union ═══════════════════════════════════════════
say "── T10 history.jsonl union"
printf '%s\n' \
	'{"display":"one","timestamp":1000,"project":"/home/dimi/p"}' \
	'{"display":"two","timestamp":2000,"project":"/home/dimi/p"}' >"$TESTROOT/A/claude/history.jsonl"
printf '%s\n' \
	'{"display":"two","timestamp":2000,"project":"/home/dimi/p"}' \
	'{"display":"three","timestamp":3000,"project":"/Users/dimi/q"}' >"$HUB/history.jsonl"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "3 unique entries local" test "$(wc -l <"$TESTROOT/A/claude/history.jsonl")" = 3
check "sides identical" cmp -s "$TESTROOT/A/claude/history.jsonl" "$HUB/history.jsonl"

# ══ T11: dry-run/status write nothing ════════════════════════════
say "── T11 status + dry-run are read-only"
sess "$TESTROOT/A/claude" "$LPRE-proj1" 99999999-7777-4777-8777-999999999999 2026-08-25T10:00:00.000Z
A_PRE="$(treesum "$TESTROOT/A")"
H_PRE="$(treesum "$HUB")"
run_on "$TESTROOT/A" "$HUB" status >/dev/null 2>&1
run_on "$TESTROOT/A" "$HUB" run --dry-run >/dev/null 2>&1
check "local unchanged" test "$A_PRE" = "$(treesum "$TESTROOT/A")"
check "hub unchanged" test "$H_PRE" = "$(treesum "$HUB")"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1 # settle for later tests

# ══ T12: cross-name project (different real dir names per side) ══
say "── T12 cross-name: same project, -home dir here, -Users dir there"
mkdir -p "$TESTROOT/A/claude/projects/$LPRE-cross" "$HUB/projects/$HPRE-cross"
printf '%s\n' '{"type":"user","cwd":"/home/dimi/cross","timestamp":"2026-08-26T10:00:00.000Z"}' \
	>"$TESTROOT/A/claude/projects/$LPRE-cross/11111111-8888-4888-8888-111111111111.jsonl"
printf '%s\n' '{"type":"user","cwd":"/Users/dimi/cross","timestamp":"2026-08-20T10:00:00.000Z"}' \
	>"$HUB/projects/$HPRE-cross/22222222-9999-4999-8999-222222222222.jsonl"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "A-only sid landed in hub's OWN dir" test -f "$HUB/projects/$HPRE-cross/11111111-8888-4888-8888-111111111111.jsonl"
checknot "no duplicate dir on hub" test -e "$HUB/projects/$LPRE-cross"
check "hub-only sid landed in A's OWN dir" test -f "$TESTROOT/A/claude/projects/$LPRE-cross/22222222-9999-4999-8999-222222222222.jsonl"
checknot "no duplicate dir on A" test -d "$TESTROOT/A/claude/projects/$HPRE-cross/22222222-9999-4999-8999-222222222222.jsonl"

# ══ T13: adopt ═══════════════════════════════════════════════════
say "── T13 adopt a pulled project: cwd rewrite, entry cloned, no symlink"
# the machine's claude.json still carries the entry under the HUB path (a copied
# ~/.claude.json): adopt must find it by the project's hub-side name and clone it
jq 'del(.projects["/home/dimi/proj2"]) | .projects["/Users/dimi/proj2"] = {"allowedTools":["X"],"hasTrustDialogAccepted":true}' \
	"$TESTROOT/A/claude.json" >"$TESTROOT/A/claude.json.t" && mv "$TESTROOT/A/claude.json.t" "$TESTROOT/A/claude.json"
OUT="$(run_on "$TESTROOT/A" "$HUB" adopt "$LPRE-proj2" 2>&1)"
check "cwd rewritten" grep -q '"cwd":"/home/dimi/proj2"' "$TESTROOT/A/claude/projects/$LPRE-proj2/bbbbbbbb-2222-4222-8222-bbbbbbbbbbbb.jsonl"
check "adopt reported rewrite" grep -q 'rewrote' <<<"$OUT"
check "entry cloned under the local path" jq -e '.projects["/home/dimi/proj2"].allowedTools == ["X"]' "$TESTROOT/A/claude.json"
checknot "no symlink under projects/" test -n "$(find "$TESTROOT/A/claude/projects" -maxdepth 1 -type l)"
# post-adopt sync must not re-transfer (ts unchanged)
OUT="$(run_on "$TESTROOT/A" "$HUB" status 2>&1)"
check "post-adopt still clean" grep -q 'plan: 0↑ 0↓ 0✗hub 0✗local' <<<"$OUT"

# ══ T14: memory-only project (mtime freshness) ═══════════════════
say "── T14 memory files ride along; deletions propagate for them too"
mkdir -p "$TESTROOT/A/claude/projects/$LPRE-proj1/memory"
echo fact >"$TESTROOT/A/claude/projects/$LPRE-proj1/memory/boarding.md"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "memory file on hub" test -f "$HUB/projects/$HPRE-proj1/memory/boarding.md"
rm -f "$TESTROOT/A/claude/projects/$LPRE-proj1/memory/boarding.md"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "boarding-file delete propagated (no zombie)" test ! -e "$HUB/projects/$HPRE-proj1/memory/boarding.md"
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
check "and stays gone (no resurrection)" grep -q 'plan: 0↑ 0↓ 0✗hub 0✗local' <<<"$OUT"

# ══ T15: three-way convergence A -> hub -> B ═════════════════════
say "── T15 subsume: A and B each push own project; both see everything"
fresh C
sess "$CR" "$LPRE-projC" 33333333-aaaa-4aaa-8aaa-333333333333 2026-08-26T12:00:00.000Z
run_on "$M" "$HUB" run >/dev/null 2>&1
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
run_on "$TESTROOT/B" "$HUB" run >/dev/null 2>&1
check "A sees C's project" test -f "$TESTROOT/A/claude/projects/$LPRE-projC/33333333-aaaa-4aaa-8aaa-333333333333.jsonl"
check "B sees C's project" test -f "$TESTROOT/B/claude/projects/$LPRE-projC/33333333-aaaa-4aaa-8aaa-333333333333.jsonl"
check "B sees A's proj1 memory-less state consistently" test -d "$TESTROOT/B/claude/projects/$LPRE-proj1"
check "C pulled the hub-native project under its own slug" test -d "$CR/projects/$LPRE-proj2" -a ! -L "$CR/projects/$LPRE-proj2"

# ══ T16: hub-format dir name + local-format json key still moves entry ══
say "── T16 entry push despite dir-name/json-key format mismatch"
mkdir -p "$TESTROOT/A/claude/projects/$HPRE-legacy" # real dir named in HUB format (old-sync legacy)
printf '%s\n' '{"type":"user","cwd":"/home/dimi/legacy","timestamp":"2026-08-26T15:00:00.000Z"}' \
	>"$TESTROOT/A/claude/projects/$HPRE-legacy/44444444-bbbb-4bbb-8bbb-444444444444.jsonl"
jq '.projects["/home/dimi/legacy"] = {"allowedTools":["T"],"lastSessionId":"44444444-bbbb-4bbb-8bbb-444444444444","hasTrustDialogAccepted":true}' \
	"$TESTROOT/A/claude.json" >"$TESTROOT/A/claude.json.t" && mv "$TESTROOT/A/claude.json.t" "$TESTROOT/A/claude.json"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "hub json got the entry under /Users key" \
	jq -e '.projects["/Users/dimi/legacy"].lastSessionId == "44444444-bbbb-4bbb-8bbb-444444444444"' "$HUB.json"
check "whitelist filtered" jq -e '.projects["/Users/dimi/legacy"] | has("allowedTools")' "$HUB.json"

# ══ T17: .credentials.json syncs (Dimi's LAN-only call), no churn ══
say "── T17 credentials sync"
echo '{"claudeAiOauth":{"accessToken":"tok-A"}}' >"$TESTROOT/A/claude/.credentials.json"
chmod 600 "$TESTROOT/A/claude/.credentials.json"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "creds pushed to hub" grep -q 'tok-A' "$HUB/.credentials.json"
check "mode preserved" test "$(stat -c %a "$HUB/.credentials.json")" = 600
echo '{"claudeAiOauth":{"accessToken":"tok-NEWER"}}' >"$HUB/.credentials.json"
touch -d '2030-01-01 10:00' "$HUB/.credentials.json"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "newer hub creds pulled" grep -q 'tok-NEWER' "$TESTROOT/A/claude/.credentials.json"
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
checknot "no creds churn when identical" grep -q 'credentials' <<<"$OUT"

# ══ T18: live-process lock files never travel ══════════════════════
say "── T18 lock files excluded from sync"
SID18=55555555-cccc-4ccc-8ccc-555555555555
sess "$TESTROOT/A/claude" "$LPRE-proj1" "$SID18" 2026-08-27T10:00:00.000Z
touch "$TESTROOT/A/claude/tasks/$SID18/.lock"
touch "$TESTROOT/A/claude/projects/$LPRE-proj1/stray.lock"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "transcript synced" test -f "$HUB/projects/$HPRE-proj1/$SID18.jsonl"
check "task payload synced" test -f "$HUB/tasks/$SID18/t.json"
checknot "task .lock did NOT travel" test -e "$HUB/tasks/$SID18/.lock"
checknot "project stray.lock did NOT travel" test -e "$HUB/projects/$HPRE-proj1/stray.lock"
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
check "locks don't cause churn" grep -q 'plan: 0↑ 0↓ 0✗hub 0✗local' <<<"$OUT"

# ══ T19: the per-machine lock is kernel-owned: an interrupted run leaves nothing behind ══
say "── T19 lock: interrupted status, orphan work dirs"
run_on "$TESTROOT/A" "$HUB" status 2>/dev/null | head -c 1 >/dev/null # the pager closes the pipe at once
OUT="$(run_on "$TESTROOT/A" "$HUB" run --dry-run 2>&1)"
checknot "run after an interrupted status is not blocked" grep -q 'another klodsync' <<<"$OUT"
check "lock is a plain file that stays" test -f "$TESTROOT/A/claude/.claude-sync/klodsync.lock"
mkdir -p "$TESTROOT/A/claude/.claude-sync/work.orphan"
run_on "$TESTROOT/A" "$HUB" run --dry-run >/dev/null 2>&1
checknot "orphan work dir swept by the next run" test -e "$TESTROOT/A/claude/.claude-sync/work.orphan"
checknot "no work dir left behind after a run" test -n "$(ls -d "$TESTROOT/A/claude/.claude-sync"/work.* 2>/dev/null)"

# ══ T20: localize — folders pulled under the hub's slug become real local-slug folders ══
say "── T20 localize: hub-slug folders (old pulls) move under the local slug"
SIDX=66666666-dddd-4ddd-8ddd-666666666666
mkdir -p "$HUB/projects/$HPRE-projX" "$TESTROOT/A/claude/projects/$HPRE-projX"
printf '%s\n' '{"type":"user","cwd":"/Users/dimi/projX","timestamp":"2026-08-28T10:00:00.000Z"}' \
	>"$HUB/projects/$HPRE-projX/$SIDX.jsonl"
cp "$HUB/projects/$HPRE-projX/$SIDX.jsonl" "$TESTROOT/A/claude/projects/$HPRE-projX/" # an old-scheme pull: hub name + alias
ln -s "$TESTROOT/A/claude/projects/$HPRE-projX" "$TESTROOT/A/claude/projects/$LPRE-projX"
ln -s "$TESTROOT/A/claude/projects/$HPRE-gone" "$TESTROOT/A/claude/projects/$LPRE-gone" # a dangling leftover
# settle first: projX is agreed on both sides before the folder moves
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
OUT="$(run_on "$TESTROOT/A" "$HUB" localize --dry-run 2>&1)"
check "dry-run announces the rename" grep -q "would rename: $HPRE-projX -> $LPRE-projX" <<<"$OUT"
check "dry-run moved nothing" test -d "$TESTROOT/A/claude/projects/$HPRE-projX" -a -L "$TESTROOT/A/claude/projects/$LPRE-projX"
OUT="$(run_on "$TESTROOT/A" "$HUB" localize 2>&1)"
check "real folder under the local slug" test -d "$TESTROOT/A/claude/projects/$LPRE-projX" -a ! -L "$TESTROOT/A/claude/projects/$LPRE-projX"
check "transcript moved with it" test -f "$TESTROOT/A/claude/projects/$LPRE-projX/$SIDX.jsonl"
checknot "hub-slug folder gone" test -e "$TESTROOT/A/claude/projects/$HPRE-projX"
checknot "dangling leftover removed" test -L "$TESTROOT/A/claude/projects/$LPRE-gone"
check "T16's legacy folder localized too" test -d "$TESTROOT/A/claude/projects/$LPRE-legacy"
checknot "no symlink left under projects/" test -n "$(find "$TESTROOT/A/claude/projects" -maxdepth 1 -type l)"
OUT="$(run_on "$TESTROOT/A" "$HUB" status 2>&1)"
check "status clean after localize (no re-transfer)" grep -q 'plan: 0↑ 0↓ 0✗hub 0✗local' <<<"$OUT"
A_MID="$(treesum "$TESTROOT/A")"
OUT="$(run_on "$TESTROOT/A" "$HUB" localize 2>&1)"
check "second localize is a no-op" test "$A_MID" = "$(treesum "$TESTROOT/A")"
check "and says so" grep -q 'nothing to localize' <<<"$OUT"
# conflict: real folders under both names → exit 1, nothing moves
mkdir -p "$TESTROOT/A/claude/projects/$HPRE-dup" "$TESTROOT/A/claude/projects/$LPRE-dup"
echo a >"$TESTROOT/A/claude/projects/$HPRE-dup/a.txt"
echo b >"$TESTROOT/A/claude/projects/$LPRE-dup/b.txt"
A_PRE="$(treesum "$TESTROOT/A")"
OUT="$(run_on "$TESTROOT/A" "$HUB" localize 2>&1)"
RC=$?
check "conflict exits 1" test "$RC" = 1
check "conflict names both folders" grep -q "$HPRE-dup and $LPRE-dup" <<<"$OUT"
check "conflict moved nothing" test "$A_PRE" = "$(treesum "$TESTROOT/A")"
rm -rf "$TESTROOT/A/claude/projects/$HPRE-dup" "$TESTROOT/A/claude/projects/$LPRE-dup"
# the hub machine itself (one slug on both sides): nothing to rename, dangling leftovers still go
ln -s "$HUB/projects/$HPRE-gone" "$HUB/projects/$LPRE-gone"
HUB_DIRS="$(find "$HUB/projects" -maxdepth 1 -type d | sort)"
OUT="$(CLAUDE_SYNC_LOCAL_CLAUDE="$HUB" CLAUDE_SYNC_LOCAL_JSON="$HUB.json" CLAUDE_SYNC_LOCAL_HOME="$HHOME" \
	CLAUDE_SYNC_HUB_HOME="$HHOME" "$CS" localize --hub "$HUB" 2>&1)"
checknot "same-slug machine: dangling symlink removed" test -L "$HUB/projects/$LPRE-gone"
check "same-slug machine: no folder renamed" test "$HUB_DIRS" = "$(find "$HUB/projects" -maxdepth 1 -type d | sort)"
# the hub machine migrating its own old pushes (folders under a satellite's slug): name that
# satellite's $HOME as the other side; every such folder moves under the hub's own slug
SIDO=99999999-0000-4000-8000-999999999999
mkdir -p "$HUB/projects/$LPRE-oldpush"
printf '%s\n' '{"type":"user","cwd":"/home/dimi/oldpush","timestamp":"2026-08-30T10:00:00.000Z"}' \
	>"$HUB/projects/$LPRE-oldpush/$SIDO.jsonl"
OUT="$(CLAUDE_SYNC_LOCAL_CLAUDE="$HUB" CLAUDE_SYNC_LOCAL_JSON="$HUB.json" CLAUDE_SYNC_LOCAL_HOME="$HHOME" \
	CLAUDE_SYNC_HUB_HOME="$LHOME" "$CS" localize --hub "$HUB" 2>&1)"
check "hub: old push renamed under the hub's own slug" test -f "$HUB/projects/$HPRE-oldpush/$SIDO.jsonl"
checknot "hub: satellite-slug folder gone" test -e "$HUB/projects/$LPRE-oldpush"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "satellite pulls it under its own slug" test -f "$TESTROOT/A/claude/projects/$LPRE-oldpush/$SIDO.jsonl"

# ══ T21: a localized project keeps syncing across the two slugs ═════
say "── T21 localized project: hub -Users dir ↔ local -home dir, both ways"
printf '%s\n' '{"type":"user","cwd":"/Users/dimi/projX","timestamp":"2026-08-29T10:00:00.000Z"}' \
	>>"$HUB/projects/$HPRE-projX/$SIDX.jsonl" # hub advances the shared session
SIDY=77777777-eeee-4eee-8eee-777777777777
printf '%s\n' '{"type":"user","cwd":"/Users/dimi/projX","timestamp":"2026-08-29T11:00:00.000Z"}' \
	>"$HUB/projects/$HPRE-projX/$SIDY.jsonl" # and starts a new one
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "advanced session pulled into the local-slug folder" grep -q '2026-08-29T10:00' "$TESTROOT/A/claude/projects/$LPRE-projX/$SIDX.jsonl"
check "new hub session pulled into the local-slug folder" test -f "$TESTROOT/A/claude/projects/$LPRE-projX/$SIDY.jsonl"
checknot "no hub-slug folder reappeared" test -e "$TESTROOT/A/claude/projects/$HPRE-projX"
SIDZ=88888888-ffff-4fff-8fff-888888888888
sess "$TESTROOT/A/claude" "$LPRE-projX" "$SIDZ" 2026-08-29T12:00:00.000Z # A starts one
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "local session pushed into the hub's own folder" test -f "$HUB/projects/$HPRE-projX/$SIDZ.jsonl"
checknot "no local-slug folder on the hub" test -e "$HUB/projects/$LPRE-projX"
OUT="$(run_on "$TESTROOT/A" "$HUB" run 2>&1)"
check "settles clean" grep -q 'plan: 0↑ 0↓ 0✗hub 0✗local' <<<"$OUT"

# ══ T22: agents folder: newest per file, both ways, a local delete does not travel ══
say "── T22 agents folder"
mkdir -p "$TESTROOT/A/claude/agents" "$HUB/agents"
echo localonly >"$TESTROOT/A/claude/agents/a1.md"
echo v1 >"$TESTROOT/A/claude/agents/a2.md"
touch -d '2026-08-01 10:00' "$TESTROOT/A/claude/agents/a2.md"
echo v2 >"$HUB/agents/a2.md"
touch -d '2026-08-02 10:00' "$HUB/agents/a2.md"
echo hubonly >"$HUB/agents/a3.md"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "local-only agent reached the hub" grep -q localonly "$HUB/agents/a1.md"
check "newer hub agent won" grep -q v2 "$TESTROOT/A/claude/agents/a2.md"
check "hub-only agent filled" test -f "$TESTROOT/A/claude/agents/a3.md"
rm "$TESTROOT/A/claude/agents/a1.md"
run_on "$TESTROOT/A" "$HUB" run >/dev/null 2>&1
check "agent deleted here comes back from the hub" test -f "$TESTROOT/A/claude/agents/a1.md"

# ══ T23: the dry run previews every write of a real run and makes none ══
say "── T23 dry run: the rest of a real run, counted, both sides untouched"
fresh D
HUB2="$TESTROOT/hub2"
mkdir -p "$HUB2/projects"
echo '{"oauthAccount":{"who":"hub2"},"userID":"u-hub2","projects":{}}' >"$HUB2.json"
sess "$CR" "$LPRE-projD" 12121212-aaaa-4aaa-8aaa-121212121212 2026-09-01T10:00:00.000Z
mkdir -p "$CR/hooks" "$CR/skills/s1" "$CR/agents" "$CR/plugins/p"
echo h1 >"$CR/hooks/h1.sh"
echo s1 >"$CR/skills/s1/SKILL.md"
echo a1 >"$CR/plugins/p/a.txt"
echo '{"model":"d1"}' >"$CR/settings.json"
echo '# d1' >"$CR/CLAUDE.md"
echo '{"claudeAiOauth":{"accessToken":"tok-D"}}' >"$CR/.credentials.json"
echo '{"plugins":{"x":[{"installPath":"/home/dimi/claude-stub/plugins/cache/x"}]}}' >"$CR/plugins/installed_plugins.json"
printf '%s\n' '{"display":"d-one","timestamp":1000,"project":"/home/dimi/projD"}' >"$CR/history.jsonl"
run_on "$M" "$HUB2" run >/dev/null 2>&1 # settle: both sides equal, state written
# the hub: a new hook, a newer skill, a newer CLAUDE.md and plugin record, one prompt
echo h2 >"$HUB2/hooks/h2.sh"
echo s1-hub >"$HUB2/skills/s1/SKILL.md"
touch -d '2026-09-04 10:00' "$CR/skills/s1/SKILL.md"
touch -d '2026-09-05 10:00' "$HUB2/skills/s1/SKILL.md"
echo '# hub2' >"$HUB2/CLAUDE.md"
touch -d '2026-09-01 10:00' "$CR/CLAUDE.md"
touch -d '2026-09-06 10:00' "$HUB2/CLAUDE.md"
echo '{"plugins":{"y":[{"installPath":"/Users/dimi/claude-stub/plugins/cache/y"}]}}' >"$HUB2/plugins/installed_plugins.json"
touch -d '2026-09-01 10:00' "$CR/plugins/installed_plugins.json"
touch -d '2026-09-06 10:00' "$HUB2/plugins/installed_plugins.json"
printf '%s\n' '{"display":"h-one","timestamp":1500,"project":"/Users/dimi/projD"}' >>"$HUB2/history.jsonl"
# both sides: one agent file, same time, different sizes: the downward step brings it
echo short >"$CR/agents/tie.md"
echo much-longer-text >"$HUB2/agents/tie.md"
touch -d '2026-09-03 10:00' "$CR/agents/tie.md" "$HUB2/agents/tie.md"
# here: a new session, a project entry, a changed and a new plugin file, newer settings, two prompts
sess "$CR" "$LPRE-projD" 34343434-bbbb-4bbb-8bbb-343434343434 2026-09-02T10:00:00.000Z
jq '.projects["/home/dimi/projD"] = {"allowedTools":["D"]}' "$CJ" >"$CJ.t" && mv "$CJ.t" "$CJ"
echo a1-changed-here >"$CR/plugins/p/a.txt"
touch -d '2026-09-01 10:00' "$HUB2/plugins/p/a.txt"
touch -d '2026-09-06 10:00' "$CR/plugins/p/a.txt"
echo b1 >"$CR/plugins/p/b.txt"
echo '{"model":"d2"}' >"$CR/settings.json"
touch -d '2026-09-01 10:00' "$HUB2/settings.json"
touch -d '2026-09-06 10:00' "$CR/settings.json"
printf '%s\n' '{"display":"d-two","timestamp":2000,"project":"/home/dimi/projD"}' \
	'{"display":"d-three","timestamp":3000,"project":"/home/dimi/projD"}' >>"$CR/history.jsonl"
D_PRE="$(treesum "$M")"
H_PRE="$(treesum "$HUB2")"
HJ_PRE="$(cksum <"$HUB2.json")"
OUT="$(run_on "$M" "$HUB2" run --dry-run 2>&1)"
check "plan line first" grep -qxF 'plan: 1↑ 0↓ 0✗hub 0✗local' <<<"$OUT"
check "heading" grep -qxF 'the rest of a real run:' <<<"$OUT"
check ".claude.json entry for the hub" grep -qxF '  .claude.json: 1 project entr(y/ies) would be updated on hub' <<<"$OUT"
checknot "no .claude.json line for this side" grep -qF 'would be updated locally' <<<"$OUT"
check "hooks: one new file down" grep -qxF '  hooks: ↓1 ↑0' <<<"$OUT"
check "skills: the newer hub file down, the older one not up" grep -qxF '  skills: ↓1 ↑0' <<<"$OUT"
check "agents: the file the downward step brings is not counted up" grep -qxF '  agents: ↓1 ↑0' <<<"$OUT"
check "plugins: two files up, one of them replaces" grep -qxF '  plugins: ↓0 ↑2 (1 of them replace a file on the hub)' <<<"$OUT"
check "plugins: the replaced file is named" grep -qxF '      p/a.txt' <<<"$OUT"
check "CLAUDE.md comes down" grep -qxF '  CLAUDE.md: ← hub (newer there)' <<<"$OUT"
check "settings.json goes up" grep -qxF '  settings.json: → hub (newer here)' <<<"$OUT"
check "credentials same" grep -qxF '  .credentials.json: same on both' <<<"$OUT"
check "pstack-models.md on neither side" grep -qxF '  pstack-models.md: missing on both' <<<"$OUT"
check "installed_plugins.json comes down" grep -qxF '  plugins/installed_plugins.json: ← hub (newer there)' <<<"$OUT"
check "known_marketplaces.json on neither side" grep -qxF '  plugins/known_marketplaces.json: missing on both' <<<"$OUT"
check "history counts per side" grep -qxF '  history.jsonl: 2 entries only here, 1 only on the hub' <<<"$OUT"
check "closing line names every hub write" grep -qxF 'writes on the hub: 1 project file(s) · .claude.json 1 project entr(y/ies) · plugins ↑2 (1 replace a file there) · settings.json · history.jsonl +2' <<<"$OUT"
check "last line" test "$(tail -n 1 <<<"$OUT")" = '(dry-run: nothing changed)'
check "dry run: local tree unchanged" test "$D_PRE" = "$(treesum "$M")"
check "dry run: hub tree unchanged" test "$H_PRE" = "$(treesum "$HUB2")"
check "dry run: hub .claude.json unchanged" test "$HJ_PRE" = "$(cksum <"$HUB2.json")"
OUT="$(run_on "$M" "$HUB2" run 2>&1)"
check "real run: the tie file stays the hub's on both sides" test "$(cat "$CR/agents/tie.md")" = much-longer-text -a "$(cat "$HUB2/agents/tie.md")" = much-longer-text
check "real run: history line names both sides" grep -qxF '  history.jsonl: merged (4 entries; +1 here, +2 on the hub)' <<<"$OUT"

# ══ T24: a workstation with nothing new writes nothing on the hub ══
say "── T24 dry run on a stale workstation: writes on the hub: none"
echo h3 >"$HUB2/hooks/h3.sh"
printf '%s\n' '{"display":"h-two","timestamp":4000,"project":"/Users/dimi/projD"}' >>"$HUB2/history.jsonl"
printf '%s\n' '{"type":"user","cwd":"/Users/dimi/projD","timestamp":"2026-09-07T10:00:00.000Z"}' \
	>"$HUB2/projects/$HPRE-projD/56565656-cccc-4ccc-8ccc-565656565656.jsonl"
OUT="$(run_on "$M" "$HUB2" run --dry-run 2>&1)"
check "the new hub session comes down" grep -qxF 'plan: 0↑ 1↓ 0✗hub 0✗local' <<<"$OUT"
check "its project entry would be updated here" grep -qxF '  .claude.json: 1 project entr(y/ies) would be updated locally' <<<"$OUT"
check "the new hub hook comes down" grep -qxF '  hooks: ↓1 ↑0' <<<"$OUT"
check "the new hub prompt comes down" grep -qxF '  history.jsonl: 0 entries only here, 1 only on the hub' <<<"$OUT"
check "nothing goes up" grep -qxF 'writes on the hub: none' <<<"$OUT"

# ══ T25: the history file is written only on the side that lacks entries ══
say "── T25 history: the side that holds every entry keeps its file"
touch -d '2026-01-01 10:00' "$HUB2/history.jsonl"
HS_PRE="$(cksum <"$HUB2/history.jsonl") $(stat -c %Y "$HUB2/history.jsonl")"
OUT="$(run_on "$M" "$HUB2" run 2>&1)"
check "hub had everything: its file untouched (bytes, time)" test "$HS_PRE" = "$(cksum <"$HUB2/history.jsonl") $(stat -c %Y "$HUB2/history.jsonl")"
check "this side got the missing entry" test "$(wc -l <"$CR/history.jsonl")" = 5
check "line counts the entry here" grep -qxF '  history.jsonl: merged (5 entries; +1 here, +0 on the hub)' <<<"$OUT"
printf '%s\n' '{"display":"d-four","timestamp":5000,"project":"/home/dimi/projD"}' >>"$CR/history.jsonl"
touch -d '2026-01-01 10:00' "$CR/history.jsonl"
LS_PRE="$(cksum <"$CR/history.jsonl") $(stat -c %Y "$CR/history.jsonl")"
OUT="$(run_on "$M" "$HUB2" run 2>&1)"
check "this side had everything: its file untouched (bytes, time)" test "$LS_PRE" = "$(cksum <"$CR/history.jsonl") $(stat -c %Y "$CR/history.jsonl")"
check "the hub got the missing entry" test "$(wc -l <"$HUB2/history.jsonl")" = 6
check "line counts the entry on the hub" grep -qxF '  history.jsonl: merged (6 entries; +0 here, +1 on the hub)' <<<"$OUT"
OUT="$(run_on "$M" "$HUB2" run 2>&1)"
checknot "settled: no history line" grep -qF 'history.jsonl' <<<"$OUT"

# ══ T26: a dry run against missing shared folders creates none ══
say "── T26 dry run: a shared folder or history file missing on either side reads as empty, nothing created"
HUB4="$TESTROOT/hub4"
mkdir -p "$HUB4/projects" "$HUB4/skills"
echo '{"oauthAccount":{"who":"hub4"},"userID":"u-hub4","projects":{}}' >"$HUB4.json"
echo k1 >"$HUB4/skills/k1.md"
printf '%s\n' '{"display":"k","timestamp":1,"project":"/Users/dimi/k"}' >"$HUB4/history.jsonl"
fresh E
mkdir -p "$CR/hooks"
echo e1 >"$CR/hooks/e1.sh"
run_on "$M" "$HUB4" status >/dev/null 2>&1 # status creates the lock file a later run uses
E_PRE="$(treesum "$M")"
H_PRE="$(treesum "$HUB4")"
OUT="$(run_on "$M" "$HUB4" run --dry-run 2>&1)"
RC=$?
check "dry run exits 0" test "$RC" = 0
check "hooks: one new file up" grep -qxF '  hooks: ↓0 ↑1 (0 of them replace a file on the hub)' <<<"$OUT"
check "skills: one file down" grep -qxF '  skills: ↓1 ↑0' <<<"$OUT"
check "agents: nothing to do" grep -qxF '  agents: nothing to do' <<<"$OUT"
check "history: the hub's entry would come here" grep -qxF '  history.jsonl: 0 entries only here, 1 only on the hub' <<<"$OUT"
check "closing line" grep -qxF 'writes on the hub: hooks ↑1 (0 replace a file there)' <<<"$OUT"
checknot "no shared folder made on the hub" test -e "$HUB4/hooks" -o -e "$HUB4/agents" -o -e "$HUB4/plugins"
checknot "no shared folder made here" test -e "$CR/skills" -o -e "$CR/agents" -o -e "$CR/plugins"
checknot "no history file made here" test -e "$CR/history.jsonl"
check "local tree unchanged" test "$E_PRE" = "$(treesum "$M")"
check "hub tree unchanged" test "$H_PRE" = "$(treesum "$HUB4")"

# ══ T27: a machine's first sync with a hub: the hub's single files win ══
say "── T27 first sync: the hub's file wins both ways; with a state file the newer one wins"
HUB3="$TESTROOT/hub3"
mkdir -p "$HUB3/projects" "$HUB3/plugins"
echo '{"oauthAccount":{"who":"hub3"},"userID":"u-hub3","projects":{}}' >"$HUB3.json"
echo '# hub3' >"$HUB3/CLAUDE.md"
echo '{"model":"hub3"}' >"$HUB3/settings.json"
echo '{"plugins":{"h":[{"installPath":"/Users/dimi/claude-stub/plugins/cache/h"}]}}' >"$HUB3/plugins/installed_plugins.json"
touch -d '2026-09-01 10:00' "$HUB3/CLAUDE.md" "$HUB3/plugins/installed_plugins.json" # older than here
touch -d '2026-09-03 10:00' "$HUB3/settings.json"                                    # newer than here
fresh F
mkdir -p "$CR/plugins"
echo '# F' >"$CR/CLAUDE.md"
echo '{"model":"F"}' >"$CR/settings.json"
echo '{"plugins":{"f":[{"installPath":"/home/dimi/claude-stub/plugins/cache/f"}]}}' >"$CR/plugins/installed_plugins.json"
touch -d '2026-09-02 10:00' "$CR/CLAUDE.md" "$CR/settings.json" "$CR/plugins/installed_plugins.json"
# the same trees once more, this machine holding a state file for that copy of the hub
cp -a "$M" "$TESTROOT/G"
cp -a "$HUB3" "$TESTROOT/hub3b"
cp -a "$HUB3.json" "$TESTROOT/hub3b.json"
mkdir -p "$TESTROOT/G/claude/.claude-sync"
: >"$TESTROOT/G/claude/.claude-sync/base.$(printf ':%s\n' "$TESTROOT/hub3b" | cksum | cut -d' ' -f1).tsv"
OUT="$(run_on "$M" "$HUB3" run --dry-run 2>&1)"
check "dry run shows the first-sync rule" grep -qxF "  CLAUDE.md: ← hub (first sync: the hub's wins)" <<<"$OUT"
check "dry run: nothing goes up" grep -qxF 'writes on the hub: none' <<<"$OUT"
OUT="$(run_on "$M" "$HUB3" run 2>&1)"
check "real run names the rule" grep -qxF "  settings.json: ← hub (first sync: the hub's wins)" <<<"$OUT"
check "older hub CLAUDE.md won here" grep -qx '# hub3' "$CR/CLAUDE.md"
check "hub CLAUDE.md kept" grep -qx '# hub3' "$HUB3/CLAUDE.md"
check "newer hub settings won here" jq -e '.model == "hub3"' "$CR/settings.json"
check "hub settings kept" jq -e '.model == "hub3"' "$HUB3/settings.json"
check "older hub plugin record won here, under this machine's home" \
	jq -e '.plugins.h[0].installPath == "/home/dimi/claude-stub/plugins/cache/h"' "$CR/plugins/installed_plugins.json"
check "hub plugin record kept" jq -e '.plugins | has("h") and (has("f") | not)' "$HUB3/plugins/installed_plugins.json"
OUT="$(run_on "$TESTROOT/G" "$TESTROOT/hub3b" run 2>&1)"
check "with a state file: the newer CLAUDE.md here went up" grep -qx '# F' "$TESTROOT/hub3b/CLAUDE.md"
check "with a state file: the newer hub settings came down" jq -e '.model == "hub3"' "$TESTROOT/G/claude/settings.json"
check "with a state file: the newer plugin record here went up" \
	jq -e '.plugins.f[0].installPath == "/Users/dimi/claude-stub/plugins/cache/f"' "$TESTROOT/hub3b/plugins/installed_plugins.json"

# ══ T28: a .trash folder inside plugins never travels ══
say "── T28 plugins: a .trash folder stays where it is, at any depth, both ways"
HUB5="$TESTROOT/hub5"
mkdir -p "$HUB5/projects" "$HUB5/plugins/.trash/old-hub" "$HUB5/plugins/p"
echo '{"oauthAccount":{"who":"hub5"},"userID":"u-hub5","projects":{}}' >"$HUB5.json"
echo t >"$HUB5/plugins/.trash/old-hub/f.txt"
echo n >"$HUB5/plugins/new-hub.txt"
fresh H
mkdir -p "$CR/plugins/.trash/old-here" "$CR/plugins/cache/x/.trash" "$CR/plugins/p"
echo t >"$CR/plugins/.trash/old-here/f.txt"
echo t >"$CR/plugins/cache/x/.trash/y"
echo n >"$CR/plugins/cache/x/new-here.txt"
# on both sides, newer here: a normal file and one in the trash folder
echo v1 | tee "$HUB5/plugins/p/a.txt" >"$HUB5/plugins/.trash/both.txt"
echo v2-here | tee "$CR/plugins/p/a.txt" >"$CR/plugins/.trash/both.txt"
touch -d '2026-09-01 10:00' "$HUB5/plugins/p/a.txt" "$HUB5/plugins/.trash/both.txt"
touch -d '2026-09-02 10:00' "$CR/plugins/p/a.txt" "$CR/plugins/.trash/both.txt"
run_on "$M" "$HUB5" status >/dev/null 2>&1 # status creates the lock file a later run uses
M_PRE="$(treesum "$M")"
H_PRE="$(treesum "$HUB5")"
OUT="$(run_on "$M" "$HUB5" run --dry-run 2>&1)"
check "dry run counts the normal files only" grep -qxF '  plugins: ↓1 ↑2 (1 of them replace a file on the hub)' <<<"$OUT"
checknot "dry run names no .trash file" grep -qF '.trash' <<<"$OUT"
check "dry run: both trees unchanged" test "$M_PRE" = "$(treesum "$M")" -a "$H_PRE" = "$(treesum "$HUB5")"
run_on "$M" "$HUB5" run >/dev/null 2>&1
check "new file here reached the hub, .trash did not" test -f "$HUB5/plugins/cache/x/new-here.txt" -a ! -e "$HUB5/plugins/.trash/old-here"
check "new hub file came down, .trash did not" test -f "$CR/plugins/new-hub.txt" -a ! -e "$CR/plugins/.trash/old-hub"
check "a deeper .trash stays here only" test -f "$CR/plugins/cache/x/.trash/y" -a ! -e "$HUB5/plugins/cache/x/.trash"

say ""
say "════ RESULT: $PASS passed, $FAIL failed ════"
say "(fixtures in $TESTROOT — removed on success)"
[[ $FAIL -eq 0 ]] && rm -rf "$TESTROOT"
exit "$FAIL"

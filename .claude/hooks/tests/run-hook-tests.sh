#!/bin/sh
#
# run-hook-tests.sh
#
# Feeds sample hook JSON to orchestrator-guard.sh and escalation-gate.sh and checks each
# result: ALLOW (exit 0, nothing on stdout) or DENY (a permissionDecision "deny" on stdout).
#
# Run from anywhere:   sh .claude/hooks/tests/run-hook-tests.sh
# Needs jq (the hooks need it too). Uses a throwaway project folder under $TMPDIR, so it
# never touches this repo's own memory/workspace.

HOOKS="$(cd "$(dirname "$0")/.." && pwd)"
GUARD="$HOOKS/orchestrator-guard.sh"
GATE="$HOOKS/escalation-gate.sh"

command -v jq >/dev/null 2>&1 || { echo "jq is required to run these tests"; exit 1; }

PASS=0
FAIL=0

# run <hook> <json> -> sets OUT and RESULT (ALLOW | DENY | ERROR)
run() {
  OUT="$(printf '%s' "$2" | sh "$1" 2>/dev/null)"
  RC=$?
  if [ -z "$OUT" ] && [ "$RC" -eq 0 ]; then
    RESULT=ALLOW
  elif printf '%s' "$OUT" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1; then
    RESULT=DENY
  else
    RESULT=ERROR
  fi
}

# expect <ALLOW|DENY> <label> <hook> <json>
expect() {
  run "$3" "$4"
  if [ "$RESULT" = "$1" ]; then
    PASS=$((PASS + 1))
    printf 'ok    %-5s %s\n' "$1" "$2"
  else
    FAIL=$((FAIL + 1))
    printf 'FAIL  want %s got %s: %s\n' "$1" "$RESULT" "$2"
    [ -n "$OUT" ] && printf '      %s\n' "$OUT"
  fi
  if [ "$RESULT" = DENY ] && [ -n "$VERBOSE" ]; then
    printf '      reason: %s\n' "$(printf '%s' "$OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason')"
  fi
}

# JSON builders. jq does the quoting so commands can hold any characters.
bash_main() { jq -n -c --arg c "$1" '{hook_event_name:"PreToolUse", tool_name:"Bash", tool_input:{command:$c}}'; }
bash_sub()  { jq -n -c --arg c "$1" '{hook_event_name:"PreToolUse", tool_name:"Bash", agent_id:"a1", agent_type:"hicks", tool_input:{command:$c}}'; }
tool_main() { jq -n -c --arg t "$1" --arg p "$2" '{hook_event_name:"PreToolUse", tool_name:$t, tool_input:{file_path:$p, content:"x"}}'; }
tool_as()   { jq -n -c --arg t "$1" --arg p "$2" --arg a "$3" '{hook_event_name:"PreToolUse", tool_name:$t, agent_id:"a1", agent_type:$a, tool_input:{file_path:$p, content:"x"}}'; }
launch()    { jq -n -c --arg s "$1" --arg p "$2" '{hook_event_name:"PreToolUse", tool_name:"Agent", tool_input:{subagent_type:$s, description:"step", prompt:$p}}'; }

echo "== orchestrator-guard.sh: file tools"
expect DENY  "main session Edit"                    "$GUARD" "$(tool_main Edit /p/src/app.js)"
expect DENY  "main session Write"                   "$GUARD" "$(tool_main Write /p/README.md)"
expect DENY  "main session MultiEdit"               "$GUARD" "$(tool_main MultiEdit /p/a.js)"
expect DENY  "main session NotebookEdit"            "$GUARD" "$(jq -n -c '{tool_name:"NotebookEdit", tool_input:{notebook_path:"/p/n.ipynb"}}')"
expect DENY  "agent_type bishop, no agent_id"       "$GUARD" "$(jq -n -c '{tool_name:"Write", agent_type:"bishop", tool_input:{file_path:"/p/x"}}')"
expect ALLOW "subagent (hicks) Edit"                "$GUARD" "$(tool_as Edit /p/src/app.js hicks)"
expect ALLOW "subagent (lambert) Write"             "$GUARD" "$(tool_as Write /p/README.md lambert)"
expect ALLOW "main thread started with --agent hicks" "$GUARD" "$(jq -n -c '{tool_name:"Edit", agent_type:"hicks", tool_input:{file_path:"/p/x"}}')"
expect ALLOW "plan-mode plan file"                  "$GUARD" "$(tool_main Write "$HOME/.claude/plans/plan.md")"
expect DENY  "plan path with .. escape"             "$GUARD" "$(tool_main Write "$HOME/.claude/plans/../settings.json")"
expect ALLOW "main session Read (not a write tool)" "$GUARD" "$(jq -n -c '{tool_name:"Read", tool_input:{file_path:"/p/x"}}')"

echo "== orchestrator-guard.sh: Bash, read-only (allowed)"
for c in \
  'git status' 'git log --oneline -5' 'git diff HEAD~1 -- README.md' 'git show HEAD' 'git -C /p blame x.sh' \
  'git branch' 'git branch -a' 'git remote -v' 'git config --get user.name' \
  'ls -la .claude' 'cat README.md | head -20' 'grep -rn "cp|mv" .claude' "grep -E 'a > b' f" \
  'wc -l a.md 2>/dev/null' 'find . -name "*.md" 2>&1 | sort' 'find . -name x -exec grep -l foo {} +' \
  'sh -n .claude/hooks/x.sh' 'jq . f.json' 'command -v rm' 'which tee' "awk '{print \$1}' f" \
  'echo "rm -rf /"' 'curl -sS http://localhost:8787/healthz' 'perl -c x.pl' 'diff a b >/dev/null' \
  'test -f a && echo yes || echo no' 'for f in *.md; do wc -l "$f"; done' 'git log --grep="cp" --oneline'
do
  expect ALLOW "$c" "$GUARD" "$(bash_main "$c")"
done

echo "== orchestrator-guard.sh: Bash, writes (refused)"
for c in \
  'echo hi > a.txt' 'echo hi >> a.txt' 'cat x 2>&1 > out.log' 'cat a | tee b' 'rm -rf build' 'mv a b' \
  'cp a b' 'touch new.md' 'mkdir -p x' 'ln -s a b' 'chmod +x a.sh' "sed -i '' 's/a/b/' f" 'sed -i.bak s/a/b/ f' \
  'sed --in-place s/a/b/ f' "perl -pi -e 's/a/b/' f" 'find . -name "*.tmp" -delete' 'find . -exec rm {} \;' \
  'curl -o out.html http://x' 'curl -sSLo out http://x' 'wget http://x' 'bash -c "echo hi"' "python3 -c 'open(\"f\",\"w\")'" \
  'node -e "1"' 'python3 - <<EOF' 'eval "$X"' 'npm install' 'make build' 'docker run x' \
  'git add .' 'git commit -m x' 'git push' 'git checkout -- a' 'git reset --hard' 'git stash' 'git branch new-thing' \
  'git branch -D old' 'ls && rm a' 'echo $(rm a)' 'echo "$(rm a)"' 'echo `touch a`' 'sudo rm a' 'xargs rm < list' \
  'cd /tmp; /bin/rm a' 'X=1 rm a' "awk '{print > \"out\"}' f" "awk 'BEGIN{system(\"rm a\")}'" 'tar -xzf a.tgz' \
  'dd if=/dev/zero of=f' 'truncate -s 0 f' 'echo a >| f' 'cat a &> out'
do
  expect DENY "$c" "$GUARD" "$(bash_main "$c")"
done

echo "== orchestrator-guard.sh: Bash from a subagent (allowed)"
expect ALLOW "hicks: echo > file"  "$GUARD" "$(bash_sub 'echo hi > a.txt')"
expect ALLOW "hicks: git commit"   "$GUARD" "$(bash_sub 'git commit -m x')"

echo "== orchestrator-guard.sh: incomplete check produces nothing"
expect ALLOW "empty input"            "$GUARD" ""
expect ALLOW "input is not JSON"      "$GUARD" "not json {"
expect ALLOW "JSON but not an object" "$GUARD" '"just a string"'
expect ALLOW "Bash with no command"   "$GUARD" '{"tool_name":"Bash","tool_input":{}}'
NOJQ="$(mktemp -d)"; for t in sh cat awk sed grep dirname basename; do p="$(command -v $t)" && ln -s "$p" "$NOJQ/$t"; done
OUT="$(printf '%s' "$(tool_main Write /p/x)" | PATH="$NOJQ" sh "$GUARD" 2>/dev/null)"; RC=$?
if [ -z "$OUT" ] && [ "$RC" -eq 0 ]; then PASS=$((PASS + 1)); echo "ok    ALLOW no jq on PATH (Write)"; else FAIL=$((FAIL + 1)); echo "FAIL  no jq on PATH: rc=$RC out=$OUT"; fi

# ---------------------------------------------------------------------------------------
echo "== escalation-gate.sh"
PROJ="$(mktemp -d)"
export CLAUDE_PROJECT_DIR="$PROJ"
ESC="$PROJ/.claude/memory/workspace/escalation"
mkdir -p "$PROJ/.claude/memory/workspace"
review() { mkdir -p "$ESC"; printf '%s\n' "# Review" "$@" >"$ESC/last-review.md"; }
# ledger_has <label> <fixed-string>: assert a ledger line contains the string.
ledger_has() {
  if grep -qF -- "$2" "$ESC/ledger.log" 2>/dev/null; then PASS=$((PASS + 1)); echo "ok    LEDGER $1"
  else FAIL=$((FAIL + 1)); echo "FAIL  ledger lacks '$2' ($1)"; fi
}

expect ALLOW "launch @hicks (initial build)"            "$GATE" "$(launch hicks 'Step 3. Build the importer.')"
expect DENY  "launch @vasquez with nothing on record"    "$GATE" "$(launch vasquez 'Fix it properly.')"
expect ALLOW "launch @apone (review step)"               "$GATE" "$(launch apone 'Review step 3.')"
review "CRITICAL: sql-injection-in-search"
expect ALLOW "launch @hicks fix round 1 of 2"            "$GATE" "$(launch hicks 'Fix round 1 of 2, answering review step 4.')"
expect DENY  "launch @vasquez after one round"           "$GATE" "$(launch vasquez 'Escalation.')"
review "CRITICAL: sql-injection-in-search"
expect ALLOW "launch @hicks fix round 2 of 2"            "$GATE" "$(launch hicks 'fix round 2 of 2 answering review step 6')"
expect DENY  "launch @vasquez before round-2 review"     "$GATE" "$(launch vasquez 'Escalation.')"
review "- CRITICAL: \`SQL injection in search\`" "CRITICAL: missing-docblock"
expect ALLOW "launch @vasquez: severity trigger (same CRITICAL after rounds 1 and 2)" "$GATE" "$(launch vasquez 'Severity trigger fired, reviews 6 and 8.')"
expect ALLOW "launch @vasquez again (senior fix round)"  "$GATE" "$(launch vasquez 'fix round 1 of 2 (senior)')"
ledger_has "severity ESCALATION line" "trigger=severity key=sql-injection-in-search"
# Gate already open: a second "fix round 1 of 2" launch must not close it.
expect ALLOW "second fix round 1 launch after gate opened" "$GATE" "$(launch hicks 'fix round 1 of 2, another cycle')"
expect ALLOW "launch @vasquez still allowed after a second round 1" "$GATE" "$(launch vasquez 'Escalate again')"
echo "      ledger after the escalation case:"; sed 's/^/        /' "$ESC/ledger.log"

# Different CRITICAL each round: the severity trigger does not hold, the round trigger does.
rm -rf "$ESC"
review "CRITICAL: race-in-cache"
expect ALLOW "case B: fix round 1 of 2"                  "$GATE" "$(launch hicks 'Fix round 1 of 2')"
review "CRITICAL: race-in-cache"
expect ALLOW "case B: fix round 2 of 2"                  "$GATE" "$(launch hicks 'Fix round 2 of 2')"
review "CRITICAL: unrelated-null-deref"
expect ALLOW "case B: @vasquez allowed, round trigger (round-2 CRITICAL differs)" "$GATE" "$(launch vasquez 'Escalate')"
ledger_has "round ESCALATION line" "trigger=rounds"

# Round 2 fixed it: the round trigger still holds.
rm -rf "$ESC"
review "CRITICAL: x"; expect ALLOW "case C: fix round 1" "$GATE" "$(launch hicks 'fix round 1 of 2')"
review "CRITICAL: x"; expect ALLOW "case C: fix round 2" "$GATE" "$(launch hicks 'fix round 2 of 2')"
review "CRITICAL: none"
expect ALLOW "case C: @vasquez allowed, round trigger (clean round-2 review)" "$GATE" "$(launch vasquez 'Escalate')"

# FIX-ROUND 2 with no FIX-ROUND 1 does not open the gate.
rm -rf "$ESC"
review "CRITICAL: y"; expect ALLOW "case D: fix round 2 only" "$GATE" "$(launch hicks 'fix round 2 of 2')"
review "CRITICAL: y"
expect DENY  "case D: @vasquez denied, no round 1 on record" "$GATE" "$(launch vasquez 'Escalate')"

# A brief naming both indexes logs the highest.
rm -rf "$ESC"
expect ALLOW "case E: brief naming both indexes" "$GATE" "$(launch hicks 'fix round 1 of 2 did not close it; this is fix round 2 of 2')"
ledger_has "highest index logged" "FIX-ROUND 2 "
if grep -q '^FIX-ROUND 1 ' "$ESC/ledger.log"; then FAIL=$((FAIL + 1)); echo "FAIL  ledger logged FIX-ROUND 1 for a two-index brief"; else PASS=$((PASS + 1)); echo "ok    LEDGER no FIX-ROUND 1 for a two-index brief"; fi

# Empty but readable ledger: nothing on record, so deny.
rm -rf "$ESC"; mkdir -p "$ESC"; : >"$ESC/ledger.log"
expect DENY  "empty readable ledger: @vasquez denied" "$GATE" "$(launch vasquez 'Escalate')"

# Records are protected.
expect DENY  "Bishop/hicks may not write ledger.log"     "$GATE" "$(tool_as Write "$ESC/ledger.log" hicks)"
expect DENY  "apone may not write ledger.log either"     "$GATE" "$(tool_as Edit "$ESC/ledger.log" apone)"
expect DENY  "hicks may not write last-review.md"        "$GATE" "$(tool_as Write "$ESC/last-review.md" hicks)"
expect DENY  "main session may not write last-review.md" "$GATE" "$(tool_main Write "$ESC/last-review.md")"
expect ALLOW "apone writes last-review.md"               "$GATE" "$(tool_as Write "$ESC/last-review.md" apone)"
expect ALLOW "relative path, apone"                      "$GATE" "$(tool_as Write ".claude/memory/workspace/escalation/last-review.md" apone)"
expect ALLOW "unrelated file write"                      "$GATE" "$(tool_as Write "$PROJ/src/a.js" hicks)"

# Incomplete checks produce nothing.
expect ALLOW "empty input"                               "$GATE" ""
expect ALLOW "input is not JSON"                         "$GATE" "{{{"
rm -rf "$ESC"; mkdir -p "$ESC"; : >"$ESC/ledger.log"; chmod 000 "$ESC/ledger.log"
expect ALLOW "unreadable ledger: skip, do not refuse"    "$GATE" "$(launch vasquez 'Escalate')"
chmod 600 "$ESC/ledger.log"
OUT="$(printf '%s' "$(launch vasquez x)" | PATH="$NOJQ" sh "$GATE" 2>/dev/null)"; RC=$?
if [ -z "$OUT" ] && [ "$RC" -eq 0 ]; then PASS=$((PASS + 1)); echo "ok    ALLOW no jq on PATH (@vasquez)"; else FAIL=$((FAIL + 1)); echo "FAIL  gate no jq: rc=$RC out=$OUT"; fi

rm -rf "$PROJ" "$NOJQ"
echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]

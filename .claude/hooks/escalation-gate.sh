#!/bin/sh
#
# escalation-gate.sh
#
# @vasquez (senior developer) is escalation only. This hook refuses any launch of @vasquez
# until the escalation condition is on record: the same CRITICAL finding reported by @apone
# after junior fix round 1 AND again after junior fix round 2.
#
# PreToolUse, registered in .claude/settings.json on Agent|Task (subagent launches) and on
# Edit|Write|MultiEdit|NotebookEdit (to protect its own records).
#
# The record lives in .claude/memory/workspace/escalation/ — scratch space, archived with the
# rest of the workspace when a new mission starts, so the count resets per mission.
#
#   last-review.md  Written by @apone at the end of every review: one line per CRITICAL
#                   finding still open, "CRITICAL: <short-key>", or "CRITICAL: none".
#                   Only @apone may write it (this hook refuses Edit/Write from anyone else).
#   ledger.log      Written only by this hook. Never edited by an agent. One line per event:
#                     FIX-ROUND <1|2> <utc>                   a junior fix round was launched
#                     REVIEW <utc> critical=<key,key|none>    a review result was collected
#   reviews/        Each collected last-review.md, kept for inspection.
#
# What happens on every subagent launch, in order:
#   1. Collect. If last-review.md exists, its CRITICAL lines become one REVIEW line in the
#      ledger and the file moves to reviews/. The review it records finished before this
#      launch, so the ledger stays in true order.
#   2. Count. If the launch is @hicks and the brief says "fix round 1 of 2" or
#      "fix round 2 of 2" (the wording the lifecycle already requires), a FIX-ROUND line is
#      appended.
#   3. Gate. If the launch is @vasquez, the ledger must show a CRITICAL key in a review after
#      FIX-ROUND 1 and the same key in a review after FIX-ROUND 2. Otherwise it is refused,
#      with a reason naming what is missing. Once the condition holds it stays true for the
#      rest of the mission, so @vasquez's own fix rounds are not blocked.
#
# Failing safe — "an incomplete check produces nothing":
#   No jq, empty or non-JSON input, a ledger that exists but cannot be read, or a ledger write
#   that fails: the hook prints nothing on stdout and exits 0. It never refuses with a reason
#   it could not establish. A one-line note goes to stderr (Claude Code's debug output).
#   This means a broken install lets @vasquez through rather than wrongly blocking the
#   mission. The README says so.
#
# A refusal prints a permissionDecision "deny" object on stdout, the reason on stderr, and
# exits 2, the same shape qa-guard.sh uses.

skip() {
  printf '[escalation-gate.sh] check skipped: %s\n' "$1" >&2
  exit 0
}

deny() {
  msg="escalation-gate: $1"
  if ! jq -n -c --arg r "$msg" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"escalation-gate: refused; see stderr for the reason."}}'
  fi
  printf '%s\n' "$msg" >&2
  exit 2
}

# Project root: trust CLAUDE_PROJECT_DIR, else two levels above this script.
if [ -n "$CLAUDE_PROJECT_DIR" ]; then
  ROOT="$CLAUDE_PROJECT_DIR"
else
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  ROOT="$(dirname "$(dirname "$SCRIPT_DIR")")"
fi

command -v jq >/dev/null 2>&1 || skip "jq not found on PATH"
command -v awk >/dev/null 2>&1 || skip "awk not found on PATH"

INPUT="$(cat)"
[ -n "$INPUT" ] || skip "no hook input on stdin"
printf '%s' "$INPUT" | jq -e 'type == "object"' >/dev/null 2>&1 || skip "hook input is not a JSON object"

TOOL="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)"
AGENT_TYPE="$(printf '%s' "$INPUT" | jq -r '.agent_type // empty' 2>/dev/null)"

DIR="$ROOT/.claude/memory/workspace/escalation"
LEDGER="$DIR/ledger.log"
MARKER="$DIR/last-review.md"
NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# --- File tools: protect the ledger and the reviewer's marker. ---
case "$TOOL" in
  Edit | Write | MultiEdit | NotebookEdit)
    TARGET="$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' 2>/dev/null)"
    [ -n "$TARGET" ] || exit 0
    case "$TARGET" in
      /*) ;;
      *) TARGET="$ROOT/$TARGET" ;;
    esac
    # Lexical clean-up: collapse "//" and "/./". A path with ".." is judged by its name alone.
    TARGET="$(printf '%s' "$TARGET" | sed -e 's#//*#/#g' -e 's#/\./#/#g')"
    case "$(basename "$TARGET")" in
      ledger.log)
        case "$TARGET" in
          */.claude/memory/workspace/escalation/ledger.log)
            deny "ledger.log is written only by escalation-gate.sh. Agents never edit it; @apone records reviews in last-review.md."
            ;;
        esac
        ;;
      last-review.md)
        case "$TARGET" in
          */.claude/memory/workspace/escalation/last-review.md)
            [ "$AGENT_TYPE" = "apone" ] && exit 0
            deny "last-review.md records @apone's review result and only @apone writes it."
            ;;
        esac
        ;;
    esac
    exit 0
    ;;
  Agent | Task) ;;
  *) exit 0 ;;
esac

SUBAGENT="$(printf '%s' "$INPUT" | jq -r '.tool_input.subagent_type // empty' 2>/dev/null)"
PROMPT="$(printf '%s' "$INPUT" | jq -r '.tool_input.prompt // empty' 2>/dev/null)"

# A ledger we cannot read or write means we cannot keep or check the record.
if [ -e "$LEDGER" ] && { [ ! -r "$LEDGER" ] || [ ! -w "$LEDGER" ]; }; then
  skip "ledger.log exists but is not readable and writable"
fi

# --- 1. Collect a finished review. ---
if [ -f "$MARKER" ]; then
  if [ -r "$MARKER" ]; then
    KEYS="$(awk '
      {
        line = $0
        if (tolower(line) !~ /^[[:space:]]*[-*]?[[:space:]]*critical[[:space:]]*:/) next
        sub(/^[^:]*:[[:space:]]*/, "", line)
        line = tolower(line)
        gsub(/[`*]/, "", line)
        sub(/[[:space:]]+$/, "", line)
        gsub(/[^a-z0-9._-]+/, "-", line)
        sub(/^-+/, "", line); sub(/-+$/, "", line)
        if (line == "" || line == "none") next
        if (!(line in seen)) { seen[line] = 1; out = out (out == "" ? "" : ",") line }
      }
      END { print (out == "" ? "none" : out) }
    ' "$MARKER" 2>/dev/null)" || skip "could not read last-review.md"
    mkdir -p "$DIR/reviews" 2>/dev/null || skip "could not create the reviews folder"
    printf 'REVIEW %s critical=%s\n' "$NOW" "$KEYS" >>"$LEDGER" 2>/dev/null || skip "could not append to ledger.log"
    mv "$MARKER" "$DIR/reviews/review-$(date -u +%Y%m%dT%H%M%SZ)-$$.md" 2>/dev/null \
      || skip "could not move last-review.md into reviews/"
  else
    skip "last-review.md exists but cannot be read"
  fi
fi

# --- 2. Count a junior fix round. ---
if [ "$SUBAGENT" = "hicks" ]; then
  ROUND="$(printf '%s' "$PROMPT" | tr 'A-Z' 'a-z' | grep -oE 'fix round [12] of 2' | head -1 | awk '{ print $3 }')"
  if [ -n "$ROUND" ]; then
    mkdir -p "$DIR" 2>/dev/null || skip "could not create the escalation folder"
    printf 'FIX-ROUND %s %s\n' "$ROUND" "$NOW" >>"$LEDGER" 2>/dev/null || skip "could not append to ledger.log"
  fi
  exit 0
fi

# --- 3. Gate @vasquez. ---
[ "$SUBAGENT" = "vasquez" ] || exit 0

VERDICT="unknown"
if [ -f "$LEDGER" ]; then
  VERDICT="$(awk '
    # seg 0: before fix round 1. seg 1: after fix round 1. seg 2: after fix round 2.
    $1 == "FIX-ROUND" && $2 == "1" { seg = 1; delete after1; r1 = 1; r2 = 0; next }
    $1 == "FIX-ROUND" && $2 == "2" { if (seg >= 1) { seg = 2; r2 = 1 } ; next }
    $1 == "REVIEW" {
      k = $3; sub(/^critical=/, "", k)
      if (k == "none" || k == "") { if (seg == 1) rev1 = 1; if (seg == 2) rev2 = 1; next }
      n = split(k, keys, ",")
      for (i = 1; i <= n; i++) {
        if (seg == 1) { after1[keys[i]] = 1; rev1 = 1 }
        if (seg == 2) { rev2 = 1; if (keys[i] in after1) hit = keys[i] }
      }
    }
    END {
      if (hit != "") { print "open " hit; exit }
      if (!r1) { print "rounds0"; exit }
      if (!r2) { print "rounds1"; exit }
      if (!rev2) { print "noreview2"; exit }
      print "norepeat"
    }
  ' "$LEDGER" 2>/dev/null)" || skip "could not read ledger.log"
else
  VERDICT="rounds0"
fi

case "$VERDICT" in
  open\ *)
    exit 0
    ;;
  rounds0)
    deny "@vasquez is escalation only and no junior fix round is on record. Send the work, or the fix, to @hicks; a fix brief says \"fix round 1 of 2\"."
    ;;
  rounds1)
    deny "@vasquez is escalation only and only junior fix round 1 of 2 is on record. Send the next fix to @hicks as \"fix round 2 of 2\"."
    ;;
  noreview2)
    deny "@vasquez is escalation only. Junior fix round 2 of 2 is on record but no @apone review after it has been collected. Run the @apone review of that fix first; @apone records it in .claude/memory/workspace/escalation/last-review.md."
    ;;
  norepeat)
    deny "@vasquez is escalation only. No CRITICAL that @apone reported after fix round 1 is still reported after fix round 2. Do not start a third junior round: record any remaining findings, or stop and ask the operator."
    ;;
  *)
    skip "could not work out the escalation state"
    ;;
esac

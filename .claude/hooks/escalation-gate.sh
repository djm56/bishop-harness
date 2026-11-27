#!/bin/sh
#
# escalation-gate.sh
#
# @vasquez (senior developer) is escalation only. This hook refuses any launch of @vasquez
# until an escalation trigger is on record. Either trigger opens the gate:
#   severity trigger  the same CRITICAL finding reported by @apone after junior fix round 1
#                     AND again after junior fix round 2.
#   round trigger     two junior fix rounds completed on this mission, whatever the severity
#                     of the findings: FIX-ROUND 1, FIX-ROUND 2, and an @apone review after
#                     round 2.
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
#                     ESCALATION <utc> trigger=severity key=<key>   @vasquez was allowed, severity trigger
#                     ESCALATION <utc> trigger=rounds               @vasquez was allowed, round trigger
#                   The ESCALATION line is the observable record of an allow, one per allowed
#                   @vasquez launch. It is informational: the gate ignores it when judging triggers.
#                   Once a severity key has opened the gate, later ESCALATION lines in the same
#                   mission may still show that earlier key, because a trigger stays true for the
#                   mission.
#   reviews/        Each collected last-review.md, kept for inspection.
#
# What happens on every subagent launch, in order:
#   1. Collect. If last-review.md exists, its CRITICAL lines become one REVIEW line in the
#      ledger and the file moves to reviews/. The review it records finished before this
#      launch, so the ledger stays in true order.
#   2. Count. If the launch is @hicks and the brief says "fix round 1 of 2" or
#      "fix round 2 of 2" (the wording the lifecycle already requires), a FIX-ROUND line is
#      appended. A brief naming both indexes logs the highest. A new FIX-ROUND 1 only starts a
#      new severity cycle; it never clears a trigger that already holds.
#   3. Gate. If the launch is @vasquez, the ledger must show one of two triggers. Severity:
#      a CRITICAL key in a review after FIX-ROUND 1 and the same key in a review after
#      FIX-ROUND 2. Rounds: FIX-ROUND 1, FIX-ROUND 2 and at least one review after
#      FIX-ROUND 2, with any content. The round trigger covers the severity trigger, which
#      needs the same three events; the severity key is still detected so the log can say
#      which trigger held. Otherwise the launch is refused, with a reason naming what is
#      missing. Once a trigger holds it stays true for the rest of the mission, so
#      @vasquez's own fix rounds are not blocked. An allow appends one ESCALATION line to the
#      ledger before exiting 0; if that append fails the launch is still allowed.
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
  ROUND="$(printf '%s' "$PROMPT" | tr 'A-Z' 'a-z' | grep -oE 'fix round [12] of 2' | awk '{ print $3 }' | sort -n | tail -1)"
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
    $1 == "FIX-ROUND" && $2 == "1" { seg = 1; delete after1; r1 = 1; next }
    $1 == "FIX-ROUND" && $2 == "2" { if (seg >= 1) { seg = 2; r2 = 1 } ; next }
    # ESCALATION lines (and anything else) match no rule and are ignored.
    $1 == "REVIEW" {
      k = $3; sub(/^critical=/, "", k)
      if (k == "none" || k == "") { if (seg == 2) rev2 = 1; next }
      n = split(k, keys, ",")
      for (i = 1; i <= n; i++) {
        if (seg == 1) after1[keys[i]] = 1
        if (seg == 2) { rev2 = 1; if (keys[i] in after1) hit = keys[i] }
      }
    }
    END {
      if (!r1) { print "rounds0"; exit }
      if (!r2) { print "rounds1"; exit }
      if (!rev2) { print "noreview2"; exit }
      if (hit != "") { print "severity " hit; exit }
      print "rounds"
    }
  ' "$LEDGER" 2>/dev/null)" || skip "could not read ledger.log"
else
  VERDICT="rounds0"
fi

case "$VERDICT" in
  severity\ *)
    # Log the allow; a failed write must not block the launch. The fallback branch is
    # defensive and no test can reach it: the writability check near the top already skips
    # when the ledger is not writable, so the append can only fail here on a full disk or a race.
    printf 'ESCALATION %s trigger=severity key=%s\n' "$NOW" "${VERDICT#severity }" >>"$LEDGER" 2>/dev/null \
      || printf '[escalation-gate.sh] could not log ESCALATION line\n' >&2
    exit 0
    ;;
  rounds)
    # Same defensive fallback as above; no test can reach it.
    printf 'ESCALATION %s trigger=rounds\n' "$NOW" >>"$LEDGER" 2>/dev/null \
      || printf '[escalation-gate.sh] could not log ESCALATION line\n' >&2
    exit 0
    ;;
  rounds0)
    deny "@vasquez is escalation only and no junior \"fix round 1 of 2\" is on record. Send the work, or the fix, to @hicks; a fix brief says \"fix round 1 of 2\"."
    ;;
  rounds1)
    deny "@vasquez is escalation only and only junior fix round 1 of 2 is on record. Send the next fix to @hicks as \"fix round 2 of 2\"."
    ;;
  noreview2)
    deny "@vasquez is escalation only. Junior fix round 2 of 2 is on record but no @apone review after it has been collected. Run the @apone review of that fix first; @apone records it in .claude/memory/workspace/escalation/last-review.md."
    ;;
  *)
    skip "could not work out the escalation state"
    ;;
esac

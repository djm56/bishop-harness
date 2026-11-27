#!/bin/sh
#
# orchestrator-guard.sh
#
# Bishop does not change files. This hook makes that a refusal instead of a request.
#
# PreToolUse, registered in .claude/settings.json on Edit|Write|MultiEdit|NotebookEdit|Bash.
# It acts only on the orchestrator. Every other caller passes straight through.
#
# How it tells the orchestrator from a subagent:
#   Claude Code adds `agent_id` to the hook input only when the hook fires inside a
#   subagent (a Task/Agent worker such as @hicks). The main thread never carries it.
#   `agent_type` is set inside subagents, and on the main thread only when the session was
#   started with `claude --agent <name>`. So the orchestrator is: no `agent_id`, and
#   `agent_type` either absent or "bishop". A session started with `--agent hicks` is
#   treated as Hicks, which is the supported way to work on the harness by hand.
#
# What it refuses for the orchestrator:
#   - Edit, Write, MultiEdit, NotebookEdit — always, except plan files under
#     ~/.claude/plans/ (Claude Code's plan mode writes there).
#   - Bash commands that write: output redirects (other than to /dev/null and fd copies such
#     as 2>&1), file commands (rm, mv, cp, tee, touch, mkdir, ln, chmod, ...), in-place
#     edits (sed -i), find -delete, curl -o, wget, inline interpreter code (bash -c,
#     python -c, perl -e, eval, ...), package managers and build tools, and git
#     subcommands that change the repository. Read-only git (status, log, diff, show,
#     blame, ...) stays allowed.
#
# It is a guard, not a sandbox. It reads the command text; it cannot see what a script file
# does when run, or a write hidden inside a quoted awk program it does not recognise. The
# README lists the gaps.
#
# Failing safe — "an incomplete check produces nothing":
#   No jq, empty input, input that is not a JSON object, or a missing awk: the hook prints
#   nothing on stdout and exits 0, so the call goes ahead exactly as if the hook were not
#   installed. It never refuses with a reason it could not establish. A one-line note goes
#   to stderr, which Claude Code shows only in its debug output.
#
# A refusal prints a permissionDecision "deny" object on stdout, the same reason on stderr,
# and exits 2 — the same shape qa-guard.sh uses — so the reason reaches the model whichever
# channel Claude Code reads.

# skip <note>: the check could not run. Say so quietly and let the call through.
skip() {
  printf '[orchestrator-guard.sh] check skipped: %s\n' "$1" >&2
  exit 0
}

# deny <reason>: refuse the call with one actionable line.
deny() {
  msg="orchestrator-guard: $1"
  if ! jq -n -c --arg r "$msg" \
    '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  then
    printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"orchestrator-guard: refused; see stderr for the reason."}}'
  fi
  printf '%s\n' "$msg" >&2
  exit 2
}

command -v jq >/dev/null 2>&1 || skip "jq not found on PATH"
command -v awk >/dev/null 2>&1 || skip "awk not found on PATH"

INPUT="$(cat)"
[ -n "$INPUT" ] || skip "no hook input on stdin"
printf '%s' "$INPUT" | jq -e 'type == "object"' >/dev/null 2>&1 || skip "hook input is not a JSON object"

AGENT_ID="$(printf '%s' "$INPUT" | jq -r '.agent_id // empty' 2>/dev/null)"
AGENT_TYPE="$(printf '%s' "$INPUT" | jq -r '.agent_type // empty' 2>/dev/null)"
TOOL="$(printf '%s' "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)"

# Inside a subagent: not ours.
[ -z "$AGENT_ID" ] || exit 0

# Main thread of a session started as another agent (claude --agent hicks): not ours.
case "$AGENT_TYPE" in
  "" | bishop) ;;
  *) exit 0 ;;
esac

DELEGATE="Hand the change to @hicks (code) or @lambert (docs and state files)."

case "$TOOL" in
  Edit | Write | MultiEdit | NotebookEdit)
    TARGET="$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' 2>/dev/null)"
    # Plan mode writes its plan file with Write. That is not a project file.
    if [ -n "$HOME" ] && [ -n "$TARGET" ]; then
      case "$TARGET" in
        "$HOME"/.claude/plans/*)
          case "$TARGET" in
            *..*) ;;
            *) exit 0 ;;
          esac
          ;;
      esac
    fi
    deny "Bishop does not edit files ($TOOL refused). $DELEGATE"
    ;;
  Bash)
    CMD="$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' 2>/dev/null)"
    [ -n "$CMD" ] || skip "Bash call carried no command"
    ;;
  *)
    exit 0
    ;;
esac

# --- Bash: read the command text and look for anything that writes. ---
#
# The awk program below prints one line — the problem found — or nothing.
# 1. It walks the command character by character and builds a "skeleton": quoted text is
#    replaced by Q so a pattern inside quotes (grep "a|rm") is never mistaken for a command,
#    while $( ... ) and `...` inside double quotes are kept, because they run.
# 2. It looks for output redirects in the skeleton, after removing the harmless ones.
# 3. It splits the skeleton into simple commands and checks each command word.
REASON="$(CMD="$CMD" awk '
function base(w) { sub(/.*\//, "", w); return w }
function found(msg) { print msg; done = 1; exit }

BEGIN {
  c = ENVIRON["CMD"]
  n = length(c)
  sk = ""; st = 0; depth = 0; dqdepth = -1
  # st: 0 = plain, 1 = single quotes, 2 = double quotes, 3 = backticks opened inside double quotes
  for (i = 1; i <= n; i++) {
    ch = substr(c, i, 1)
    nx = substr(c, i + 1, 1)
    if (st == 1) { if (ch == "\047") st = 0; continue }
    if (st == 2) {
      if (ch == "\\") { i++; continue }
      if (ch == "\"") { st = 0; sk = sk "Q"; continue }
      if (ch == "$" && nx == "(") { sk = sk "\n"; i++; depth++; dqdepth = depth; st = 0; continue }
      if (ch == "`") { sk = sk "\n"; st = 3; continue }
      continue
    }
    if (st == 3) {
      if (ch == "`") { sk = sk "\n"; st = 2; continue }
      sk = sk ch; continue
    }
    # plain
    if (ch == "\\") { sk = sk "_"; i++; continue }
    if (ch == "\047") { st = 1; sk = sk "Q"; continue }
    if (ch == "\"") { st = 2; continue }
    if (ch == "$" && nx == "(") { sk = sk "$\n"; i++; depth++; continue }
    if (ch == "(") { depth++; sk = sk ch; continue }
    if (ch == ")") {
      if (depth == dqdepth) { sk = sk "\n"; depth--; dqdepth = -1; st = 2; continue }
      depth--; sk = sk ch; continue
    }
    if (ch == "`") { sk = sk "\n"; continue }
    sk = sk ch
  }

  # --- redirects ---
  r = sk
  gsub(/<<</, " ", r)
  gsub(/<<-?/, " ", r)
  gsub(/[0-9]*>&[0-9]+-?/, " ", r)
  gsub(/[0-9]*>&-/, " ", r)
  gsub(/(&|[0-9]*)>>?\|?[ \t]*\/dev\/(null|stderr|stdout|tty)/, " ", r)
  if (index(r, ">") > 0) found("an output redirect (> or >>) writes a file")

  # awk programs sit inside quotes, so check the raw text for awk writing files or running commands.
  if (c ~ /(^|[^A-Za-z0-9_])(g|n|m)?awk([^A-Za-z0-9_]|$)/ && (c ~ /system[ \t]*\(/ || c ~ /print[^;}]*>/ || c ~ /\|[ \t]*getline/))
    found("an awk program that writes files or runs commands")

  # --- simple commands ---
  s = sk
  gsub(/&&|\|\|/, "\n", s)
  gsub(/[;|&(){}!]/, "\n", s)
  nseg = split(s, seg, "\n")

  split("rm rmdir unlink mv cp tee touch mkdir ln chmod chown chgrp truncate dd install rsync scp shred patch mkfifo mknod split csplit unzip gunzip bunzip2 uncompress xz unxz zip ed ex vi vim nvim nano emacs", a, " ")
  for (k in a) WRITES[a[k]] = 1
  split("npm npx yarn pnpm bun pip pip3 pipx uv poetry conda brew port apt apt-get yum dnf apk make cmake ninja composer cargo rustup gem bundle mvn gradle docker podman kubectl helm terraform wp", b, " ")
  for (k in b) BUILDS[b[k]] = 1
  split("sh bash zsh dash ksh fish", d, " ")
  for (k in d) SHELLS[d[k]] = 1
  split("python python3 python2 node nodejs perl ruby php deno lua osascript", e, " ")
  for (k in e) INTERP[e[k]] = 1
  split("sudo doas env command builtin nohup time nice exec xargs then do else if elif while until", f, " ")
  for (k in f) WRAP[f[k]] = 1
  split("status log diff show blame rev-parse ls-files ls-tree grep describe shortlog cat-file rev-list whatchanged help version count-objects merge-base name-rev for-each-ref show-ref check-ignore var", g, " ")
  for (k in g) GITREAD[g[k]] = 1

  for (si = 1; si <= nseg; si++) {
    nw = split(seg[si], w, /[ \t]+/)
    j = 1
    while (j <= nw && w[j] == "") j++
    # skip variable assignments and wrappers (and the options that follow a wrapper)
    while (j <= nw) {
      if (w[j] ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { j++; continue }
      if (w[j] == "$") { j++; continue }
      if (base(w[j]) in WRAP) {
        if (base(w[j]) == "command" && (w[j+1] == "-v" || w[j+1] == "-V")) { j = nw + 1; break }
        j++
        while (j <= nw && w[j] ~ /^-/) j++
        continue
      }
      break
    }
    if (j > nw) continue
    v = base(w[j])
    if (v == "") continue

    if (v in WRITES) found("`" v "` changes files")
    if (v in BUILDS) found("`" v "` installs, builds or deploys; that is a developer step")
    if (v == "eval" || v == "source" || v == ".") found("`" v "` runs code the guard cannot inspect")
    if (v == "wget") found("`wget` downloads to a file")
    if (v == "gofmt" || v == "go") {
      for (m = j + 1; m <= nw; m++) {
        if (v == "gofmt" && w[m] ~ /^-[a-z]*w/) found("`gofmt -w` rewrites files")
        if (v == "go" && w[m] ~ /^(build|install|get|mod|generate|run|clean|test|fmt|work)$/) found("`go " w[m] "` builds or changes files")
      }
    }
    if (v == "tar") {
      if (w[j+1] ~ /^-?[A-Za-z]*[xcru]/ || w[j+1] ~ /^--(extract|create|append|update)/) found("`tar` extracting or creating an archive writes files")
    }
    if (v in SHELLS) {
      for (m = j + 1; m <= nw; m++) if (w[m] ~ /^-[A-Za-z]*c[A-Za-z]*$/) found("`" v " -c` runs inline code the guard cannot inspect")
    }
    if (v == "osascript") found("`osascript` runs scripts the guard cannot inspect")
    if (v in INTERP) {
      # The flag letters that mean "run this inline code" differ per interpreter.
      # perl -c and ruby -c only check syntax, so they stay allowed.
      fl = "c"
      if (v ~ /^(node|nodejs|deno)$/) fl = "ep"
      if (v == "perl") fl = "eEi"
      if (v == "ruby") fl = "ei"
      if (v == "php") fl = "r"
      if (v == "lua") fl = "e"
      for (m = j + 1; m <= nw; m++) {
        if (w[m] == "-") found("`" v " -` runs code from standard input, which can write files")
        if (w[m] ~ /^-[A-Za-z]+$/ && w[m] !~ /^--/) {
          for (q = 2; q <= length(w[m]); q++) if (index(fl, substr(w[m], q, 1)) > 0) found("`" v " " w[m] "` runs inline code, which can write files")
        }
        if (v == "deno" && w[m] == "eval") found("`deno eval` runs inline code, which can write files")
      }
    }
    if (v == "sed" || v == "gsed") {
      for (m = j + 1; m <= nw; m++) if (w[m] ~ /^-[A-Za-z]*i/ || w[m] ~ /^--in-place/) found("`sed -i` edits files in place")
    }
    if (v == "find") {
      for (m = j + 1; m <= nw; m++) {
        if (w[m] == "-delete") found("`find -delete` deletes files")
        if (w[m] ~ /^-fprint/ || w[m] == "-fls") found("`find " w[m] "` writes a file")
        if (w[m] ~ /^-(exec|execdir|ok|okdir)$/) {
          x = base(w[m+1])
          if ((x in WRITES) || (x in BUILDS) || (x in SHELLS) || (x in INTERP)) found("`find " w[m] " " x "` changes files")
          if (x == "sed") { for (q = m + 2; q <= nw; q++) if (w[q] ~ /^-[A-Za-z]*i/) found("`find -exec sed -i` edits files in place") }
        }
      }
    }
    if (v == "curl") {
      for (m = j + 1; m <= nw; m++) if (w[m] ~ /^-[A-Za-z]*[oO][A-Za-z]*$/ || w[m] ~ /^--(output|remote-name|output-dir|create-dirs)/) found("`curl` saving to a file")
    }
    if (v == "git") {
      m = j + 1
      while (m <= nw) {
        if (w[m] == "-C" || w[m] == "-c") { m += 2; continue }
        if (w[m] ~ /^-/) { m++; continue }
        break
      }
      sub_ = w[m]
      if (sub_ == "") continue
      if (sub_ in GITREAD) continue
      ok = 0
      if (sub_ == "branch") {
        ok = 1
        for (q = m + 1; q <= nw; q++) {
          if (w[q] ~ /^-(d|D|m|M|c|C|f|u)$/ || w[q] ~ /^--(delete|move|copy|force|set-upstream|unset-upstream|edit-description|track)/) ok = 0
          if (w[q] !~ /^-/ && w[q-1] !~ /^(--list|-l|--contains|--merged|--no-merged|--points-at|--sort|--format)$/ && w[q] != "") ok = 0
        }
      }
      if (sub_ == "remote") ok = (w[m+1] == "" || w[m+1] == "-v" || w[m+1] == "show" || w[m+1] == "get-url")
      if (sub_ == "config") { for (q = m + 1; q <= nw; q++) if (w[q] ~ /^(--get|--get-all|--get-regexp|--list|-l|--show-origin)$/) ok = 1 }
      if (sub_ == "tag") ok = (w[m+1] == "" || w[m+1] == "-l" || w[m+1] == "--list" || w[m+1] == "-n")
      if (sub_ == "stash") ok = (w[m+1] == "list" || w[m+1] == "show")
      if (sub_ == "worktree") ok = (w[m+1] == "list")
      if (sub_ == "reflog") ok = (w[m+1] == "" || w[m+1] == "show")
      if (sub_ == "notes") ok = (w[m+1] == "" || w[m+1] == "list" || w[m+1] == "show")
      if (!ok) found("`git " sub_ "` changes the repository; Bishop only reads it (status, log, diff, show, blame)")
    }
  }
}
' 2>/dev/null)"
AWK_RC=$?

# awk could not run the program: the check is incomplete, so it produces nothing.
[ "$AWK_RC" -eq 0 ] || skip "awk failed while reading the command"

if [ -n "$REASON" ]; then
  deny "Bishop does not change files — $REASON. $DELEGATE"
fi

exit 0

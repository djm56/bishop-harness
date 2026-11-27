---
name: mission-lifecycle
description: "Single canonical source of truth for how missions flow through the system. Covers mission IDs, the state-update contract, agent delegation rules, the code-quality pipeline, and findings/learning. Referenced by Bishop, commands, and the doc writer (lambert)."
---

# The Mission Lifecycle

This is the **one canonical reference** for how missions run. Where any other document disagrees with this file, this file wins.

Every agent and command that does work follows what's below.

---

## What This Covers

The full lifecycle — the `/mission` path that `@bishop` drives. It applies to every mission the harness runs: durable session state (`CURRENT-MISSION.md`, `FLIGHT-RECORDER.md`, `MISSION-ARCHIVE.md`, `missions/mission-[id]/`), a sync after every step, and the learning pass at the end. The **Delegation Contract** below rides along with it: junior starts all implementation, reviewer checks every step, senior stays in reserve.

---

## Terms

- **Logical plan step** — a numbered step in Bishop's plan. One step is one delegation to one sub-agent (e.g. "Step 2: @hicks — implement feature X").
- **State-sync delegation** — the required checkpoint handed to @lambert (doc writer) right after each logical step. It may go unnumbered in the written plan, but it is never optional at runtime. It is not itself a numbered step: it takes no sync of its own, and its sign-off reads `STATE-SYNC [N] COMPLETE`, where `[N]` is the step being synced. Its own IMPROVEMENT-NOTE is carried by the next step's sync.
- **Code-producing step** — any step that creates or changes files outside `.claude/`.

### Three Kinds Of Not Done

When you check a tracker against what's actually on disk, three different things look identical if you file them all as "not started". Name them apart:

- **not done** — planned, then deferred or never begun.
- **done but untracked** — the step finished and the code is there, but its state-sync never happened. A gap in the ceremony, not in the work.
- **never in plan** — code on disk with no step in `PROGRESS.md` or `BRIEF.md` that accounts for it. Delivery nobody recorded.

The three have different fixes. Collapsing them into one label loses the only information that tells you which fix applies.

---

## Mission IDs

Every `/mission` run gets its own ID, shaped **`mission-YYYYMMDD-NN`**:

- `YYYYMMDD` — the day the mission was created, in **UTC**. Same clock as the timestamps in `FLIGHT-RECORDER.md` and `MISSION-ARCHIVE.md`, so nothing has to be converted to work out the sequence.
- `NN` — a zero-padded counter **scoped to that UTC day**. Starts at `01`, goes up by one per mission created that day, and resets to `01` when the UTC date rolls over.

So: `mission-20260711-01` → `mission-20260711-02` (same UTC day) → `mission-20260712-01` (next day, reset).

### Working Out The Next One

Bishop derives the ID before delegating anything, and does it deterministically:

1. `date` = today's UTC date as `YYYYMMDD`.
2. Find the highest `NN` already taken for `date`, looking at **both**:
   - folders matching `.claude/memory/missions/mission-<date>-*`, and
   - rows mentioning `mission-<date>-*` in `.claude/memory/state/FLIGHT-RECORDER.md` and `.claude/memory/state/MISSION-ARCHIVE.md`.
3. `NN` = highest found + 1. Nothing found for `date` means `NN` = `01`. Zero-pad to two digits.

**Why both places.** Stale-mission cleanup deletes finished mission folders, but `FLIGHT-RECORDER.md` and `MISSION-ARCHIVE.md` are append-only and keep the record. Checking the logs as well as the folders is what guarantees a retired ID never comes back around — a reused ID makes the audit trail ambiguous, which is the one thing the journal exists to prevent. On a day that somehow passes 99 missions, carry on with three digits (`100`, `101`, …).

The ID belongs to Bishop, not to the agent creating the folder. Nobody invents their own scheme.

### Central Mode — When bishop-memory Owns The ID

Which route applies is decided by `.claude/bishop-memory.conf` at the project root. Read it before deriving anything.

- **No file, or `BISHOP_MEMORY_MODE=standalone`** — derive the ID locally exactly as described above. Nothing else changes and bishop-memory need not be running.
- **`BISHOP_MEMORY_MODE=central`** — the ID is allocated, not derived. Call the `mission_allocate` MCP tool with the mission `title`. It returns the ID and registers the mission in one atomic operation, which is what makes duplication impossible: the row holding the ID is created in the same transaction that computed it. The owning harness comes from the project-scope MCP registration, so it does not need passing.
- **If bishop-memory is unreachable in central mode, stop and tell the operator. Never fall back to local derivation.** State the reason plainly: local derivation is right for one harness and wrong for several — two harnesses both compute the same `NN` — and a reused ID makes the audit trail ambiguous, which is the one thing the journal exists to prevent. A blocked mission start is recoverable; a duplicate ID in an append-only journal is not.

**Central mode carries two obligations.** The ID is allocated at mission start via `mission_allocate`. The reconciler runs at mission close via the script in step 10 of the Closing Checklist below. Between them, a hook mirrors journal rows and mission steps continuously, so the journal and steps stay current — the reconciler at mission close acts as a backstop for all structured tables (mission steps, findings, patterns, service records) and the full reconcile ensures everything is in sync with the Markdown truth.

---

## The State-Sync Contract

### Who Does What

- **Bishop** decides what changed and what happens next.
- **@lambert** does the writing, on Bishop's delegation.
- @lambert updates all three state files (PROGRESS.md, CURRENT-MISSION.md, FLIGHT-RECORDER.md) — plus `findings-scratch.md` where the step's IMPROVEMENT-NOTE wasn't `none` — in **one delegation**, never as separate ones.

### The Sync Targets

Every sync touches three mandatory targets, plus a conditional fourth:

| File | What changes |
|------|--------------|
| `.claude/memory/state/FLIGHT-RECORDER.md` | One appended row — the primary continuity record: Timestamp \| Mission ID \| Step \| Agent \| Event \| Note. Event is `step-sync`. This row is the authoritative record that the sync happened. |
| `.claude/memory/state/CURRENT-MISSION.md` | The live pointer: mission id, status, owner, next action, last-updated timestamp, blockers. |
| `.claude/memory/missions/mission-[id]/PROGRESS.md` | The finished step marked done. The plan and its live status live here. |
| `.claude/memory/workspace/findings-scratch.md` | Conditional. Where the step's IMPROVEMENT-NOTE was not `none`, the note appended verbatim as `**Step [N] — @agent —** note`. Nothing to append when the note was `none`, and the sync confirmation says which. |

### The Audit Journal

`.claude/memory/state/FLIGHT-RECORDER.md` is the primary continuity record and the source of truth for a mission's history. One row per state-sync delegation. Schema is in `.claude/templates/state/STATE-FILE-TEMPLATE.md` — Timestamp | Mission ID | Step | Agent | Event | Note. Event is `step-sync`, timestamp is the moment of the sync in `YYYY-MM-DD HH:MM UTC`, Note carries brief context. It isn't a side note; it's the record.

### Checking The Row You Just Wrote

A corrupt journal row is worse than a missing one — it reads as history. So after appending to `FLIGHT-RECORDER.md`, @lambert re-reads the row it just wrote and confirms four things:

1. **Both pipes are there.** The row starts with `|` and ends with `|`. A row missing its leading or trailing pipe isn't a table row at all, and counting cells will not catch it.
2. **Exactly six cells.** Split on `|` and count: Timestamp, Mission ID, Step, Agent, Event, Note. More than six means an unescaped `|` got into the Note and split the cell. Fix it now.
3. **The timestamp is whole.** Exactly `YYYY-MM-DD HH:MM UTC`, 24-hour. A bare date with no time (`2026-07-24 UTC`) is invalid. Never invent a time, never estimate one, never carry one forward from earlier in the conversation — a fabricated timestamp in an audit journal does more damage than a visible gap.
4. **Time moves forward.** The new row's timestamp is greater than or equal to the row above it. If it's earlier, the row was inserted into the middle of the file rather than appended, and the journal's ordering — the only thing making it a journal — is broken.

That check is reported as part of the sync confirmation. A failed check gets corrected and re-verified before the sync is called done.

**One tool constraint.** Append the row with Write or Edit — never a shell heredoc. A heredoc writes `\|` as a literal backslash followed by a pipe, which defeats the escape, splits the cell, and produces exactly the corruption the escape existed to stop.

### Timing

| Trigger | What happens |
|---------|--------------|
| **Mission start** — before step 1 of a genuinely new mission | Build `missions/mission-[id]/BRIEF.md` and `PROGRESS.md` from `.claude/templates/mission/MISSION-TEMPLATE.md`, copied exactly — same headings, order, structure. Fill in the planned-step rows in `PROGRESS.md`; the plan lives there. Initialize `CURRENT-MISSION.md` with the new mission id and status `in-progress`. Confirm `FLIGHT-RECORDER.md` exists. Clear `.claude/memory/workspace/` — but only once you've confirmed the previous mission is complete or deliberately replaced, and clear it in the sense defined under The Scratch Workspace below: archive, don't delete. That item needs a shell, so it only goes to an agent whose `tools:` list names Bash — an agent file with no `tools:` line inherits everything rather than being restricted, and does not satisfy this check until its list is written. |
| **After EVERY numbered step** | Hand a state-sync to @lambert: append the FLIGHT-RECORDER.md row, update the CURRENT-MISSION.md pointer, mark the step done in PROGRESS.md, and — where the step's IMPROVEMENT-NOTE wasn't `none` — append it to `findings-scratch.md`. Three mandatory targets plus the conditional fourth, one delegation. Mandatory — and handed over **in the same turn as the step report that triggered it**. A sync mentioned in a closing sentence and left for the next turn has been skipped, not started. The step went to `in-progress` when its brief was delegated; the sync is what marks it `done`. |
| **Operator-injected step** — scope the operator adds mid-mission | The PROGRESS.md row goes in **before** the work is delegated: status `in-progress`, note `(operator-directed, injected HH:MM UTC)`. From there it takes the same per-step sync as anything else. A row backfilled afterwards is a record repaired rather than a record kept — for the whole time the work was in flight, the state on disk didn't mention it. Urgency is the reason to write the row, not the excuse for skipping it; it costs one delegation. |
| **Bishop-injected step** — a cleanup, correction, or remediation Bishop orders, including work arising from the closing tracker check | The PROGRESS.md row goes in **before** the work is delegated: status `in-progress`, note `(bishop-directed, injected HH:MM UTC)`. From there it takes the same per-step sync as anything else. This applies after the final numbered step as much as during the plan — remediation found by the closing tracker check is a step, and the plan grows by one. A deliverable changed with no row and no sync row is the unrecorded work that check exists to catch. |
| **Step resumed mid-flight** — picked up from an agent's transcript rather than restarted | The resuming agent opens with a state report saying what it had and hadn't written to disk before the interruption. The step isn't synced done until that report exists, or the next step has to work it out from scratch. |
| **Mission completion** — after the final step | Run the learning pass (BLOCKING). Only then set `CURRENT-MISSION.md` to complete. Only then append to `MISSION-ARCHIVE.md`. |

### The Sync Rewrites; It Doesn't Copy

The CURRENT-MISSION.md update is a rewrite of what has stopped being true, not a transcription of the previous version with a new timestamp.

Any sentence anywhere in the file describing something as outstanding, pending, awaiting a decision, or blocked gets re-checked against what the intervening steps actually did, and rewritten or removed where they closed it. Finishing the work does not update the sentence calling it unfinished. A sentence carried forward unchanged invites the next reader to re-decide something already settled — and because it sits in the state file, it reads as authoritative while being wrong. Say so in the sync delegation, so the receiver performs the re-check instead of copying the text.

### The Scratch Workspace

- During a mission, any agent may create, update, edit, delete, and organise files under `.claude/memory/workspace/`.
- The structure inside it is deliberately unconstrained.
- It's temporary and scoped to the mission: drafts, checklists, scratch notes, analysis, review write-ups while work is in flight.
- When the active mission is `in-progress` or `blocked`, everything in there survives across sessions and counts as valid context on resume.
- The canonical files stay canonical regardless: `PROGRESS.md` (plan and step status), `CURRENT-MISSION.md` (live pointer), `FLIGHT-RECORDER.md` (continuity record).
- Clearing happens only at confirmed new-mission initialization, and **clearing means archiving**: keep `.gitkeep` and `README.md` in place, **move** every other file and folder (screenshots and QA evidence included) except `findings-scratch.md` and existing `archive-mission-*` folders into `.claude/memory/workspace/archive-mission-[id]/`. Nothing is deleted — a workspace file is sometimes the only copy of a deliverable that never shipped. The evidence that this ran is the `ls -la` of the directory afterwards, returned with the confirmation. A claim on its own doesn't satisfy it.
  - `findings-scratch.md` is **copied, not moved**: `cp` it into `archive-mission-[id]/`, then reset the live file in place with Edit so it holds only the fresh header — `# Findings Scratch — mission-[id]`, a blank line, then `IMPROVEMENT-NOTE findings collected per step. Consolidated in the closing learning pass.` The file has to be Read before the Edit. It is never recreated with the Write tool. Claude Code's Write tool carries an undocumented subagent guard (input validation, not a permission rule — no allow rule or setting lifts it) that refuses any subagent Write whose file name matches `^(REPORT|SUMMARY|FINDINGS|ANALYSIS).*\.md$`, case-insensitive, with "Subagents should return findings as text, not write report files." Only the name counts — content, heading and folder make no difference. `findings-scratch.md` matches, so a move-then-recreate init blocks every time. Edits to the existing file pass. Observed in Claude Code v2.1.311; re-check after each upgrade, as the pattern may change. If the file is missing, create it with a shell `printf` redirect instead.
  - This exception is scoped to `findings-scratch.md`, a sanctioned scratch collector, and the operator approved it. It is not a general route around the subagent guard for any other file. During a mission, notes are appended to `findings-scratch.md` with Edit (Read first) or a shell `>>` append — never Write, which the same guard refuses for this file name. `.claude/memory/findings/FINDINGS.md` also matches the pattern, so ledger entries are appended the same way. Every other report goes back to Bishop as text.

### Where Things Live

Putting a file in the wrong directory breaks the contract. The mapping:

| Artifact | Where it goes |
|----------|---------------|
| Session checkpoints, handoff notes, scratch analysis, review drafts, `findings-scratch.md` | `.claude/memory/workspace/` — temporary, archived at new-mission init (`findings-scratch.md` is copied and reset in place — see Scratch Workspace) |
| Live pointer, audit journal, finished-mission index | `.claude/memory/state/` — **only** `CURRENT-MISSION.md`, `FLIGHT-RECORDER.md`, `MISSION-ARCHIVE.md` |
| Mission plan and status, context, completion report | `.claude/memory/missions/mission-[id]/` — `PROGRESS.md`, `BRIEF.md`, `DEBRIEF.md` |
| Findings, patterns, agent calibration notes | `.claude/memory/findings/` — `FINDINGS.md`, `PATTERNS.md`, `service-records/<name>.md` |
| Binding human-ratified directives | `.claude/memory/reference/DIRECTIVES.md` — human-edited only |

- **`state/` is a closed directory.** The three canonical state files, plus machine-written harness state produced by a hook registered in `.claude/settings.json`. Nothing else, ever — no checkpoints, session notes, drafts, or reports. An agent cannot bring a file into scope simply by writing it there. The full allowlist is in `.claude/templates/state/STATE-FILE-TEMPLATE.md`. A checkpoint or handoff note belongs in `workspace/`, referenced from the active mission's `BRIEF.md` so resume can find it.
- **Rules never live inside the folder they describe.** How the system works belongs in agents, skills, and templates. A doctrine file written into `memory/` — `workspace/` especially — gets archived at the next mission init, and the rule goes with it.

### The Rule

> When a numbered step finishes, Bishop delegates a state-sync to @lambert in the same turn as the step report, and before calling the next sub-agent. No exceptions, no batching, no skipping, no saving it for the end, and no leaving it for the next turn.

If Bishop can't open a state file and see the current position in the plan, the contract is already broken.

### The Blocking Gate

- Bishop does not delegate the next step until the sync has succeeded.
- A sync that's missing, partial, malformed, or stale sets the mission to `blocked` and stops execution until it's fixed.
- One catch-up write at the end does not retroactively satisfy the syncs that were skipped.

### Validating A Sync

All of this has to hold before execution continues:

1. FLIGHT-RECORDER.md row appended (event=step-sync), matching the STATE-FILE-TEMPLATE schema: Timestamp | Mission ID | Step | Agent | Event | Note — and passing the four post-write checks above.
2. CURRENT-MISSION.md updated — mission id, status, owner, next action, last-updated (`YYYY-MM-DD HH:MM UTC`), blockers — with stale prose rewritten rather than carried forward.
3. PROGRESS.md step table — the finished step marked `done`. The next step is already `in-progress`; it was set that way when its brief went out.
4. All three conform to `.claude/templates/state/STATE-FILE-TEMPLATE.md` and `.claude/templates/mission/MISSION-TEMPLATE.md`.
5. The sync describes the step immediately preceding it, and nothing else.
6. Where the step's IMPROVEMENT-NOTE was not `none`, it has been appended to `.claude/memory/workspace/findings-scratch.md` in this same delegation, and the confirmation says so.

### The Sync-Evidence Gate

- Closing actions (`CURRENT-MISSION complete`, `MISSION-ARCHIVE`) are only permitted once every logical step has sync evidence behind it.
- A step without that evidence makes completion invalid. The mission stays `in-progress` or `blocked`.

### Appending To MISSION-ARCHIVE

- Append-only.
- One new row at the end for the finished mission.
- Existing rows are never modified.
- The header and separator rows are never rewritten.
- Exactly this shape and column order:

```markdown
| Mission ID  | Completed        | Outcome | Summary                                                              |
|-------------|------------------|---------|----------------------------------------------------------------------|
| mission-[id] | YYYY-MM-DD HH:MM UTC | done|failed | [concise summary]                                                   |
```

---

## Where The Schemas Live

State files follow `.claude/templates/state/STATE-FILE-TEMPLATE.md`. That's the schema reference. This skill says *when* and *why* to write; the template says *what the file looks like*.

Mission files follow `.claude/templates/mission/MISSION-TEMPLATE.md` for `BRIEF.md` and `PROGRESS.md`.

Human-ratified directives live in `.claude/memory/reference/DIRECTIVES.md`, scaffolded by `.claude/templates/reference/DIRECTIVES-TEMPLATE.md`. Binding, and human-edited only — see the Directives Contract below.

---

## The Delegation Contract — Not Negotiable

Who gets coding work. Applies while planning *and* while executing. Bishop enforces it.

### Rule 1 — @hicks starts everything

- Every coding implementation step in the plan goes to `@hicks` (junior developer).
- `@vasquez` (senior developer) gets no step in the initial plan.
- True regardless of how complex, architectural, performance-critical, or difficult the mission looks.
- No exceptions. Complexity is handled by scoping the mission, not by picking a different agent.

### Rule 2 — @apone follows every coding step

- Wherever `@hicks` or `@vasquez` writes or changes code, the **very next numbered step** is `@apone` (code reviewer).
- "Very next" means nothing in between. The review sits directly behind the code.
- Fix rounds included — every fix attempt by any developer gets its own review step.

### Rule 3 — @vasquez only by escalation

- `@vasquez` arrives through the Code-Quality Pipeline below, and no other way.
- Bishop escalates when **either** trigger fires, whichever comes first:
  - **Severity trigger** — the same CRITICAL finding is still open after two junior fix rounds, confirmed by two separate `@apone` reviews. Counted **per issue**.
  - **Round trigger** — `@hicks` has completed two fix rounds on this mission, whatever the severity of the findings. Counted **per mission**.
  - `.claude/hooks/escalation-gate.sh` refuses every launch of `@vasquez` until `.claude/memory/workspace/escalation/ledger.log` shows one of them. The hook writes the ledger itself: a `FIX-ROUND` line when Bishop launches `@hicks` with `fix round 1 of 2` or `fix round 2 of 2` in the brief, a `REVIEW` line from the `last-review.md` file `@apone` leaves after each review, and an `ESCALATION` line each time it allows `@vasquez`. The round trigger holds once the ledger has both fix rounds and a review after round 2, whatever that review says. The severity trigger also needs the same CRITICAL key in the reviews after both rounds. A refusal names what is missing. Bishop cannot talk its way past it.
- A fix round is a developer step answering `@apone` findings or `@ripley` QA findings, plus its paired `@apone` review. A step answering anything else does not increment the counter, but still takes a review immediately behind it under Rule 2.
- Neither trigger outranks the other. Zero CRITICAL findings does not extend the round allowance.
- Every developer fix brief states its round index — `fix round 1 of 2` or `fix round 2 of 2` — and the step it answers — the `@apone` review or the `@ripley` QA step whose findings it addresses. A sub-agent cannot count its own rounds across separate delegations, so a fix brief without the index is malformed. This applies to `@vasquez`'s own rounds exactly as it does to `@hicks`'s. The index goes to the developer only; a review brief carries no round count.
- The escalation brief to `@vasquez` names which trigger fired; the two step numbers behind it — for the severity trigger, the two `@apone` reviews confirming the CRITICAL, and that CRITICAL's ledger key from `ledger.log`; for the round trigger, one step number per fix round, the `@apone` review or `@ripley` QA step that round answered, repeated when both rounds answered the same step; and the fix-round index reached. `@vasquez` refuses a call-in missing any of the three, so a brief without them stalls the escalation instead of starting it.
- Bishop never pre-plans that step. It appears during execution or not at all.

### Breaking Them

| What happened | What it costs |
|---------------|---------------|
| `@vasquez` given a step in the initial plan | Plan INVALID. Rewrite before executing. |
| A coding step without `@apone` immediately after | Plan INVALID. Rewrite before executing. |
| Escalating to `@vasquez` before two confirmed junior rounds | Escalation INVALID. Finish the junior rounds. |
| A third junior fix round instead of escalating | Escalation SKIPPED. Mission BLOCKED until `@vasquez` takes it. |
| Code shipped without an `@apone` pass | Quality contract broken. Mission BLOCKED. |
| "It's complex" / "it's architectural" used to justify `@vasquez` up front | Not a valid reason. Rule 1 has no exceptions. |

---

## The Code-Quality Pipeline

Any step where `@hicks` or `@vasquez` creates or changes files outside `.claude/` is followed **immediately** by `@apone`. Mandatory — a coding step without a review behind it doesn't exist in a valid plan.

1. `@apone` reviews the output. Always. There is no "too trivial to review".
2. **CRITICAL** findings → fix goes to `@hicks` → `@apone` reviews again. That's a new numbered pair of steps.
3. Junior gets **two fix rounds** (each round = one fix step plus one review step). Escalate to `@vasquez` when the same CRITICAL finding is still open after both, or when both rounds are used whatever the severity — whichever comes first. A junior step answering something other than an `@apone` review or a `@ripley` QA finding does not increment the counter, but still takes a review immediately behind it.
4. `@vasquez` remediates → `@apone` reviews again. Senior gets **two fix rounds**.
5. Still failing after two senior rounds → stop and escalate to the operator. Do not keep going.
6. `@lambert` updates docs only where it's warranted: a public API changed, new files appeared, or something README-relevant moved.

**Brief content is Rule 3's job, not this section's.** Every fix brief here — junior or senior — carries the round index and the step it answers; the escalation brief to `@vasquez` carries the trigger, the two step numbers behind the trigger, and the fix-round index reached. See Rule 3 above for the exact wording; this section doesn't restate it, so the two can't drift apart the way they just did.

The review step is a numbered plan step like any other, and it gets its own state-sync afterwards.

**Sync the findings before the fix round starts.** When a review turns up a CRITICAL and triggers a fix round, the review's *full* findings — the non-blocking WARNINGs and the reasoning behind the decisions, not just the CRITICAL — go into `FLIGHT-RECORDER.md` before the fix begins, not afterwards with the re-review. An interruption between the review and the fix otherwise takes the WARNINGs and the context with it, and the re-review has to rediscover them.

---

## QA Verification — Ripley's Terminal Phase

This section is the canonical statement of how `@ripley` (QA verification) fits a mission. `.claude/agents/ripley.md` covers her conduct, `.claude/skills/visual-qa/SKILL.md` the procedure, and `.claude/commands/qa.md` the standalone command. Where any of them disagrees with this section, this section wins.

### Where She Sits

- Ripley is a **terminal, opt-in phase**, not part of the per-step rotation or the code-quality pipeline. `@apone` follows every coding step automatically; Ripley follows none of them automatically.
- She is never in a plan **by default**. When the operator asks for QA up front, her step may appear in the initial plan, after the final coding step and its `@apone` review; only non-coding steps, such as `@lambert` documentation, may follow it. In the initial plan, a Ripley step anywhere else makes the plan INVALID. The fix, review and re-verify steps her findings lead to are injected during execution, never planned.
- Call her when the work produced a rendered surface — a page, a UI, an interactive feature — and a design reference or written acceptance criteria exists to verify against, or when the operator asks for QA.

### The Pre-Flight Gate (Blocking)

Bishop clears all five before delegating to her. Any one missing is a stop, and Bishop asks the operator, because Ripley cannot — `AskUserQuestion` is filtered from sub-agents.

Order matters: confirm the environment is non-production (item 4) and read the conf for the target's origin (item 1) before any request goes to the target — the reachability check included. Bishop's shell is outside the guard.

1. **A reachable target URL** — staging, development, localhost, or a preview URL, with an origin `qa-guard.sh` allows. Read `.claude/qa.conf` whatever the origin: with no conf, or one that doesn't set `QA_ALLOWED_ORIGINS`, only localhost (`localhost`, `127.0.0.1`, `[::1]`, any port) is allowed; a set `QA_ALLOWED_ORIGINS` replaces that default, a `QA_BLOCKED_ORIGINS` entry always wins, and an entry without a port matches only its scheme's default port (80 for `http`, 443 for `https`). Only the operator writes the conf, or authorises a step that does — Bishop cannot. Then, and only then, confirm it resolves now — a read-only request such as `curl -sI <url>` is enough.
2. **A design reference or written acceptance criteria** — a design file or frame, a screenshot, a specification, or an explicit statement of intent. None supplied is a stop, never an inference.
3. **The target is staged and ready** — built, content in place, forms wired to something safe, authentication arranged if needed. Ready now, not almost.
4. **The environment is named and confirmed non-production**, and the target's origin is not in `QA_BLOCKED_ORIGINS` — that list is where production belongs.
5. **Browser tooling is connected** — at least one browser server providing the capabilities listed in `.claude/skills/visual-qa/SKILL.md` is connected in this session, under a server name Ripley's `tools:` line grants. Bishop confirms it from his own tool list or `/mcp` before delegating. With none connected, stop and tell the operator. A screenshot-only review happens only when the operator authorises it for that run, and Ripley's report then says plainly that no browser was driven.

### Before The First Pass

- **Link-check pre-run.** Ripley's browser can read the status of same-origin links and of the assets a page loaded, but not of links to other sites, and she holds no shell. So before her first pass, Bishop runs whatever link checker is installed, read-only, against the target — no cache or report files written, destructive URLs excluded — every pattern on the skip list in `.claude/skills/visual-qa/technical-integrity.md`, and every `QA_BLOCKED_ORIGINS` entry, because the crawl runs from Bishop's shell, outside the guard. Bishop confirms the checker's cache and output defaults first — its `--help`, for example — and doesn't run it if he can't confirm it writes nothing; its output goes to the terminal, never to a file. Bishop pastes the output into Ripley's brief, the same way `@apone` receives diffs, and does not grade it; Ripley does. No particular checker is required. With none installed, the brief says so and Ripley reports cross-origin links as unchecked.
- **Which browser.** Ripley's default is an isolated automation browser. She uses the operator's own logged-in browser — Claude in Chrome, for example — only when the brief names it for that run, on the operator's say-so for that run.

### Passes And Rounds

- **First pass** — the initial verification. Its brief carries no round index and is labelled `QA pass — initial`.
- **Re-verify** — after a DEFECT is fixed, or a DEVIATION the operator sent back is fixed, Ripley re-verifies. At most two: `QA re-verify 1 of 2` and `QA re-verify 2 of 2`. Every re-verify brief states its index and names the QA step it follows up. Ripley is stateless and cannot count her own passes, so a re-verify brief without its index is malformed and she refuses it.
- **At most three Ripley passes per mission.** A DEFECT, or a DEVIATION the operator sent back, still open after `QA re-verify 2 of 2` ends the QA phase and goes to the operator.

### Fixing What She Finds

- A developer step answering Ripley's findings is a fix round under Rule 3, which says how it counts and what its brief carries.
- Whoever holds the code fixes it — `@hicks`, or `@vasquez` once escalation has happened. If Rule 3's round trigger fires during QA fixes, escalate before the next fix.
- Every QA fix step is followed immediately by `@apone` (Rule 2). Only then does Ripley re-verify.
- Fix, review and re-verify steps are Bishop-injected steps: each gets its PROGRESS.md row before its brief goes out, under the injected-step rule.

### Her Verdicts

- Ripley grades in her own vocabulary — **DEFECT**, **DEVIATION**, **OBSERVATION**, **PASS** — and never uses CRITICAL, which belongs to `@apone` and drives the severity trigger. Her findings never count toward the severity trigger.
- **DEFECT** — the intent is not met. An open DEFECT blocks the mission from closing as `done`: it is fixed and re-verified, or the operator decides — accepting the risk, recorded in the `QA Verdict` section of `DEBRIEF.md`, or closing the mission `failed`.
- **DEVIATION** — it works, but does not match the design or stated intent. The operator accepts it or sends it back for a fix; Bishop never decides on the operator's behalf. Accepted deviations are recorded in the `QA Verdict` section of `DEBRIEF.md`.
- **OBSERVATION** — non-blocking; recorded.
- Items Ripley reports as unverified, or as needing human review, are listed and recorded in the `QA Verdict` section of `DEBRIEF.md`. They do not block.
- Severity is hers alone. A QA brief may say what to look at, never what will be found — no proposed severity, no count of passes closed without a DEFECT, no "cosmetic" or "minor" before she has graded it. Bishop never overrides a grade.

### Evidence

Ripley keeps screenshots, console and network captures, and working notes under `.claude/memory/workspace/qa/<run-id>/`. It is scratch like the rest of the workspace, and it is archived with every other file there at the next mission init.

### Standalone `/qa`

- Outside a mission, `/qa` only reports. Anything that needs fixing becomes a `/mission`. Ripley runs as a subagent there too; the guard depends on it.
- While a mission is `in-progress`, QA work is an injected step in that mission — its PROGRESS.md row goes in before the work is delegated, as for any injected step.

---

## Findings And Learning

### The Chain

Every finding write follows this path. It's built so the pass can't be quietly skipped — collection forces it, rather than memory being asked to.

1. **Sub-agents** end **every** step-completion report with an `IMPROVEMENT-NOTE:` line, sitting immediately above the `STEP N COMPLETE` line. The value is `none` when there was nothing — valid and expected — or one concrete, actionable observation. A report missing the line is malformed, and Bishop asks for it before syncing.
2. **Bishop delegates** each non-`none` note to `@lambert` as part of the same state-sync it hands out for that step — one line per finding: step, agent, note. Bishop writes no files, so the append is never by Bishop's own hand and never a separate delegation. `none` values aren't recorded.
3. **Bishop** at completion reads that scratch list, adds its own Bishop-level observations, and applies the Quality Gate in `.claude/skills/self-improvement/SKILL.md` to decide what qualifies.
4. **Bishop delegates** whatever qualifies to `@lambert`, naming the file targets and the entry content, per `.claude/templates/findings/FINDINGS-TEMPLATE.md`.
5. **`@lambert`** appends. It executes; it doesn't decide what's worth recording.

> **The pass always runs; the writes are conditional.** An empty scratch list — every step reported `none` — means the pass finishes with no file writes, and that's a complete outcome. What's not allowed is skipping the collection or the pass. `findings-scratch.md` is scratch: at the next new-mission init it is copied into the archive and reset in place, per the Workspace rule in the Scratch Workspace section above.

**A process observation that would change the next brief goes into that brief now.** It doesn't wait for the pass at the end. Ask review and verification steps for process observations mid-mission, not only at completion; where one is actionable — a bundled acceptance criterion that should have been two questions, a question phrased so it can't fail — rewrite the next brief and say in it that you did. It still gets appended to the scratch file; the two aren't alternatives. The completion pass can't change an outcome. The next brief can.

### Applying Approved Findings

**Approved findings too.** `@hicks`, `@vasquez`, `@apone`, and `@ripley` read `.claude/memory/findings/FINDINGS.md` during their own work — not only at completion — and apply any entry a human has moved to `approved` that bears on what's in front of them. Like `DIRECTIVES.md`, it is read-only to them here too: no agent sets or changes a `Status`, an `Approver`, or a `Date approved`.

### Agent Notes (`findings/service-records/<agent-name>.md`)

- Written only when something noteworthy happened — good or bad.
- Nothing notable means nothing written. No "no issues" entries.
- Either self-reported (the agent noting its own behaviour) or bishop-observed (Bishop noting it). Both valid — set `Source` accordingly.
- Written at completion, during the learning pass delegation.

### FINDINGS.md

- Written at **completion only**.
- The findings ledger: specific, observed findings, one entry per observation. May cite code, paths, and symbols.
- Concrete and actionable — a change to a prompt, a skill, a tool, or a candidate directive. Nothing vague.
- Has to clear the Quality Gate in `.claude/skills/self-improvement/SKILL.md`.
- A single occurrence is enough. You don't need to see something twice before recording it.
- Nothing to report means no write. No empty entries, no placeholders.
- `Status` belongs to the human operator (`proposed` → `approved` → `applied`, with `rejected`, `retired`, and `superseded` as terminal branches). No agent sets it, changes it, or touches `Approver`/`Date approved`.

### PATTERNS.md

- Written at **completion only**.
- Reusable solutions, architecture decisions, and technical approaches. Advisory and non-binding — `DIRECTIVES.md` wins on any conflict.
- Has to clear the Quality Gate.
- Nothing to report means no write.

### When The Same Finding Keeps Coming Back

A finding logged three or more times is telling you something the ledger can't fix. It means an agent or skill definition has a hole in it, not that a directive is missing. Fix the definition — don't log the finding a fourth time.

That fix is a **proposal, not an edit**. Agent and skill definitions are human-ratified, exactly like `DIRECTIVES.md`. An agent that spots a definition-level hole records the proposal and puts it in front of the operator; it does not amend the definition mid-mission.

### The Rule

> The learning pass runs at the end of every mission, without exception. Files get written only where findings are concrete, actionable, and clear the Quality Gate. Empty, vague, or placeholder entries are forbidden.

---

## The Directives Contract

`.claude/memory/reference/DIRECTIVES.md` holds binding directives that a human ratified — generalised practices and methodologies, not only coding rules. Every entry exists to prevent a **class** of problem, never the single instance that prompted it. It sits deliberately outside the findings loop:

- **Read before acting.** `@hicks`, `@vasquez`, `@apone`, and `@ripley` read every entry whose **Applies when** trigger their change satisfies — before writing or reviewing — and comply.
- **Binding beats advisory.** On any conflict, `DIRECTIVES.md` (ratified) overrides `PATTERNS.md` (observed).
- **Agents never write to it.** A discovered directive is proposed through `FINDINGS.md` as `proposed`; a human ratifies it across. That is the only path, under any circumstances.
- **Reviewer enforces it.** `@apone` tests the change against the `Reviewer check` of every triggered `active` entry. A violation is CRITICAL.
- **No match gets reported too.** When a change triggers **no** `active` entry, `@apone` says so explicitly — describing the change and stating that nothing covered it. That's a coverage gap, not a violation: never CRITICAL, never blocking. It exists so "passed because nothing applied" reads differently from "passed because it complied". An unmatched change is a candidate for a new directive through the proposal path, and silence is how that candidate disappears into an apparently clean review.
- **Not a finding.** Ratified directives aren't logged as rules in `FINDINGS.md` or `PATTERNS.md`. Only the human-ratification path adds to `DIRECTIVES.md`.

---

## Starting A Mission — Checklist

Bishop derives the mission ID first (see Mission IDs above), then confirms all of this, via delegation to @lambert:

1. [ ] `.claude/memory/workspace/` cleared in the archive sense — `.gitkeep` and `README.md` kept, every other file and folder except existing `archive-mission-*` folders moved to `archive-mission-[id]/`, `findings-scratch.md` copied into `archive-mission-[id]/` and reset in place with a fresh header (see mission-lifecycle, Workspace) — and proven by a returned `ls -la` of the directory. A stated claim without the listing doesn't satisfy this item, and it only goes to an agent whose `tools:` list names Bash — an agent file with no `tools:` line inherits everything rather than being restricted, and does not satisfy this check until its list is written.
2. [ ] `.claude/memory/missions/mission-[id]/BRIEF.md` built from `.claude/templates/mission/MISSION-TEMPLATE.md`, exactly. Every path written into `Key Files` confirmed to exist as it's written; a path that doesn't exist yet is marked `— to be created at step N`, never left bare. A wrong path in canonical mission state is invisible guidance — later agents assume the documented structure is right and nobody questions it.
3. [ ] `.claude/memory/missions/mission-[id]/PROGRESS.md` built from the same template, exactly, with the step table filled in for every planned step
4. [ ] `state/CURRENT-MISSION.md` initialized — new mission id, status `in-progress`, owner, next action
5. [ ] `state/FLIGHT-RECORDER.md` present and ready for the first append

All five confirmed before the first numbered step runs.

---

## Closing A Mission — Checklist

Once every step is done, in this exact order:

1. [ ] Final state-sync (last step marked done, FLIGHT-RECORDER row appended with event=step-sync)
2. [ ] Closing summary written for the operator
3. [ ] **Tracker-and-reality check (BLOCKING):** diff every canonical tracker the mission touched — a project `progress.md`, a README status table, anything that claims what's done — against what's actually on disk. Drift either way is a blocking discovery: code present with no completed step, or a tracker claiming completion with the code missing. Sync the tracker before closing, or record the drift explicitly in `DEBRIEF.md` using the three kinds of not done from Terms above. Remediation you carry out here is a step: give it a PROGRESS.md row and a sync before continuing the close, then note the drift and its fix in `DEBRIEF.md`.
   - **QA verdicts (BLOCKING, when Ripley ran):** no DEFECT is open unless the operator has decided on it, and every DEVIATION carries the operator's accept-or-fix decision. Each decision, every accepted DEFECT risk, and every item Ripley reported as unverified or needing human review is recorded in the `QA Verdict` section of `DEBRIEF.md`.
4. [ ] **Learning pass run (BLOCKING — you cannot skip it):**
   - 4a. [ ] Bishop reads `.claude/memory/workspace/findings-scratch.md` — the notes collected as the steps ran. That list *is* the input; the pass consolidates it rather than recalling it.
   - 4b. [ ] Bishop reviews its own observations — Bishop-level patterns, agent behaviour, delegation and skill gaps
   - 4c. [ ] Anything concrete? Delegate the writes to `@lambert` with named file targets and entry content, per `.claude/templates/findings/FINDINGS-TEMPLATE.md`, all applicable files in one delegation
   - 4d. [ ] `@lambert` appends to `FINDINGS.md`, `PATTERNS.md`, and/or `service-records/[name].md` as applicable. Every `FINDINGS.md` entry carries `**Mission**: mission-[id]` — in central mode that line is what links the finding to its mission in bishop-memory
   - Nothing found? The pass is complete. No delegation, no writes.
5. [ ] `missions/mission-[id]/DEBRIEF.md` written by `@lambert` from `.claude/templates/mission/DEBRIEF-TEMPLATE.md`
   - Mandatory sections: wrong assumptions, and per-agent mistakes with corrective actions
   - Written once at completion — not maintained as a rolling log
   - Applies to active and newly finished missions only. No retroactive backfill unless asked.
6. [ ] `state/CURRENT-MISSION.md` set to `complete`, Next Action set to `none` (the completion-gate hook checks DEBRIEF.md exists)
7. [ ] FLIGHT-RECORDER row appended with event=complete (schema in STATE-FILE-TEMPLATE.md)
8. [ ] Row appended to `state/MISSION-ARCHIVE.md`
   - Append-only, columns exactly `Mission ID | Completed | Outcome | Summary`
9. [ ] Every logical step confirmed to have sync evidence before the mission closes
10. [ ] Reconcile bishop-memory with the Markdown (central mode only)
   - Skip when `.claude/bishop-memory.conf` is absent or `BISHOP_MEMORY_MODE` is not `central`
   - Run `.claude/lib/reconcile-bishop-memory.sh` from the project root. It reads `BISHOP_MEMORY_HOME`, `BISHOP_MEMORY_URL` and `BISHOP_HARNESS` from the conf and always passes `--harness`, so every finding, pattern and service record is attributed to this harness
   - Runs after step 8 so the mission's outcome is present in MISSION-ARCHIVE.md
   - Idempotent and safe to re-run; a non-zero exit means the derived copy is stale, not that the close failed

### The Closing Gate

Bishop does not mark `CURRENT-MISSION.md` complete or append to `MISSION-ARCHIVE.md` until the tracker-and-reality check (3), its QA verdict check included, the learning pass (4), and `DEBRIEF.md` (5) have all run. Skip or defer any of the three and the mission stays `in-progress` and cannot close. This is as serious as skipping a per-step sync.

### The Hooks

Five POSIX-sh hooks in `.claude/hooks/`. Four are wired up in `.claude/settings.json`, and one is scoped to `@ripley`. `sh .claude/hooks/tests/run-hook-tests.sh` feeds sample hook JSON to `orchestrator-guard.sh` and `escalation-gate.sh` and checks every allowed and refused case.

- **orchestrator-guard.sh** (PreToolUse, HARD BLOCK, matcher `Edit|Write|MultiEdit|NotebookEdit|Bash`) — acts only on the main session. Claude Code puts `agent_id` in the hook input only when the hook fires inside a subagent, so a call with no `agent_id`, and an `agent_type` that is absent or `bishop`, is Bishop. A session started with `claude --agent <name>` carries that `agent_type` and is treated as that agent. For Bishop it refuses the four file tools (plan files under `~/.claude/plans/` excepted) and Bash commands that write: output redirects other than to `/dev/null` and fd copies, file commands (`rm`, `mv`, `cp`, `tee`, `touch`, `mkdir`, `ln`, `chmod`, `dd`, `truncate`, ...), `sed -i` in any spelling, `find -delete` and `find -exec` with a writing command, `curl -o`, `wget`, inline interpreter code (`bash -c`, `python -c`, `node -e`, `perl -e`/`-i`, `eval`, `source`), awk programs calling `system()` or printing to a file, package managers and build tools, and git subcommands outside a read-only list (status, log, diff, show, blame, rev-parse, ls-files, grep, and list forms of branch, tag, remote, stash, config). Quoted text is masked before the check, so `grep "cp|mv"` passes; `$( )` and backticks inside double quotes are still checked, because they run. It reads command text only: a script file run by name is not inspected.
- **escalation-gate.sh** (PreToolUse, HARD BLOCK, matcher `Agent|Task|Edit|Write|MultiEdit|NotebookEdit`) — refuses any launch of `@vasquez` until an escalation trigger is on record. Its record is `.claude/memory/workspace/escalation/`: `last-review.md`, written by `@apone` after every review (`CRITICAL: <key>` per open CRITICAL, or `CRITICAL: none`), and `ledger.log`, written only by the hook. On every subagent launch it first collects a waiting `last-review.md` into a `REVIEW` line (moving the file to `reviews/`), then appends `FIX-ROUND 1` or `FIX-ROUND 2` when the launch is `@hicks` and the brief says `fix round 1 of 2` or `fix round 2 of 2`, then — for `@vasquez` only — checks for either trigger. An allow appends an `ESCALATION` line (`trigger=severity key=<key>` or `trigger=rounds`) to the ledger; a failed append still allows. A brief naming both indexes logs the higher; a new `FIX-ROUND 1` starts a new severity cycle and never clears a trigger that already holds. Severity trigger: one CRITICAL key appears in a review after `FIX-ROUND 1` and again in a review after `FIX-ROUND 2`. Round trigger: `FIX-ROUND 1`, `FIX-ROUND 2` and at least one review after round 2, with any content. Each refusal names what is missing: no rounds, one round, or no review after round 2. Once a trigger holds it stays true for the mission, so `@vasquez`'s own rounds pass. It also refuses Edit/Write to `ledger.log` from anyone, and to `last-review.md` from anyone but `@apone`. The workspace archive at mission init resets the count.
- **Both guards fail open, on purpose: an incomplete check produces nothing.** No `jq`, empty or non-JSON input, a ledger that cannot be read or written, or an awk failure: the hook prints nothing and exits 0, with a one-line note on stderr. A refusal is only ever issued for a reason the hook established. A refusal prints the same JSON `permissionDecision: deny` object `qa-guard.sh` prints, writes the reason to stderr, and exits 2.

- **completion-gate.sh** (PreToolUse, HARD BLOCK) — refuses to let `CURRENT-MISSION.md` go to `complete` unless the mission's `DEBRIEF.md` exists **and** carries both mandatory sections, `Wrong Assumptions` and `Sub-Agent Mistakes and Corrections`, each with at least one table row. A heading alone is not enough: the failure that prompted the check was a section whose heading was intact with its row dropped. It also resolves the mission ID from the file on disk when the write does not carry one, so a bare edit — a `new_string` that trims to exactly `complete`, with no `Status:` text anywhere in the diff — is still caught. That bare-word match is narrow, though: `- complete`, `` `complete` ``, `complete.`, `**complete**`, and `complete |` all trim to something other than the literal word `complete`, and every one of them passes through with no denial. It blocks only for the shapes its pattern recognises. The other hard blocks are `orchestrator-guard.sh` and `escalation-gate.sh` above, and `qa-guard.sh` below, which applies only to `@ripley`.
- **state-continuity.sh** (PostToolUse, WARN ONLY) — three advisory checks, always exiting 0. Cross-mission staleness, once the active mission has a row of its own in the journal; within-mission lag, comparing `PROGRESS.md`'s last `done` step against the newest journal row's Step, and only when the triggering write is ordinary work rather than part of the state machinery; and structural validation of the newest row — pipes, six cells, timestamp format, ordering. Both gates exist because a check that fires during the very operation it audits reports noise, not lag.
- **qa-guard.sh** (PreToolUse, HARD BLOCK, scoped to `@ripley`) — registered in the `hooks:` frontmatter of `.claude/agents/ripley.md` rather than in `settings.json`, so it runs only while Ripley runs, and only once the operator has accepted the workspace trust dialog for the folder. One hook entry, matcher `Write|Edit|mcp__.*`, runs these checks on every call, in this order: the conf's entries, navigation, `save_to_disk`, then file paths. Tested with jq 1.7.1; with an older jq, rerun the test matrix before relying on it. `about:blank` passes the navigation check but skips nothing else. A denial reports the first error found, whichever check it came from.
  - **Navigation.** Any call whose `tool_input` carries a `url` field is checked, whatever the tool is called; a call with no `url` field — going back, listing tabs — passes this check. A `url` that is not a non-empty string — empty, `null`, a number, an array, an object — is refused. A string passes only if it is exactly `about:blank`, or an `http` or `https` URL that parses under these rules and whose origin is allowed and not blocked:
    - the scheme, compared lower-case, is followed by `://`;
    - the URL contains no backslash, whitespace or control character anywhere;
    - the authority runs to the first `/`, `?` or `#`, and contains no `@` — userinfo, as in `http://localhost@evil.example`, is refused outright;
    - the host, lower-cased with one trailing dot dropped, is either characters from `[a-z0-9.-]` with no empty label, or a bracketed IPv6 literal of hex digits, `:` and `.`, with no `%`;
    - the port, when present, is one to five digits with no leading zero, from 1 to 65535; when absent it is the scheme default — 80 for `http`, 443 for `https`.

    Anything else — relative, scheme-less, unparseable, or on another scheme, `file:`, `data:` and `javascript:` included — is refused.
  - **Origins.** `.claude/qa.conf` sets `QA_ALLOWED_ORIGINS` and `QA_BLOCKED_ORIGINS`, each a space-separated list of entries shaped `scheme://host[:port]` — scheme `http` or `https`, required; no path; the host lower-cased before comparison and held to the same rules as a URL host, with an optional leading `*.`. A port written `:*` matches any port; an entry without a port matches only the scheme's default port. `*.example.com` matches a subdomain of `example.com` at any depth — `a.example.com`, `a.b.example.com` — but not `example.com` itself. A blocked match always wins. A malformed entry in either list denies every call until it is fixed, and the denial names the entry. A set `QA_ALLOWED_ORIGINS` **replaces** the default allowlist — list localhost yourself if you still want it — and set but empty allows only `about:blank`. With no conf, or a conf that doesn't set `QA_ALLOWED_ORIGINS`, the default applies: `http://localhost:*`, `https://localhost:*`, `http://127.0.0.1:*`, `https://127.0.0.1:*`, `http://[::1]:*` and `https://[::1]:*`.
  - **File paths.** Every field of `tool_input` whose key, lower-cased, ends in `path`, `paths`, `file`, `files`, `filename`, `filenames`, `dir` or `directory` is checked — a string value directly, an array of strings element by element (an empty array passes); any other value — a number, a boolean, `null`, an object, or an array holding a non-string — is refused. Fields under other keys are not descended into. Each value must resolve to `.claude/memory/workspace/qa/` itself or something under it. Uploads are covered too: a file a browser tool reads from disk to upload must come from the evidence folder. The one read-source key, `sourcePath` — matched exactly and case-sensitively —, may instead resolve inside `.claude/skills/visual-qa/`. Resolution is lexical, with no symlink resolution: the project root is `CLAUDE_PROJECT_DIR`, falling back to two directories above the script as `completion-gate.sh` does; a relative value is joined to the root; repeated `/` and `./` segments collapse; and an empty value, a leading `~`, or any `..` segment is refused. The prefix test compares whole path segments, so `qa-evil/` never passes as `qa/`. A `save_to_disk` field that is boolean `true`, or the string `"true"` in any case, is refused, because its destination can't be checked.
  - **It fails closed.** Missing `jq`, unparseable input, a project root that is not an absolute path, or a conf that exists but can't be read denies the call with a message naming the fix. A denial prints the same JSON `permissionDecision: deny` object `completion-gate.sh` prints, writes the reason to stderr as well, and exits 2. That is the reverse of `completion-gate.sh`'s fail-open, on purpose: a missed check here can put Ripley on production.
  - **The conf is read line by line and never sourced**, so it cannot execute anything. Blank lines and lines starting with `#` are skipped; every other line splits on its first `=` into key and value (a line with no `=` is a key with an empty value), with no whitespace trimming and no quote stripping; unknown keys are ignored; the last occurrence of a key wins; a final line without a trailing newline is still read. A value carrying a carriage return or other control character makes its entries malformed. `.claude/qa.conf` is per-repo and untracked; `.claude/qa.conf.example` is the portable template.
  - **It exists only in Ripley's frontmatter**, so she always runs as a subagent — Bishop never performs her procedure in the main session, `/qa` included.

**completion-gate.sh and state-continuity.sh fail open, though not all of it is by design.** The missing-`jq` and missing-`awk` checks in `completion-gate.sh` are deliberate: an explicit `command -v` guard prints a warning and exits 0 before anything else runs, because a gate that jams the loop is worse than one that misses. But the `grep -c` count inside `check_section` has no equivalent guard — if `grep` can't produce a count, `pipe_count` comes back empty and `[ "$pipe_count" -lt 3 ]` errors instead of testing true or false, so the deny branch is skipped and the function falls through to its own success case. That path fails open too, but by accident of how `test` handles a non-numeric operand, not by a written check. Either way, neither hook can be relied on as a guarantee.

`completion-gate.sh` and `state-continuity.sh` are reversible: they back up the written rules; they don't replace them. `qa-guard.sh` is reversible too — remove its `hooks:` entry from `.claude/agents/ripley.md` — but while it is registered it is a hard block, not a backup.

### What Is Not Enforced

Almost everything in this file is prose instruction to a model. Six things have mechanical backing, and none is absolute — the bullets below and the hook descriptions above say where each stops. `orchestrator-guard.sh` refuses file edits and writing shell commands from the main session. `escalation-gate.sh` refuses to launch `@vasquez` before a severity trigger or a round trigger is on record. `tools:` scoping is permission configuration rather than a hook: none of the five crew agents (`@hicks`, `@vasquez`, `@apone`, `@lambert`, `@ripley`) lists `Task` or `Agent` in its `tools:` line, so a crew agent cannot call another agent. Each of them also lists `Agent` and `Task` in `disallowedTools` (`Task` is the older name of the same tool), which removes the tool even if a `tools:` line is dropped. `completion-gate.sh` refuses a `Write` or `Edit` that sets `CURRENT-MISSION.md` to `complete` unless a `DEBRIEF.md` exists carrying both mandatory sections, each with at least one table row. `qa-guard.sh` confines `@ripley`'s navigation to an allowlist and her file writes to the QA evidence folder. And `.claude/settings.json` carries two `permissions.deny` rules refusing `sed -i` and `perl -i`, which retire a mechanism that once corrupted a doctrine file while reporting the edit as applied. Everything else below is compliance rather than mechanism. Being specific about the gaps matters more than the reassurance of not naming them:

- **completion-gate.sh and state-continuity.sh match `Write|Edit` only.** A shell mutation — `sed -i`, a redirect, a heredoc, `tee` — is invisible to both. Any agent holding Bash can write a state file with no gate consulted and no warning raised.
- **The crew guards stop at their own edges.** `orchestrator-guard.sh` cannot see inside a script run by name, and it does not limit what Bishop asks a subagent to do. `escalation-gate.sh` trusts `@apone` to reuse a key for the same issue and trusts the `fix round N of 2` wording in Bishop's brief. For the round trigger it checks that both rounds and the round-2 review ran, not whether findings remain; that judgement is Bishop's. Any agent holding Bash could append to `ledger.log` by hand, since the gate blocks only the file tools. Rule 1 (every coding step to `@hicks`), Rule 2 (`@apone` after every coding step), and the two-round ceiling for each developer remain prose.
- **No path in this repository is protected from an agent, and the two deny rules restrict a habit rather than a location.** The exceptions are `qa-guard.sh`, which confines `@ripley`'s writes and only hers, and `escalation-gate.sh`, which protects its own two record files from the file tools. Path-based rules over `.claude/agents/**`, `.claude/skills/**` and `.claude/memory/reference/DIRECTIVES.md` were added and then deliberately lifted, because locking the harness's own files blocked their own correction within a day. Even while they stood they reached only the built-in file tools and the shell file commands Claude Code recognises — never a script that opens a file itself. The two surviving rules match `sed -i` and `perl -i` literally, so `sed -i.bak`, `sed --in-place` and `perl -pi -e` all pass. Human ratification of agent and skill definitions is doctrine, not mechanism.
- **qa-guard.sh sees direct navigation only.** A clicked link, a form submit, a script that sets `location`, or a server-side redirect can still take Ripley's browser off the allowlist. The browser server's own origin restrictions, where it has them, are the layer that catches those; `INSTALL.md` covers configuring them.
- **qa-guard.sh checks the field names it knows.** A browser server that writes files through a differently named field, or inside a nested object, writes unchecked.
- **Files written without a path field land wherever the browser server puts them.** A screenshot taken with no filename goes to the server's own output directory, which the guard never sees. Ripley always passes an explicit path; `INSTALL.md` covers pointing the server's output directory at the evidence folder.
- **Fail-open means not-enforced on a host missing a tool.** Without `jq` or `awk` the completion gate stands aside entirely.
- **The mandatory-section check counts pipe-prefixed lines, not filled-in content.** `check_section` requires at least three lines starting with `|` under each heading — header, separator, one row, by shape alone. `DEBRIEF-TEMPLATE.md`'s own unfilled placeholder rows already clear that count, so a DEBRIEF.md submitted as the bare template — headings present, every field still reading `[assumption]` or `[what went wrong]` — satisfies the gate exactly as a properly filled-in one would.
- **`MISSION-ARCHIVE.md` has no gate.** Nothing prevents an outcome row being appended out of order, or at all.
- **`CURRENT-MISSION.md`'s `Last Updated` is checked by nothing.** Only `FLIGHT-RECORDER.md` rows have their ordering verified, and only the newest one.
- **The delegation contract has three mechanical points; everything else in it is compliance.** First, `escalation-gate.sh` refuses to launch `@vasquez` until a trigger is on record; deciding whether to escalate stays Bishop's. Second, `tools:` scoping: none of the five crew agents lists `Task` or `Agent` in its `tools:` line, and each lists `Agent` and `Task` in `disallowedTools`, so a crew agent cannot call another agent and every delegation comes from Bishop. Third, `orchestrator-guard.sh` refuses file changes from the main session, so changes go through the crew. None of the three is absolute: both hooks let a call through when they cannot run their check, the guard cannot see inside a script run by name (see "The crew guards stop at their own edges" above), and the `tools:` and `disallowedTools` block holds only while those frontmatter lines stay as they are. Rule 1, Rule 2, the fix-round limits, the decision to escalate, the per-step sync, the tracker check and the learning pass are compliance, not mechanism.
- **qa-guard.sh does not run in a `-p` session.** Frontmatter hooks wait for the workspace trust dialog, and a `-p` session never counts as accepting it. Run Ripley in an interactive session when the guard matters.
- **qa-guard.sh resolves paths lexically.** A symlink already inside `.claude/memory/workspace/qa/` that points elsewhere is followed by whatever writes through it.
- **qa-guard.sh does not see page scripts or reads.** In-page `fetch`, XHR and `window.open` from a page script pass no hook, and Ripley's `Read`, `Glob` and `Grep` are not checked at all. Those limits are doctrine, in `.claude/agents/ripley.md` and `.claude/skills/visual-qa/technical-integrity.md`.

Treat every other "blocking gate" in this document as a rule an agent is asked to follow, and write briefs accordingly.

---

## What A Plan Looks Like

```
Plan for mission-20260711-01:
1. @hicks — Create authentication module
   → [state-sync delegation to @lambert]
2. @apone — Review authentication module
   → [state-sync delegation to @lambert]
3. @hicks — Fix any CRITICAL issues from review
   → [state-sync delegation to @lambert]
4. @lambert — Update README with auth docs
   → [state-sync delegation to @lambert]
Close: summary → tracker check → learning pass (BLOCKING) → DEBRIEF (BLOCKING) → CURRENT-MISSION complete → MISSION-ARCHIVE
```

Every `→ [state-sync delegation]` is required at runtime and cannot be put off.

---

## The Whole Thing, End To End

```
OPERATOR REQUEST
    │
    ▼
┌─────────────────────────────────────────┐
│ PLANNING                                │
│ Goal → Criteria → Risks → Plan          │
│ ⚠️ Every code step → @hicks             │
│ ⚠️ Every code step → @apone             │
│ ⚠️ @vasquez NEVER in the plan           │
└─────────────────────┬───────────────────┘
                      │ plan settled
                      ▼
┌─────────────────────────────────────────┐
│ INITIALIZATION                          │
│ Mission ID → archive → BRIEF → PROGRESS │
│ CURRENT-MISSION → FLIGHT-RECORDER       │
│ ⚠️ All 5 confirmed before step 1        │
└─────────────────────┬───────────────────┘
                      │ confirmed
                      ▼
┌─────────────────────────────────────────┐
│ EXECUTION LOOP (every step)             │
│ A.Hand out → B.Read → C.Sync →          │
│ D.Confirm → E.Continue                  │
│ ⚠️ The sync blocks the next step        │
│ ⚠️ Same turn as the step report         │
│                                         │
│ Code step? → CODE-QUALITY PIPELINE      │
└─────────────────────┬───────────────────┘
                      │ all steps done
                      ▼
┌─────────────────────────────────────────┐
│ CLOSING GATE                            │
│ A.Summary → B.Tracker + QA check →      │
│ C.Learning pass → D.DEBRIEF →           │
│ E.Mark complete →                       │
│ F.FLIGHT-RECORDER complete row →        │
│ G.Append MISSION-ARCHIVE                │
│ ⚠️ B, C and D all block the close       │
└─────────────────────────────────────────┘
```

---

## Everything That Blocks

| Checkpoint | Kind | What it stops |
|------------|------|---------------|
| @hicks on every initial code step | Hard rule | Plan INVALID otherwise |
| @apone directly after every code step | Hard rule | Plan INVALID otherwise |
| @vasquez absent from the initial plan | Hard rule | Plan INVALID otherwise |
| Mission ID derived locally from folders *and* logs, or allocated by bishop-memory in central mode | Hard rule | A reused ID makes the audit trail ambiguous |
| All 5 initialization items confirmed | Blocking gate | Step 1 can't start |
| State-sync after each step, in the same turn | Blocking gate | Next step can't start |
| Sync validation (FLIGHT-RECORDER + CURRENT-MISSION + PROGRESS, plus findings-scratch.md when the note isn't `none`) | Blocking gate | Execution can't continue |
| FLIGHT-RECORDER row re-read and verified after append | Blocking gate | Sync can't be reported complete |
| Two junior fix rounds maximum, per mission | Escalation rule | Must go to @vasquez |
| @vasquez launched only after an escalation trigger is on record | Hard block (escalation-gate.sh) | The launch is denied |
| Bishop (main session) editing files or running writing shell commands | Hard block (orchestrator-guard.sh) | The tool call is denied |
| Two senior fix rounds maximum | Escalation rule | Must go to the operator |
| Ripley pre-flight gate (target URL, design reference, target staged, environment non-production, browser tooling connected) | Blocking gate | Ripley can't be delegated |
| Two QA re-verifies maximum (three Ripley passes) | Escalation rule | Must go to the operator |
| Open QA DEFECT at close | Blocking gate | Mission can't close as done without the operator's decision |
| Ripley's navigation inside the QA allowlist and her writes inside the QA evidence folder | Hard block (qa-guard.sh) | The tool call is denied |
| Tracker-and-reality check at completion | Blocking gate | Mission can't close |
| Learning pass at completion | Blocking gate | Mission can't close |
| DEBRIEF written at completion | Blocking gate | Mission can't close |
| CURRENT-MISSION marked complete before MISSION-ARCHIVE | Sequencing | MISSION-ARCHIVE can't be appended |
| FLIGHT-RECORDER `complete` row appended before MISSION-ARCHIVE | Sequencing | Journal and MISSION-ARCHIVE disagree about whether the mission ever closed |

---

**Of everything in that table, three rows have some mechanical backing, and the three differ in kind.** `DEBRIEF written at completion` is enforced by `completion-gate.sh`, which refuses the transition to `complete` without it — that row blocks. `FLIGHT-RECORDER row re-read and verified after append` is backed too, partially: `state-continuity.sh` runs the same four structural checks — leading and trailing pipes, six cells, a valid timestamp, and forward ordering — automatically, on every write, but only as an advisory warning. It never denies the write, so the row's blocking force still rests on @lambert's manual read-back, not on the hook. `Ripley's navigation inside the QA allowlist and her writes inside the QA evidence folder` is enforced by `qa-guard.sh`, which blocks, fails closed, and covers only Ripley. Every other row is doctrine — a rule an agent is asked to follow, with nothing checking that it did. See What Is Not Enforced above.

## Templates

| For | File |
|-----|------|
| State file schemas | `.claude/templates/state/STATE-FILE-TEMPLATE.md` |
| Mission files (BRIEF.md, PROGRESS.md) | `.claude/templates/mission/MISSION-TEMPLATE.md` |
| Completion report (DEBRIEF.md) | `.claude/templates/mission/DEBRIEF-TEMPLATE.md` |
| Finding entries | `.claude/templates/findings/FINDINGS-TEMPLATE.md` |
| Directive entries (format scaffold) | `.claude/templates/reference/DIRECTIVES-TEMPLATE.md` |

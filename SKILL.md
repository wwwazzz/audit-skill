---
name: audit
description: "Dual parallel agent audit: an adversarial Opus deep review AND an independent Codex agent review run in parallel on the same change, merged/deduped, iterating up to 3 rounds (fix → re-audit the corrected state) until clean. Use after implementing features, fixing multi-file bugs, or when the user says 'audit this'. Checks types, API contracts, data consistency, auth, pagination, dead code, edge cases, migrations, and anything else that looks off."
model: opus
effort: xhigh
allowed-tools: Bash(bun test *) Bash(bun run *) Bash(bunx tsc *) Bash(bun -e *) Bash(curl -s http://localhost:*) Bash(curl -sS http://localhost:*) Bash(curl -sf http://localhost:*) Bash(grep *) Bash(find *) Bash(head *) Bash(tail *) Bash(wc *) Bash(cat *) Bash(mkdir *) Bash(git diff *) Bash(git status *) Bash(git log *) Bash(git show *) Bash(git blame *) Bash(bash *codex-audit.sh*) Read Grep Glob Write
---

# Code Audit — dual parallel agent review (Opus + Codex)

Two **independent deep agent-audits run in PARALLEL** on the same change — an adversarial **Opus** agent and a **Codex** agent (`codex exec`) — then their findings are merged/deduped and fixed, **iterating up to 3 rounds (fix → re-audit the corrected state) until a round is clean**.

> **Why parallel, not Opus-then-Codex.** Different models catch different things — the *union* is the value (e.g. Opus reconciles SQL to the dollar; Codex catches a non-executable cron wrapper). They run on **separate backends** (Anthropic + OpenAI) so there's **zero mutual contention**, and both are non-blocking. Duplicate findings are cheap — the merge dedups them, and a finding flagged by **both** is just *higher confidence*. The one thing parallel loses — Codex never seeing the fixes — is recovered by **re-auditing the corrected state each round** (the loop below).

> **Prerequisites:** the bundled `codex-audit.sh` (ships in this skill's directory) + the `codex` CLI installed and logged in (`codex login`). The `allowed-tools` verification patterns assume a **Bun/TypeScript** stack — adjust them (`npm`/`pnpm`/`cargo`/…) for your toolchain.

## Flow — iterate until clean (max 3 rounds)

Each **round** is a parallel dual-agent audit on the CURRENT state. Repeat until a round returns **zero** confirmed findings, or 3 rounds elapse — then escalate.

1. **Scope** the change → ONE shared `CHANGE_CONTEXT` (Step 1). Done once.
2. **Round `r` (r = 1, 2, 3):**
   - **a.** Fire BOTH agents in **parallel, non-blocking** on the current state — Opus agent (Agent tool, `run_in_background`) + Codex agent (`codex-audit.sh`, `run_in_background`). Both **READ-ONLY** (Step 2 block mandatory). Round 1 audits the full change; rounds 2–3 scope to the files touched by the change + the fixes (catches fix-induced regressions + residuals without rescanning unrelated code).
   - **b.** **Merge + dedup** → confirmed findings tagged `source: opus | codex | both` (Step 4).
   - **c.** **Zero confirmed findings → DONE:** the change is clean — commit per the project DoD. Stop.
   - **d.** **Else → FIX** every confirmed finding (Step 5), then **go to round `r+1`**, re-auditing the **corrected** state.
3. **After round 3 with findings still open → STOP and escalate to the user** (Step 6): summarize the remaining findings + what each round caught, and ask them to decide — one more pass, commit as-is, or hand-fix. Never loop past 3 rounds, and never commit with open CRITICAL/HIGH without the user's say-so.

## Mandatory rules

- Both agents are **READ-ONLY auditors** — the **DO-NOT-EDIT block** (Step 2) is **MANDATORY, verbatim, at the TOP of BOTH prompts**. It's the primary edit guard (the Codex wrapper runs `-s danger-full-access` so it can verify live against the DB/network; the prompt keeps it read-only, exactly like the Opus agent's trust model). **Enforcement backstop:** the wrapper snapshots the worktree and, if Codex edited a tree that was **clean** before, **auto-reverts** it (prints `CODEX_AUDIT_REVERTED`); if the tree was already **dirty** (auditing uncommitted work), it can't safely revert and prints **`CODEX_AUDIT_WARN_EDITED`** + the paths — manually revert those and treat it as a failed Codex pass before trusting the diff.
- **Codex never blocks the audit.** It always runs or fails cleanly — `< /dev/null` (no stdin hang) + `timeout` + 1 retry + a non-empty-output gate (catches the "saw the banner, did nothing" case). If the wrapper still exits non-zero, proceed with the **Opus findings only** and say so.
- **Parallel-safe across projects.** Each run uses an isolated per-run `CODEX_HOME` (own log DB → no contention on the shared `~/.codex` DB) + namespaced temp files. Audit **quality is independent** regardless — every run reads its own files + runs its own verification, so findings are never cross-contaminated. The only shared resource is the Codex **account rate limit**; under heavy concurrent load a run may slow or degrade to Opus-only (handled by timeout/retry/best-effort), never produce wrong results.

## Step 1 — Scope the audit

- **With arguments** (`/audit src/foo.ts`): scope to those files + related code.
- **Without arguments:** the most recent coherent feature/fix completed this session. Identify via: (1) `git status` / `git diff` for uncommitted changes; (2) if clean, `git log origin/HEAD..HEAD` for unpushed commits; (3) focus on the single coherent change. If multiple unrelated changes, ask the user which one.

Fill in a `CHANGE_CONTEXT` block: one-paragraph summary, all files touched, the design decisions made, and known edge cases. This block is shared **verbatim** by both agents.

## Step 2 — The MANDATORY do-not-edit block

Prepend this **verbatim** to BOTH prompts:

```
🚫 MANDATORY — READ-ONLY AUDIT (NON-NEGOTIABLE): You are auditing, NOT fixing. Do
NOT edit, write, create, move, rename, or delete ANY file. Do NOT run any command
that mutates the repo, the database, or any state — no git add/commit/checkout/
reset/stash, no migrations, no INSERT/UPDATE/DELETE/DDL, no file writes/redirects.
You may ONLY read files and run READ-ONLY commands (cat/grep/find/git show/git diff/
git log, psql SELECT, curl GET to localhost) to VERIFY your findings. Any
modification of repo or DB state is a CRITICAL FAILURE of this task. Report findings
only — the calling workflow applies fixes.
```

## Step 3a — Each round: spawn the Opus agent (background)

Use the Agent tool: `subagent_type: general-purpose`, `model: opus`, `run_in_background: true`. Prompt = the **do-not-edit block** + `CHANGE_CONTEXT` + the **Audit checklist** (bottom) + the **Finding format** (bottom). The agent reads/greps/runs verification commands (it has full Bash to run psql etc.) and returns the structured findings. It does NOT fix.

## Step 3b — Each round: launch the Codex agent (background, same turn)

In the **same turn** as 3a (so they run in parallel), do:

1. Pick a unique run id and namespace temp files (parallel-safe across projects):
   `RUN_ID` = current epoch + pid (compute it in the launch command, e.g. `RUN_ID=$(date +%s)-$$`).
2. **Write** the Codex prompt — identical content to the Opus prompt (do-not-edit block + `CHANGE_CONTEXT` + checklist + Finding format) — to `/tmp/audit-${RUN_ID}-codex-prompt.txt` (use the Write tool, or a quoted heredoc).
3. **Launch the wrapper in the background** — via `bash` (no executable-bit dependency) and `$HOME`-relative (portable across machines/users):
   ```
   bash "$HOME/.claude/skills/audit/codex-audit.sh" \
     /tmp/audit-${RUN_ID}-codex-prompt.txt \
     /tmp/audit-${RUN_ID}-codex-findings.txt \
     600 <repo-abs-path>
   ```
   The wrapper handles `< /dev/null` (anti-hang), `--output-last-message` (clean capture), `-s danger-full-access` (live verification), an **isolated per-run `CODEX_HOME`** (parallel-safe — own log DB), timeout + 1 retry, a non-empty-output gate, best-effort exit, and the do-not-edit **auto-revert / dirty guard**. Findings land in `…-codex-findings.txt`; the full trace in `…-codex-findings.txt.trace`.

Then end the turn and wait for **both** background completions (each fires a notification).

## Step 4 — Merge + dedup

When both are back, read the Opus result + `/tmp/audit-${RUN_ID}-codex-findings.txt` (and check the wrapper stdout for `CODEX_AUDIT_OK` / `CODEX_AUDIT_FAILED` / `CODEX_AUDIT_WARN_EDITED`). Normalize every finding to the **Finding format**, then merge:

- Two findings are **duplicates** if they point at the **same location** AND describe the **same logical problem** (even if worded differently). Merge into one with `source: both`, keeping the more detailed description and combining recommendations.
- Unique findings keep `source: opus` or `source: codex`.
- **`source: both` findings are highest-confidence** — fix-priority them.
- Sort CRITICAL → HIGH → MEDIUM → LOW.

If Codex failed (best-effort), proceed with Opus-only findings and **say so explicitly** to the user.

**Present to the user — the SAME table every run (MANDATORY).** After merging, ALWAYS show the consolidated findings as this exact table — whether the round has zero findings or many — so audit output is consistent across every run and every project (the raw per-agent F-NNN dumps are NOT the user-facing result; this table is):

| # | Severity | Source | Location | Issue | Recommendation |
|---|----------|--------|----------|-------|----------------|
| F-001 | CRITICAL | both | `file:line` | what's wrong (1 line) | the fix (1 line) |

Follow the table with a one-line tally — `Round r: N findings (C crit · H high · M med · L low); sources: opus N · codex N · both N` — and note if Codex degraded to best-effort (Opus-only). If the round is **clean** (zero findings), state `✅ Clean — no findings` and list the key things verified OK. Present this for EVERY round of the loop.

## Step 5 — Fix

Fix every CRITICAL/HIGH and every confirmed MEDIUM; use judgment on LOW/INFO. Treat findings as **blockers** per the project's DoD. Keep fixes minimal and scoped to the finding.

## Step 6 — Iterate or escalate (the loop's exit)

- **Clean round (0 confirmed findings)** → the change is clean: **commit** per the project DoD (no open CRITICAL/HIGH; confirmed MEDIUMs fixed). Stop.
- **Findings remain** → fix (Step 5), then re-run from Step 3 on the corrected state.
- **Hard cap: 3 rounds.** If round 3 still has findings, STOP — no 4th round, no unilateral commit. Escalate: list the remaining findings (severity + source) and what each round resolved, and let the user choose — (a) one more targeted pass, (b) commit as-is, or (c) hand off specific findings. If the count isn't shrinking each round, say so.

## Security escalation

If the change touches an **auth/authz boundary**, **cryptographic primitives**, or the user flags it security-critical, ADD a third adversarial security lens — a second Codex pass (the wrapper) and/or an extra Opus agent, both with an explicitly security-framed prompt. Don't reach for this by default; it's for the three narrow triggers only.

---

## Audit checklist (shared by both prompts)

Work each category; skip those that clearly don't apply. Report anything off-checklist that looks wrong too.

1. **Type safety** — runtime values match TS types (esp. nullability)? Unjustified `as`/`any`/`!`? API response shapes match FE interfaces field-by-field?
2. **API contracts** — input validation; every field the FE reads exists in the response (same name/type); correct status codes; auth/role gating.
3. **Data consistency** — multi-source merges shaped/sorted/sized right; pagination `total`/`limit`/`offset` correct; filter values all handled; label maps / enums in sync.
4. **State & side effects** — DB constraints (NOT NULL/FK/CHECK/UNIQUE); idempotency; error paths; queue/cache/Redis consistency.
5. **Migrations** (if any) — fresh-DB order, idempotency, journal/snapshot integrity, backfill correctness, reversibility.
6. **Auth & access control** — new/changed write endpoints gated correctly per role; nothing accidentally public; identity fields populated.
7. **Dead code & cleanup** — removed components/imports/CSS/types fully gone; no orphans or commented-out blocks.
8. **Edge cases** — empty state, null propagation, boundary values (limit=0, huge offset, empty string), concurrent access.
9. **Live verification** — call the changed endpoint(s) with valid auth + each role; reconcile any derived/aggregated values against source data; ≥3 param combos incl. an edge case. **Staleness-aware:** if the value is a precomputed/cached column or materialized view with a DOCUMENTED refresh cadence, reconcile **as-of-last-refresh** (run the refresher, THEN compare — as the integration test does) and verify the refresher itself is correct + scheduled. Do NOT flag expected stale-cache-vs-live drift as a finding — that's the designed tradeoff, not a bug; a "verify exact live equality" check against a deliberately-stale feature produces a false CHANGES-REQUESTED.
10. **Open investigation** — anything fragile, future-breaking, N+1/perf, injection/leak, or contradicting the project's documented invariants/conventions (e.g. `CLAUDE.md`).

## Finding format (both agents emit this)

```
### F-{NNN}: {title}
- **Dimension:** {checklist # or short name}
- **Severity:** CRITICAL | HIGH | MEDIUM | LOW
- **Location:** {file:line}
- **Detail:** {what is wrong — actual vs expected, quoting code; cite any verification run}
- **Recommendation:** {the fix}
```

Number sequentially from F-001, CRITICAL first. If a dimension has no findings, output nothing for it. If nothing is found at all, say so explicitly and list what was verified OK. End with a one-line **VERDICT: APPROVE** (no CRITICAL/HIGH) or **CHANGES-REQUESTED**.

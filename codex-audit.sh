#!/usr/bin/env bash
# Hardened Codex agent-audit wrapper — used by the /audit skill (the Codex pass).
#
# Runs Codex as a FULL agent on a freeform audit prompt (the same depth the Opus
# auditor agent gets) so it can run git / psql / curl to VERIFY findings live, not
# just reason statically. Built to GUARANTEE three things:
#
#   (1) It always RUNS or fails cleanly — never "shows the title and hangs forever":
#         < /dev/null            : a background Bash leaves stdin "piped but
#                                   waiting" and codex blocks forever; closing it
#                                   forces immediate EOF so codex proceeds on the
#                                   positional prompt.
#         timeout + 1 retry      : each attempt is time-bounded; a hang is killed
#                                   and retried once.
#         non-empty-output gate  : a run that exits 0 but produced NO findings
#                                   (the "saw the banner, did nothing" case) is
#                                   treated as a failure and retried.
#         best-effort exit 1     : if it still can't produce output, the caller
#                                   proceeds with the Opus findings only — Codex is
#                                   NEVER a hard blocker.
#         --output-last-message  : capture ONLY the final findings (no scraping).
#
#   (2) It is PARALLEL-SAFE across projects — per-run CODEX_HOME so concurrent
#       audits don't contend on the shared ~/.codex log DB (the contention that,
#       once bloated, wedged codex). auth/config are COPIED in (not symlinked) so a
#       mid-run token refresh can't corrupt the shared auth; the home is removed on
#       exit. The caller also namespaces the output paths, so nothing collides.
#       (Audit QUALITY is independent regardless — each run reads its own files and
#       runs its own verification; isolation just removes the speed contention.)
#
#   (3) It ENFORCES the read-only mandate — Codex runs -s danger-full-access so it
#       can verify live against the DB/network, so the ONLY edit guard is the
#       MANDATORY do-not-edit block the caller MUST put at the TOP of the prompt
#       (same trust model as the Opus agent). This wrapper backstops it: if Codex
#       leaves the worktree dirtier than it found it, and the tree was CLEAN before,
#       it AUTO-REVERTS to clean; if the tree was already dirty (auditing
#       uncommitted work), it cannot safely revert, so it WARNS loudly with the paths.
#
# Usage: codex-audit.sh <prompt-file> <output-file> [timeout-secs] [repo-dir]
#   <output-file> gets the findings; <output-file>.trace gets the full log.
#   Namespace the output path per run (e.g. ...-$(date +%s)-$$...) for parallel use.
set -uo pipefail

PROMPT_FILE="${1:?prompt-file required}"
OUT_FILE="${2:?output-file required}"
TIMEOUT="${3:-600}"
REPO="${4:-$(pwd)}"

cd "$REPO" || { echo "CODEX_AUDIT_FAILED cannot cd $REPO"; exit 1; }

# (2) Per-run isolated CODEX_HOME (under ~/.cache, NOT /tmp — codex warns about
# helper binaries under /tmp). Copy auth+config so a token refresh can't rename a
# symlink out from under the shared home. Removed on any exit.
mkdir -p "${HOME}/.cache"
RUN_HOME="$(mktemp -d "${HOME}/.cache/codex-audit-home.XXXXXX")"
trap 'rm -rf "$RUN_HOME"' EXIT
cp -p "${HOME}/.codex/auth.json"   "$RUN_HOME/" 2>/dev/null || true
cp -p "${HOME}/.codex/config.toml" "$RUN_HOME/" 2>/dev/null || true
export CODEX_HOME="$RUN_HOME"

# (3) Snapshot the worktree to detect — and revert/flag — any edits.
before="$(git status --porcelain 2>/dev/null | sort)"

max=2
attempt=0
rc=1
while [ "$attempt" -lt "$max" ]; do
  attempt=$((attempt + 1))
  : > "$OUT_FILE"
  if timeout "$TIMEOUT" codex exec -s danger-full-access -C "$REPO" \
       --output-last-message "$OUT_FILE" "$(cat "$PROMPT_FILE")" \
       < /dev/null > "${OUT_FILE}.trace" 2>&1; then
    if [ -s "$OUT_FILE" ]; then rc=0; break; fi
  fi
  echo "CODEX_AUDIT_RETRY attempt=$attempt (timed out, errored, or empty output)"
  sleep 5
done

# (3) Enforce the do-not-edit mandate.
after="$(git status --porcelain 2>/dev/null | sort)"
if [ "$before" != "$after" ]; then
  if [ -z "$before" ]; then
    git checkout -- . 2>/dev/null || true
    git clean -fdq 2>/dev/null || true
    echo "CODEX_AUDIT_REVERTED — Codex edited a CLEAN worktree despite the read-only mandate; auto-reverted to clean."
  else
    echo "CODEX_AUDIT_WARN_EDITED — Codex modified an already-dirty worktree; CANNOT auto-revert safely. Offending paths:"
    comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after")
    echo "Manually revert these (git checkout -- <path> / git clean -fd) before trusting the diff."
  fi
fi

if [ "$rc" -eq 0 ]; then
  echo "CODEX_AUDIT_OK attempt=$attempt bytes=$(wc -c < "$OUT_FILE")"
else
  echo "CODEX_AUDIT_FAILED after $max attempts — caller proceeds best-effort (Opus findings only)"
fi
exit "$rc"

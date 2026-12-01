#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# ci/ci-sync.sh - align $RVOCS_ROOT with the commit that triggered this run.
#
# Why: the build host keeps a persistent source tree (19 GB upstream/ + warm
# ccache) instead of a fresh checkout per job; actions/checkout cannot be used
# because codeload.github.com is unreachable on this network.
#
# What it does, in order:
#   1. compare local HEAD with $GITHUB_SHA and PRINT THE DIFFERENCE
#      (commit list + diffstat) so the job log answers "what changed";
#   2. fetch origin (best effort) and switch with `checkout --detach` when the
#      target commit is available, then ASSERT `rev-parse HEAD == target`;
#   3. optional freshness check (RVOCS_SYNC_REQUIRE_HEAD=1, branch refs only):
#      fail/warn when origin/<branch> already moved past the run's commit;
#   4. write artifacts/<run>-1/sync.json + $GITHUB_STEP_SUMMARY for the report.
#
# Dirty policy:
#   * submodule content (upstream/therock carries the patch series) is EXPECTED
#     to be dirty and is excluded from the dirty check (--ignore-submodules=all);
#     its HEAD / recorded pin / dirty-path count are still recorded for audit;
#   * modified TRACKED files elsewhere block the switch: warning by default,
#     hard failure with RVOCS_SYNC_STRICT=1, because "build whatever local tree
#     happens to be here" is exactly the failure mode this script exists to stop.
#
# Env:
#   RVOCS_ROOT                 default /home/ubuntu/RVOCs-CICD/rvocs-hcs-amd
#   GITHUB_SHA                 target commit (defaults to current HEAD)
#   GITHUB_REF / GITHUB_REF_NAME / GITHUB_RUN_ID / GITHUB_STEP_SUMMARY
#   RVOCS_SYNC_STRICT=1        fail instead of silently keeping a stale tree
#   RVOCS_SYNC_REQUIRE_HEAD=1  also require target == origin/<branch> tip
#   ART_ROOT                   default /home/ubuntu/RVOCs-CICD/artifacts
#   RVOCS_SYNC_SUBMODULE       default upstream/therock (audited, never blocks)
#
# Exit: 0 aligned or (non-strict) skipped | 1 strict violation / checkout broke
# ---------------------------------------------------------------------------
set -euo pipefail

R="${RVOCS_ROOT:-/home/ubuntu/RVOCs-CICD/rvocs-hcs-amd}"
TARGET="${GITHUB_SHA:-}"
STRICT="${RVOCS_SYNC_STRICT:-0}"
REQUIRE_HEAD="${RVOCS_SYNC_REQUIRE_HEAD:-0}"
ART_ROOT="${ART_ROOT:-/home/ubuntu/RVOCs-CICD/artifacts}"
RID="${GITHUB_RUN_ID:-local-$(date +%s)}"
OUTD="$ART_ROOT/$RID-1"
SUB="${RVOCS_SYNC_SUBMODULE:-upstream/therock}"
BRANCH_HINT="$(printf %s "${GITHUB_REF_NAME:-${GITHUB_REF:-}}" | sed -e "s|^refs/heads/||" -e "s|^refs/tags/||")"

note() { printf '%s\n' "$*"; }
warn() { printf '::warning::%s\n' "$*"; }
err()  { printf '::error::%s\n' "$*"; }
sstep() { [ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '%s\n' "$*" >>"$GITHUB_STEP_SUMMARY" || true; }

[ -d "$R/.git" ] || { err "RVOCS_ROOT is not a git repository: $R"; exit 1; }

BEFORE="$(git -C "$R" rev-parse HEAD)"
WAS_REF="$(git -C "$R" rev-parse --abbrev-ref HEAD)"
TARGET="${TARGET:-$BEFORE}"
DIRTY="$(git -C "$R" status --porcelain --untracked-files=no --ignore-submodules=all | wc -l | tr -d ' ')"
SUB_HEAD="-"; SUB_PIN="-"; SUB_DIRTY=0
if [ -e "$R/$SUB/.git" ]; then
  SUB_HEAD="$(git -C "$R/$SUB" rev-parse HEAD 2>/dev/null || echo '-')"
  SUB_PIN="$(git -C "$R" rev-parse "HEAD:$SUB" 2>/dev/null || echo '-')"
  SUB_DIRTY="$(git -C "$R/$SUB" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
fi

note "root=$R"
note "was_ref=$WAS_REF"
note "before=$BEFORE"
note "target=$TARGET"
note "tracked_dirty=$DIRTY (submodules ignored)"
note "submodule=$SUB head=$SUB_HEAD pin=$SUB_PIN dirty_paths=$SUB_DIRTY"
note "strict=$STRICT require_head=$REQUIRE_HEAD trigger=${GITHUB_EVENT_NAME:-?}:${BRANCH_HINT:-?}"

RESULT=""; FRESH="n/a"; TIP=""

# ---- 1. show what actually differs -----------------------------------------
if [ "$BEFORE" != "$TARGET" ]; then
  cnt="$(git -C "$R" rev-list --count "$BEFORE..$TARGET" 2>/dev/null || echo '?')"
  note "sync: $cnt commit(s) between local HEAD and target"
  git -C "$R" log --oneline --no-decorate -n 20 "$BEFORE..$TARGET" 2>/dev/null | sed 's/^/  | /' || true
  git -C "$R" diff --stat "$BEFORE" "$TARGET" 2>/dev/null | tail -3 | sed 's/^/  | /' || true
fi

# ---- 2. switch -------------------------------------------------------------
if [ "$BEFORE" = "$TARGET" ]; then
  RESULT="already_at_target"
  note "sync=already_at_target"
elif [ "$DIRTY" -ne 0 ]; then
  if [ "$STRICT" = 1 ]; then
    err "tracked files modified (dirty=$DIRTY); refusing to build a tree that is not $TARGET"
    git -C "$R" status --short --untracked-files=no --ignore-submodules=all | head -20 || true
    RESULT="failed_dirty"
  else
    warn "tracked files modified (dirty=$DIRTY); keeping current tree $BEFORE instead of $TARGET"
    RESULT="skipped_dirty"
  fi
else
  git -C "$R" fetch --no-tags --prune origin '+refs/heads/*:refs/remotes/origin/*' >/dev/null 2>&1 \
    || warn "git fetch failed (network?); trying the local object store only"
  if git -C "$R" cat-file -e "${TARGET}^{commit}" 2>/dev/null; then
    if git -C "$R" checkout --detach "$TARGET" >/dev/null 2>&1; then
      AFTER="$(git -C "$R" rev-parse HEAD)"
      if [ "$AFTER" = "$TARGET" ]; then
        RESULT="switched"
        note "sync=switched"
        note "checked_out=$AFTER"
      else
        err "checkout landed on $AFTER, expected $TARGET"
        RESULT="failed_checkout"
      fi
    else
      err "git checkout --detach $TARGET failed"
      RESULT="failed_checkout"
    fi
  else
    if [ "$STRICT" = 1 ]; then
      err "commit $TARGET is not available locally and fetch did not bring it"
      RESULT="failed_missing_commit"
    else
      warn "commit $TARGET is not present locally; keeping current tree $BEFORE"
      RESULT="skipped_missing_commit"
    fi
  fi
fi

# ---- 3. freshness (branch refs only) --------------------------------------
if [ "$REQUIRE_HEAD" = 1 ] && [ -n "${GITHUB_REF:-}" ] && [ "${GITHUB_REF#refs/heads/}" != "$GITHUB_REF" ]; then
  TIP="$(git -C "$R" rev-parse "origin/$BRANCH_HINT" 2>/dev/null || echo '')"
  if [ -z "$TIP" ]; then
    FRESH="unknown"
    warn "cannot resolve origin/$BRANCH_HINT for the freshness check"
  elif [ "$TIP" = "$TARGET" ]; then
    FRESH="fresh"
    note "fresh: target is origin/$BRANCH_HINT tip"
  else
    FRESH="stale"
    if [ "$STRICT" = 1 ]; then
      err "origin/$BRANCH_HINT already moved to $TIP; this run targets $TARGET"
      [ "$RESULT" = "already_at_target" -o "$RESULT" = "switched" ] && RESULT="failed_stale"
    else
      warn "origin/$BRANCH_HINT already moved to $TIP; this run targets $TARGET"
    fi
  fi
fi

# ---- 4. evidence -----------------------------------------------------------
HEAD_AFTER="$(git -C "$R" rev-parse HEAD)"
mkdir -p "$OUTD" 2>/dev/null || true
RESULT="$RESULT" BEFORE="$BEFORE" HEAD_AFTER="$HEAD_AFTER" TARGET="$TARGET" DIRTY="$DIRTY" \
SUB="$SUB" SUB_HEAD="$SUB_HEAD" SUB_PIN="$SUB_PIN" SUB_DIRTY="$SUB_DIRTY" STRICT="$STRICT" \
REQUIRE_HEAD="$REQUIRE_HEAD" FRESH="$FRESH" TIP="$TIP" WAS_REF="$WAS_REF" OUT="$OUTD/sync.json" \
python3 - <<'PY' || true
import json, os, datetime
e = os.environ
d = {
    "ts": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "run_id": e.get("GITHUB_RUN_ID", ""),
    "trigger_event": e.get("GITHUB_EVENT_NAME", ""),
    "trigger_actor": e.get("TRIGGER_ACTOR", ""),
    "trigger_ref": e.get("TRIGGER_REF", e.get("GITHUB_REF", "")),
    "was_ref": e.get("WAS_REF", ""),
    "before": e.get("BEFORE", ""),
    "target": e.get("TARGET", ""),
    "head_after": e.get("HEAD_AFTER", ""),
    "result": e.get("RESULT", ""),
    "tracked_dirty": int(e.get("DIRTY") or 0),
    "strict": e.get("STRICT") == "1",
    "require_head": e.get("REQUIRE_HEAD") == "1",
    "fresh": e.get("FRESH", ""),
    "branch_tip": e.get("TIP", ""),
    "submodule": {
        "path": e.get("SUB", ""),
        "head": e.get("SUB_HEAD", ""),
        "recorded_pin": e.get("SUB_PIN", ""),
        "dirty_paths": int(e.get("SUB_DIRTY") or 0),
    },
}
open(e["OUT"], "w", encoding="utf-8").write(json.dumps(d, ensure_ascii=False, indent=2) + "\n")
print("sync.json ->", e["OUT"])
PY

sstep "### Source sync"
sstep ""
sstep "| item | value |"
sstep "|---|---|"
sstep "| target | \`$TARGET\` |"
sstep "| head after | \`$HEAD_AFTER\` |"
sstep "| result | **$RESULT** |"
sstep "| tracked dirty (submodules ignored) | $DIRTY |"
sstep "| submodule $SUB | head \`$SUB_HEAD\` pin \`$SUB_PIN\` dirty $SUB_DIRTY |"
sstep "| freshness | $FRESH${TIP:+ (tip $TIP)} |"
sstep ""

if [ "$STRICT" = 1 ]; then
  case "$RESULT" in
    failed_*) err "strict sync refused: $RESULT (HEAD=$HEAD_AFTER target=$TARGET)"; exit 1 ;;
  esac
  if [ "$HEAD_AFTER" != "$TARGET" ]; then
    err "strict sync: HEAD $HEAD_AFTER != target $TARGET"
    exit 1
  fi
fi

note "sync=$RESULT head=$HEAD_AFTER"
exit 0

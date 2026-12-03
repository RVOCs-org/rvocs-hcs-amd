#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# 本文件是夜间 CI 的**唯一源**（canonical）；部署到运行位置：
#   install -m755 ci/nightly-ci.sh /home/ubuntu/RVOCs-CICD/nightly-ci.sh
# 由 /etc/systemd/system/rvocs-nightly.timer 每天 00:00 (Asia/Shanghai) 触发；
# 失败（含硬崩溃）由 OnFailure=rvocs-nightly-notify.service 发告警邮件。
# ---------------------------------------------------------------------------
# nightly-ci.sh - 本机定时 CI（替代一直不触发的 GitHub schedule）
#   timer: rvocs-nightly.timer  OnCalendar=*-*-* 00:00:00 (Asia/Shanghai)
#   流程与 .github/workflows/build.yml 对齐：
#     sync -> preflight -> build -> wheels -> image -> push -> GPU smoke ->
#     model-verify -> bench(c=4) -> 报告邮件
#   环境变量 NIGHTLY_DRY=1 时只做 sync + preflight + 打印计划（用于验证配置）
# ---------------------------------------------------------------------------
set -uo pipefail

BASE="${RVOCS_BASE:-/home/ubuntu/RVOCs-CICD}"
export RVOCS_ROOT="${RVOCS_ROOT:-$BASE/rvocs-hcs-amd}"
export ART_ROOT="${ART_ROOT:-$BASE/artifacts}"
LOG_DIR="${LOG_DIR:-$BASE/logs}"
mkdir -p "$LOG_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
RID="local-$STAMP"
LOG="$LOG_DIR/nightly-$STAMP.log"
exec > >(tee -a "$LOG") 2>&1
find "$LOG_DIR" -name 'nightly-*.log' -mtime +30 -delete 2>/dev/null || true

export GITHUB_RUN_ID="$RID" GITHUB_RUN_ATTEMPT=1
export GITHUB_REF="refs/heads/main" GITHUB_REF_NAME="nightly-local" GITHUB_EVENT_NAME="schedule-local"
export REPO_SLUG="RVOCs-org/rvocs-hcs-amd"
mkdir -p "$ART_ROOT/$RID-1"
export GITHUB_STEP_SUMMARY="$ART_ROOT/$RID-1/summary.md"
export RVOCS_SYNC_STRICT=1
export INNER_JOBS="${INNER_JOBS:-64}"

say()  { printf '\n=== [%s] %s ===\n' "$(date '+%F %T')" "$*"; }
FAILED=""
fail() { FAILED="$1"; echo "!!!!! [FAIL] $1"; }

# 单实例：防止上一夜没跑完又叠加
exec 8>/var/lock/rvocs-nightly.lock
flock -w 60 8 || { echo "另一个 nightly 仍在运行，跳过本次"; exit 0; }

cd "$RVOCS_ROOT" || exit 1
say "sync source to origin/main"
git fetch -q origin --prune || true
GITHUB_SHA="$(git rev-parse origin/main)"; export GITHUB_SHA
echo "target=$GITHUB_SHA  $(git log -1 --format='%s' "$GITHUB_SHA")"
bash ci/ci-sync.sh || fail sync

TS="$(date +%m-%d-%H-%M)"                        # 本地时间；本地名与推送名共用同一后缀
TAG="rvocs-vllm-therock10.0-r9700-riscv64:ci-$TS"   # 本地构建镜像名: ...:ci-12-02-11-02
export IMAGE_TAG="$TAG"

# Registry target. swr.env only carries credentials + registry host; the repo path
# lives in the workflow's env block, so default it here (kept in sync with
# .github/workflows/build.yml). Sourced before the DRY exit so a dry run exercises
# exactly the same code path as the real push.
set -a; . /home/ubuntu/.config/rvocs/swr.env; set +a
SWR_REGISTRY="${SWR_REGISTRY:-swr.cn-east-3.myhuaweicloud.com}"
SWR_REPO="${SWR_REPO:-cloud-mdgx/rvocs-vllm-therock10.0-r9700-riscv64}"
FULL="$SWR_REGISTRY/$SWR_REPO:ci-$TS"
export SWR_REGISTRY SWR_REPO FULL

if [ "${NIGHTLY_DRY:-0}" = "1" ]; then
  say "DRY RUN: 只跑 preflight，并打印后续计划"
  bash ci/stage.sh preflight || fail preflight
  bash ci/stage.sh build  --dry-run 2>&1 | tail -3
  bash ci/stage.sh image  --tag "$TAG" --dry-run 2>&1 | tail -3
  echo "local tag : $TAG"
  echo "pushed tag: $FULL"
  echo "DRY RUN 结束 (failed=${FAILED:-none})"
  exit 0
fi

if [ -z "$FAILED" ]; then say preflight; bash ci/stage.sh preflight || fail preflight; fi
if [ -z "$FAILED" ]; then say build;     bash ci/stage.sh build  --timeout 86400 || fail build; fi
if [ -z "$FAILED" ]; then say wheels;    bash ci/stage.sh wheels --timeout 14000 || fail wheels; fi
if [ -z "$FAILED" ]; then say image;     bash ci/stage.sh image  --tag "$TAG" --timeout 4800 || fail image; fi

if [ -z "$FAILED" ]; then
  say "registry login + push"
  echo "push target: $FULL"
  printf '%s' "$SWR_PASSWORD" | sudo -n docker login -u "$SWR_USER" --password-stdin "$SWR_REGISTRY" \
    || fail login
  if [ -z "$FAILED" ]; then
    # 缓存命中时 image 阶段不产新镜像 -> 取最新本地构建补上本次名字
    if ! sudo -n docker image inspect "$TAG" >/dev/null 2>&1; then
      SRC=$(sudo -n docker images --format '{{.Repository}}:{{.Tag}}\t{{.CreatedAt}}' \
              | awk -F'\t' '$1 ~ /^ci-/ || $1 ~ /^rvocs-(vllm|runtime)-therock/ {print $2"\t"$1}' \
              | sort -r | head -1 | cut -f2)
      [ -n "$SRC" ] && { echo "retag $SRC -> $TAG (cache hit)"; sudo -n docker tag "$SRC" "$TAG"; }
    fi
    # 推送名 <registry>/<repo>:ci-<MM-DD-hh-mm>（retag，不重建）
    sudo -n docker tag "$TAG" "$FULL"
    sudo -n docker push "$FULL" || fail push
    mkdir -p "$RVOCS_ROOT/work/artifacts"
    sudo -n docker inspect --format '{{index .RepoDigests 0}}' "$FULL" \
      > "$RVOCS_ROOT/work/artifacts/image-digest.txt" 2>/dev/null || true
  fi
fi

gpu() { exec 9>/var/lock/rvocs-gpu.lock; flock -w 3600 9 || { echo "GPU lock 超时"; return 1; }; export RVOCS_LOCK_HELD=1; "$@"; }

if [ -z "$FAILED" ]; then say "verify: GPU smoke";      gpu bash ci/stage.sh verify --tag "$TAG" --timeout 3600 || fail verify; fi
if [ -z "$FAILED" ]; then say "verify: model 27B";       gpu bash scripts/verify/model-verify.sh "$TAG" || fail model-verify; fi
if [ -z "$FAILED" ]; then say "verify: bench c=4";       gpu env BENCH_IMAGE="$TAG" bash ci/quick-bench.sh 4 || fail bench; fi

say "归档证据"
OUT="$ART_ROOT/$RID-1/verify"; mkdir -p "$OUT"
cp -a "$RVOCS_ROOT"/work/logs/ci-verify-*.log "$OUT"/ 2>/dev/null || true
cp -a "$RVOCS_ROOT"/work/ci-summary.json "$OUT"/ 2>/dev/null || true
cp -a /home/ubuntu/bench-results/ci-bench-summary.json "$OUT"/ 2>/dev/null || true

STATUS=$([ -z "$FAILED" ] && echo success || echo failure)
say "邮件报告: status=$STATUS failed=${FAILED:-none}"
GITHUB_RUN_ID="$RID" REPO_SLUG="$REPO_SLUG" TRIGGER_REF="nightly-local" \
  MAIL_SUBJECT="[RVOCs-org/rvocs-hcs-amd] 夜间CI $STATUS · main@${GITHUB_SHA:0:7} · $(date +%F)" \
  bash scripts/ci-report.sh || echo "[warn] 报告/邮件生成失败"

say "结束 status=$STATUS failed=${FAILED:-none}"
echo "log: $LOG"
[ -z "$FAILED" ]

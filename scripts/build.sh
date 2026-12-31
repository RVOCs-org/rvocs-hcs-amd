#!/usr/bin/env bash
# rvocs-hcs-amd one-shot build entry point (the only command you need to remember)
#
# Usage:
#   ./scripts/build.sh [options]
#
# Dimensions (orthogonal profiles; see docs/COMBOS.md):
#   --arch <id>               target arch: riscv64 (default host) | x86_64 | aarch64
#   --distro <id>             build-environment distro profile (default: host, or the
#                             combo's builder); e.g. ubuntu-26.04, fedora-45
#   --image-os <id>           runtime base image profile (default: the combo's image_os)
#   --baseline <id>           software version set (see --list-baselines; default:
#                             therock-10.0-torch2.12-triton3.8-vllm0.27)
#   --combo <id>              declared platform combo (arch.builder.image_os;
#                             see --list-combos)
#   Stages (--stage; each can run on its own, default all):
#   preflight  environment self-check (plan/toolchain/docker/submodule/patchelf)
#   fetch      fetch sources: source mode pulls TheRock plus framework-side repos
#              (torch/triton/vllm); prebuilt mode only downloads the official
#              ROCm tarball
#   workdir    apply the patch tree of the active baseline+arch
#              (patches/<baseline-id>/<arch>/)
#   build      TheRock: cmake configure + ninja -> build/dist/rocm
#   wheels     build/install the Python stack (torch/triton/torchvision/vLLM) -> venv-stack
#   image      assemble the context and run docker build (vllm or runtime)
#   verify     in-container smoke checks (ROCm/GPU/vllm imports, optional serve smoke)
#   prep       = fetch + workdir (only the editable, already patched sources)
#   all        run every stage in the order dictated by the current mode
#
# Common options:
#   --gpu <id>                target GPU (default r9700; --list-gpus shows all)
#   --family <family>         THEROCK_AMDGPU_FAMILIES when giving a raw gfx arch
#   --mode source|prebuilt    ROCm source (per arch profile; x86 defaults prebuilt,
#                             riscv64 is source-only)
#   --image-kind vllm|runtime artifact kind (default vllm: can serve models directly)
#   --wheel-mode auto|pip|source  Python stack source (per arch profile)
#   --components runtime|ml|all   TheRock component set (default ml)
#   --wheelhouse <dir>        offline wheel directory (preferred when given)
#   --venv <dir>              reuse an existing Python environment (skips the wheels stage)
#   --rocm-version <v>        override the baseline's ROCm version
#   --channel stable|nightly|rc|bkc|dev
#   --base-image <image>      override the image profile's base image
#   --proxy cn|direct|auto    network mode (default auto detection)
#   --workdir <dir>           override the combo-derived work directory
#   --jobs <n>                parallelism (default nproc)
#   --image-tag <tag>         override the generated qualified tag
#   --dry-run                 print the plan and commands only
#   --list-gpus               print the GPU target table
#   --list-combos             print buildable combinations (platform x baseline)
#                             with --baseline <id> you can filter to one baseline
#   --list-baselines          print declared software baselines + version matrix
#   --show-plan               print the resolved plan and exit (creates no files)
#   --print <field>           with --show-plan: print one field (env|plan-fp|
#                             image-tag|image-repo|workdir|combo|arch|distro|
#                             image-os|baseline|baseline-versions|supported-baselines|
#                             patch-root|builder-image|build-exec|base-image)
#   --describe [--format json]  machine-readable capability contract (rvocs-main)
#   -h, --help                show this help
#
# Examples:
#   ./scripts/build.sh                          # one-shot vLLM image (arch defaults)
#   ./scripts/build.sh --stage build            # build TheRock only
#   ./scripts/build.sh --stage wheels           # Python stack only
#   ./scripts/build.sh --image-kind runtime     # ROCm base image only
#   ./scripts/build.sh --stage prep --gpu r9700 # riscv64: fetch sources + apply patches
#   ./scripts/build.sh --wheelhouse /wheels     # assemble from offline wheels
#   ./scripts/build.sh --distro fedora-45       # Fedora 45 build environment (first new OS)
#   ./scripts/build.sh --list-combos
#   ./scripts/build.sh --combo riscv64.fedora-45.ubuntu-26.04 --baseline therock-10.0-torch2.12-triton3.8-vllm0.27 --show-plan
#   ./scripts/build.sh --show-plan --print image-tag
#   GPU_RUN=1 ./scripts/build.sh --stage verify # include the GPU smoke test
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Print the comment block at the top of this file as help (adapts to its length
# automatically and never leaks code)
_usage_text() { awk 'NR>1 && /^#/ { sub(/^# ?/,""); print; next } NR>1 { exit }' "$0"; }
usage() { _usage_text; exit 0; }
usage_err() { printf '\033[1;31m[ERROR]\033[0m %s\n\n' "$*" >&2; _usage_text >&2; exit 1; }

# ---------------------------------------------------------------------------
# Phase 1: parse arguments (before sourcing common.sh so defaults can be overridden)
# ---------------------------------------------------------------------------
STAGE=all
LIST_GPUS=0
LIST_COMBOS=0
LIST_BASELINES=0
SHOW_PLAN=0
DESCRIBE=0
PRINT_FIELD=""
FORMAT="json"

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)         STAGE="${2:?--stage requires an argument}"; shift 2 ;;
    --gpu)           GPU_ID="${2:?--gpu requires an argument}"; shift 2 ;;
    --family)        GPU_FAMILY_OVERRIDE="${2:?--family requires an argument}"; shift 2 ;;
    --arch)          ARCH="${2:?--arch requires an argument}"; shift 2 ;;
    --distro)        DISTRO="${2:?--distro requires an argument}"; shift 2 ;;
    --image-os)      IMAGE_OS="${2:?--image-os requires an argument}"; shift 2 ;;
    --baseline)      BASELINE="${2:?--baseline requires an argument}"; shift 2 ;;
    --combo)         COMBO="${2:?--combo requires an argument}"; shift 2 ;;
    --mode)          MODE="${2:?--mode requires an argument}"; shift 2 ;;
    --image-kind)    IMAGE_KIND="${2:?--image-kind requires an argument}"; shift 2 ;;
    --wheel-mode)    WHEEL_MODE="${2:?--wheel-mode requires an argument}"; shift 2 ;;
    --components)    COMPONENTS="${2:?--components requires an argument}"; shift 2 ;;
    --proxy)         PROXY_MODE="${2:?--proxy requires an argument}"; shift 2 ;;
    --workdir)       WORK_DIR="${2:?--workdir requires an argument}"; shift 2 ;;
    --jobs)          JOBS="${2:?--jobs requires an argument}"; shift 2 ;;
    --image-tag)     IMAGE_TAG="${2:?--image-tag requires an argument}"; shift 2 ;;
    --rocm-version)  ROCM_VERSION="${2:?--rocm-version requires an argument}"; shift 2 ;;
    --channel)       RELEASE_CHANNEL="${2:?--channel requires an argument}"; shift 2 ;;
    --base-image)    BASE_IMAGE="${2:?--base-image requires an argument}"; shift 2 ;;
    --wheelhouse)    WHEELHOUSE_DIR="${2:?--wheelhouse requires an argument}"; shift 2 ;;
    --venv)          VENV_STACK="${2:?--venv requires an argument}"; SKIP_WHEELS=1; shift 2 ;;
    --build-type)    BUILD_TYPE="${2:?--build-type requires an argument}"; shift 2 ;;
    --print)         PRINT_FIELD="${2:?--print requires an argument}"; shift 2 ;;
    --format)        FORMAT="${2:?--format requires an argument}"; shift 2 ;;
    --describe)      DESCRIBE=1; shift ;;
    --show-plan)     SHOW_PLAN=1; shift ;;
    --list-combos)   LIST_COMBOS=1; shift ;;
    --list-baselines) LIST_BASELINES=1; shift ;;
    --dry-run)       DRY_RUN=1; shift ;;
    --list-gpus)     LIST_GPUS=1; shift ;;
    -h|--help)       usage ;;
    *)               usage_err "unknown argument: $1" ;;
  esac
done

# ---------------------------------------------------------------------------
# Phase 2: load the shared environment (profiles -> plan -> paths/defaults)
# ---------------------------------------------------------------------------
# --list-combos is a pure profile listing: do not resolve a plan (it must work
# on any host, including ones without a matching distro profile).
if [ "$LIST_COMBOS" = 1 ]; then
  # shellcheck source=lib/plan.sh
  source "$SCRIPT_DIR/lib/plan.sh"
  plan_load_configs
  plan_list_combos
  exit 0
fi
if [ "$LIST_BASELINES" = 1 ]; then
  # shellcheck source=lib/plan.sh
  source "$SCRIPT_DIR/lib/plan.sh"
  plan_load_configs
  plan_list_baselines
  exit 0
fi

# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

if [ "$LIST_GPUS" = 1 ]; then gpu_list; exit 0; fi
if [ "$DESCRIBE" = 1 ]; then
  case "$FORMAT" in
    json) plan_describe_json ;;
    *) die "unknown --format for --describe: $FORMAT (expected json)" ;;
  esac
  exit 0
fi
if [ "$SHOW_PLAN" = 1 ]; then
  if [ -n "$PRINT_FIELD" ]; then plan_print_field "$PRINT_FIELD"; else plan_show; fi
  exit 0
fi

# ---------------------------------------------------------------------------
# Validation (dimensions/mode/wheel-mode were already validated by plan_resolve)
# ---------------------------------------------------------------------------
if [ -n "$PRINT_FIELD" ]; then die "--print is only meaningful with --show-plan"; fi

components_flags "$COMPONENTS" || die "unknown --components: $COMPONENTS (choices: $(components_list))"

mkdir -p "$WORK_DIR" "$LOG_DIR"
if [ "$DRY_RUN" != 1 ]; then
  plan_write
  export RVOCS_PLAN="$PLAN_FILE"
fi

# ---------------------------------------------------------------------------
# Stage orchestration
# ---------------------------------------------------------------------------
ALL_STAGES=""
[ "$MODE" = source ] && ALL_STAGES="$ALL_STAGES fetch workdir"
[ "$MODE" = prebuilt ] && ALL_STAGES="$ALL_STAGES fetch"
[ "$MODE" = source ] && ALL_STAGES="$ALL_STAGES build"
if [ "$IMAGE_KIND" = vllm ] && [ "${SKIP_WHEELS:-0}" != 1 ]; then
  ALL_STAGES="$ALL_STAGES wheels"
fi
ALL_STAGES="preflight$ALL_STAGES image verify"

stage_script() {
  case "$1" in
    preflight) echo "00-preflight.sh" ;;
    fetch)     echo "01-fetch.sh" ;;
    workdir)   echo "02-workdir.sh" ;;
    build)     echo "03-build.sh" ;;
    wheels)    echo "04-wheels.sh" ;;
    image)     echo "05-image.sh" ;;
    verify)    echo "06-verify.sh" ;;
    *)         return 1 ;;
  esac
}

# Stages that execute in the build environment (host or builder container).
# image/verify always stay on the host (docker + device access).
in_build_env() {
  case " fetch workdir build wheels " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

run_stage_builder() { # run_stage_builder <stage> <script> <logfile>
  local s="$1" script="$2"
  local host_arch; host_arch=$(uname -m)
  if [ "${ARCH}" != "$host_arch" ]; then
    die "builder exec requires host arch == target arch (host $host_arch, target $ARCH); no cross/emulated builds"
  fi
  local ccmd=(
    docker run --rm
    -v "$REPO_ROOT:$REPO_ROOT" -w "$REPO_ROOT"
    -v "$WORK_DIR:$WORK_DIR"
    -e "RVOCS_PLAN=$PLAN_FILE"
    -e "HOME=/tmp"
    --user "$(id -u):$(id -g)"
    "$BUILDER_IMAGE"
    bash "$SCRIPT_DIR/$script"
  )
  if [ "$DRY_RUN" = 1 ]; then
    printf '  [dry-run] %s\n' "$(printf '%q ' "${ccmd[@]}")"
    log "stage finished (dry-run): $s"
    return 0
  fi
  if [ -z "$BUILDER_IMAGE" ]; then
    die "BUILD_EXEC=builder but distro '$DISTRO' declares no builder_image"
  fi
  command -v docker >/dev/null 2>&1 || die "BUILD_EXEC=builder needs docker on the host (target distro '$DISTRO' != host '$HOST_OS')"
  log "stage $s runs in builder container: $BUILDER_IMAGE"
  if "${ccmd[@]}" 2>&1 | tee -a "$LOG_DIR/build.log"; then
    log "stage finished: $s (builder)"
  else
    die "stage failed: $s in builder $BUILDER_IMAGE (see $LOG_DIR/build.log and the output above)"
  fi
}

run_stage() {
  local s="$1" script
  script=$(stage_script "$s") || die "unknown stage: $s"
  log "========== stage: $s =========="
  if in_build_env "$s" && [ "$BUILD_EXEC" = builder ]; then
    run_stage_builder "$s" "$script"
    return 0
  fi
  if [ "$DRY_RUN" = 1 ]; then
    bash "$SCRIPT_DIR/$script" || warn "stage $s returned non-zero (dry-run keeps printing the remaining plan)"
    log "stage finished (dry-run): $s"
  elif bash "$SCRIPT_DIR/$script" 2>&1 | tee -a "$LOG_DIR/build.log"; then
    log "stage finished: $s"
  else
    die "stage failed: $s (see $LOG_DIR/build.log and the output above)"
  fi
}

banner() {
  echo "============================================================"
  echo " rvocs-hcs-amd  |  TheRock -> ${IMAGE_KIND} image"
  echo "============================================================"
  gpu_summary
  printf '  %-13s: %s\n' "arch" "$ARCH"
  printf '  %-13s: %s\n' "combo" "$COMBO"
  printf '  %-13s: %s\n' "builder" "$DISTRO ($([ "$BUILD_EXEC" = builder ] && echo "container via $BUILDER_IMAGE" || echo "native on host $HOST_OS"))"
  printf '  %-13s: %s -> %s\n' "image" "$IMAGE_OS" "$BASE_IMAGE"
  printf '  %-13s: %s (%s)\n' "baseline" "$BASELINE" "$ROCM_VERSION $RELEASE_CHANNEL"
  printf '  %-13s: %s\n' "ROCm source" "$MODE"
  printf '  %-13s: %s (%s)\n' "Python stack" \
    "$([ "$IMAGE_KIND" = vllm ] && echo "$WHEEL_MODE" || echo 'not needed')" \
    "$([ "$IMAGE_KIND" = vllm ] && echo "venv -> $STACK_VENV" || echo 'the runtime image has no Python')"
  printf '  %-13s: %s\n' "components" "$COMPONENTS"
  printf '  %-13s: %s\n' "workdir" "$WORK_DIR"
  printf '  %-13s: %s\n' "image tag" "$IMAGE_TAG"
  printf '  %-13s: %s\n' "plan fp" "$PLAN_FP"
  printf '  %-13s: %s\n' "branch" "$(current_branch)"
  if is_porting_branch; then
    printf '  %-13s: %s\n' "patch layer" "$(patch_root)"
  else
    printf '  %-13s: none (patches/ missing)\n' "patch layer"
  fi
  printf '  %-13s: %s\n' "stages" "$ALL_STAGES"
  echo "============================================================"
}

banner

if [ "$DRY_RUN" = 1 ]; then
  warn "dry-run: only printing the commands that would run, nothing is changed"
fi

case "$STAGE" in
  all)
    for s in $ALL_STAGES; do run_stage "$s"; done
    log "all done. image: $IMAGE_TAG"
    ;;
  prep)
    run_stage fetch
    if [ "$MODE" = source ]; then
      run_stage workdir
      log "source workspace ready (patched): $SRC_TREE"
      log "after editing, capture the changes with scripts/tools/patch.sh capture, then --stage build"
    else
      log "prebuilt mode has no workdir stage; artifacts are ready: $TARBALL_DIR"
    fi
    ;;
  *)
    case " $ALL_STAGES " in
      *" $STAGE "*) ;;
      *) die "current mode ($MODE / $IMAGE_KIND) does not support --stage $STAGE; available: prep $ALL_STAGES" ;;
    esac
    run_stage "$STAGE"
    ;;
esac

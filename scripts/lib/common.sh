#!/usr/bin/env bash
# ============================================================================
# Shared environment and helpers (sourced by every stage script; never executed
# directly)
#
# Convention: every variable that can be overridden on the command line gets
# its default here; stage scripts only read them. scripts/build.sh parses the
# arguments and exports them.
#
# Multi-dimension model (see docs/COMBOS.md):
#   arch (config/arch) + builder distro (config/distro) + image_os (config/image)
#   + baseline (config/baseline) resolve into ONE frozen plan (scripts/lib/plan.sh).
#   Everything below is derived from that plan; stage scripts read the resolved
#   values and must not branch on the distro/arch names.
# ============================================================================
set -euo pipefail

REPO_ROOT="${REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"

# ---------------------------------------------------------------- logging
log()  { printf '\033[1;32m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- configuration
# shellcheck source=../../config/defaults.sh
source "$REPO_ROOT/config/defaults.sh"
# shellcheck source=../../config/gpu-targets.sh
source "$REPO_ROOT/config/gpu-targets.sh"
# shellcheck source=../../config/sources.sh
source "$REPO_ROOT/config/sources.sh"
# shellcheck source=gpu.sh
source "$REPO_ROOT/scripts/lib/gpu.sh"
# shellcheck source=patch.sh
source "$REPO_ROOT/scripts/lib/patch.sh"
# shellcheck source=plan.sh
source "$REPO_ROOT/scripts/lib/plan.sh"

# ---------------------------------------------------------------- upstream pin
therock_pin_commit() { # read the gitlink recorded by this repository
  git -C "$REPO_ROOT" ls-tree HEAD upstream/therock 2>/dev/null | awk '{print $3}'
}

therock_head() { # current commit of the submodule (empty when not initialized)
  # without the guard, git -C would walk up and report the parent repository commit
  [ -e "$REPO_ROOT/upstream/therock/.git" ] || { echo ""; return 0; }
  git -C "$REPO_ROOT/upstream/therock" rev-parse HEAD 2>/dev/null || echo ""
}

# ---------------------------------------------------------------- load profiles
plan_load_configs

# A stage may be started with RVOCS_PLAN=<work>/plan.env to consume the frozen
# plan from build.sh; otherwise the dimensions are resolved from CLI/env/host.
if [ -n "${RVOCS_PLAN:-}" ] && [ -f "$RVOCS_PLAN" ] && [ "${RVOCS_PLAN_SOURCED:-0}" != 1 ]; then
  plan_load_file "$RVOCS_PLAN" || true
fi

# Parallelism: JOBS (environment, or --jobs which is parsed before this file is
# sourced) is the ONLY knob. Everything below derives from it:
#   * the outer ninja:      cmake --build $THEROCK_BUILD -j $JOBS   (03-build.sh)
#   * TheRock nested builds: every component is built through teatime.py ->
#     `cmake --build <component>` WITHOUT -j, so the outer -j is not inherited and
#     the nested ninja falls back to nproc (80 on the 80-core / 121 GB host ->
#     cc1plus OOM-killed in flang/lib/Lower). cmake honours the environment
#     variable CMAKE_BUILD_PARALLEL_LEVEL instead, hence the export below.
#   * wheels:               MAX_JOBS in scripts/wheels/*.sh
# Never set CMAKE_BUILD_PARALLEL_LEVEL by hand; set JOBS.
default_jobs() { # min(nproc, MemTotal GB / 4): flang/clang units take 2-4 GB per cc1plus
  local n mem
  n=$(nproc 2>/dev/null || echo 4)
  mem=$(awk '/^MemTotal:/ {printf "%d", $2/1048576}' /proc/meminfo 2>/dev/null || echo 0)
  if [ "${mem:-0}" -gt 0 ] && [ "$((mem / 4))" -lt "$n" ]; then echo $((mem / 4)); else echo "$n"; fi
}

# ---------------------------------------------------------------- run parameters
# ARCH stays unset unless given (CLI/env): plan_resolve resolves host/alias.
GPU_ID="${GPU_ID:-$DEFAULT_GPU}"
WHEELHOUSE_DIR="${WHEELHOUSE_DIR:-}"       # offline wheel directory (--wheelhouse)
PYTHON_PACKAGES="${PYTHON_PACKAGES:-torch torchvision torchaudio vllm}"
BUILD_TYPE="${BUILD_TYPE:-Release}"
COMPONENTS="${COMPONENTS:-ml}"
PROXY_MODE="${PROXY_MODE:-auto}"     # cn | direct | auto
PROXY="${PROXY:-}"                   # 1|0 after resolve_proxy
DRY_RUN="${DRY_RUN:-0}"

# load_gpu sets GPU_ID/GPU_FAMILY/GPU_TARGET/GPU_PRODUCT; plan_resolve needs them
load_gpu "$GPU_ID" || exit 1

# Resolve all dimensions + derive the plan (sets MODE, WHEEL_MODE, DISTRO,
# IMAGE_OS, BASELINE, COMBO, BASE_IMAGE, IMAGE_TAG, WORK_DIR, PLAN_FP, ...)
plan_resolve

JOBS="${JOBS:-$(default_jobs)}"
export CMAKE_BUILD_PARALLEL_LEVEL="$JOBS"

# ---------------------------------------------------------------- directory layout
#
# Design choice: the source workspace IS the upstream/therock submodule itself
# (patched in place).
#   - 30 GB of sources are never copied and the submodule .git link stays intact
#   - after patching the submodule shows up as dirty, which is expected
#     (that is what git diff captures into patches)
#   - to return to a pristine upstream: scripts/tools/baseline.sh restore
UPSTREAM_DIR="$REPO_ROOT/upstream"
SRC_TREE="$UPSTREAM_DIR/therock"              # TheRock source workspace (= submodule work tree)
THEROCK_BUILD="$SRC_TREE/build"               # TheRock build directory
DIST_DIR="$THEROCK_BUILD/dist/rocm"           # flattened, complete ROCm SDK
ARTIFACT_DIR="$WORK_DIR/artifacts"            # download/unpack directory in prebuilt mode
TARBALL_DIR="$ARTIFACT_DIR/tarballs"
PREBUILT_INSTALL="$ARTIFACT_DIR/install"
SRC_ROOT="$WORK_DIR/src"                      # framework-side sources (torch/triton/vllm...)
VENV_STACK="$WORK_DIR/venv-stack"             # host-side build point of the in-image Python env
WHEELHOUSE="$WORK_DIR/wheelhouse"             # locally produced wheels
IMAGE_CTX="$WORK_DIR/image-ctx"               # docker build context
LOG_DIR="$WORK_DIR/logs"
BASELINE_STAMP="$WORK_DIR/.baseline"
SOURCE_PINS="$WORK_DIR/.sources-pins"

# ROCm tree to install into the image: dist/rocm in source mode, the unpacked
# tarball in prebuilt mode
rocm_tree() {
  if [ "$MODE" = prebuilt ]; then printf '%s' "$PREBUILT_INSTALL"; else printf '%s' "$DIST_DIR"; fi
}

# Image kind: vllm (with the Python stack) | runtime (ROCm only)
case "$IMAGE_KIND" in
  vllm|runtime) ;;
  *) die "unknown IMAGE_KIND: $IMAGE_KIND (expected vllm|runtime)" ;;
esac

# Multi-GPU NCCL compatibility defaults (needed on RISC-V KFD; auto -> riscv64 only)
if [ "${VLLM_RCCL_FIX:-auto}" = auto ]; then
  case "$ARCH" in
    riscv64) VLLM_RCCL_FIX=1 ;;
    *)       VLLM_RCCL_FIX=0 ;;
  esac
fi

# ---------------------------------------------------------------- package hints
pkg_hint() { # pkg_hint <cmd> -> install hint for the target distro family
  local cmd="$1" pkg
  if [ "${DISTRO_PROFILE_FOUND:-1}" = 1 ]; then
    pkg="$(distro_pkg_for "$DISTRO" "$cmd")"
  else
    pkg="$cmd"
  fi
  case "${DISTRO_FAMILY:-unknown}" in
    deb) echo "apt-get install -y $pkg" ;;
    rpm) echo "dnf install -y $pkg" ;;
    *)   echo "install $pkg" ;;
  esac
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1 (install: $(pkg_hint "$1"))"
}

# Disk space check (GB)
require_disk() { # require_disk <GB> <path>
  local need="$1" path="${2:-$REPO_ROOT}" avail
  avail=$(df -Pk "$path" | awk 'NR==2 {print int($4/1048576)}')
  [ "$avail" -ge "$need" ] || die "insufficient disk space: $path has ${avail}GB < required ${need}GB"
}

# Common execution wrapper: only prints when DRY_RUN=1
run() {
  if [ "${DRY_RUN:-0}" = 1 ]; then
    printf '  [dry-run] %s\n' "$*"
    return 0
  fi
  "$@"
}

# ---------------------------------------------------------------- network proxy
gh_url() { # gh_url <https://github.com/...>
  if [ "${PROXY:-0}" = 1 ]; then echo "https://gh-proxy.com/$1"; else echo "$1"; fi
}

# Resolve and freeze PROXY=1|0; GIT_CONFIG_* lets every git subprocess (including
# the git calls inside fetch_sources.py) inherit insteadOf without polluting the
# user's global configuration.
resolve_proxy() {
  [ -n "${PROXY:-}" ] && return 0
  case "$PROXY_MODE" in
    cn)     PROXY=1 ;;
    direct) PROXY=0 ;;
    auto)
      # Direct mode needs both the source host (GitHub) and the wheel index
      # (PyPI); without the second check a reachable GitHub makes pip hang.
      _probe_failed=""
      curl -fsSI -m 8 https://github.com >/dev/null 2>&1 || _probe_failed="github.com"
      curl -fsSL -m 8 -o /dev/null https://pypi.org/simple/pip/ 2>/dev/null \
        || _probe_failed="${_probe_failed:+$_probe_failed, }pypi.org"
      if [ -z "$_probe_failed" ]; then
        PROXY=0
      else
        PROXY=1
        warn "direct access failed (${_probe_failed}), enabling mirror mode (gh-proxy + Tsinghua PyPI)"
      fi ;;
    *) die "unknown --proxy mode: $PROXY_MODE (expected cn|direct|auto)" ;;
  esac
  export PROXY
  if [ "$PROXY" = 1 ]; then
    export GIT_CONFIG_COUNT=1
    export GIT_CONFIG_KEY_0="url.https://gh-proxy.com/https://github.com/.insteadOf"
    export GIT_CONFIG_VALUE_0="https://github.com/"
    export PIP_INDEX_URL="$PYPI_MIRROR"
    export PIP_EXTRA_INDEX_URL="$PYPI_MIRROR"
    export UV_INDEX_URL="$PYPI_MIRROR"
    export UV_DEFAULT_INDEX="$PYPI_MIRROR"
  fi
}

therock_describe() {
  local commit; commit=$(therock_head)
  if [ -z "$commit" ]; then
    echo "(not initialized)"
  elif [ ! -e "$SRC_TREE/.git" ]; then
    echo "$commit"
  else
    git -C "$SRC_TREE" describe --tags --always 2>/dev/null || echo "$commit"
  fi
}

# ---------------------------------------------------------------- branch checks
current_branch() { git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown"; }
is_porting_branch() { [ -d "$REPO_ROOT/patches" ]; }
patch_arch_dir() { echo "$(patch_root)"; }

# ---------------------------------------------------------------- framework sources
src_dir() { printf '%s/%s' "$SRC_ROOT" "$1"; }     # src_dir pytorch
src_url() { printf '%s' "${SRC_URL[$1]:-}"; }
src_ref() { printf '%s' "${SRC_REF[$1]:-}"; }

export REPO_ROOT WORK_DIR LOG_DIR ARCH GPU_ID GPU_FAMILY GPU_TARGET GPU_PRODUCT \
       MODE JOBS PROXY_MODE DRY_RUN BUILD_TYPE COMPONENTS PYTHON_PACKAGES \
       ROCM_VERSION RELEASE_CHANNEL BASE_IMAGE IMAGE_TAG THEROCK_EXTRA_ARGS \
       IMAGE_KIND WHEEL_MODE SRC_ROOT VENV_STACK WHEELHOUSE IMAGE_CTX STACK_VENV \
       VLLM_DEFAULT_MODEL VLLM_DEFAULT_PORT VLLM_RCCL_FIX WHEELHOUSE_DIR \
       AMDG_VERSION IMG_ARCH IMAGE_REPO \
       DISTRO DISTRO_FAMILY DISTRO_PROFILE_FOUND IMAGE_OS IMAGE_FAMILY IMAGE_INSTALL_FRAGMENT \
       BASELINE COMBO COMBO_DESC BASELINE_PATCH_DIR THEROCK_PIN \
       BUILDER_IMAGE BUILD_EXEC BUILD_HOST_OS HOST_OS HOST_ARCH \
       PYTHON_BIN SYSTEM_PYTHON DISTRO_PYTHON_VERSION \
       LLVM_CC LLVM_CXX PIP_BUILD_CC PIP_BUILD_CXX PIP_BUILD_CXXFLAGS \
       TRITON_BUILD_PROTON IMAGE_VENV_RELINK IMAGE_LIBEDIT_COMPAT \
       PLAN_FP PLAN_FILE IMAGE_TAG_QUALIFIED THEROCK_TAG

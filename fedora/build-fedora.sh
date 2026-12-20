#!/usr/bin/env bash
# Fedora 45 host entry point for building the rvocs-hcs-amd image.
#
# This kit supplies the recipes in this repository plus a prebuilt cp314
# wheelhouse (torch / torchvision / triton / vLLM). Everything else is built
# from source on the Fedora 45 riscv64 host: TheRock/ROCm, Python runtime
# dependencies, and the Ubuntu 26.04 container image.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

KIT_VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION")"
RELEASE_TAG="fedora45-${KIT_VERSION}"
DEFAULT_IMAGE_TAG="rvocs-vllm-therock10.0-r9700-riscv64:${RELEASE_TAG}"
WHEELHOUSE_ASSET="rvocs-${RELEASE_TAG}-wheelhouse-cp314-riscv64.tar.zst"
WHEELHOUSE_SHA_FILE="$SCRIPT_DIR/wheelhouse.sha256"

STAGE="all"
WORK_DIR="${WORK_DIR:-$REPO_ROOT/work}"
IMAGE_TAG="${IMAGE_TAG:-$DEFAULT_IMAGE_TAG}"
BASE_IMAGE="${BASE_IMAGE:-ubuntu:26.04}"
PROXY_MODE="${PROXY_MODE:-auto}"
JOBS="${JOBS:-}"
WHEELHOUSE_PATH="${WHEELHOUSE_PATH:-}"
GPU_ID="${GPU_ID:-r9700}"
ALLOW_UNSUPPORTED_HOST=0
DRY_RUN=0
GPU_RUN="${GPU_RUN:-0}"

log()  { printf '\033[1;36m[%s]\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: ./fedora/build-fedora.sh [options]

Builds the rvocs-hcs-amd vLLM image on a Fedora 45 riscv64 host using the
prebuilt wheelhouse and source-building TheRock/ROCm.

Options:
  --stage <name>        all | preflight | prep | build | wheels | image | verify
                        (default: all; use individual stages to resume)
  --wheelhouse <path>   wheelhouse .tar.zst asset or unpacked wheel directory
                        (default: search next to the recipe and ./wheelhouse)
  --tag <image:tag>     image tag (default: $DEFAULT_IMAGE_TAG)
  --base-image <image>  final image base (default: ubuntu:26.04)
  --workdir <dir>       work directory (default: <repo>/work)
  --jobs <n>            passed to scripts/build.sh --jobs
  --proxy <mode>        auto | cn | direct (default: auto)
  --gpu <id>            GPU id (default: r9700)
  --dry-run             print the plan without changing the work directory
  --allow-unsupported-host  skip the strict Fedora 45 riscv64 host check
  -h, --help            show this help

Examples:
  ./fedora/build-fedora.sh --wheelhouse ../$WHEELHOUSE_ASSET
  ./fedora/build-fedora.sh --stage prep
  ./fedora/build-fedora.sh --stage build --jobs 24
  ./fedora/build-fedora.sh --stage wheels --wheelhouse ../$WHEELHOUSE_ASSET
  ./fedora/build-fedora.sh --stage image --tag my-registry/rvocs:fedora45
  GPU_RUN=1 ./fedora/build-fedora.sh --stage verify --wheelhouse ../$WHEELHOUSE_ASSET

Environment:
  GPU_RUN=1             enable /dev/kfd + /dev/dri checks in the verify stage
  WORK_DIR, BASE_IMAGE, IMAGE_TAG, PROXY_MODE, JOBS, WHEELHOUSE_PATH, GPU_ID
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --stage)                 STAGE="${2:?--stage requires an argument}"; shift 2 ;;
    --wheelhouse)            WHEELHOUSE_PATH="${2:?--wheelhouse requires an argument}"; shift 2 ;;
    --tag|--image-tag)       IMAGE_TAG="${2:?$1 requires an argument}"; shift 2 ;;
    --base-image)            BASE_IMAGE="${2:?--base-image requires an argument}"; shift 2 ;;
    --workdir)               WORK_DIR="${2:?--workdir requires an argument}"; shift 2 ;;
    --jobs)                  JOBS="${2:?--jobs requires an argument}"; shift 2 ;;
    --proxy)                 PROXY_MODE="${2:?--proxy requires an argument}"; shift 2 ;;
    --gpu)                   GPU_ID="${2:?--gpu requires an argument}"; shift 2 ;;
    --dry-run)               DRY_RUN=1; shift ;;
    --allow-unsupported-host) ALLOW_UNSUPPORTED_HOST=1; shift ;;
    -h|--help)               usage; exit 0 ;;
    *)                       die "unknown argument: $1 (use --help)" ;;
  esac
done

case "$STAGE" in
  all|preflight|prep|build|wheels|image|verify) ;;
  *) die "unknown --stage: $STAGE (expected: all|preflight|prep|build|wheels|image|verify)" ;;
esac

case "$PROXY_MODE" in
  auto|cn|direct) ;;
  *) die "unknown --proxy: $PROXY_MODE (expected: auto|cn|direct)" ;;
esac

check_host() {
  local strict=1
  [ "$ALLOW_UNSUPPORTED_HOST" = 1 ] && strict=0

  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [ "${ID:-}" != fedora ] || [ "${VERSION_ID:-}" != 45 ]; then
      if [ "$strict" = 1 ]; then
        die "this kit is validated on Fedora 45, found ${PRETTY_NAME:-unknown}. Use --allow-unsupported-host to override."
      fi
      warn "unsupported host: ${PRETTY_NAME:-unknown} (continuing because --allow-unsupported-host was given)"
    fi
  elif [ "$strict" = 1 ]; then
    die "cannot read /etc/os-release; expected Fedora 45 (use --allow-unsupported-host to override)"
  fi

  if [ "$(uname -m)" != riscv64 ] && [ "$strict" = 1 ]; then
    die "this kit is validated on riscv64, found $(uname -m). Use --allow-unsupported-host to override."
  fi

  local c
  for c in git docker tar zstd sha256sum; do
    command -v "$c" >/dev/null 2>&1 || die "missing required command: $c"
  done

  if [ ! -x /usr/bin/python3.14 ]; then
    die "missing /usr/bin/python3.14 (required by the image's Python 3.14 venv and TheRock CMake build)"
  fi
  # Fedora 45's default python3 is 3.15; pin all build-side Python calls to 3.14.
  export PYTHON_BIN="/usr/bin/python3.14"
  export SYSTEM_PYTHON="/usr/bin/python3.14"

  if [ "$DRY_RUN" != 1 ] && ! docker info >/dev/null 2>&1; then
    die "cannot talk to the Docker daemon (run as root or add your user to the docker group)"
  fi

  log "host: $(. /etc/os-release && echo "${PRETTY_NAME:-Fedora}") $(uname -m); python: $(/usr/bin/python3.14 --version 2>&1)"
}

ensure_git_metadata() {
  if [ -e "$REPO_ROOT/.git" ]; then
    return 0
  fi
  local bundle="$REPO_ROOT/.git-bundle/repo.bundle"
  if [ -f "$bundle" ]; then
    log "initializing Git metadata from bundled recipe snapshot"
    git -C "$REPO_ROOT" init -q
    git -C "$REPO_ROOT" fetch -q "$bundle" \
      "refs/tags/${RELEASE_TAG}:refs/tags/${RELEASE_TAG}"
    git -C "$REPO_ROOT" checkout -q -f "$RELEASE_TAG"
    return 0
  fi
  die "this directory has no .git metadata and no .git-bundle/repo.bundle.
Clone the tagged recipe instead:
  git clone --branch $RELEASE_TAG --depth 1 https://github.com/RVOCs-org/rvocs-hcs-amd.git"
}

resolve_wheelhouse() {
  if [ -z "$WHEELHOUSE_PATH" ]; then
    local c
    for c in "$REPO_ROOT/../$WHEELHOUSE_ASSET" "$REPO_ROOT/$WHEELHOUSE_ASSET" "$REPO_ROOT/wheelhouse"; do
      if [ -e "$c" ]; then WHEELHOUSE_PATH="$c"; break; fi
    done
  fi
  if [ -d "$WHEELHOUSE_PATH" ]; then
    WHEELHOUSE_PATH="$(cd "$WHEELHOUSE_PATH" && pwd)"
  elif [ -f "$WHEELHOUSE_PATH" ]; then
    WHEELHOUSE_PATH="$(cd "$(dirname "$WHEELHOUSE_PATH")" && pwd)/$(basename "$WHEELHOUSE_PATH")"
  else
    [ -n "$WHEELHOUSE_PATH" ] || die "wheelhouse asset not found next to the recipe or in ./wheelhouse.
Pass --wheelhouse /path/to/$WHEELHOUSE_ASSET"
    die "wheelhouse path does not exist: $WHEELHOUSE_PATH"
  fi
}

stage_wheelhouse() {
  resolve_wheelhouse
  local dst="$WORK_DIR/wheelhouse"

  if [ -d "$WHEELHOUSE_PATH" ]; then
    warn "using an unpacked wheelhouse directory; archive checksum verification is skipped: $WHEELHOUSE_PATH"
    if [ "$DRY_RUN" = 1 ]; then
      log "[dry-run] would copy *.whl from $WHEELHOUSE_PATH to $dst"
      return 0
    fi
    rm -rf "$dst"
    mkdir -p "$dst"
    find "$WHEELHOUSE_PATH" -maxdepth 1 -type f -name '*.whl' -exec cp -f {} "$dst/" \;
  else
    local expected actual
    expected="$(awk 'NR==1{print $1}' "$WHEELHOUSE_SHA_FILE")"
    [ -n "$expected" ] || die "missing expected checksum in $WHEELHOUSE_SHA_FILE"
    actual="$(sha256sum "$WHEELHOUSE_PATH" | awk '{print $1}')"
    if [ "$actual" != "$expected" ]; then
      die "wheelhouse checksum mismatch for $WHEELHOUSE_PATH
  expected: $expected
  actual:   $actual"
    fi
    log "wheelhouse checksum OK ($actual)"
    if [ "$DRY_RUN" = 1 ]; then
      log "[dry-run] would extract $WHEELHOUSE_PATH to $dst"
      return 0
    fi
    rm -rf "$dst"
    mkdir -p "$dst"
    zstd -dc "$WHEELHOUSE_PATH" | tar -xf - -C "$dst"
  fi

  local p
  for p in 'torch-*.whl' 'torchvision-*.whl' 'triton-*.whl' 'vllm-*.whl'; do
    ls "$dst"/$p >/dev/null 2>&1 || die "wheelhouse is missing $p (staged at $dst)"
  done
  log "wheelhouse staged at $dst:"
  ls -lh "$dst"/*.whl | sed 's/^/  /'
}

run_build_stage() {
  local stage="$1"
  local args=(
    --gpu "$GPU_ID"
    --arch riscv64
    --mode source
    --wheel-mode source
    --components ml
    --proxy "$PROXY_MODE"
    --workdir "$WORK_DIR"
    --base-image "$BASE_IMAGE"
    --image-tag "$IMAGE_TAG"
  )
  [ -n "$JOBS" ] && args+=( --jobs "$JOBS" )
  [ "$DRY_RUN" = 1 ] && args+=( --dry-run )
  log "scripts/build.sh --stage $stage ${args[*]}"
  ( cd "$REPO_ROOT" && ./scripts/build.sh --stage "$stage" "${args[@]}" )
}

check_host
ensure_git_metadata
mkdir -p "$WORK_DIR"

# Propagate the kit version into image OCI labels without changing the
# repository's stock VERSION file.
export PYTHON_BIN SYSTEM_PYTHON
export RVOCS_VERSION="$KIT_VERSION"
export BUILD_KIT_VERSION="$RELEASE_TAG"
export BUILD_HOST_OS="fedora-45"
export GPU_RUN

case "$STAGE" in
  preflight)
    run_build_stage preflight
    ;;
  prep)
    run_build_stage prep
    ;;
  build)
    run_build_stage build
    ;;
  wheels)
    stage_wheelhouse
    run_build_stage wheels
    ;;
  image)
    run_build_stage image
    ;;
  verify)
    run_build_stage verify
    ;;
  all)
    run_build_stage preflight
    run_build_stage prep
    run_build_stage build
    stage_wheelhouse
    run_build_stage wheels
    run_build_stage image
    run_build_stage verify
    log "all done: image $IMAGE_TAG"
    ;;
esac

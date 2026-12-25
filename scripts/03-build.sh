#!/usr/bin/env bash
# Stage 3: TheRock source build (cmake configure + ninja)
#   Artifact: $DIST_DIR (flattened, complete ROCm SDK including .kpack device code)
#
# Note: once TheRock's build directory is configured, do not reconfigure it for a
#       different family. After a baseline/family change, delete build/ or run
#       scripts/tools/baseline.sh clean.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

source "$SCRIPT_DIR/lib/dist-dev-artifacts.sh"
if [ "$MODE" = prebuilt ]; then
  log "prebuilt mode needs no local compilation, skipping the build stage"
  exit 0
fi

require_cmd cmake
require_cmd ninja

if [ ! -f "$SRC_TREE/CMakeLists.txt" ]; then
  [ "$DRY_RUN" = 1 ] || die "sources not ready: $SRC_TREE (run --stage fetch first)"
  warn "dry-run: sources are not ready yet: $SRC_TREE"
fi

# ---------------------------------------------------------------------------
# Component set -> cmake switches
# ---------------------------------------------------------------------------
components_flags "$COMPONENTS" || die "unknown component set: $COMPONENTS"

# ------------------------------------------------- content-addressed shortcut --
# If the inputs are byte-identical to the last successful build and the dist
# tree is still there, there is nothing to compile. Without this guard the stage
# calls cmake/ninja anyway, and ninja is mtime based: re-checking out sources in
# the fetch stage (or any touch) rebuilds hours of work with zero content change.
FP=""
STAMP="$THEROCK_BUILD/.rvocs-inputs"
if [ -f "$SCRIPT_DIR/../ci/lib/inputs.sh" ]; then
  # shellcheck source=../ci/lib/inputs.sh
  source "$SCRIPT_DIR/../ci/lib/inputs.sh"
  FP="$(stage_key_of "$REPO_ROOT" build "$PLAN_FP" "$SRC_TREE")"
fi
if [ "${RVOCS_PRINT_FP:-0}" = 1 ]; then printf 'FP=%s\n' "$FP"; exit 0; fi
# ---------------------------------------------------------------------------
# prune_foreign_arch_devcode - keep old-arch device code out of the dist
# ---------------------------------------------------------------------------
# $DIST_DIR is a persistent install tree: narrowing THEROCK_AMDGPU_TARGETS (or
# removing a target in therock_amdgpu_targets.cmake) makes ninja skip those
# subprojects, but blobs installed by earlier multi-arch runs stay behind --
# rocBLAS Tensile fallback libs, hipBLASLt library/<arch>/, .kpack entries.
# 05-image.sh copies the dist wholesale, so stale arches would ship in the image.
# Measured 2026-11-28: 119 gfx1200 files (dated 11-22/11-23) survived a
# gfx1201-only build and would have entered RVOCs-CI-2026-11-28.
#
# Modes (RVOCS_PRUNE_OTHER_ARCH):
#   backup (default) - MOVE foreign-arch paths into
#                      ${RVOCS_ARCHIVE_ROOT:-$REPO_ROOT/work/archive/foreign-arch}/<UTC>/
#                      using the dist-relative layout plus manifest.txt, so they
#                      can be put back WITHOUT a rebuild:
#                        rsync -a <archive>/dist/ "$DIST_DIR/"
#                      Nothing is ever destroyed on the local/dev path.
#   delete           - rm -rf them (previous behaviour; use on image builds when
#                      the archive would waste disk).
#   0 | off          - leave them in $DIST_DIR untouched.
prune_foreign_arch_devcode() {
  [ "$DRY_RUN" != 1 ] || return 0
  [ -n "${GPU_TARGET:-}" ] || return 0
  local mode="${RVOCS_PRUNE_OTHER_ARCH:-backup}"
  case "$mode" in
    0|off|no) return 0 ;;
    backup|delete) ;;
    *) warn "unknown RVOCS_PRUNE_OTHER_ARCH='$mode' -> using backup"; mode=backup ;;
  esac
  local f rel pruned=0 left=0 dir=""
  if [ "$mode" = backup ]; then
    dir="${RVOCS_ARCHIVE_ROOT:-$REPO_ROOT/work/archive/foreign-arch}/$(date -u +%Y%m%dT%H%M%SZ)"
  fi
  while IFS= read -r f; do
    case "$f" in
      *"$GPU_TARGET"*) continue ;;   # keep the arch we build for
    esac
    if [ "$mode" = backup ]; then
      rel="${f#"$DIST_DIR"/}"
      mkdir -p "$dir/dist/$(dirname "$rel")" 2>/dev/null || continue
      if mv "$f" "$dir/dist/$rel" 2>/dev/null; then
        printf '%s\n' "$rel" >>"$dir/manifest.txt"
        pruned=$((pruned + 1))
      fi
    else
      rm -rf "$f" && pruned=$((pruned + 1))
    fi
  done < <(find "$DIST_DIR" \( -name '*gfx1[0-9][0-9][0-9]*' -o -name '*gfx9[0-9][0-9][0-9]*' \) -print 2>/dev/null)
  if [ "$pruned" -gt 0 ]; then
    if [ "$mode" = backup ]; then
      log "archived $pruned foreign-arch path(s) -> $dir (restore: rsync -a '$dir/dist/' '$DIST_DIR/')"
    else
      log "deleted $pruned foreign-arch path(s); dist keeps $GPU_TARGET only"
    fi
  fi
  left=$(find "$DIST_DIR" \( -name '*gfx1[0-9][0-9][0-9]*' -o -name '*gfx9[0-9][0-9][0-9]*' \) ! -name "*$GPU_TARGET*" -print 2>/dev/null | wc -l)
  [ "${left:-0}" -gt 0 ] && warn "prune left $left foreign-arch path(s) under $DIST_DIR"
  return 0
}

if [ "$DRY_RUN" != 1 ] && [ -n "$FP" ] \
   && [ "${FORCE_REBUILD:-0}" != 1 ] && [ "${RECONFIGURE:-0}" != 1 ] \
   && [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$FP" ] && [ -d "$DIST_DIR/lib" ]; then
  log "inputs unchanged (fp=$FP) and dist present -> skipping configure+ninja (nothing to rebuild)"
  ensure_dist_dev_artifacts
  prune_foreign_arch_devcode
  log "build done (cached)"
  exit 0
fi

CMAKE_ARGS=(
  "-DCMAKE_BUILD_TYPE=$BUILD_TYPE"
  "-DTHEROCK_AMDGPU_FAMILIES=$GPU_FAMILY"
)
CMAKE_ARGS+=( "${THEROCK_CMAKE_ARGS[@]}" )

# Test targets are off when the arch profile says so (riscv64: BUILD_TESTING=ON
# pulls in gtest static libraries, which triggers a clang/lld bug with GCC-built
# COMDAT plus exception table sections). Force tests on with THEROCK_BUILD_TESTING=1.
if [ "$(arch_get "$ARCH" build_testing)" = OFF ] && [ "${THEROCK_BUILD_TESTING:-0}" != 1 ]; then
  CMAKE_ARGS+=( -DBUILD_TESTING=OFF )
fi

# ---- pin the GPU architecture ----------------------------------------------
# TheRock expands THEROCK_AMDGPU_FAMILIES into a per-arch target list, but that
# expansion only lives in a local scope: the THEROCK_AMDGPU_TARGETS cache entry
# ends up EMPTY, so subprojects get configured with an empty GPU_TARGETS. Any
# component whose CMakeLists has a built-in default then builds for every GPU it
# knows about - RCCL does exactly that (`GPU_TARGETS` defaults to `DEFAULT_GPUS`
# in projects/rccl/CMakeLists.txt). Measured on this tree (gfx1201 / R9700):
#
#   unpinned : rccl configured with 23 architectures -> 70162 ninja edges,
#              and after ~9 hours gfx1201 still had zero object files,
#   pinned   : rccl configured with gfx1200;gfx1201   -> 5790 ninja edges.
#
# So pin the resolved arch explicitly. Notes:
#   * THEROCK_AMDGPU_DIST_BUNDLE_NAME must be given too, otherwise TheRock
#     aborts with "More than one AMDGPU target bundle selected
#     (gfx120X-all;gfx1201)" - the family and the explicit target are both
#     counted as bundle selections. It only affects artifact naming
#     (therock_artifacts.cmake), not the target set.
#   * Keep the bundle name equal to the family so artifact names stay stable.
#   * A user-supplied -DTHEROCK_AMDGPU_TARGETS in THEROCK_EXTRA_ARGS (below)
#     still wins, since later -D arguments override earlier ones.
#   * THEROCK_PIN_AMDGPU_TARGET=0 restores the old (multi-arch) behaviour.
if [ -n "${GPU_TARGET:-}" ] && [ "${THEROCK_PIN_AMDGPU_TARGET:-1}" = 1 ]; then
  CMAKE_ARGS+=(
    "-DTHEROCK_AMDGPU_TARGETS=$GPU_TARGET"
    "-DTHEROCK_AMDGPU_DIST_BUNDLE_NAME=${GPU_FAMILY:-$GPU_TARGET}"
    "-DTHEROCK_TEST_AMDGPU_TARGETS=$GPU_TARGET"
  )
fi

# Extra cmake arguments (space separated), e.g.:
#   THEROCK_EXTRA_ARGS="-DTHEROCK_ENABLE_RCCL=ON -DTHEROCK_BUNDLE_3RDPARTY=OFF"
if [ -n "$THEROCK_EXTRA_ARGS" ]; then
  # shellcheck disable=SC2206
  CMAKE_ARGS+=( $THEROCK_EXTRA_ARGS )
fi

# Memory safety for the compiler subproject (OOM post-mortem 2026-11-25).
# At -j64 the LLVM/flang compile peaked past 121 GB: one cc1plus compiling flang
# objects holds ~2.7 GB RSS, the kernel OOM-killed compilers at 17:27 and the
# whole host wedged (sshd stopped forking, the CI job lost its runner). TheRock
# forwards these two knobs into the amd-llvm subproject, whose ninja ignores the
# top-level -j:
#   FLANG_PARALLEL_COMPILE_JOBS  cap concurrent flang compiles (the memory hog)
#   LLVM_PARALLEL_LINK_JOBS      cap concurrent lld links (also memory heavy)
FLANG_COMPILE_JOBS="${FLANG_COMPILE_JOBS:-24}"
LLVM_LINK_JOBS="${LLVM_LINK_JOBS:-8}"
CMAKE_ARGS+=(
  "-DFLANG_PARALLEL_COMPILE_JOBS=$FLANG_COMPILE_JOBS"
  "-DLLVM_PARALLEL_LINK_JOBS=$LLVM_LINK_JOBS"
)
if [ "${DRY_RUN:-0}" != 1 ] && [ -f "$THEROCK_BUILD/CMakeCache.txt" ]; then
  for kv in "FLANG_PARALLEL_COMPILE_JOBS=$FLANG_COMPILE_JOBS" "LLVM_PARALLEL_LINK_JOBS=$LLVM_LINK_JOBS"; do
    k="${kv%%=*}"; v="${kv#*=}"
    cv="$(sed -n "s/^${k}:[A-Z]*=//p" "$THEROCK_BUILD/CMakeCache.txt" | head -1)"
    if [ "$cv" != "$v" ]; then
      RECONFIGURE=1
      log "cache $k='$cv' -> '$v' -> forcing RECONFIGURE=1"
    fi
  done
fi

# ccache (optional, speeds up repeated builds significantly)
# Default comes from the arch profile (riscv64: 0, x86_64/aarch64: 1);
# USE_CCACHE=0|1 overrides.
CCACHE_ON=0
if command -v ccache >/dev/null 2>&1; then
  case "${USE_CCACHE:-auto}" in
    0|off|no)  CCACHE_ON=0 ;;
    1|on|yes)  CCACHE_ON=1 ;;
    *)         [ "$(arch_get "$ARCH" ccache_default)" = 1 ] && CCACHE_ON=1 || CCACHE_ON=0 ;;
  esac
elif [ "${USE_CCACHE:-auto}" = 1 ]; then
  warn "USE_CCACHE=1 but ccache is not installed (install: $(pkg_hint ccache))"
fi
if [ "$CCACHE_ON" = 1 ]; then
  if [ -f "$SRC_TREE/build_tools/setup_ccache.py" ]; then
    # TheRock recommends generating a fixed .ccache configuration with this script
    if [ "$DRY_RUN" != 1 ] && eval "$(python3 "$SRC_TREE/build_tools/setup_ccache.py" 2>/dev/null)"; then
      log "ccache enabled: $(ccache --version | head -1)"
    else
      warn "setup_ccache.py had no effect, using ccache defaults"
    fi
  fi
  CMAKE_ARGS+=(
    -DCMAKE_C_COMPILER_LAUNCHER=ccache
    -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
    -DCMAKE_HIP_COMPILER_LAUNCHER=ccache
  )
fi

# Use the SYSTEM python3 explicitly, not the venv from the fetch stage:
# if CMake resolves Python3_EXECUTABLE from the venv, hipBLASLt fails while
# generating Tensile device libraries because rocisa (nanobind) reports a leaked
# function at interpreter exit, so tensilelite-device-libraries-TensileLogic.stamp
# never gets produced. The reference implementation (103) also uses /usr/bin/python3.
SYSTEM_PYTHON="${SYSTEM_PYTHON:-/usr/bin/python3}"
[ -x "$SYSTEM_PYTHON" ] || SYSTEM_PYTHON="$(command -v python3)"
CMAKE_ARGS+=( "-DPython3_EXECUTABLE=$SYSTEM_PYTHON" )

# meson is installed into ~/.local/bin (pip --user) and non-interactive shells do
# not have that on PATH, while THEROCK_BUNDLE_SYSDEPS=ON configures check for it
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac
command -v meson >/dev/null 2>&1 || warn "meson not found on PATH (needed when THEROCK_BUNDLE_SYSDEPS=ON): pip3 install --user meson"

# Host ROCm hygiene: TheRock is self-contained, and its sub-project configures
# only unset ROCM_PATH/ROCM_DIR/HIP_PATH/HIP_DIR. Everything else a login shell
# exports for a host ROCm install still leaks into the sub-projects (2026-12-01):
#   * every ".../rocm*/bin" entry on PATH is a find_package(CONFIG) search prefix,
#     so rocWMMA resolved the host ROCm's openmp config and compiled against the
#     host clang resource headers ("unknown type name 'uint64_t'" in
#     __clang_hip_math.h); rocprofiler-sdk picked up the host rccl config
#   * HIP_CLANG_PATH is honoured by enable_language(HIP), so CMAKE_HIP_COMPILER
#     in several sub-projects resolved to the host clang
# Drop those variables and PATH entries for this stage only.
for _v in ROCM_PATH ROCM_DIR HIP_PATH HIP_DIR HIP_CLANG_PATH HSA_PATH; do
  if [ -n "${!_v:-}" ]; then
    log "ignoring host ROCm variable from the environment: $_v=${!_v}"
    unset "$_v"
  fi
done
_clean_path=()
IFS=: read -r -a _all_path <<<"$PATH"
for _d in "${_all_path[@]}"; do
  case "$_d" in
    */rocm*/bin) log "ignoring host ROCm PATH entry: $_d" ;;
    *) _clean_path+=("$_d") ;;
  esac
done
export PATH="$(IFS=:; echo "${_clean_path[*]}")"

log "build python: $SYSTEM_PYTHON (system interpreter, not the venv)"

# ---------------------------------------------------------------------------
# gfx1201-only: pin subproject DEFAULT_GPUS
# ---------------------------------------------------------------------------
# THEROCK_AMDGPU_TARGETS only reaches subprojects that honour it. hipBLASLt
# derives its architecture list from DEFAULT_GPUS, which comes from the
# gfx120X-all family in cmake/therock_amdgpu_targets.cmake. Measured 2026-11-25:
# a CI run configured hipBLASLt with "gfx1200;gfx1201" and regenerated the whole
# Tensile device library for both arches. Drop gfx1200 from that family so
# DEFAULT_GPUS has exactly one member; that changes a cache input, so force a
# reconfigure. Idempotent, and only active when the target is gfx1201.
if [ "${GPU_TARGET:-}" = gfx1201 ] && [ "${THEROCK_PIN_AMDGPU_TARGET:-1}" = 1 ]; then
  pin_out="$("$SCRIPT_DIR/tools/gfx1201-only.sh" "$SRC_TREE/cmake/therock_amdgpu_targets.cmake" 2>&1)" || {
    warn "gfx1201-only: could not patch therock_amdgpu_targets.cmake; hipBLASLt may build gfx1200 too"
    pin_out=""
  }
  [ -n "$pin_out" ] && printf '%s
' "$pin_out" | sed 's/^/  /'
  case "$pin_out" in
    *CHANGED=1*) RECONFIGURE=1; log "gfx1201-only: family list changed -> forcing RECONFIGURE=1" ;;
  esac
fi

# ---------------------------------------------------------------------------
# configure
# ---------------------------------------------------------------------------
# Keep the build hermetic: a host ROCm install (e.g. /opt/rocm -> rocm7.14.0)
# leaks into sub-projects through find_package(OpenMP) ->
#   CMakeCache: OpenMP_DIR=/opt/rocm/lib/cmake/openmp
#   compile:    -isystem /opt/rocm/lib/clang/20/include
# That older clang resource dir shadows the in-tree clang's <stdint.h> wrapper
# (same include guard, include_next chain breaks) and the device pass dies with
# "unknown type name 'uint64_t'" in __clang_hip_math.h (rocWMMA samples, on any
# machine that has a system ROCm). Hide host ROCm from find_* and scrub the
# env vars; TheRock itself does the same for the amd-llvm sub-build.
if [ -n "${THEROCK_IGNORE_HOST_ROCM:-1}" ]; then
  export CMAKE_IGNORE_PREFIX_PATH="/opt/rocm${CMAKE_IGNORE_PREFIX_PATH:+;$CMAKE_IGNORE_PREFIX_PATH}"
  unset ROCM_PATH ROCM_HOME ROCM_DIR HIP_PATH HIP_DIR 2>/dev/null || true
fi

CACHE="$THEROCK_BUILD/CMakeCache.txt"
# The TheRock build directory is shared across combos (single source tree). A
# build directory belongs to one combo/plan: mixing toolchains or distro
# profiles produces invalid objects. Record the owning plan and refuse to
# silently reuse it for a different plan.
COMBO_STAMP="$THEROCK_BUILD/.rvocs-plan"
if [ -f "$COMBO_STAMP" ] && [ "$(cat "$COMBO_STAMP" 2>/dev/null)" != "$PLAN_FP" ]; then
  die "build directory $THEROCK_BUILD belongs to another plan/combo ($(cat "$COMBO_STAMP")).
   Current combo=$COMBO plan=$PLAN_FP. Run:
      scripts/tools/baseline.sh clean --yes     # removes build/ (sources and patches are kept)
   then run --stage build again, or use a separate work directory."
fi
if [ -f "$CACHE" ]; then
  cached_family=$(sed -n 's/^THEROCK_AMDGPU_FAMILIES[^=]*=//p' "$CACHE" | head -1)
  if [ -n "$cached_family" ] && [ "$cached_family" != "$GPU_FAMILY" ]; then
    die "the build directory is configured for family=$cached_family, which differs from $GPU_FAMILY derived from --gpu.
   TheRock cannot reconfigure an existing build directory for a different family. Run:
      scripts/tools/baseline.sh clean        # removes build/ (sources and patches are kept)
   then run --stage build again"
  fi
  if [ "${RECONFIGURE:-0}" = 1 ]; then
    log "RECONFIGURE=1 -> reconfiguring the existing build directory (needed after component changes)"
    log "  ${CMAKE_ARGS[*]}"
    run cmake -B "$THEROCK_BUILD" -GNinja "$SRC_TREE" "${CMAKE_ARGS[@]}"
  else
    log "build directory already configured ($THEROCK_BUILD), skipping configure"
    log "  after changing component switches (--components / THEROCK_EXTRA_ARGS) re-run with RECONFIGURE=1"
  fi
else
  log "configure: family=$GPU_FAMILY  components=$COMPONENTS"
  log "  ${CMAKE_ARGS[*]}"
  run cmake -B "$THEROCK_BUILD" -GNinja "$SRC_TREE" "${CMAKE_ARGS[@]}"
fi
if [ "$DRY_RUN" != 1 ]; then
  printf '%s\n' "$PLAN_FP" > "$COMBO_STAMP"
fi

# Distro-specific host compiler override for amd-llvm (profile keys llvm_cc /
# llvm_cxx; e.g. Fedora 45: GCC 16 miscompiles the LLVM 23 optimizer -> gcc-15).
# Runs after every configure because TheRock regenerates _toolchain.cmake.
if [ "$DRY_RUN" != 1 ] && [ -n "$LLVM_CC$LLVM_CXX" ]; then
  _llvm_tc="$THEROCK_BUILD/compiler/amd-llvm/_toolchain.cmake"
  if [ -f "$_llvm_tc" ]; then
    if _out="$(bash "$SCRIPT_DIR/tools/llvm-host-compiler.sh" "$_llvm_tc" "$LLVM_CC" "$LLVM_CXX" 2>&1)"; then
      [ -n "$_out" ] && log "$_out"
    else
      warn "amd-llvm host compiler override failed: $_out"
    fi
  else
    warn "amd-llvm _toolchain.cmake not found at $_llvm_tc (compiler override skipped)"
  fi
fi

# ---------------------------------------------------------------------------
# build
# ---------------------------------------------------------------------------
# Memory-aware clamp. Measured 2026-11-25 on this host: one cc1plus compiling
# LLVM/flang objects peaks at ~2.7 GB RSS; with -j64 that is >170 GB and the
# kernel OOM-killed compilers at 17:27, which wedged the whole box (sshd could
# not fork, the CI job lost its runner). Budget 80% of MemAvailable at 3 GB per
# concurrent compiler so the build degrades in speed instead of dying.
if [ "$DRY_RUN" != 1 ]; then
  mem_gb=$(awk '/MemAvailable/{printf "%d",$2/1024/1024}' /proc/meminfo)
  safe_jobs=$(( mem_gb * 80 / 100 / 3 ))
  [ "$safe_jobs" -lt 4 ] && safe_jobs=4
  if [ -n "${RVOCS_SAFE_JOBS_OVERRIDE:-}" ]; then
    log "memory clamp override: safe_jobs=$safe_jobs -> $RVOCS_SAFE_JOBS_OVERRIDE (RVOCS_SAFE_JOBS_OVERRIDE)"
    safe_jobs="$RVOCS_SAFE_JOBS_OVERRIDE"
  fi
  if [ "$JOBS" -gt "$safe_jobs" ]; then
    log "clamp parallel $JOBS -> $safe_jobs (MemAvailable ${mem_gb}G, ~3G per compiler)"
    JOBS=$safe_jobs
  fi
fi

# Nested sub-builds read CMAKE_BUILD_PARALLEL_LEVEL from the environment, not
# from the outer -j, so keep them aligned with the clamped value (unless an
# explicit sub-build cap is requested further down).
if [ "${THEROCK_SUBPROJECT_JOBS:-0}" = 0 ]; then
  export CMAKE_BUILD_PARALLEL_LEVEL="$JOBS"
fi

# The explicit -j only steers the outer ninja. TheRock's per-component builds
# (teatime.py -> `cmake --build` without -j) take their parallelism from
# CMAKE_BUILD_PARALLEL_LEVEL, exported from JOBS in lib/common.sh.
log "compiling (parallel=$JOBS, nested=$CMAKE_BUILD_PARALLEL_LEVEL)... log: $LOG_DIR/build.log"
# Sub-build parallelism -------------------------------------------------------
# Each subproject is built by `cmake --build <dir>` with no -j (verified in
# build/logs/*_build.log: the EXEC line is plain `cmake --build <dir>`), so
# every concurrently running subproject spawns its own full-machine job set.
# Measured 2026-11-25 22:40: rccl + composable_kernel + hipBLASLt + rocFFT were
# running together -> 247 clang processes on 80 cores, load 160, 0% idle, while
# composable_kernel only finished 1.3 of 1015 edges per minute. `cmake --build`
# honours CMAKE_BUILD_PARALLEL_LEVEL from the environment, so one shared value
# keeps the SUM of sub-builds near the core count (and bounds memory as well).
# Default 0 = no cap (each sub-build uses the whole machine). Measured on
# 2026-11-25: capping at 24 made composable_kernel 3x slower (0.4 vs 1.3
# completed objects per minute), because its instance TUs are pure CPU work
# and there is no memory win. Set THEROCK_SUBPROJECT_JOBS=<n> to cap again.
if [ "${THEROCK_SUBPROJECT_JOBS:-0}" != 0 ]; then
  export CMAKE_BUILD_PARALLEL_LEVEL="${THEROCK_SUBPROJECT_JOBS:-0}"
  log "sub-build parallelism: CMAKE_BUILD_PARALLEL_LEVEL=$CMAKE_BUILD_PARALLEL_LEVEL (sum over subprojects; THEROCK_SUBPROJECT_JOBS=${THEROCK_SUBPROJECT_JOBS:-0})"
fi

# rocisa nanobind stable-ABI workaround (riscv64 / Python 3.14) ---------------
# _rocisa.abi3.so (AMD clang 23) segfaults in __dynamic_cast during TensileLite
# kernel generation (2026-11-26, reproducible twice, 10-15G RSS -> not memory).
# Rebuilding without the stable ABI is verified; the helper is idempotent.
if [ "${DRY_RUN:-0}" != 1 ]; then
  bash "$SCRIPT_DIR/tools/patch-rocisa-noabi3.sh" "$SCRIPT_DIR/.." || {
    log "ERROR: rocisa stable-ABI workaround failed"; exit 1; }
fi

# Progress heartbeat ---------------------------------------------------------
# The top-level ninja advances once per whole subproject, so hours can pass
# without a new line in build.log (2026-11-25: hipBLASLt Tensile launched 50198
# assembly tasks and printed nothing for ~2 h, which looked like a hang). Append
# one line every 5 min with each subproject's own edge counter plus memory/load,
# so "slow" can be told apart from "dead".
if [ "$DRY_RUN" != 1 ]; then
  (
    while :; do
      sleep 300
      line="$(date +%H:%M:%S) heartbeat"
      for f in "$THEROCK_BUILD"/logs/*_build.log; do
        [ -f "$f" ] || continue
        p="$(grep -aoE '\[[0-9]+/[0-9]+\]' "$f" | tail -1)"
        [ -n "$p" ] && line="$line $(basename "$f" _build.log)=$p"
      done
      line="$line mem=$(awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}END{printf "%dG/%dG",(t-a)/1048576,t/1048576}' /proc/meminfo)"
      line="$line load=$(cut -d' ' -f1 /proc/loadavg)"
      printf '%s\n' "$line" >> "$LOG_DIR/build.heartbeat.log"
    done
  ) &
  HB_PID=$!
  trap 'kill "$HB_PID" 2>/dev/null || true' EXIT
fi
if [ "$DRY_RUN" = 1 ]; then
  printf '  [dry-run] cmake --build %s -j %s\n' "$THEROCK_BUILD" "$JOBS"
else
  cmake --build "$THEROCK_BUILD" -j "$JOBS" 2>&1 | tee -a "$LOG_DIR/build.log"
fi

# ---------------------------------------------------------------------------
# result checks
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" != 1 ]; then
  [ -d "$DIST_DIR" ] || die "build artifact not found: $DIST_DIR"
  log "build artifact: $DIST_DIR ($(du -sh "$DIST_DIR" | awk '{print $1}'))"
  if [ -d "$DIST_DIR/.kpack" ]; then
    n=$(ls -1 "$DIST_DIR/.kpack" | grep -c -- "$GPU_TARGET" || true)
    log "  device code kpack ($GPU_TARGET): ${n:-0} entries"
    [ "${n:-0}" -gt 0 ] || warn "no kpack for $GPU_TARGET, check whether THEROCK_AMDGPU_FAMILIES=$GPU_FAMILY is correct"
  else
    warn "$DIST_DIR/.kpack not found (older TheRock may inline device code in the .so files)"
  fi
fi

# ---------------------------------------------------------------------------
# rccl-tests (NCCL benchmark tools: all_reduce_perf, ...)
# ---------------------------------------------------------------------------
# Not part of the TheRock build graph: rccl is configured with BUILD_TESTS=OFF
# and rocm-systems never adds the rccl-tests subproject, so the *_perf tools
# are missing from the dist. Build them from the in-tree source project
# against $DIST_DIR and install into it - 05-image.sh copies the dist tree
# wholesale, so the tools ship in the images automatically.
# ROCM_PATH must be explicit: rccl-tests' toolchain file and its
# CMAKE_INSTALL_PREFIX both default to /opt/rocm (host install). GPU_TARGETS
# must be pinned, otherwise the project compiles for every arch in its
# DEFAULT_GPUS list (14 targets).
if [ "${BUILD_RCCL_TESTS:-1}" = 1 ]; then
  RCCL_TESTS_SRC="$SRC_TREE/rocm-systems/projects/rccl-tests"
  RCCL_TESTS_BUILD="$THEROCK_BUILD/rccl-tests"
  if [ ! -f "$RCCL_TESTS_SRC/CMakeLists.txt" ]; then
    warn "rccl-tests sources not found: $RCCL_TESTS_SRC (skipping)"
  elif [ "$DRY_RUN" = 1 ]; then
    printf '  [dry-run] cmake -B %s -GNinja -S %s -DROCM_PATH=%s -DGPU_TARGETS=%s -DUSE_MPI=OFF\n' \
      "$RCCL_TESTS_BUILD" "$RCCL_TESTS_SRC" "$DIST_DIR" "$GPU_TARGET"
  else
    log "building rccl-tests -> $DIST_DIR/bin (log: $LOG_DIR/rccl-tests.log)"
    cmake -B "$RCCL_TESTS_BUILD" -GNinja -S "$RCCL_TESTS_SRC" \
      -DCMAKE_BUILD_TYPE=Release \
      -DROCM_PATH="$DIST_DIR" \
      -DCMAKE_INSTALL_PREFIX="$DIST_DIR" \
      -DCMAKE_INSTALL_RPATH="\$ORIGIN/../lib" \
      -DGPU_TARGETS="$GPU_TARGET" \
      -DUSE_MPI=OFF \
      2>&1 | tee -a "$LOG_DIR/rccl-tests.log"
    cmake --build "$RCCL_TESTS_BUILD" -j "$JOBS" 2>&1 | tee -a "$LOG_DIR/rccl-tests.log"
    cmake --install "$RCCL_TESTS_BUILD" 2>&1 | tee -a "$LOG_DIR/rccl-tests.log"
    # cmake's install-time RPATH rewrite leaves the host-absolute build path
    # ($DIST_DIR/lib) in the binaries; rewrite to the portable $ORIGIN-relative
    # form the rest of the dist tree uses, so the tools also run without
    # LD_LIBRARY_PATH set (e.g. bare `docker exec ... /opt/rocm/bin/*_perf`).
    if command -v patchelf >/dev/null 2>&1; then
      for t in "$DIST_DIR"/bin/*_perf; do
        patchelf --set-rpath '$ORIGIN/../lib' "$t" 2>>"$LOG_DIR/rccl-tests.log" || true
      done
    else
      warn "patchelf not found: rccl-tests keep a host-absolute RUNPATH (image ENV LD_LIBRARY_PATH still resolves it)"
    fi
    n=$(find "$DIST_DIR/bin" -maxdepth 1 -type f -name '*_perf' | wc -l)
    if [ "${n:-0}" -gt 0 ]; then
      log "rccl-tests installed: $n perf tools in $DIST_DIR/bin"
    else
      warn "rccl-tests install produced no *_perf tools, check $LOG_DIR/rccl-tests.log"
    fi
  fi
fi

ensure_dist_dev_artifacts
prune_foreign_arch_devcode
[ "$DRY_RUN" != 1 ] && [ -n "$FP" ] && printf '%s\n' "$FP" > "$STAMP"
log "build done"

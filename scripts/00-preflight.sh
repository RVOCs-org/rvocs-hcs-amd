#!/usr/bin/env bash
# Stage 0: environment self-check (read-only; reports problems and gives one-line installs)
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

FAIL=0
ok()   { printf '  [ OK ] %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAIL=1; }
note() { printf '  [ -- ] %s\n' "$*"; }

echo "== plan =="
ok "arch=$ARCH  builder=$DISTRO ($BUILD_EXEC)  image-os=$IMAGE_OS  baseline=$BASELINE"
if [ "$DISTRO_PROFILE_FOUND" = 1 ]; then
  ok "combo=$COMBO (supported baselines: $(combo_get "$COMBO" supported_baselines))"
else
  note "no build-environment profile for distro '$DISTRO' (prebuilt fallback; declared: ${DISTRO_IDS[*]})"
fi
ok "base image: $BASE_IMAGE  image tag: $IMAGE_TAG"
ok "workdir: $WORK_DIR  plan-fp: $PLAN_FP"
if [ "$BUILD_EXEC" = builder ]; then
  ok "stages fetch/workdir/build/wheels run in builder container: $BUILDER_IMAGE"
else
  ok "stages fetch/workdir/build/wheels run natively on host ($HOST_OS)"
fi

echo "== host =="
ok "arch=$(uname -m)  target arch=$ARCH  jobs=$JOBS (nested builds: CMAKE_BUILD_PARALLEL_LEVEL=$CMAKE_BUILD_PARALLEL_LEVEL)"
[ "$(uname -m)" = "$ARCH" ] || note "target arch differs from host ($ARCH != $(uname -m)): only reasonable with cross/emulated builds"
mem_total=$(awk '/^MemTotal/ {print int($2/1048576)}' /proc/meminfo 2>/dev/null || echo 0)
if [ "$MODE" = source ]; then
  if [ "$mem_total" -ge 60 ]; then ok "memory ${mem_total}GB"
  else note "memory ${mem_total}GB - lower --jobs on small hosts (amd-llvm linking takes 4-8GB per job)"; fi
else
  ok "memory ${mem_total}GB"
fi
if [ "$DISTRO_FAMILY" = deb ] && command -v ldd >/dev/null 2>&1; then
  glibc=$(ldd --version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+' | head -n1 || true)
  want_glibc="$(distro_get "$DISTRO" glibc_min)"
  if [ -n "$glibc" ] && [ -n "$want_glibc" ]; then
    if [ "$(printf '%s\n%s\n' "$glibc" "$want_glibc" | sort -V | head -1)" = "$want_glibc" ]; then
      ok "glibc $glibc (>= $want_glibc)"
    else
      note "glibc $glibc < $want_glibc expected by profile $DISTRO"
    fi
  fi
fi

echo "== toolchain =="
for c in git curl tar; do
  command -v "$c" >/dev/null 2>&1 && ok "$c $(command -v "$c")" || bad "missing $c (install: $(pkg_hint "$c"))"
done

if [ "$MODE" = source ]; then
  if [ "$BUILD_EXEC" = builder ]; then
    note "source toolchain is provided by builder image: $BUILDER_IMAGE"
    if command -v docker >/dev/null 2>&1; then
      if docker image inspect "$BUILDER_IMAGE" >/dev/null 2>&1; then
        ok "builder image present locally: $BUILDER_IMAGE"
      else
        note "builder image not pulled yet: $BUILDER_IMAGE (docker will pull it on first stage)"
      fi
    else
      note "docker not reachable on host; builder container cannot start until docker is installed"
    fi
  else
    for c in cmake ninja; do
      command -v "$c" >/dev/null 2>&1 && ok "$c" || bad "missing $c (install: $(pkg_hint "$c"))"
    done
    if [ -x "$PYTHON_BIN" ] || command -v "$PYTHON_BIN" >/dev/null 2>&1; then
      ok "python (build) $PYTHON_BIN $("$PYTHON_BIN" --version 2>&1 | awk '{print $2}')"
    else
      bad "missing build python: $PYTHON_BIN (install: $(pkg_hint "$(basename "$PYTHON_BIN")"))"
    fi
    if [ -x "$SYSTEM_PYTHON" ] || command -v "$SYSTEM_PYTHON" >/dev/null 2>&1; then
      ok "python (system, CMake) $SYSTEM_PYTHON"
    else
      bad "missing system python: $SYSTEM_PYTHON"
    fi
    # gfortran is often installed with a version suffix (gfortran-15) while TheRock
    # needs an executable named gfortran
    if command -v gfortran >/dev/null 2>&1; then
      ok "gfortran $(command -v gfortran)"
    elif ls /usr/bin/gfortran-* >/dev/null 2>&1; then
      note "only $(basename "$(ls /usr/bin/gfortran-* | head -1)") is present; the gfortran symlink is missing:
         sudo ln -s $(ls /usr/bin/gfortran-* | head -1) /usr/local/bin/gfortran"
    else
      bad "missing gfortran (install: $(pkg_hint gfortran))"
    fi
    if command -v cmake >/dev/null 2>&1; then
      cmake_ver=$(cmake --version | head -1 | awk '{print $3}')
      ok "cmake version $cmake_ver"
    fi
    if command -v ninja >/dev/null 2>&1; then ok "ninja $(ninja --version)"; fi

    # TheRock's sysdeps are built with meson (the docs ask for 1.12.0)
    if command -v meson >/dev/null 2>&1; then
      ok "meson $(meson --version 2>/dev/null)"
    else
      note "missing meson (needed by TheRock sysdeps): install: $(pkg_hint meson)"
    fi

    # patchelf: TheRock's kpack unpacking needs the build carrying PR#544
    if command -v patchelf >/dev/null 2>&1; then
      note "patchelf $(patchelf --version 2>&1 | awk '{print $2}') - if kpack splitting reports ELF errors, install the pinned upstream build:
         sudo env INSTALL_PREFIX=/usr/local $SRC_TREE/dockerfiles/install_pinned_patchelf.sh"
    else
      note "patchelf is not installed: kpack unpacking will fail. Before building run
         sudo env INSTALL_PREFIX=/usr/local $SRC_TREE/dockerfiles/install_pinned_patchelf.sh"
    fi

    # python dependencies needed by kpack splitting: the fetch stage installs
    # them into the build venv; check that interpreter when it already exists.
    _kpack_py=""
    if [ -x "$WORK_DIR/venv/bin/python" ]; then _kpack_py="$WORK_DIR/venv/bin/python"; fi
    if [ -n "$_kpack_py" ] && "$_kpack_py" -c 'import msgpack, zstandard' >/dev/null 2>&1; then
      ok "python modules msgpack/zstandard ($_kpack_py)"
    elif "$PYTHON_BIN" -c 'import msgpack, zstandard' >/dev/null 2>&1; then
      ok "python modules msgpack/zstandard ($PYTHON_BIN)"
    else
      note "missing msgpack or zstandard (needed for kpack splitting); the fetch stage installs them into the build venv ($WORK_DIR/venv)"
    fi

    # profile-selected compilers (distro-specific workarounds)
    if [ -n "$LLVM_CC" ] || [ -n "$LLVM_CXX" ]; then
      for c in "$LLVM_CC" "$LLVM_CXX"; do
        [ -z "$c" ] && continue
        if [ -x "$c" ] || command -v "$c" >/dev/null 2>&1; then ok "amd-llvm compiler $c"
        else bad "amd-llvm compiler from profile not found: $c (install: $(pkg_hint "$(basename "$c")"))"; fi
      done
    fi
    if [ -n "$PIP_BUILD_CC" ] || [ -n "$PIP_BUILD_CXX" ]; then
      for c in "$PIP_BUILD_CC" "$PIP_BUILD_CXX"; do
        [ -z "$c" ] && continue
        if [ -x "$c" ] || command -v "$c" >/dev/null 2>&1; then ok "pip source-build compiler $c"
        else bad "pip source-build compiler from profile not found: $c (install: $(pkg_hint "$(basename "$c"))"))"; fi
      done
    fi
  fi
else
  for c in curl tar; do require_cmd "$c"; done
  ok "prebuilt mode: no local compiler needed"
fi

echo "== docker =="
if command -v docker >/dev/null 2>&1; then
  ok "docker $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ,)"
  if docker info >/dev/null 2>&1; then
    ok "docker daemon reachable (BuildKit: $(docker buildx version 2>/dev/null | awk '{print $2}' | head -1))"
  else
    bad "docker daemon unreachable (add your user to the docker group, or use sudo)"
  fi
  docker buildx version >/dev/null 2>&1 || note "installing buildx is recommended (--build-context needs BuildKit >= 0.11)"
else
  bad "missing docker (install: $(pkg_hint docker))"
fi

echo "== disk =="
if [ "$MODE" = source ]; then
  need=220
else
  need=40
fi
avail=$(df -Pk "$REPO_ROOT" | awk 'NR==2 {print int($4/1048576)}')
if [ "$avail" -ge "$need" ]; then ok "${avail}GB available (>= ${need}GB recommended)"
else bad "${avail}GB available < ${need}GB recommended (a source build needs 200GB+)"; fi

echo "== upstream baseline =="
pin=$(therock_pin_commit)
if [ -z "$pin" ]; then
  bad "no upstream/therock submodule gitlink found (.gitmodules missing or the repository is incomplete)"
else
  ok "pin = ${pin:0:12} ($(git -C "$REPO_ROOT" config -f .gitmodules --get submodule.upstream/therock.url 2>/dev/null || echo '?')); baseline $BASELINE expects ${THEROCK_PIN:0:12}"
  if [ "$THEROCK_PIN" != "$pin" ]; then
    note "baseline profile pin (${THEROCK_PIN:0:12}) differs from the submodule gitlink (${pin:0:12}) - the gitlink stays authoritative for source builds"
  fi
  if [ -d "$SRC_TREE/.git" ] || [ -f "$SRC_TREE/.git" ]; then
    head=$(therock_head)
    if [ "$head" = "$pin" ]; then ok "submodule work tree = pin"
    else note "submodule work tree ${head:0:12} != pin ${pin:0:12} (--stage fetch synchronizes it)"; fi
  else
    note "submodule not initialized (--stage fetch clones it)"
  fi
fi

if is_porting_branch; then
  echo "== patch layer =="
  pr="$(patch_root)"
  ok "$pr (components: $(patch_components | tr '\n' ' '))"
  miss=0
  for comp in $(patch_components); do
    s="$pr/$comp/series"
    [ -f "$s" ] || { note "component $comp has no series file"; continue; }
    while IFS= read -r p; do
      case "$p" in ''|'#'*) continue ;; esac
      [ -f "$pr/$comp/$p" ] || { bad "patch file missing: $pr/$comp/$p"; miss=1; }
    done < "$s"
  done
  [ "$miss" = 0 ] && ok "every patch referenced by the series is present"
else
  note "patches/ missing (patch layer disabled)"
fi

echo
if [ "$FAIL" = 0 ]; then
  log "PREFLIGHT_OK"
else
  die "PREFLIGHT_FAILED (fix the [FAIL] items above and retry)"
fi

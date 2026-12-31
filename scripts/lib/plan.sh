#!/usr/bin/env bash
# ============================================================================
# Plan engine: orthogonal dimensions -> profiles -> resolved, frozen plan.
#
# Dimensions (all declared as data, never as script branches):
#   arch       config/arch/<id>.sh       target architecture
#   builder    config/distro/<id>.sh     build-environment distro (host or container)
#   image_os   config/image/<id>.sh      runtime base image distro
#   baseline   config/baseline/<id>.sh   software version set (upstream pins + patches)
#   combos     config/combos.sh          declared platforms (arch,builder,image_os) + supported baselines
#
# Resolution precedence (single implementation, plan_resolve):
#   CLI options > environment > combo declaration / host os-release > profile defaults
#
# The resolved plan is frozen into $WORK_DIR/plan.env (product-affecting inputs
# only); plan_fp is its sha256 prefix and is used by cache keys, CI markers and
# OCI labels. Execution knobs (--jobs, --workdir, --proxy) are NOT part of it.
# ============================================================================

type die >/dev/null 2>&1 || die() { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

declare -A ARCH_KV=() DISTRO_KV=() IMAGE_KV=() BASELINE_KV=() COMBO_KV=()
declare -A DISTRO_PKG=()
ARCH_IDS=() DISTRO_IDS=() IMAGE_IDS=() BASELINE_IDS=() COMBO_IDS=()

# ---- declarative profile builders -----------------------------------------
_plan_kv_store() { # _plan_kv_store <array-name> <id> <key=value...>
  local arr="$1" id="$2"; shift 2
  local kv k
  for kv in "$@"; do
    case "$kv" in *=*) ;; *) continue ;; esac
    k="${kv%%=*}"
    eval "$arr[\"\$id:\$k\"]=\"\${kv#*=}\""
  done
}

arch_define()     { local id="$1"; shift; ARCH_IDS+=("$id");     _plan_kv_store ARCH_KV "$id" "$@"; }
distro_define()   { local id="$1"; shift; DISTRO_IDS+=("$id");   _plan_kv_store DISTRO_KV "$id" "$@"; }
image_define()    { local id="$1"; shift; IMAGE_IDS+=("$id");    _plan_kv_store IMAGE_KV "$id" "$@"; }
baseline_define() { local id="$1"; shift; BASELINE_IDS+=("$id"); _plan_kv_store BASELINE_KV "$id" "$@"; }

arch_get()     { local id="$1" k="$2"; printf '%s' "${ARCH_KV["$id:$k"]:-}"; }
distro_get()   { local id="$1" k="$2"; printf '%s' "${DISTRO_KV["$id:$k"]:-}"; }
image_get()    { local id="$1" k="$2"; printf '%s' "${IMAGE_KV["$id:$k"]:-}"; }
baseline_get() { local id="$1" k="$2"; printf '%s' "${BASELINE_KV["$id:$k"]:-}"; }
combo_get()    { local id="$1" k="$2"; printf '%s' "${COMBO_KV["$id:$k"]:-}"; }

distro_pkg() { # distro_pkg <distro> <cmd> <package>
  DISTRO_PKG["$1:$2"]="$3"
}
distro_pkg_for() { # distro_pkg_for <distro> <cmd> -> package name (cmd itself as fallback)
  local d="$1" cmd="$2"
  printf '%s' "${DISTRO_PKG["$d:$cmd"]:-$cmd}"
}

combo_declare() { # combo_declare <id> <arch> <builder> <image_os> <supported-baselines|all> [description...]
  local id="$1" arch="$2" builder="$3" image_os="$4" supported="$5"
  shift 5 || true
  COMBO_IDS+=("$id")
  COMBO_KV["$id:arch"]="$arch"
  COMBO_KV["$id:builder"]="$builder"
  COMBO_KV["$id:image_os"]="$image_os"
  COMBO_KV["$id:supported_baselines"]="$supported"
  COMBO_KV["$id:desc"]="${*:-}"
}

plan_load_configs() {
  local f
  for f in "$REPO_ROOT"/config/arch/*.sh; do [ -f "$f" ] && source "$f"; done
  for f in "$REPO_ROOT"/config/distro/*.sh; do [ -f "$f" ] && source "$f"; done
  for f in "$REPO_ROOT"/config/image/*.sh; do [ -f "$f" ] && source "$f"; done
  for f in "$REPO_ROOT"/config/baseline/*.sh; do [ -f "$f" ] && source "$f"; done
  [ -f "$REPO_ROOT/config/combos.sh" ] && source "$REPO_ROOT/config/combos.sh"
  return 0
}

# ---- host / distro identification ------------------------------------------
_plan_os_release_file() { printf '%s' "${RVOCS_OS_RELEASE:-/etc/os-release}"; }

host_os_release_field() { # host_os_release_field <ID|VERSION_ID|ID_LIKE>
  local f key="$1" v=""
  f="$(_plan_os_release_file)"
  if [ -r "$f" ]; then
    v=$(sed -n "s/^${key}=//p" "$f" | head -1 | tr -d '"' | tr -d "'")
  fi
  printf '%s' "$v"
}

host_os_id() { # normalized id-version, e.g. ubuntu-26.04 / fedora-45
  local id vid
  id=$(host_os_release_field ID | tr '[:upper:]' '[:lower:]')
  vid=$(host_os_release_field VERSION_ID | tr -cd '0-9.')
  [ -n "$id" ] || id=unknown
  if [ -n "$vid" ]; then printf '%s-%s' "$id" "$vid"; else printf '%s' "$id"; fi
}

plan_host_family() { # family of a distro id (deb | rpm | unknown)
  local id="${1%%-*}"
  case "$id" in
    ubuntu|debian|linuxmint|pop)                   echo deb ;;
    fedora|rhel|centos|rocky|almalinux|ol|openruyi) echo rpm ;;
    *)                                             echo unknown ;;
  esac
}

plan_normalize_arch() {
  case "${1:-host}" in
    host|"")                         uname -m ;;
    x86|x86_64|amd64|x64|X86_64)     echo x86_64 ;;
    riscv|riscv64|rv64|rv64gc)       echo riscv64 ;;
    aarch64|arm64)                   echo aarch64 ;;
    *)                               echo "$1" ;;
  esac
}

# ---- profile lookups --------------------------------------------------------
_plan_in_list() { local needle="$1"; shift; local x; for x in $*; do [ "$x" = "$needle" ] && return 0; done; return 1; }

plan_combo_find() { # plan_combo_find <arch> <builder> <image_os|*> -> first matching combo id
  local id
  for id in "${COMBO_IDS[@]}"; do
    [ "${COMBO_KV["$id:arch"]}" = "$1" ] || continue
    [ "${COMBO_KV["$id:builder"]}" = "$2" ] || continue
    [ "$3" = "*" ] || [ "${COMBO_KV["$id:image_os"]}" = "$3" ] || continue
    printf '%s' "$id"
    return 0
  done
  return 1
}

# Legacy alias support: the pre-dot ids were "<arch>-<builder>" (declared
# combos, even when image_os differed) or "<arch>-<builder>-<image_os>" (the old
# undeclared fallback). Both are accepted with a deprecation note.
plan_combo_legacy_ids() { # <combo-id> -> legacy id(s), one per line
  local id="$1" a b i
  a="$(combo_get "$id" arch)"; b="$(combo_get "$id" builder)"; i="$(combo_get "$id" image_os)"
  printf '%s-%s\n' "$a" "$b"
  if [ "$i" != "$b" ]; then printf '%s-%s-%s\n' "$a" "$b" "$i"; fi
}

plan_combo_alias() { # <input> -> dot id (or return 1)
  local input="$1" id legacy
  case "$input" in *.*) return 1 ;; esac
  for id in "${COMBO_IDS[@]}"; do
    while IFS= read -r legacy; do
      if [ "$legacy" = "$input" ]; then
        printf '  [deprecated] combo id "%s" is an alias for "%s"\n' "$input" "$id" >&2
        printf '%s' "$id"
        return 0
      fi
    done < <(plan_combo_legacy_ids "$id")
  done
  return 1
}

combo_supports_baseline() { # <combo-id> <baseline-id>
  local combo="$1" bid="$2" sup b
  sup="$(combo_get "$combo" supported_baselines)"
  case "${sup:-none}" in
    all|ALL|\*) return 0 ;;
  esac
  for b in $(printf '%s' "$sup" | tr ',' ' '); do
    [ "$b" = "$bid" ] && return 0
  done
  return 1
}
plan_combo_supported_baselines_display() { # comma-separated display list
  local combo="$1" sup out="" b sep=""
  sup="$(combo_get "$combo" supported_baselines)"
  case "${sup:-none}" in
    all|ALL|\*) sup="${BASELINE_IDS[*]}" ;;
  esac
  for b in $(printf '%s' "$sup" | tr ',' ' '); do
    out="${out}${sep}${b}"; sep=", "
  done
  printf '%s' "${out:-none}"
}
plan_baseline_supports_arch() { # <baseline-id> <arch>
  local list
  list="$(baseline_get "$1" arches)"
  [ -n "$list" ] || return 0
  _plan_in_list "$2" $list
}
plan_baseline_versions() { # compact version matrix for display
  local id="$1" tr ro th tri vl
  tr="$(baseline_get "$id" therock_ref)"; ro="$(baseline_get "$id" rocm_version)"
  th="$(baseline_get "$id" torch_version)"; tri="$(baseline_get "$id" triton_version)"
  vl="$(baseline_get "$id" vllm_version)"
  printf 'therock=%s rocm=%s torch=%s triton=%s vllm=%s' \
    "${tr:--}" "${ro:--}" "${th:--}" "${tri:--}" "${vl:--}"
}

# ---- plan resolution --------------------------------------------------------
# Inputs (all optional, from CLI/env): ARCH DISTRO IMAGE_OS BASELINE COMBO MODE
# WHEEL_MODE IMAGE_KIND BASE_IMAGE PYTHON_BIN SYSTEM_PYTHON LLVM_CC LLVM_CXX
# PIP_BUILD_CC PIP_BUILD_CXX PIP_BUILD_CXXFLAGS TRITON_BUILD_PROTON
# IMAGE_VENV_RELINK IMAGE_LIBEDIT_COMPAT BUILDER_IMAGE BUILD_EXEC ROCM_VERSION
# COMPONENTS BUILD_TYPE THEROCK_EXTRA_ARGS GPU_ID WORK_DIR IMAGE_TAG
plan_resolve() {
  local cli_combo="${COMBO:-}" cli_arch="${ARCH:-}" cli_distro="${DISTRO:-}"
  local cli_image="${IMAGE_OS:-}" cli_baseline="${BASELINE:-}"

  # ---- arch ----
  ARCH="$(plan_normalize_arch "${cli_arch:-host}")"
  [ -n "$(arch_get "$ARCH" oci)" ] || die "unsupported arch: $ARCH (profiles: ${ARCH_IDS[*]})"
  local ref_distro ref_combo
  ref_distro="$(arch_get "$ARCH" reference_distro)"
  ref_combo="$(arch_get "$ARCH" reference_combo)"

  # ---- combo / builder / image_os ----
  local combo="" distro="" image_os=""
  if [ -n "$cli_combo" ]; then
    if [ -z "$(combo_get "$cli_combo" arch)" ]; then
      local alias_combo
      if alias_combo="$(plan_combo_alias "$cli_combo")"; then
        cli_combo="$alias_combo"
      fi
    fi
    [ -n "$(combo_get "$cli_combo" arch)" ] || die "unknown --combo: $cli_combo (see --list-combos)"
    local ca cb ci
    ca="$(combo_get "$cli_combo" arch)"; cb="$(combo_get "$cli_combo" builder)"; ci="$(combo_get "$cli_combo" image_os)"
    if [ -n "$cli_arch" ] && [ "$ARCH" != "$ca" ]; then
      die "--combo $cli_combo uses arch $ca, but --arch $ARCH was given"
    fi
    if [ -n "$cli_distro" ] && [ "$cli_distro" != "$cb" ]; then
      die "--combo $cli_combo uses builder $cb, but --distro $cli_distro was given"
    fi
    if [ -n "$cli_image" ] && [ "$cli_image" != "$ci" ]; then
      die "--combo $cli_combo uses image_os $ci, but --image-os $cli_image was given"
    fi
    ARCH="$ca"; distro="$cb"; image_os="$ci"; combo="$cli_combo"
  else
    distro="${cli_distro:-$(host_os_id)}"
    local found=""
    if [ -z "$cli_image" ]; then
      if found=$(plan_combo_find "$ARCH" "$distro" "*"); then
        image_os="$(combo_get "$found" image_os)"
      elif [ -n "$(image_get "$distro" base)" ]; then
        image_os="$distro"
      else
        image_os="$ref_distro"
      fi
    else
      image_os="$cli_image"
    fi
    if found=$(plan_combo_find "$ARCH" "$distro" "$image_os"); then
      combo="$found"
    else
      combo="${ARCH}.${distro}.${image_os}"
    fi
  fi

  # ---- baseline ----
  BASELINE="${cli_baseline:-${DEFAULT_BASELINE:-}}"
  [ -n "$(baseline_get "$BASELINE" rocm_version)" ] || die "unknown baseline: $BASELINE (declared: ${BASELINE_IDS[*]}; see --list-baselines)"
  local _mode_eff="${MODE:-$(arch_get "$ARCH" default_mode)}"
  [ -n "$_mode_eff" ] || case "$ARCH" in riscv64) _mode_eff=source ;; *) _mode_eff=prebuilt ;; esac
  # Baseline arch constraints apply to source builds; the x86_64 prebuilt
  # download path is not a build target and stays internal.
  if [ "$_mode_eff" != prebuilt ] && ! plan_baseline_supports_arch "$BASELINE" "$ARCH"; then
    die "baseline $BASELINE does not support arch $ARCH (supported: $(baseline_get "$BASELINE" arches))"
  fi

  # ---- image_os profile ----
  [ -n "$(image_get "$image_os" base)" ] || die "no image profile for '$image_os' (declared: ${IMAGE_IDS[*]}; see config/image/)"

  # ---- platform/baseline compatibility ----
  # Only declared build platforms restrict baselines (x86_64 prebuilt fallback
  # and other undeclared environments are resolved for the prebuilt path only).
  if [ -n "$(combo_get "$combo" arch)" ] && ! combo_supports_baseline "$combo" "$BASELINE"; then
    die "baseline '$BASELINE' is not supported by platform combo '$combo' (supported baselines: $(plan_combo_supported_baselines_display "$combo"); see --list-combos)"
  fi

  # ---- builder (distro) profile ----
  DISTRO="$distro"
  IMAGE_OS="$image_os"
  COMBO="$combo"
  COMBO_DESC="$(combo_get "$COMBO" desc)"

  # mode / wheel-mode defaults come from the arch profile
  if [ -z "${MODE:-}" ]; then
    MODE="$(arch_get "$ARCH" default_mode)"
    case "$ARCH" in
      riscv64) [ -n "$MODE" ] || MODE=source ;;
      *)       [ -n "$MODE" ] || MODE=prebuilt ;;
    esac
  fi
  if [ -z "${WHEEL_MODE:-}" ] || [ "$WHEEL_MODE" = auto ]; then
    case "$ARCH" in
      riscv64) WHEEL_MODE=source ;;
      *)       WHEEL_MODE=pip ;;
    esac
  fi
  MODE="${MODE:-source}"
  WHEEL_MODE="${WHEEL_MODE:-pip}"

  local arch_modes arch_wheel_modes
  arch_modes="$(arch_get "$ARCH" modes)"
  arch_wheel_modes="$(arch_get "$ARCH" wheel_modes)"
  _plan_in_list "$MODE" "$arch_modes" || die "arch $ARCH does not support --mode $MODE (supported: $arch_modes)"
  _plan_in_list "$WHEEL_MODE" "$arch_wheel_modes" || die "arch $ARCH does not support --wheel-mode $WHEEL_MODE (supported: $arch_wheel_modes)"

  DISTRO_PROFILE_FOUND=1
  if [ -z "$(distro_get "$DISTRO" family)" ]; then
    DISTRO_PROFILE_FOUND=0
    if [ "$MODE" = source ]; then
      die "no build-environment profile for distro '$DISTRO' (declared: ${DISTRO_IDS[*]}).
       add config/distro/$DISTRO.sh, or pick a declared distro with --distro <id> / --combo <id>"
    fi
    warn "no build-environment profile for distro '$DISTRO'; using generic prebuilt defaults (want: ${DISTRO_IDS[*]})"
  fi

  # ---- profile-derived values (explicit CLI/env wins) ----
  local dv
  if [ "$DISTRO_PROFILE_FOUND" = 1 ]; then
    DISTRO_FAMILY="$(distro_get "$DISTRO" family)"
    dv="$(distro_get "$DISTRO" python)";            PYTHON_BIN="${PYTHON_BIN:-${dv:-python3}}"
    dv="$(distro_get "$DISTRO" system_python)";     SYSTEM_PYTHON="${SYSTEM_PYTHON:-${dv:-/usr/bin/python3}}"
    dv="$(distro_get "$DISTRO" llvm_cc)";           LLVM_CC="${LLVM_CC:-$dv}"
    dv="$(distro_get "$DISTRO" llvm_cxx)";          LLVM_CXX="${LLVM_CXX:-$dv}"
    dv="$(distro_get "$DISTRO" pip_cc)";            PIP_BUILD_CC="${PIP_BUILD_CC:-$dv}"
    dv="$(distro_get "$DISTRO" pip_cxx)";           PIP_BUILD_CXX="${PIP_BUILD_CXX:-$dv}"
    dv="$(distro_get "$DISTRO" pip_cxxflags)";      PIP_BUILD_CXXFLAGS="${PIP_BUILD_CXXFLAGS:-$dv}"
    dv="$(distro_get "$DISTRO" triton_build_proton)"; TRITON_BUILD_PROTON="${TRITON_BUILD_PROTON:-${dv:-ON}}"
    dv="$(distro_get "$DISTRO" image_venv_relink)"; IMAGE_VENV_RELINK="${IMAGE_VENV_RELINK:-${dv:-0}}"
    dv="$(distro_get "$DISTRO" image_libedit_compat)"; IMAGE_LIBEDIT_COMPAT="${IMAGE_LIBEDIT_COMPAT:-${dv:-0}}"
    dv="$(distro_get "$DISTRO" builder_image)";     BUILDER_IMAGE="${BUILDER_IMAGE:-$dv}"
    DISTRO_PYTHON_VERSION="$(distro_get "$DISTRO" python_version)"
  else
    DISTRO_FAMILY="$(plan_host_family "$DISTRO")"
    PYTHON_BIN="${PYTHON_BIN:-python3}"
    SYSTEM_PYTHON="${SYSTEM_PYTHON:-/usr/bin/python3}"
    LLVM_CC="${LLVM_CC:-}"; LLVM_CXX="${LLVM_CXX:-}"
    PIP_BUILD_CC="${PIP_BUILD_CC:-}"; PIP_BUILD_CXX="${PIP_BUILD_CXX:-}"
    PIP_BUILD_CXXFLAGS="${PIP_BUILD_CXXFLAGS:-}"
    TRITON_BUILD_PROTON="${TRITON_BUILD_PROTON:-ON}"
    IMAGE_VENV_RELINK="${IMAGE_VENV_RELINK:-0}"
    IMAGE_LIBEDIT_COMPAT="${IMAGE_LIBEDIT_COMPAT:-0}"
    BUILDER_IMAGE="${BUILDER_IMAGE:-}"
    DISTRO_PYTHON_VERSION=""
  fi

  # ---- baseline pin / ROCm version ----
  local git_pin
  git_pin=$(therock_pin_commit 2>/dev/null || true)
  THEROCK_PIN="$(baseline_get "$BASELINE" therock_pin)"
  [ -n "$THEROCK_PIN" ] || THEROCK_PIN="$git_pin"
  if [ -z "${ROCM_VERSION:-}" ]; then
    ROCM_VERSION="$(baseline_get "$BASELINE" rocm_version)"
    ROCM_VERSION="${ROCM_VERSION:-10.0.0}"
  fi
  BASELINE_PATCH_DIR="$(baseline_get "$BASELINE" patch_dir)"

  # ---- image kind / base image ----
  IMAGE_KIND="${IMAGE_KIND:-vllm}"
  COMPONENTS="${COMPONENTS:-ml}"
  BUILD_TYPE="${BUILD_TYPE:-Release}"
  THEROCK_EXTRA_ARGS="${THEROCK_EXTRA_ARGS:-}"
  BASE_IMAGE="${BASE_IMAGE:-$(image_get "$IMAGE_OS" base)}"
  IMAGE_FAMILY="$(image_get "$IMAGE_OS" family)"
  IMAGE_INSTALL_FRAGMENT="$(image_get "$IMAGE_OS" install_fragment)"

  # ---- build execution environment: native when host matches, else builder container ----
  local host_os host_arch
  host_os=$(host_os_id)
  host_arch=$(uname -m)
  if [ -z "${BUILD_EXEC:-}" ]; then
    if [ "$host_os" = "$DISTRO" ]; then
      BUILD_EXEC=host
    elif [ -n "$BUILDER_IMAGE" ]; then
      BUILD_EXEC=builder
    else
      BUILD_EXEC=host
    fi
  fi
  BUILD_HOST_OS="$DISTRO"
  HOST_OS="$host_os"
  HOST_ARCH="$host_arch"

  # ---- work directory: reference combo+baseline keeps work/, others isolate ----
  local ref_path="0"
  [ "$COMBO" = "$ref_combo" ] && [ "$BASELINE" = "${DEFAULT_BASELINE}" ] && ref_path=1
  if [ -z "${WORK_DIR:-}" ]; then
    if [ "$ref_path" = 1 ]; then
      WORK_DIR="$REPO_ROOT/work"
    else
      local key="$COMBO"
      [ "$BASELINE" = "${DEFAULT_BASELINE}" ] || key="${key}-b-${BASELINE}"
      WORK_DIR="$REPO_ROOT/work/$key"
    fi
  fi

  # ---- image naming ----
  IMG_ARCH="$(arch_get "$ARCH" oci)"
  case "$IMAGE_KIND" in
    runtime) IMAGE_REPO="${IMAGE_RUNTIME_PREFIX}-${GPU_ID}-${IMG_ARCH}" ;;
    vllm|*)  IMAGE_REPO="${IMAGE_VLLM_PREFIX}-${GPU_ID}-${IMG_ARCH}" ;;
  esac
  if [ "$ARCH" = riscv64 ]; then
    :
  fi
  # keep the legacy generated name available for diagnostics only
  THEROCK_TAG=$(printf '%s' "$ROCM_VERSION" | awk -F. '{print $1"."$2}')
  local tag="${AMDG_VERSION}"
  if [ "$BASELINE" != "${DEFAULT_BASELINE}" ]; then tag="${tag}.b-${BASELINE}"; fi
  if [ "$DISTRO_PROFILE_FOUND" = 1 ] && [ "$DISTRO" != "$ref_distro" ]; then tag="${tag}.h-${DISTRO}"; fi
  if [ "$IMAGE_OS" != "$ref_distro" ]; then tag="${tag}.i-${IMAGE_OS}"; fi
  COMPUTED_IMAGE_TAG="${IMAGE_REPO}:${tag}"
  IMAGE_TAG="${IMAGE_TAG:-$COMPUTED_IMAGE_TAG}"
  IMAGE_TAG_QUALIFIED="${tag}"

  # ---- plan fingerprint ----
  PLAN_FP="$(plan_inputs | LC_ALL=C sort | sha256sum | awk '{print substr($1,1,16)}')"
  PLAN_FILE="$WORK_DIR/plan.env"
  return 0
}

# Product-affecting inputs, in canonical order (execution knobs excluded).
PLAN_VAR_NAMES=(
  ARCH BASELINE BASE_IMAGE BUILD_TYPE COMPONENTS DISTRO
  GPU_FAMILY GPU_ID GPU_TARGET
  IMAGE_KIND IMAGE_LIBEDIT_COMPAT IMAGE_OS IMAGE_VENV_RELINK
  LLVM_CC LLVM_CXX MODE
  PIP_BUILD_CC PIP_BUILD_CXX PIP_BUILD_CXXFLAGS
  PYTHON_BIN ROCM_VERSION SYSTEM_PYTHON
  THEROCK_EXTRA_ARGS THEROCK_PIN TRITON_BUILD_PROTON WHEEL_MODE
)

plan_quote() { # shell-safe single-quoted value
  local v="$1"
  printf "'%s'" "${v//\'/\'\\\'\'}"
}

plan_inputs() {
  local k
  for k in "${PLAN_VAR_NAMES[@]}"; do
    printf '%s=%s\n' "$k" "$(plan_quote "${!k:-}")"
  done
}

# Write the frozen plan (shell-sourceable, sorted). Must not include execution knobs.
plan_write() {
  local f="${PLAN_FILE:-$WORK_DIR/plan.env}" tmp
  mkdir -p "$(dirname "$f")"
  tmp="$f.tmp.$$"
  plan_inputs | LC_ALL=C sort > "$tmp"
  mv "$tmp" "$f"
}

plan_load_file() { # shell-source a plan.env into the environment
  local f="$1"
  [ -f "$f" ] || return 1
  # shellcheck disable=SC1090
  . "$f"
  export RVOCS_PLAN_SOURCED=1
  return 0
}

plan_print_field() { # plan_print_field <field>
  case "$1" in
    env)            plan_inputs | LC_ALL=C sort ;;
    arch)           printf '%s\n' "$ARCH" ;;
    distro|builder) printf '%s\n' "$DISTRO" ;;
    image-os)       printf '%s\n' "$IMAGE_OS" ;;
    baseline)       printf '%s\n' "$BASELINE" ;;
    combo)          printf '%s\n' "$COMBO" ;;
    baseline-versions) printf '%s\n' "$(plan_baseline_versions "$BASELINE")" ;;
    supported-baselines) printf '%s\n' "$(plan_combo_supported_baselines_display "$COMBO")" ;;
    patch-root)     printf '%s\n' "$(patch_root)" ;;
    builder-image)  printf '%s\n' "$BUILDER_IMAGE" ;;
    build-exec)     printf '%s\n' "$BUILD_EXEC" ;;
    base-image)     printf '%s\n' "$BASE_IMAGE" ;;
    image-tag)      printf '%s\n' "$IMAGE_TAG" ;;
    image-repo)     printf '%s\n' "$IMAGE_REPO" ;;
    workdir)        printf '%s\n' "$WORK_DIR" ;;
    plan-fp|fp)     printf '%s\n' "$PLAN_FP" ;;
    mode)           printf '%s\n' "$MODE" ;;
    wheel-mode)     printf '%s\n' "$WHEEL_MODE" ;;
    python-bin)     printf '%s\n' "$PYTHON_BIN" ;;
    system-python)  printf '%s\n' "$SYSTEM_PYTHON" ;;
    llvm-cc)        printf '%s\n' "$LLVM_CC" ;;
    llvm-cxx)       printf '%s\n' "$LLVM_CXX" ;;
    pip-cc)         printf '%s\n' "$PIP_BUILD_CC" ;;
    pip-cxx)        printf '%s\n' "$PIP_BUILD_CXX" ;;
    pip-cxxflags)   printf '%s\n' "$PIP_BUILD_CXXFLAGS" ;;
    triton-build-proton) printf '%s\n' "$TRITON_BUILD_PROTON" ;;
    *) die "unknown --print field: $1 (fields: env arch builder image-os baseline baseline-versions combo supported-baselines patch-root builder-image build-exec base-image image-tag image-repo workdir plan-fp mode wheel-mode python-bin system-python llvm-cc llvm-cxx pip-cc pip-cxx pip-cxxflags triton-build-proton)" ;;
  esac
}

plan_show() {
  echo "plan (resolved)"
  printf '  %-16s: %s\n' "arch" "$ARCH"
  printf '  %-16s: %s\n' "builder distro" "$DISTRO$([ "$DISTRO_PROFILE_FOUND" = 1 ] && echo '' || echo ' (no profile; prebuilt fallback)')"
  printf '  %-16s: %s\n' "image os" "$IMAGE_OS"
  printf '  %-16s: %s\n' "base image" "$BASE_IMAGE"
  printf '  %-16s: %s (%s)\n' "baseline" "$BASELINE" "$(plan_baseline_versions "$BASELINE")"
  printf '  %-16s: %s%s\n' "combo" "$COMBO" "$([ -n "$COMBO_DESC" ] && echo " - $COMBO_DESC")"
  printf '  %-16s: %s\n' "supported bases" "$(plan_combo_supported_baselines_display "$COMBO")"
  printf '  %-16s: %s (%s)\n' "build exec" "$BUILD_EXEC" \
    "$([ "$BUILD_EXEC" = builder ] && echo "container $BUILDER_IMAGE" || echo "native on $HOST_OS")"
  printf '  %-16s: %s\n' "gpu" "$GPU_ID ($GPU_TARGET / $GPU_FAMILY)"
  printf '  %-16s: %s\n' "mode" "ROCm=$MODE wheel=$WHEEL_MODE kind=$IMAGE_KIND components=$COMPONENTS"
  printf '  %-16s: %s\n' "python" "build=$PYTHON_BIN system=$SYSTEM_PYTHON"
  [ -n "$LLVM_CC$PIP_BUILD_CC$PIP_BUILD_CXXFLAGS" ] && \
    printf '  %-16s: %s\n' "compilers" "llvm=${LLVM_CC:-default} pip=${PIP_BUILD_CC:-default} cxxflags=${PIP_BUILD_CXXFLAGS:-none}"
  printf '  %-16s: %s\n' "patch root" "$(patch_root)"
  printf '  %-16s: %s\n' "image tag" "$IMAGE_TAG"
  printf '  %-16s: %s\n' "image fixups" "venv-relink=$IMAGE_VENV_RELINK libedit-compat=$IMAGE_LIBEDIT_COMPAT triton-proton=$TRITON_BUILD_PROTON"
  printf '  %-16s: %s\n' "workdir" "$WORK_DIR"
  printf '  %-16s: %s\n' "plan fp" "$PLAN_FP"
}

plan_list_combos() {
  local bid cid arch builder image_os supported sep count=0
  if [ -n "${BASELINE:-}" ] && [ -z "$(baseline_get "$BASELINE" rocm_version)" ]; then
    die "unknown baseline: $BASELINE (declared: ${BASELINE_IDS[*]}; see --list-baselines)"
  fi
  printf '%-7s %-12s %-12s %-40s %s\n' \
    ARCH BUILDER IMAGE_OS COMBO SUPPORTED_BASELINES
  for cid in "${COMBO_IDS[@]}"; do
    arch="$(combo_get "$cid" arch)"
    builder="$(combo_get "$cid" builder)"
    image_os="$(combo_get "$cid" image_os)"
    supported=""
    sep=""
    for bid in "${BASELINE_IDS[@]}"; do
      [ -n "${BASELINE:-}" ] && [ "$bid" != "$BASELINE" ] && continue
      combo_supports_baseline "$cid" "$bid" || continue
      plan_baseline_supports_arch "$bid" "$arch" || continue
      supported="${supported}${sep}${bid}"
      sep=", "
    done
    [ -n "$supported" ] || continue
    printf '%-7s %-12s %-12s %-40s %s\n' \
      "$arch" "$builder" "$image_os" "$cid" "$supported"
    count=$((count + 1))
  done
  echo
  echo "Legend: COMBO = platform (arch.builder.image_os); SUPPORTED_BASELINES = baselines this platform is adapted to."
  echo "Usage:  ./scripts/build.sh --combo <platform-id> --baseline <baseline-id>   (baselines: see --list-baselines)"
  if [ "$count" = 0 ]; then
    echo "No buildable combinations for the current filter."
  fi
}

plan_list_baselines() {
  local id
  if [ -n "${BASELINE:-}" ] && [ -z "$(baseline_get "$BASELINE" rocm_version)" ]; then
    die "unknown baseline: $BASELINE (declared: ${BASELINE_IDS[*]})"
  fi
  printf '%-50s %-12s %-8s %-6s %-6s %-6s %-16s %s\n' \
    BASELINE THEROCK ROCM TORCH TRITON VLLM ARCHES DESCRIPTION
  for id in "${BASELINE_IDS[@]}"; do
    [ -n "${BASELINE:-}" ] && [ "$id" != "$BASELINE" ] && continue
    printf '%-50s %-12s %-8s %-6s %-6s %-6s %-16s %s\n' \
      "$id" "$(baseline_get "$id" therock_ref)" "$(baseline_get "$id" rocm_version)" \
      "$(baseline_get "$id" torch_version)" "$(baseline_get "$id" triton_version)" \
      "$(baseline_get "$id" vllm_version)" \
      "$(baseline_get "$id" arches)" "$(baseline_get "$id" description)"
  done
  echo
  echo "Usage: ./scripts/build.sh --baseline <baseline-id> ..."
  echo "       ./scripts/build.sh --list-combos --baseline <baseline-id>   # filter combos"
}

plan_describe_json() {
  local id sep bid cid arch bsep
  printf '{\n'
  printf '  "schema": 1,\n'
  printf '  "target": "therock",\n'
  printf '  "entry": "scripts/build.sh",\n'
  printf '  "started": {\n'
  printf '    "arch": "%s",\n' "$ARCH"
  printf '    "builder": "%s",\n' "$DISTRO"
  printf '    "image_os": "%s",\n' "$IMAGE_OS"
  printf '    "baseline": "%s",\n' "$BASELINE"
  printf '    "combo": "%s",\n' "$COMBO"
  printf '    "build_exec": "%s",\n' "$BUILD_EXEC"
  printf '    "builder_image": "%s",\n' "$BUILDER_IMAGE"
  printf '    "base_image": "%s",\n' "$BASE_IMAGE"
  printf '    "image_tag": "%s",\n' "$IMAGE_TAG"
  printf '    "workdir": "%s",\n' "$WORK_DIR"
  printf '    "plan_fp": "%s"\n' "$PLAN_FP"
  printf '  },\n'
  printf '  "dimensions": {\n'
  printf '    "arch": ['; sep=""; for id in "${ARCH_IDS[@]}"; do printf '%s"%s"' "$sep" "$id"; sep=", "; done; printf '],\n'
  printf '    "distro": ['; sep=""; for id in "${DISTRO_IDS[@]}"; do printf '%s"%s"' "$sep" "$id"; sep=", "; done; printf '],\n'
  printf '    "image_os": ['; sep=""; for id in "${IMAGE_IDS[@]}"; do printf '%s"%s"' "$sep" "$id"; sep=", "; done; printf '],\n'
  printf '    "baseline": ['; sep=""; for id in "${BASELINE_IDS[@]}"; do printf '%s"%s"' "$sep" "$id"; sep=", "; done; printf ']\n'
  printf '  },\n'
  printf '  "platforms": [\n'
  sep=""
  for id in "${COMBO_IDS[@]}"; do
    printf '%s    {"id": "%s", "arch": "%s", "builder": "%s", "image_os": "%s", "supported_baselines": [' \
      "$sep" "$id" "$(combo_get "$id" arch)" "$(combo_get "$id" builder)" \
      "$(combo_get "$id" image_os)"
    bsep=""
    for bid in "${BASELINE_IDS[@]}"; do
      combo_supports_baseline "$id" "$bid" || continue
      plan_baseline_supports_arch "$bid" "$(combo_get "$id" arch)" || continue
      printf '%s"%s"' "$bsep" "$bid"
      bsep=", "
    done
    printf '], "description": "%s"}\n' "$(combo_get "$id" desc)"
    sep=","
  done
  printf '  ],\n'
  printf '  "baselines": [\n'
  sep=""
  local arch_sep a
  for id in "${BASELINE_IDS[@]}"; do
    printf '%s    {"id": "%s", "therock_ref": "%s", "rocm_version": "%s", "torch_version": "%s", "triton_version": "%s", "vllm_version": "%s", "arches": [' \
      "$sep" "$id" "$(baseline_get "$id" therock_ref)" "$(baseline_get "$id" rocm_version)" \
      "$(baseline_get "$id" torch_version)" "$(baseline_get "$id" triton_version)" \
      "$(baseline_get "$id" vllm_version)"
    arch_sep=""
    for a in $(baseline_get "$id" arches); do
      printf '%s"%s"' "$arch_sep" "$a"
      arch_sep=", "
    done
    printf '], "description": "%s"}\n' "$(baseline_get "$id" description)"
    sep=","
  done
  printf '  ],\n'
  printf '  "combos": [\n'
  sep=""
  for cid in "${COMBO_IDS[@]}"; do
    arch="$(combo_get "$cid" arch)"
    for bid in "${BASELINE_IDS[@]}"; do
      combo_supports_baseline "$cid" "$bid" || continue
      plan_baseline_supports_arch "$bid" "$arch" || continue
      printf '%s    {"combo": "%s", "baseline": "%s", "arch": "%s", "builder": "%s", "image_os": "%s"}\n' \
        "$sep" "$cid" "$bid" "$arch" "$(combo_get "$cid" builder)" \
        "$(combo_get "$cid" image_os)"
      sep=","
    done
  done
  printf '  ],\n'
  printf '  "actions": ["install", "build", "download", "version", "doctor", "list-releases", "list-combos", "list-baselines", "clone"],\n'
  printf '  "stages": ["preflight", "fetch", "workdir", "build", "wheels", "image", "verify"],\n'
  printf '  "artifacts": {\n'
  printf '    "image_pattern": "%s-<gpu>-<arch>:<version>[.b-<baseline>][.h-<distro>][.i-<image_os>]",\n' "$IMAGE_VLLM_PREFIX"
  printf '    "vllm_image": "%s",\n' "$IMAGE_VLLM_PREFIX"
  printf '    "runtime_image": "%s"\n' "$IMAGE_RUNTIME_PREFIX"
  printf '  }\n'
  printf '}\n'
}

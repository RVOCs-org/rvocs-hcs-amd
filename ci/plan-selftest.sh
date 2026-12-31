#!/usr/bin/env bash
# ============================================================================
# Dimension / plan contract self-test (no docker, no GPU, creates no work dirs).
#
#   bash ci/plan-selftest.sh
#
# Uses RVOCS_OS_RELEASE=<fake os-release> to exercise host-distro detection on
# any machine. Covers: combo resolution, supported baselines, tag qualifiers, build exec
# (native vs builder container), plan fingerprint rules, CLI error paths,
# machine-readable contract output and the amd-llvm compiler helper.
# ============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  [ OK ] %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  [FAIL] %s\n' "$*"; }
eq()   { # eq <desc> <actual> <expected>
  if [ "$2" = "$3" ]; then ok "$1 ($2)"; else bad "$1: got '$2', expected '$3'"; fi
}
ne()   { # ne <desc> <a> <b>
  if [ "$2" != "$3" ]; then ok "$1"; else bad "$1: both '$2'"; fi
}
has()  { # has <desc> <haystack> <needle>
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1: '$3' not found in: $2" ;; esac
}

cat > "$TMP/os-ubuntu28" <<'EOF'
ID=ubuntu
VERSION_ID="28.04"
PRETTY_NAME="Ubuntu 28.04 LTS"
EOF
cat > "$TMP/os-ubuntu26" <<'EOF'
ID=ubuntu
VERSION_ID="26.04"
PRETTY_NAME="Ubuntu 26.04 LTS"
EOF
cat > "$TMP/os-ubuntu24" <<'EOF'
ID=ubuntu
VERSION_ID="24.04"
PRETTY_NAME="Ubuntu 24.04 LTS"
EOF
cat > "$TMP/os-fedora45" <<'EOF'
ID=fedora
VERSION_ID=45
PRETTY_NAME="Fedora Linux 45"
EOF
cat > "$TMP/os-arch" <<'EOF'
ID=arch
VERSION_ID=rolling
PRETTY_NAME="Arch Linux"
EOF

rsh() { # run build.sh with an os-release
  local release="$1"; shift
  RVOCS_OS_RELEASE="$release" ./scripts/build.sh "$@" 2>/dev/null
}
rsh_err() { # expect failure
  local release="$1"; shift
  RVOCS_OS_RELEASE="$release" ./scripts/build.sh "$@" >/dev/null 2>&1
}

BASE_ID="therock-10.0-torch2.12-triton3.8-vllm0.27"
UBUNTU_COMBO="riscv64.ubuntu-26.04.ubuntu-26.04"
FEDORA_COMBO="riscv64.fedora-45.ubuntu-26.04"

echo "== profiles, baselines and buildable combo listing =="
list="$(./scripts/build.sh --list-combos 2>/dev/null)"
has "platform $UBUNTU_COMBO listed" "$list" "$UBUNTU_COMBO"
has "platform $FEDORA_COMBO listed" "$list" "$FEDORA_COMBO"
has "supported baselines column lists baseline" "$list" "$BASE_ID"
has "supported baselines header present" "$list" "SUPPORTED_BASELINES"
has "usage hint printed once in footer" "$list" "Usage:  ./scripts/build.sh --combo <platform-id> --baseline <baseline-id>"
has "combos legend explains terms" "$list" "Legend: COMBO = platform"
if printf '%s\n' "$list" | grep -Eq '(^|[[:space:]])TIER([[:space:]]|$)|(^|[[:space:]])USAGE([[:space:]]|$)'; then
  bad "TIER/USAGE column still shown in --list-combos"
else
  ok "no TIER/USAGE columns in --list-combos"
fi
if printf '%s\n' "$list" | grep -Eq '^x86_64 '; then
  bad "x86_64 build combo still listed"
else
  ok "no x86_64 build combo listed"
fi
if case "$list" in *"riscv64-fedora-45-image"*) true ;; *) false ;; esac; then
  bad "removed Fedora image combo still listed"
else
  ok "Fedora image combo removed (Ubuntu-only image bases)"
fi
blist="$(./scripts/build.sh --list-baselines 2>/dev/null)"
has "baseline table lists new baseline id" "$blist" "$BASE_ID"
has "baseline table lists torch version" "$blist" "2.12"
has "baseline table lists triton version" "$blist" "3.8"
has "baseline table lists vllm version" "$blist" "0.27"
if printf '%s\n' "$blist" | grep -q 'TIER'; then
  bad "baseline table still shows TIER"
else
  ok "baseline table has no TIER column"
fi
filtered="$(./scripts/build.sh --list-combos --baseline "$BASE_ID" 2>/dev/null)"
has "filtered combos retains baseline rows" "$filtered" "$BASE_ID"
eq "filtered combo rows for riscv64" "$(printf '%s\n' "$filtered" | grep -c '^riscv64 ')" "2"
if rsh_err "$TMP/os-ubuntu26" --list-combos --baseline nosuch; then
  bad "unknown baseline accepted by --list-combos"
else
  ok "unknown baseline rejected by --list-combos"
fi

echo "== reference combo: Ubuntu 26.04 riscv64 =="
eq "default combo" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print combo)" "$UBUNTU_COMBO"
eq "default baseline" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print baseline)" "$BASE_ID"
eq "supported baselines for combo" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print supported-baselines)" "$BASE_ID"
eq "builder distro" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print distro)" "ubuntu-26.04"
eq "image os" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print image-os)" "ubuntu-26.04"
eq "base image" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print base-image)" "ubuntu:26.04"
eq "build exec" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print build-exec)" "host"
eq "image repo has no baseline/rocm suffix" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print image-repo)" "rvocs-vllm-therock-r9700-riscv64"
eq "reference tag" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print image-tag)" "rvocs-vllm-therock-r9700-riscv64:$(cat VERSION)"
case "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print workdir)" in
  */rvocs-hcs-amd/work) ok "reference workdir is work/" ;;
  *) bad "reference workdir: $(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print workdir)" ;;
esac
case "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print patch-root)" in
  */patches/$BASE_ID/riscv64) ok "patch root is patches/<baseline-id>/<arch>" ;;
  *) bad "patch root: $(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print patch-root)" ;;
esac
case "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan)" in
  *"patch root"*patches/$BASE_ID/riscv64*) ok "show-plan displays readable patch layer" ;;
  *) bad "show-plan missing patch layer" ;;
esac

echo "== first new OS: Fedora 45 =="
eq "fedora host resolves combo" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print combo)" "riscv64.fedora-45.ubuntu-26.04"
eq "fedora host supported baselines" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print supported-baselines)" "$BASE_ID"
eq "fedora host -> validated ubuntu image" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print image-os)" "ubuntu-26.04"
eq "fedora host base image" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print base-image)" "ubuntu:26.04"
eq "fedora host builds natively" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print build-exec)" "host"
eq "fedora host image tag carries .h-" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print image-tag)" "rvocs-vllm-therock-r9700-riscv64:$(cat VERSION).h-fedora-45"
case "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print workdir)" in
  */rvocs-hcs-amd/work/riscv64.fedora-45.ubuntu-26.04) ok "non-reference workdir is isolated (work/<combo>)" ;;
  *) bad "fedora workdir: $(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print workdir)" ;;
esac
eq "fedora build python pinned to 3.14" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print python-bin)" "/usr/bin/python3.14"
fed_plan="$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan)"
has "fedora: amd-llvm compiler gcc-15" "$fed_plan" "llvm=/usr/bin/gcc-15"
has "fedora: pip cxxflags set" "$fed_plan" "cxxflags=-Wno-array-bounds"
has "fedora: venv relink + libedit fixups enabled" "$fed_plan" "venv-relink=1 libedit-compat=1"
has "fedora: triton proton off" "$fed_plan" "triton-proton=OFF"
eq "fedora plan mode is source" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print mode)" "source"
eq "fedora plan wheel-mode is source" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print wheel-mode)" "source"
eq "fedora plan llvm-cc" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print llvm-cc)" "/usr/bin/gcc-15"
eq "fedora plan pip-cxx" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print pip-cxx)" "/usr/bin/g++-15"
eq "fedora plan pip-cxxflags" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print pip-cxxflags)" "-Wno-array-bounds"
eq "fedora plan triton-build-proton" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print triton-build-proton)" "OFF"
has "fedora plan build exec wording" "$fed_plan" "native on fedora-45"

echo "== Ubuntu host builds Fedora combo via builder container =="
eq "ubuntu host chooses combo" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --distro fedora-45 --show-plan --print combo)" "riscv64.fedora-45.ubuntu-26.04"
eq "ubuntu host -> builder exec" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --distro fedora-45 --show-plan --print build-exec)" "builder"
eq "ubuntu host -> builder image" "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --distro fedora-45 --show-plan --print builder-image)" "registry.fedoraproject.org/fedora:45"
eq "same tag as native fedora build" \
  "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --distro fedora-45 --show-plan --print image-tag)" \
  "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print image-tag)"
eq "same plan fp as native fedora build" \
  "$(rsh "$TMP/os-ubuntu26" --arch riscv64 --distro fedora-45 --show-plan --print plan-fp)" \
  "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print plan-fp)"

echo "== image-base policy: Ubuntu only =="
if rsh_err "$TMP/os-fedora45" --arch riscv64 --image-os fedora-45 --show-plan; then
  bad "Fedora image base accepted"
else
  ok "image_os fedora-45 rejected (no non-Ubuntu image profile)"
fi
eq "fedora builder + explicit ubuntu-26.04 image" "$(rsh "$TMP/os-fedora45" --arch riscv64 --image-os ubuntu-26.04 --show-plan --print combo)" "riscv64.fedora-45.ubuntu-26.04"
eq "fedora builder image base stays ubuntu:26.04" "$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print base-image)" "ubuntu:26.04"

echo "== --combo / --baseline and conflicts =="
eq "--combo explicit" "$(rsh "$TMP/os-ubuntu26" --combo "$FEDORA_COMBO" --show-plan --print combo)" "$FEDORA_COMBO"
eq "--combo with matching --baseline" "$(rsh "$TMP/os-ubuntu26" --combo "$FEDORA_COMBO" --baseline "$BASE_ID" --show-plan --print baseline)" "$BASE_ID"
eq "legacy --combo alias resolves" "$(rsh "$TMP/os-ubuntu26" --combo riscv64-fedora-45 --show-plan --print combo)" "$FEDORA_COMBO"
eq "--combo with matching --distro" "$(rsh "$TMP/os-ubuntu26" --combo "$FEDORA_COMBO" --distro fedora-45 --show-plan --print distro)" "fedora-45"
if rsh_err "$TMP/os-ubuntu26" --combo "$FEDORA_COMBO" --distro ubuntu-26.04 --show-plan; then bad "conflicting --combo/--distro accepted"; else ok "conflicting --combo/--distro rejected"; fi
if rsh_err "$TMP/os-ubuntu26" --combo "$FEDORA_COMBO" --arch x86_64 --show-plan; then bad "conflicting --combo/--arch accepted"; else ok "conflicting --combo/--arch rejected"; fi
if rsh_err "$TMP/os-ubuntu26" --combo nope --show-plan; then bad "unknown --combo accepted"; else ok "unknown --combo rejected"; fi
if printf '%s\n' "$list" | grep -Eq '^aarch64 '; then
  bad "aarch64 build combo listed"
else
  ok "no aarch64 build combo listed"
fi

echo "== x86_64 prebuilt =="
eq "x86 combo" "$(rsh "$TMP/os-ubuntu24" --arch x86_64 --show-plan --print combo)" "x86_64.ubuntu-24.04.ubuntu-24.04"
eq "x86 image tag" "$(rsh "$TMP/os-ubuntu24" --arch x86_64 --show-plan --print image-tag)" "rvocs-vllm-therock-r9700-amd64:$(cat VERSION)"
eq "x86 workdir is reference work/" "$(rsh "$TMP/os-ubuntu24" --arch x86_64 --show-plan --print workdir | sed 's#.*/##')" "work"
case "$(rsh "$TMP/os-ubuntu24" --arch x86_64 --show-plan --print base-image)" in ubuntu:24.04) ok "x86 base ubuntu:24.04" ;; *) bad "x86 base" ;; esac

echo "== invalid dimensions =="
if rsh_err "$TMP/os-ubuntu26" --arch riscv64 --mode prebuilt --show-plan; then bad "riscv64 prebuilt accepted"; else ok "riscv64 --mode prebuilt rejected"; fi
if rsh_err "$TMP/os-ubuntu26" --arch riscv64 --distro nosuch --show-plan; then bad "unknown distro accepted"; else ok "unknown distro rejected for source build"; fi
if rsh_err "$TMP/os-ubuntu26" --arch riscv64 --baseline nosuch --show-plan; then bad "unknown baseline accepted"; else ok "unknown baseline rejected"; fi
if rsh_err "$TMP/os-ubuntu26" --arch mips --show-plan; then bad "unknown arch accepted"; else ok "unknown arch rejected"; fi

echo "== unknown host, prebuilt fallback =="
eq "arch prebuilt host without profile resolves fallback combo" "$(rsh "$TMP/os-arch" --arch x86_64 --show-plan --print combo)" "x86_64.arch.ubuntu-24.04"
eq "fallback image is the arch reference image" "$(rsh "$TMP/os-arch" --arch x86_64 --show-plan --print image-os)" "ubuntu-24.04"
if rsh_err "$TMP/os-arch" --arch riscv64 --show-plan; then bad "unprofiled source host accepted"; else ok "source build on unprofiled host rejected"; fi

echo "== plan fingerprint rules =="
fp1="$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print plan-fp)"
fp2="$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print plan-fp)"
eq "deterministic" "$fp1" "$fp2"
eq "fp length 16" "${#fp1}" "16"
fp_ubuntu="$(rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print plan-fp)"
ne "distro change changes fp" "$fp1" "$fp_ubuntu"
fp_jobs="$(rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --jobs 3 --print plan-fp)"
eq "execution knob (--jobs) does not affect fp" "$fp1" "$fp_jobs"
fp_proxy="$(PROXY_MODE=cn rsh "$TMP/os-fedora45" --arch riscv64 --show-plan --print plan-fp)"
eq "execution knob (--proxy) does not affect fp" "$fp1" "$fp_proxy"
fp_comp="$(rsh "$TMP/os-fedora45" --arch riscv64 --components runtime --show-plan --print plan-fp 2>/dev/null || true)"
[ -z "$fp_comp" ] && fp_comp="$(rsh "$TMP/os-fedora45" --arch riscv64 --components runtime --show-plan --print plan-fp)"
ne "components change changes fp" "$fp1" "$fp_comp"

echo "== --show-plan creates no files =="
rm -rf "$TMP/checkrepo"
mkdir -p "$TMP/checkrepo"
( cd "$TMP/checkrepo" && mkdir -p scripts/lib config && cp -r "$ROOT/scripts" "$ROOT/config" "$ROOT/VERSION" . \
  && RVOCS_OS_RELEASE="$TMP/os-fedora45" ./scripts/build.sh --arch riscv64 --show-plan --print image-tag >/dev/null 2>&1 )
if [ -d "$TMP/checkrepo/work" ]; then bad "--show-plan created work/"; else ok "--show-plan created no work directory"; fi

echo "== platform supported_baselines constraint =="
cat > "$TMP/checkrepo/config/baseline/test-fake.sh" <<'EOF'
baseline_define test-fake \
  therock_ref=test \
  rocm_version=9.9.9 \
  torch_version=0.0 \
  triton_version=0.0 \
  vllm_version=0.0 \
  arches="riscv64" \
  description="test fake baseline"
EOF
if ( cd "$TMP/checkrepo" && RVOCS_OS_RELEASE="$TMP/os-ubuntu26" ./scripts/build.sh --arch riscv64 --baseline test-fake --show-plan >/dev/null 2>&1 ); then
  bad "unsupported combo/baseline pair accepted"
else
  ok "platform supported_baselines constraint enforced"
fi
if ( cd "$TMP/checkrepo" && RVOCS_OS_RELEASE="$TMP/os-ubuntu26" ./scripts/build.sh --list-combos 2>/dev/null | grep -q test-fake ); then
  bad "unadapted baseline listed in --list-combos"
else
  ok "unadapted baseline absent from --list-combos"
fi

echo "== machine-readable contract =="
desc="$(rsh "$TMP/os-ubuntu26" --arch riscv64 --describe --format json)"
has "describe json has schema" "$desc" '"schema": 1'
has "describe lists fedora builder" "$desc" '"fedora-45"'
has "describe has image_pattern" "$desc" 'image_pattern'
has "describe includes resolved plan fp" "$desc" "\"plan_fp\": \"$fp_ubuntu\""
has "describe exposes platforms" "$desc" '"platforms": ['
has "describe exposes baselines" "$desc" '"baselines": ['
has "describe exposes buildable combos" "$desc" '"combos": ['
has "describe lists new baseline id" "$desc" "$BASE_ID"
has "describe platforms list supported baselines" "$desc" '"supported_baselines": ["'$BASE_ID'"]'
has "describe baseline arches limited to riscv64" "$desc" '"arches": ["riscv64"]'
if printf '%s\n' "$desc" | grep -q '"tier"\|_tier'; then
  bad "describe still exposes tier fields"
else
  ok "describe has no tier fields"
fi
if case "$desc" in *"riscv64-fedora-45-image"*) true ;; *) false ;; esac; then
  bad "describe still lists fedora image combo"
else
  ok "describe has no Fedora image combo"
fi

echo "== env-owned dimensions (no CLI flags) =="
eq "DISTRO env resolves combo" "$(DISTRO=fedora-45 rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print combo)" "$FEDORA_COMBO"
eq "BASELINE env validates" "$(BASELINE="$BASE_ID" rsh "$TMP/os-ubuntu26" --arch riscv64 --show-plan --print baseline)" "$BASE_ID"

echo "== amd-llvm compiler override helper =="
fakecc="$TMP/fake-gcc"; fakecxx="$TMP/fake-g++"
printf '#!/bin/sh\nexit 0\n' > "$fakecc"; printf '#!/bin/sh\nexit 0\n' > "$fakecxx"; chmod +x "$fakecc" "$fakecxx"
cat > "$TMP/_toolchain.cmake" <<'EOF'
set(CMAKE_C_COMPILER "/usr/bin/gcc")
set(CMAKE_CXX_COMPILER "/usr/bin/g++")
set(FOO "bar")
EOF
o1="$(bash scripts/tools/llvm-host-compiler.sh "$TMP/_toolchain.cmake" "$fakecc" "$fakecxx")"
case "$o1" in *CHANGED=1*) ok "override applied once" ;; *) bad "override output: $o1" ;; esac
grep -q "set(CMAKE_C_COMPILER \"$fakecc\")" "$TMP/_toolchain.cmake" && ok "C compiler rewritten" || bad "C compiler not rewritten"
grep -q 'set(FOO "bar")' "$TMP/_toolchain.cmake" && ok "unrelated line preserved" || bad "unrelated line lost"
o2="$(bash scripts/tools/llvm-host-compiler.sh "$TMP/_toolchain.cmake" "$fakecc" "$fakecxx")"
eq "second run is silent (idempotent)" "$o2" ""
if bash scripts/tools/llvm-host-compiler.sh "$TMP/_toolchain.cmake" "/no/such/cc" "$fakecxx" >/dev/null 2>&1; then bad "missing compiler accepted"; else ok "missing compiler rejected"; fi

echo "== stage_key_of =="
# shellcheck source=lib/inputs.sh
source ci/lib/inputs.sh
k1="$(stage_key_of "$ROOT" build "$fp1" "$ROOT/upstream/therock")"
k2="$(stage_key_of "$ROOT" build "$fp1" "$ROOT/upstream/therock")"
k3="$(stage_key_of "$ROOT" build "$fp_ubuntu" "$ROOT/upstream/therock")"
eq "stage key deterministic" "$k1" "$k2"
ne "plan fp changes stage key" "$k1" "$k3"

echo
echo "PLAN_SELFTEST: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]

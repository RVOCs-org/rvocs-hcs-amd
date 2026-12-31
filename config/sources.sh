#!/usr/bin/env bash
# ============================================================================
# Framework-side source pins (RISC-V porting variant)
#
# Everything points at PUBLIC upstream; no internal GitLab is involved. Porting
# changes live as patches under patches/therock-10.0-torch2.12-triton3.8-vllm0.27/riscv64/<component>/series (see
# patches/therock-10.0-torch2.12-triton3.8-vllm0.27/riscv64/README.md).
#
# The refs below are the BASELINE COMMITS of the patches and must match exactly
# the base used when the patches were exported, otherwise git apply conflicts:
#   pytorch     0d62256a2b  tag v2.12.0 (version.txt = 2.12.0a0)
#   triton      4cff872ced  tag v3.8.0
#   vllm        4bdc8a788d  tag v0.27.0 -- the upstream baseline of the x86
#                           rocm/vllm:..._vllm_0.27.0 image. scripts/wheels/
#                           vllm.sh sets VLLM_VERSION_OVERRIDE from the tag so
#                           the wheel reports 0.27.0 instead of the
#                           setuptools-scm dev form 0.27.1.dev0+g4bdc8a788.d<date>
#   torchvision v0.27.0     tag v0.27.0, no patches, pure upstream
# ============================================================================

declare -A SRC_URL=()
declare -A SRC_REF=()
SRC_ORDER=()

src_define() {
  SRC_ORDER+=( "$1" )
  SRC_URL["$1"]="$2"
  SRC_REF["$1"]="$3"
}

src_define pytorch     https://github.com/pytorch/pytorch.git      v2.12.0
src_define torchvision https://github.com/pytorch/vision.git       v0.27.0
src_define triton      https://github.com/triton-lang/triton.git    4cff872ced001ea92d9fcf05b3f6517e2b486d19
src_define vllm        https://github.com/vllm-project/vllm.git     4bdc8a788d2e2ce9165d552b3d4d8b72604626bf

# When changing the baseline:
#   1) update the refs here (tag or commit)
#   2) ./scripts/build.sh --stage fetch          fetch the new sources
#   3) ./scripts/tools/patch.sh check --verbose  see whether the patches still apply
#   4) fix conflicts as described in docs/PATCHES.md section 2, or capture them again

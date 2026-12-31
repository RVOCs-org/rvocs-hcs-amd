#!/usr/bin/env bash
# ============================================================================
# Software baseline profile: therock-10.0-torch2.12-triton3.8-vllm0.27
#
# A baseline groups the upstream pins, ROCm version and patch tree. It is
# immutable once published: a new software version combination gets a new
# baseline id (config/baseline/<id>.sh), never an edited one.
#
# Naming rule: <therock-tag>-torch<X.Y>-triton<X.Y>-vllm<X.Y>
# The id MUST include every framework version that changes the patch set (see
# patches/<baseline-id>/<arch>/), so two baselines can coexist safely.
#
# Keys:
#   therock_ref     upstream tag/branch (documentation; the gitlink stays authoritative)
#   therock_pin     expected submodule gitlink (checked when set)
#   rocm_version    ROCm version shipped by this baseline
#   torch_version   PyTorch baseline version (display / matrix)
#   triton_version  Triton baseline version (display / matrix)
#   vllm_version    vLLM baseline version (display / matrix)
#   arches          architectures this baseline supports (space-separated);
#                   platform compatibility is declared per platform in
#                   config/combos.sh via supported_baselines
#   patch_dir       explicit patch tree override (workspace-relative); empty ->
#                   patches/<baseline id>/<arch>
# ============================================================================

baseline_define therock-10.0-torch2.12-triton3.8-vllm0.27 \
  therock_ref=therock-10.0 \
  therock_pin=16adc4d875fd4f65ea23c7c84e1c66706fde3047 \
  rocm_version=10.0.0 \
  torch_version=2.12 \
  triton_version=3.8 \
  vllm_version=0.27 \
  arches="riscv64" \
  patch_dir= \
  description="ROCm/TheRock therock-10.0 + torch 2.12 + triton 3.8 + vLLM 0.27"

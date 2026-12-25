#!/usr/bin/env bash
# ============================================================================
# Software baseline profile: therock-10.0
#
# A baseline groups the upstream pins, ROCm version and patch tree. It is
# immutable once published: a new software version combination gets a new
# baseline id (config/baseline/<id>.sh), never an edited one.
#
# Keys:
#   therock_ref     upstream tag/branch (documentation; the gitlink stays authoritative)
#   therock_pin     expected submodule gitlink (checked when set)
#   rocm_version    ROCm version shipped by this baseline
#   patch_dir       patch tree for this baseline; empty -> patches/<baseline id>,
#                   falling back to the legacy patches/<arch> when that exists
# ============================================================================

baseline_define therock-10.0 \
  therock_ref=therock-10.0 \
  therock_pin=16adc4d875fd4f65ea23c7c84e1c66706fde3047 \
  rocm_version=10.0.0 \
  patch_dir= \
  description="ROCm/TheRock therock-10.0 + torch 2.13 + triton 3.7 + vLLM 0.29"

#!/usr/bin/env bash
# ============================================================================
# Platform combo registry: declared (arch, builder, image_os) build platforms
# and the baselines each platform is adapted to.
#
#   combo_declare <platform-id> <arch> <builder> <image_os> \
#                 <supported-baselines|all> [description...]
#
# supported-baselines:
#   Comma-separated baseline ids (e.g.
#   "therock-10.0-torch2.12-triton3.8-vllm0.27,therock-10.1-...") or "all".
#   --list-combos only offers a platform for baselines listed here (and whose
#   own `arches=` supports the platform arch). Not every builder is adapted to
#   every baseline, so add the new baseline id explicitly when a builder is
#   validated against it. `plan_resolve` also rejects unsupported combos.
#
# platform-id rule: <arch>.<builder>.<image_os> (all three parts, dot-separated;
# never omit a dimension). The user-facing buildable combinations are rendered
# by --list-combos with usage:
#   --combo <platform-id> --baseline <baseline-id>
#
# Legacy ids without dots (riscv64-ubuntu-26.04 etc.) are still parsed as
# deprecated aliases.
#
# x86_64 is NOT a build platform: its prebuilt download/retag path is internal
# and is not listed as a buildable combo.
# ============================================================================

combo_declare riscv64.ubuntu-26.04.ubuntu-26.04 \
  riscv64 ubuntu-26.04 ubuntu-26.04 \
  "therock-10.0-torch2.12-triton3.8-vllm0.27" \
  "reference: Ubuntu 26.04 riscv64 build host -> Ubuntu 26.04 image"

combo_declare riscv64.fedora-45.ubuntu-26.04 \
  riscv64 fedora-45 ubuntu-26.04 \
  "therock-10.0-torch2.12-triton3.8-vllm0.27" \
  "Fedora 45 riscv64 build host -> Ubuntu 26.04 image (fedora45-v0.1.0)"

# Image-base policy: every runtime image uses an Ubuntu base (ubuntu:26.04 on
# riscv64, ubuntu:24.04 on x86_64/aarch64). Non-Ubuntu distros are supported as
# build environments (builder) only; no Fedora/RHEL image-base combo is declared.

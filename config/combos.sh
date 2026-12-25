#!/usr/bin/env bash
# ============================================================================
# Combo registry: declared (arch, builder, image_os) pairs and their
# verification tier.
#
#   combo_declare <id> <arch> <builder> <image_os> <tier> [description...]
#
# tier 1 = reference (CI builds it by default)
# tier 2 = validated on a real machine manually
# tier 0 = declared but unverified (resolution still works; warning only)
#
# Adding a combination = add one line. When several combos share (arch,builder),
# the first declared one is the default; pick another with --image-os.
# ============================================================================

combo_declare riscv64-ubuntu-26.04 \
  riscv64 ubuntu-26.04 ubuntu-26.04 1 \
  "reference: Ubuntu 26.04 riscv64 build host -> Ubuntu 26.04 image"

combo_declare x86_64-ubuntu-24.04 \
  x86_64 ubuntu-24.04 ubuntu-24.04 1 \
  "x86_64: AMD TheRock tarball + official wheels (prebuilt, no compilation)"

combo_declare riscv64-fedora-45 \
  riscv64 fedora-45 ubuntu-26.04 2 \
  "Fedora 45 riscv64 build host -> Ubuntu 26.04 image (fedora45-v0.1.0)"

combo_declare riscv64-fedora-45-image \
  riscv64 fedora-45 fedora-45 0 \
  "Fedora 45 riscv64 build host -> Fedora 45 image (unverified)"

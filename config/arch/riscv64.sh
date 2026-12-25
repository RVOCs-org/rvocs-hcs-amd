#!/usr/bin/env bash
# ============================================================================
# Architecture profile: riscv64
#
# Dimensions are declared as data (see scripts/lib/plan.sh); stage scripts must
# not branch on ARCH. Keys:
#   oci              OCI image architecture name (amd64 / arm64 / riscv64)
#   modes            ROCm source modes allowed for this arch
#   wheel_modes      Python stack wheel modes allowed for this arch
#   reference_distro reference build-host / image distro id (tier 1 combo)
#   reference_combo  combo id used for the shorthand image tag (no qualifiers)
#   build_testing    BUILD_TESTING for TheRock when THEROCK_BUILD_TESTING is unset
#   ccache_default   ccache on/off when USE_CCACHE=auto
# ============================================================================

arch_define riscv64 \
  oci=riscv64 \
  modes="source" \
  wheel_modes="source" \
  reference_distro=ubuntu-26.04 \
  reference_combo=riscv64-ubuntu-26.04 \
  build_testing=OFF \
  ccache_default=0

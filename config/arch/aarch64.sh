#!/usr/bin/env bash
# Architecture profile: aarch64 (see config/arch/riscv64.sh for key meanings)
arch_define aarch64 \
  oci=arm64 \
  modes="prebuilt source" \
  wheel_modes="pip source" \
  reference_distro=ubuntu-24.04 \
  reference_combo=aarch64.ubuntu-24.04.ubuntu-24.04 \
  build_testing=ON \
  ccache_default=1

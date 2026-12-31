#!/usr/bin/env bash
# Architecture profile: x86_64 (see config/arch/riscv64.sh for key meanings)
arch_define x86_64 \
  oci=amd64 \
  modes="prebuilt source" \
  wheel_modes="pip source" \
  reference_distro=ubuntu-24.04 \
  reference_combo=x86_64.ubuntu-24.04.ubuntu-24.04 \
  build_testing=ON \
  ccache_default=1

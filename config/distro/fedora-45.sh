#!/usr/bin/env bash
# ============================================================================
# Build-environment profile: Fedora 45 (riscv64)
#
# Validated on Fedora Linux 45 riscv64 (see the fedora/v0.1.0 branch for the
# original host kit and versions.lock.json):
#   - /usr/bin/python3.14 (Fedora's default python3 is 3.15; wheelhouse/image
#     use cp314)
#   - GCC 16 miscompiles the LLVM 23 optimizer -> amd-llvm is built with
#     gcc-15/g++-15
#   - GCC 16 false-positive -Werror=array-bounds in xgrammar -> gcc-15 +
#     -Wno-array-bounds
#   - triton proton is not built
#   - when the image base is Ubuntu 26.04, the venv needs its symlinks/pyvenv
#     repointed and libedit.so.0 -> libedit.so.2 added
# ============================================================================

distro_define fedora-45 \
  os_id=fedora os_version=45 family=rpm \
  python=/usr/bin/python3.14 system_python=/usr/bin/python3.14 python_version=3.14 \
  llvm_cc=/usr/bin/gcc-15 llvm_cxx=/usr/bin/g++-15 \
  pip_cc=/usr/bin/gcc-15 pip_cxx=/usr/bin/g++-15 pip_cxxflags=-Wno-array-bounds \
  triton_build_proton=OFF \
  image_venv_relink=1 image_libedit_compat=1 \
  builder_image=registry.fedoraproject.org/fedora:45 \
  glibc_min=2.44

distro_pkg fedora-45   git             git
distro_pkg fedora-45   curl            curl
distro_pkg fedora-45   cmake           cmake
distro_pkg fedora-45   ninja           ninja-build
distro_pkg fedora-45   gfortran        gcc-gfortran
distro_pkg fedora-45   gcc             gcc
distro_pkg fedora-45   g++             gcc-c++
distro_pkg fedora-45   gcc-15          gcc15
distro_pkg fedora-45   g++-15          gcc15-c++
distro_pkg fedora-45   python3         python3
distro_pkg fedora-45   python3.14      python3.14
distro_pkg fedora-45   python3-devel   python3-devel
distro_pkg fedora-45   python3.14-devel python3.14-devel
distro_pkg fedora-45   patchelf        patchelf
distro_pkg fedora-45   meson           meson
distro_pkg fedora-45   git-lfs         git-lfs
distro_pkg fedora-45   zstd            zstd
distro_pkg fedora-45   pip3            python3-pip
distro_pkg fedora-45   openssl         openssl

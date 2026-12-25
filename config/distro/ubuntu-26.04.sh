#!/usr/bin/env bash
# ============================================================================
# Build-environment (distro) profile: Ubuntu 26.04
#
# A distro profile describes the userland that runs fetch/workdir/build/wheels.
# It is independent of the physical host OS: when the host does not match, the
# stages run inside `builder_image` (always the same architecture, no QEMU).
#
# Keys:
#   os_id / os_version / family   identification + package family (deb / rpm)
#   python                        interpreter used to create build/stack venvs
#   system_python                 interpreter passed to CMake (Python3_EXECUTABLE)
#   llvm_cc / llvm_cxx            host compilers forced for amd-llvm (empty = default)
#   pip_cc / pip_cxx / pip_cxxflags  compilers injected into pip source builds (empty = default)
#   triton_build_proton           TRITON_BUILD_PROTON for the triton wheel build
#   image_venv_relink             1 = rewrite venv pyvenv.cfg/symlinks in the image
#   image_libedit_compat          1 = add libedit.so.0 -> libedit.so.2 in the image
#   builder_image                 container image used when the host is not this distro
#   glibc_min                     minimum glibc version of this build environment
# ============================================================================

distro_define ubuntu-26.04 \
  os_id=ubuntu os_version=26.04 family=deb \
  python=/usr/bin/python3 system_python=/usr/bin/python3 python_version=3 \
  llvm_cc= llvm_cxx= \
  pip_cc= pip_cxx= pip_cxxflags= \
  triton_build_proton=ON \
  image_venv_relink=0 image_libedit_compat=0 \
  builder_image=ubuntu:26.04 \
  glibc_min=2.41

distro_pkg ubuntu-26.04   git             git
distro_pkg ubuntu-26.04   curl            curl
distro_pkg ubuntu-26.04   cmake           cmake
distro_pkg ubuntu-26.04   ninja           ninja-build
distro_pkg ubuntu-26.04   gfortran        gfortran
distro_pkg ubuntu-26.04   gcc             gcc
distro_pkg ubuntu-26.04   g++             g++
distro_pkg ubuntu-26.04   python3         python3
distro_pkg ubuntu-26.04   python3-venv    python3-venv
distro_pkg ubuntu-26.04   python3-dev     python3-dev
distro_pkg ubuntu-26.04   patchelf        patchelf
distro_pkg ubuntu-26.04   meson           meson
distro_pkg ubuntu-26.04   git-lfs         git-lfs
distro_pkg ubuntu-26.04   zstd            zstd
distro_pkg ubuntu-26.04   pip3            python3-pip

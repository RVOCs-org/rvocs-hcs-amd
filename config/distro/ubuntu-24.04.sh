#!/usr/bin/env bash
# Build-environment profile: Ubuntu 24.04 (see config/distro/ubuntu-26.04.sh)
distro_define ubuntu-24.04 \
  os_id=ubuntu os_version=24.04 family=deb \
  python=/usr/bin/python3 system_python=/usr/bin/python3 python_version=3 \
  llvm_cc= llvm_cxx= \
  pip_cc= pip_cxx= pip_cxxflags= \
  triton_build_proton=ON \
  image_venv_relink=0 image_libedit_compat=0 \
  builder_image=ubuntu:24.04 \
  glibc_min=2.39

distro_pkg ubuntu-24.04   git             git
distro_pkg ubuntu-24.04   curl            curl
distro_pkg ubuntu-24.04   cmake           cmake
distro_pkg ubuntu-24.04   ninja           ninja-build
distro_pkg ubuntu-24.04   gfortran        gfortran
distro_pkg ubuntu-24.04   gcc             gcc
distro_pkg ubuntu-24.04   g++             g++
distro_pkg ubuntu-24.04   python3         python3
distro_pkg ubuntu-24.04   python3-venv    python3-venv
distro_pkg ubuntu-24.04   python3-dev     python3-dev
distro_pkg ubuntu-24.04   patchelf        patchelf
distro_pkg ubuntu-24.04   meson           meson
distro_pkg ubuntu-24.04   git-lfs         git-lfs
distro_pkg ubuntu-24.04   zstd            zstd
distro_pkg ubuntu-24.04   pip3            python3-pip

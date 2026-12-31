#!/usr/bin/env bash
# Runtime image profile: Ubuntu 24.04 (see config/image/ubuntu-26.04.sh)
image_define ubuntu-24.04 \
  base=ubuntu:24.04 family=deb \
  install_fragment=docker/distro/ubuntu-24.04.install

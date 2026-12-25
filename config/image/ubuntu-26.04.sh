#!/usr/bin/env bash
# ============================================================================
# Runtime image profile: Ubuntu 26.04
# Keys:
#   base              image reference used by `FROM`
#   family            package family installed by the fragment (deb / rpm)
#   install_fragment  script copied into the build context and run as /tmp/distro-install.sh
# ============================================================================
image_define ubuntu-26.04 \
  base=ubuntu:26.04 family=deb \
  install_fragment=docker/distro/ubuntu-26.04.install

#!/usr/bin/env bash
# Runtime image profile: Fedora 45
# Unverified tier 0 pairing (builder=fedora-45, image=fedora-45); the validated
# Fedora path uses the Ubuntu 26.04 image profile.
image_define fedora-45 \
  base=registry.fedoraproject.org/fedora:45 family=rpm \
  install_fragment=docker/distro/fedora-45.install

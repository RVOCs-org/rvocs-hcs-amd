#!/usr/bin/env bash
# Host-side (kernel) layer entry point. The amdgpu module is NOT shipped in the
# image (images are userspace-only); this script pins, fetches and verifies the
# separate driver repository. It never installs anything by itself.
set -euo pipefail
SELF=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$SELF/../.." && pwd)
LOCK="$ROOT/config/stack.lock"
[ -f "$LOCK" ] || { echo "missing $LOCK" >&2; exit 1; }
# shellcheck disable=SC1090
. "$LOCK"
WORK="${HOST_WORK:-$ROOT/work/host/kernel-p2p}"
KVER=$(uname -r)
die(){ echo "ERROR: $*" >&2; exit 1; }
in_container(){ [ -f /.dockerenv ] || grep -qa 'docker\|containerd\|kubepods' /proc/1/cgroup 2>/dev/null; }
gpu_count(){ lspci -nn 2>/dev/null | grep -c '1002:7551' || true; }
usage(){ cat <<'U'
usage: scripts/host/kernel-p2p.sh <command>

  status   pin, running kernel, GPU count, in-tree module, stock backup sidecar
  fetch    clone/fetch the driver repo at the pinned commit into work/host/kernel-p2p
  verify   run the driver repo's verify.sh (needs the patched module installed + reboot)

The module itself is built and installed by the driver repo:
  git -C work/host/kernel-p2p show v?, then: scripts/build.sh -> scripts/install.sh -> reboot
U
}
cmd_status(){
  echo "pin      : ${KERNEL_P2P_REPO} @ ${KERNEL_P2P_COMMIT:0:12} (${KERNEL_P2P_REF:-main})"
  echo "verified : ${KERNEL_P2P_VERIFIED_KERNELS:-unknown}   min=${KERNEL_P2P_MIN_KERNEL:-?}"
  echo "image    : ${STACK_IMAGE:-?}"
  echo "kernel   : $KVER"
  echo "gpus     : $(gpu_count) x 1002:7551 (P2P needs >=2 on one switch)"
  local m=/lib/modules/$KVER/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko.zst b=/root/amdgpu_stock_$KVER.ko.zst
  echo "in-tree  : $(md5sum "$m" 2>/dev/null | cut -d' ' -f1 || echo 'unreadable (root?)')"
  if [ -f "$b" ]; then
    echo "stock    : $(md5sum "$b" 2>/dev/null | cut -d' ' -f1 || echo 'unreadable (root?)')  sidecar=$(cat "$b.md5" 2>/dev/null || echo none)"
  else
    echo "stock    : no backup at $b (or /root unreadable - rerun with sudo)"
  fi
  echo "driver   : $([ -d "$WORK/.git" ] && git -C "$WORK" rev-parse --short HEAD || echo 'not fetched (run: fetch)')"
}
cmd_fetch(){
  [ -n "${KERNEL_P2P_COMMIT:-}" ] || die "KERNEL_P2P_COMMIT empty in $LOCK"
  if [ -d "$WORK/.git" ]; then
    git -C "$WORK" fetch -q origin "${KERNEL_P2P_REF:-main}"
  else
    mkdir -p "$(dirname "$WORK")"
    git clone -q --filter=blob:none "$KERNEL_P2P_REPO" "$WORK"
  fi
  git -C "$WORK" checkout -q "$KERNEL_P2P_COMMIT"
  echo "fetched $WORK @ $(git -C "$WORK" rev-parse --short HEAD)"
}
cmd_verify(){
  in_container && die "refusing to run inside a container: install/reboot must happen on the host"
  [ "$(gpu_count)" -ge 2 ] || die "only $(gpu_count) R9700 visible: P2P needs >=2 on the same PCIe switch"
  [ -d "$WORK/.git" ] || die "driver repo not fetched (run: $0 fetch)"
  exec bash "$WORK/scripts/verify.sh"
}
case "${1:-}" in
  status) cmd_status ;;
  fetch)  cmd_fetch ;;
  verify) cmd_verify ;;
  ''|-h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac

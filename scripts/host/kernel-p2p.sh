#!/usr/bin/env bash
# Host-side (kernel) layer entry point. The amdgpu module is NOT shipped in the
# image (images are userspace-only); this script pins, fetches and verifies the
# separate kernel repo (rvocs-kernel). It never installs anything by itself.
set -euo pipefail
SELF=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$SELF/../.." && pwd)
LOCK="$ROOT/config/stack.lock"
[ -f "$LOCK" ] || { echo "missing $LOCK" >&2; exit 1; }
# shellcheck disable=SC1090
. "$LOCK"
WORK="${HOST_WORK:-$ROOT/work/host/rvocs-kernel}"
KVER=$(uname -r)
die(){ echo "ERROR: $*" >&2; exit 1; }
in_container(){ [ -f /.dockerenv ] || grep -qa 'docker\|containerd\|kubepods' /proc/1/cgroup 2>/dev/null; }
gpu_count(){ lspci -nn 2>/dev/null | grep -c '1002:7551' || true; }
usage(){ cat <<'U'
usage: scripts/host/kernel-p2p.sh <command>

  status   pin, running kernel, GPU count, in-tree module, stock backup sidecar
  fetch    clone/fetch rvocs-kernel at the pinned commit into work/host/rvocs-kernel
  verify   run `kb module verify` (needs the patched module installed + reboot)

Everything else is done through the kernel repo's own entry point:
  ./kb list | plan --series <id> | module build|install|verify|restore
U
}
cmd_status(){
  echo "pin      : ${KERNEL_REPO} @ ${KERNEL_COMMIT:0:12} (${KERNEL_REF:-main})"
  echo "series   : ${KERNEL_SERIES:-?}   verified=${KERNEL_VERIFIED_KERNELS:-unknown} min=${KERNEL_MIN_KERNEL:-?}"
  echo "image    : ${STACK_IMAGE:-?}"
  echo "kernel   : $KVER"
  echo "gpus     : $(gpu_count) x 1002:7551 (P2P needs >=2 on one switch)"
  local m=/lib/modules/$KVER/kernel/drivers/gpu/drm/amd/amdgpu/amdgpu.ko.zst b=/root/amdgpu_stock_$KVER.ko.zst
  echo "in-tree  : $(md5sum "$m" 2>/dev/null | cut -d' ' -f1 || echo 'unreadable (root?)')"
  if [ -r "$b" ]; then
    echo "stock    : $(md5sum "$b" | cut -d' ' -f1)  sidecar=$(cat "$b.md5" 2>/dev/null || echo none)"
  else
    echo "stock    : $b (unreadable or absent; rerun with sudo)"
  fi
  echo "kernel rp: $([ -d "$WORK/.git" ] && git -C "$WORK" rev-parse --short HEAD || echo 'not fetched (run: fetch)')"
}
cmd_fetch(){
  [ -n "${KERNEL_COMMIT:-}" ] || die "KERNEL_COMMIT empty in $LOCK"
  if [ -d "$WORK/.git" ]; then git -C "$WORK" fetch -q origin "${KERNEL_REF:-main}"
  else mkdir -p "$(dirname "$WORK")"; git clone -q --filter=blob:none "$KERNEL_REPO" "$WORK"; fi
  git -C "$WORK" checkout -q "$KERNEL_COMMIT"
  echo "fetched $WORK @ $(git -C "$WORK" rev-parse --short HEAD)"
}
cmd_verify(){
  in_container && die "refusing to run inside a container: install/reboot must happen on the host"
  [ "$(gpu_count)" -ge 2 ] || die "only $(gpu_count) R9700 visible: P2P needs >=2 on the same PCIe switch"
  [ -x "$WORK/kb" ] || die "kernel repo not fetched (run: $0 fetch)"
  exec bash "$WORK/kb" module verify --series "$KERNEL_SERIES"
}
case "${1:-}" in
  status) cmd_status ;;
  fetch)  cmd_fetch ;;
  verify) cmd_verify ;;
  ''|-h|--help|help) usage ;;
  *) usage; exit 2 ;;
esac

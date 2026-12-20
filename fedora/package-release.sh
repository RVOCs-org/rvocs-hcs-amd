#!/usr/bin/env bash
# Maintainer helper: package the Fedora 45 release assets from a tagged checkout.
#
# Produces:
#   $OUT_DIR/rvocs-$TAG-recipe.tar.gz
#   $OUT_DIR/rvocs-$TAG-wheelhouse-cp314-riscv64.tar.zst
# and verifies the wheelhouse archive against fedora/wheelhouse.sha256.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
KIT_VERSION="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION")"
TAG="fedora45-${KIT_VERSION}"
ASSET_PREFIX="rvocs-${TAG}"
WHEELHOUSE_ASSET="${ASSET_PREFIX}-wheelhouse-cp314-riscv64.tar.zst"
WHEELHOUSE_SHA_FILE="$SCRIPT_DIR/wheelhouse.sha256"
WHEELHOUSE_SRC="/opt/rvocs-work/image-ctx/wheelhouse"
OUT_DIR=""
UPLOAD=0
REUSE_ASSET=1

log()  { printf '\033[1;36m[%s]\033[0m %s\n' "$(date -u +%H:%M:%S)" "$*"; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<EOF
Usage: ./fedora/package-release.sh [options]

Options:
  --out-dir <dir>       output directory (default: $REPO_ROOT/release-assets)
  --wheelhouse-src <dir> unpacked wheelhouse directory (default: $WHEELHOUSE_SRC)
  --upload              create/upload a GitHub Release with gh (must be authenticated)
  --no-reuse            rebuild the wheelhouse archive even if it already exists
  -h, --help            show this help

Requires a clean tagged checkout: git describe --tags --exact-match must be $TAG.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out-dir)       OUT_DIR="${2:?--out-dir requires an argument}"; shift 2 ;;
    --wheelhouse-src) WHEELHOUSE_SRC="${2:?--wheelhouse-src requires an argument}"; shift 2 ;;
    --upload)        UPLOAD=1; shift ;;
    --no-reuse)      REUSE_ASSET=0; shift ;;
    -h|--help)       usage; exit 0 ;;
    *)               die "unknown argument: $1 (use --help)" ;;
  esac
done

[ -z "$OUT_DIR" ] && OUT_DIR="$REPO_ROOT/release-assets"
mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null \
  || die "tag $TAG does not exist locally; create it from the recipe commit first"
HEAD_TAG="$(git -C "$REPO_ROOT" describe --tags --exact-match 2>/dev/null || true)"
[ "$HEAD_TAG" = "$TAG" ] || die "HEAD is not at tag $TAG (found: ${HEAD_TAG:-none}); checkout $TAG before packaging"

expected_sha="$(awk 'NR==1{print $1}' "$WHEELHOUSE_SHA_FILE")"
[ -n "$expected_sha" ] || die "missing checksum in $WHEELHOUSE_SHA_FILE"

WHEELHOUSE_OUT="$OUT_DIR/$WHEELHOUSE_ASSET"
if [ "$REUSE_ASSET" = 1 ] && [ -f "$WHEELHOUSE_OUT" ] && \
   [ "$(sha256sum "$WHEELHOUSE_OUT" | awk '{print $1}')" = "$expected_sha" ]; then
  log "reusing existing wheelhouse asset matching pinned SHA-256"
else
  [ -d "$WHEELHOUSE_SRC" ] || die "wheelhouse source directory not found: $WHEELHOUSE_SRC"
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  stage="$tmp/wheelhouse"
  mkdir -p "$stage"
  chmod 755 "$stage"
  find "$WHEELHOUSE_SRC" -maxdepth 1 -type f -name '*.whl' -exec cp -p {} "$stage/" \;
  for p in 'torch-*.whl' 'torchvision-*.whl' 'triton-*.whl' 'vllm-*.whl'; do
    ls "$stage"/$p >/dev/null 2>&1 || die "wheelhouse source is missing $p: $WHEELHOUSE_SRC"
  done
  log "creating $WHEELHOUSE_OUT from $WHEELHOUSE_SRC"
  tar -C "$stage" --sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
    -cf - . | zstd -T0 -3 -o "$WHEELHOUSE_OUT"
  actual_sha="$(sha256sum "$WHEELHOUSE_OUT" | awk '{print $1}')"
  [ "$actual_sha" = "$expected_sha" ] || die "rebuilt wheelhouse checksum differs from fedora/wheelhouse.sha256
  expected: $expected_sha
  actual:   $actual_sha"
  rm -rf "$tmp"
  trap - EXIT
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
recipe_name="$ASSET_PREFIX"
mkdir -p "$tmp/$recipe_name/.git-bundle"
git -C "$REPO_ROOT" archive --format=tar "$TAG" | tar -xf - -C "$tmp/$recipe_name"
git -C "$REPO_ROOT" bundle create "$tmp/$recipe_name/.git-bundle/repo.bundle" "$TAG" >/dev/null
RECIPE_OUT="$OUT_DIR/${recipe_name}-recipe.tar.gz"
tar -C "$tmp" --sort=name --mtime='UTC 1970-01-01' --owner=0 --group=0 --numeric-owner \
  -czf "$RECIPE_OUT" "$recipe_name"
rm -rf "$tmp"
trap - EXIT

log "recipe:      $RECIPE_OUT ($(du -h "$RECIPE_OUT" | awk '{print $1}'))"
log "wheelhouse:  $WHEELHOUSE_OUT ($(du -h "$WHEELHOUSE_OUT" | awk '{print $1}'))"
log "wheelhouse sha256: $expected_sha"

if [ "$UPLOAD" = 1 ]; then
  command -v gh >/dev/null 2>&1 || die "--upload requested but gh is not installed"
  gh -R RVOCs-org/rvocs-hcs-amd release view "$TAG" >/dev/null 2>&1 \
    || gh -R RVOCs-org/rvocs-hcs-amd release create "$TAG" \
         --title "$TAG" \
         --notes "Fedora 45 host build kit ${KIT_VERSION}: recipe + cp314 riscv64 wheelhouse. See fedora/README.md."
  gh -R RVOCs-org/rvocs-hcs-amd release upload "$TAG" \
    "$RECIPE_OUT" "$WHEELHOUSE_OUT" --clobbe
  log "uploaded release assets to RVOCs-org/rvocs-hcs-amd@$TAG"
fi

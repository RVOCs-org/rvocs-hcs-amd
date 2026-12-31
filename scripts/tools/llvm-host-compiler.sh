#!/usr/bin/env bash
# ============================================================================
# Idempotently force the host C/C++ compilers used to build the amd-llvm
# subproject inside a configured TheRock build tree.
#
#   llvm-host-compiler.sh <toolchain.cmake> [cc] [cxx]
#
# Why: some build hosts carry a compiler that miscompiles LLVM (Fedora 45:
# GCC 16.1 miscompiles the LLVM 23 optimizer -> build amd-llvm with gcc-15).
# TheRock regenerates compiler/amd-llvm/_toolchain.cmake on every outer
# configure, so this helper is run after every configure step. It is silent
# and exits 0 when the override is already in place.
# ============================================================================
set -euo pipefail

TC="${1:?usage: llvm-host-compiler.sh <toolchain.cmake> [cc] [cxx]}"
CC_BIN="${2:-}"
CXX_BIN="${3:-}"

if [ -z "$CC_BIN" ] && [ -z "$CXX_BIN" ]; then
  exit 0
fi
[ -f "$TC" ] || { echo "llvm-host-compiler: missing $TC" >&2; exit 1; }

# Resolve to absolute paths when present; a configured override must exist.
resolve_bin() { # resolve_bin <path-or-cmd>
  local b="$1"
  case "$b" in
    /*) [ -x "$b" ] && printf '%s' "$b" ;;
    *)  command -v "$b" 2>/dev/null || true ;;
  esac
}
_cc_abs=""
_cxx_abs=""
if [ -n "$CC_BIN" ]; then
  _cc_abs="$(resolve_bin "$CC_BIN")"
  [ -n "$_cc_abs" ] || { echo "llvm-host-compiler: compiler not found: $CC_BIN" >&2; exit 1; }
fi
if [ -n "$CXX_BIN" ]; then
  _cxx_abs="$(resolve_bin "$CXX_BIN")"
  [ -n "$_cxx_abs" ] || { echo "llvm-host-compiler: compiler not found: $CXX_BIN" >&2; exit 1; }
fi

cur_cc="$(sed -n 's/^set(CMAKE_C_COMPILER "\(.*\)")$/\1/p' "$TC" | head -1)"
cur_cxx="$(sed -n 's/^set(CMAKE_CXX_COMPILER "\(.*\)")$/\1/p' "$TC" | head -1)"
want_cc="${_cc_abs:-$cur_cc}"
want_cxx="${_cxx_abs:-$cur_cxx}"
if [ "$cur_cc" = "$want_cc" ] && [ "$cur_cxx" = "$want_cxx" ]; then
  exit 0
fi

tmp="$(mktemp)"
awk -v cc="$want_cc" -v cxx="$want_cxx" '
  /^set\(CMAKE_C_COMPILER ".*"\)$/   { print "set(CMAKE_C_COMPILER \"" cc "\")"; next }
  /^set\(CMAKE_CXX_COMPILER ".*"\)$/ { print "set(CMAKE_CXX_COMPILER \"" cxx "\")"; next }
  { print }
' "$TC" > "$tmp"
# Only rewrite when the expected lines actually exist (never create them blindly).
if grep -q '^set(CMAKE_C_COMPILER "' "$TC" && grep -q '^set(CMAKE_CXX_COMPILER "' "$TC"; then
  cat "$tmp" > "$TC"
  echo "amd-llvm host compiler forced to ${want_cc}/${want_cxx} in $TC (CHANGED=1; profile override)"
else
  echo "llvm-host-compiler: compiler lines not found in $TC" >&2
  rm -f "$tmp"
  exit 1
fi
rm -f "$tmp"

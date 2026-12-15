#!/bin/bash
# macOS Bash 3.2. Paths are relative to the caller, not the checkout.
#   bash scripts/build_macos_mcp.sh OUT             # one native slice
#   bash scripts/build_macos_mcp.sh OUT OTHER       # native + other runner
#   bash scripts/build_macos_mcp.sh OUT FIRST NEXT  # merge two native slices
# Build both slices from the same immutable commit with the same locked SDK.
set -euo pipefail
unset CDPATH

die() { printf 'macOS MCP: %s\n' "$1" >&2; exit 1; }
[[ $# -ge 1 && $# -le 3 ]] || die 'Expected OUT [OTHER] or OUT FIRST NEXT.'
[[ $(uname -s) == Darwin ]] || die 'A macOS runner is required.'
root=$(cd "$(dirname "$0")/.." && pwd -P)
absolute() {
  [[ -n $1 ]] || die 'Empty path.'
  case $1 in /*) printf '%s\n' "$1" ;; *) printf '%s/%s\n' "$PWD" "$1" ;; esac
}
output=$(absolute "$1")
[[ $output != */ && ! -L $output && ( ! -e $output || -f $output ) ]] || die 'Invalid output file.'
mkdir -p "$root/tool/.tmp"
work=$(mktemp -d "$root/tool/.tmp/macos-mcp.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# A downloaded Actions artifact may have lost its executable bit. Check the
# Mach-O type without running code supplied by a different runner.
slice_arch() {
  local path=$1 arch
  [[ -s $path && -f $path && ! -L $path ]] || die 'Missing or invalid thin binary.'
  arch=$(xcrun lipo -archs "$path" | awk '{$1=$1;print}') || die 'Cannot read Mach-O architecture.'
  case $arch in arm64|x86_64) ;; *) die 'Each input must be one arm64 or x86_64 slice.' ;; esac
  xcrun otool -hv "$path" | awk '$1 == "MH_MAGIC_64" && /EXECUTE/ { ok=1 } END { exit !ok }' \
    || die 'Expected a 64-bit Mach-O executable.'
  printf '%s\n' "$arch"
}

if [[ $# -lt 3 ]]; then
  host=$(uname -m)
  case $host in arm64|x86_64) ;; *) die 'Unsupported native host.' ;; esac
  if [[ $host == x86_64 && ( $(/usr/sbin/sysctl -in sysctl.proc_translated 2>/dev/null || true) == 1 ||
        $(/usr/sbin/sysctl -in hw.optional.arm64 2>/dev/null || true) == 1 ) ]]; then
    die 'Use a native shell and Dart SDK, not Rosetta.'
  fi
  [[ ${MCP_EXPECTED_ARCH:-$host} == "$host" ]] || die 'Runner does not match MCP_EXPECTED_ARCH.'
  [[ -f $root/.dart_tool/package_config.json ]] || die 'Resolve locked dependencies first.'
  # Dart 3.13.4 exposes --target-arch but this package has native build hooks.
  # Use the host toolchain on each runner, not a cross-target snapshot/runtime.
  (cd "$root" && dart build cli --target bin/nai_launcher_mcp.dart --output "$work/native")
  first="$work/native/bundle/bin/nai_launcher_mcp"
  first_arch=$(slice_arch "$first")
  [[ $first_arch == "$host" ]] || die 'Dart produced a non-native slice.'
else
  first=$(absolute "$2")
  first_arch=$(slice_arch "$first")
fi

result="$work/nai_launcher_mcp"
if [[ $# -eq 1 ]]; then
  cp "$first" "$result"
else
  second=$(absolute "${!#}")
  second_arch=$(slice_arch "$second")
  [[ $first_arch != "$second_arch" ]] || die 'Both runners produced the same architecture.'
  xcrun lipo -create "$first" "$second" -output "$result"
  xcrun lipo "$result" -verify_arch arm64 x86_64
fi
chmod 755 "$result"
xcrun lipo -info "$result"
mkdir -p "$(dirname "$output")"
mv -f "$result" "$output"
# The enclosing application must be signed after this step.

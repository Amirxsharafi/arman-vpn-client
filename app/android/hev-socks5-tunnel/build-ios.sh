#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:-$ROOT/build-ios}"
SRC="$ROOT/src"
TASK="$ROOT/third-part/hev-task-system"
LWIP="$ROOT/third-part/lwip"
YAML="$ROOT/third-part/yaml"

build_one() {
  local sdk="$1" arch="$2" min_flag="$3" label="$4"
  local sdk_path
  sdk_path="$(xcrun --sdk "$sdk" --show-sdk-path)"
  local objdir="$OUT/obj-$label"
  mkdir -p "$objdir"

  local -a includes=(
    "-I$SRC"
    "-I$SRC/misc"
    "-I$SRC/core/include"
    "-I$YAML/include"
    "-I$LWIP/src/include"
    "-I$LWIP/src/ports/include"
    "-I$TASK/include"
    "-I$TASK/src"
  )
  local -a flags=(
    -O2 -fPIC -fvisibility=hidden
    -DENABLE_LIBRARY
    -DFD_SET_DEFINED -DSOCKLEN_T_DEFINED
    -DENABLE_STACK_OVERFLOW_DETECTION
    -DENABLE_MEMALLOC_SLICE
    -DCONFIG_STACK_BACKEND=STACK_MMAP
    -DCONFIG_STACK_OVERFLOW_DETECTION=1
    -DCONFIG_MEMALLOC_SLICE_ALIGN=16
    -DCONFIG_MEMALLOC_SLICE_MAX_SIZE=4096
    -DCONFIG_MEMALLOC_SLICE_MAX_COUNT=1000
    -DYAML_VERSION_MAJOR=0
    -DYAML_VERSION_MINOR=2
    -DYAML_VERSION_PATCH=5
    -DYAML_VERSION_STRING='"0.2.5"'
    -DCONFIG_SCHED_CLOCK=CLOCK_NONE
    -DCONFIG_SCHED_IO_POLL_INTERVAL=50000
    -DCOMMIT_ID=\"ios\"
  )

  local count=0
  while IFS= read -r source; do
    local rel="${source#"$ROOT/"}"
    local object="$objdir/${rel//\//_}.o"
    xcrun --sdk "$sdk" clang -arch "$arch" -isysroot "$sdk_path" "$min_flag" \
      "${flags[@]}" "${includes[@]}" -c "$source" -o "$object"
    count=$((count + 1))
  done < <(find "$SRC" "$TASK/src" "$LWIP/src" "$YAML/src" \
      -type f \( -name '*.c' -o -name '*.S' \) | sort)

  if [[ "$count" -eq 0 ]]; then
    echo "No native sources found for $label" >&2
    exit 1
  fi

  mkdir -p "$OUT/lib-$label"
  xcrun --sdk "$sdk" libtool -static -o "$OUT/lib-$label/libhev-socks5-tunnel.a" "$objdir"/*.o
}

rm -rf "$OUT"
mkdir -p "$OUT"
build_one iphoneos arm64 -miphoneos-version-min=15.0 ios-arm64
build_one iphonesimulator arm64 -mios-simulator-version-min=15.0 simulator-arm64
build_one iphonesimulator x86_64 -mios-simulator-version-min=15.0 simulator-x86_64
xcrun lipo -create \
  "$OUT/lib-simulator-arm64/libhev-socks5-tunnel.a" \
  "$OUT/lib-simulator-x86_64/libhev-socks5-tunnel.a" \
  -output "$OUT/lib-simulator-universal.a"

# Publish a small, stable C interface for the Swift Packet Tunnel extension.
# Keep the public header independent of Hev's internal headers.
mkdir -p "$OUT/Headers"
cp "$SRC/hev-main.h" "$OUT/Headers/HevSocks5Tunnel.h"
cat > "$OUT/Headers/module.modulemap" <<'MODULE'
framework module HevSocks5Tunnel {
  umbrella header "HevSocks5Tunnel.h"
  export *
  module * { export * }
}
MODULE

xcodebuild -create-xcframework \
  -library "$OUT/lib-ios-arm64/libhev-socks5-tunnel.a" \
  -headers "$OUT/Headers" \
  -library "$OUT/lib-simulator-universal.a" \
  -headers "$OUT/Headers" \
  -output "$OUT/HevSocks5Tunnel.xcframework"

echo "Created $OUT/HevSocks5Tunnel.xcframework"

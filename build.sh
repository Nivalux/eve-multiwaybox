#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

SRCS="src/main.c src/cJSON.c"
GEN=build/gen
mkdir -p "$GEN" build

SCANNER="${WAYLAND_SCANNER:-wayland-scanner}"
command -v "$SCANNER" >/dev/null || { echo "wayland-scanner not found; run via ./build.sh (nix-shell)"; exit 1; }

for p in ext-image-capture-source-v1 ext-image-copy-capture-v1 ext-foreign-toplevel-list-v1 wlr-layer-shell-unstable-v1 xdg-shell; do
  "$SCANNER" client-header "protocols/$p.xml" "$GEN/$p-client-protocol.h"
  "$SCANNER" private-code "protocols/$p.xml" "$GEN/$p-protocol.c"
done

CFLAGS="$(pkg-config --cflags wayland-client wayland-cursor cairo) -O2 -g -Wall -Wextra -Wno-unused-parameter -I$GEN ${CFLAGS_EXTRA:-}"
LIBS="$(pkg-config --libs wayland-client wayland-cursor cairo) -lm"

gcc $CFLAGS $SRCS "$GEN"/*-protocol.c -o build/eve-multiwaybox $LIBS
echo "built build/eve-multiwaybox"

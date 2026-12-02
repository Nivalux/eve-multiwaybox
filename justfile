binary := "build/eve-multiwaybox"

# Show this list
default:
    @just --list

# Build; drops into nix-shell when the toolchain is not already active
build:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v wayland-scanner >/dev/null 2>&1 && pkg-config --exists wayland-client cairo; then
        ./build.sh
    else
        nix-shell shell.nix --run ./build.sh
    fi

# Build and show the preview wall (args pass through, e.g. just run --output NAME --cols 2)
run *args: build
    exec {{binary}} {{args}}

# Print the compositor window list (id, app_id, title, workspace, visible, active)
list: build
    {{binary}} --list

# Rebuild with warnings turned into errors
check:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v wayland-scanner >/dev/null 2>&1 && pkg-config --exists wayland-client cairo; then
        CFLAGS_EXTRA=-Werror ./build.sh
    else
        nix-shell shell.nix --run 'env CFLAGS_EXTRA=-Werror ./build.sh'
    fi

# Format the sources in place
fmt:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v clang-format >/dev/null 2>&1; then
        clang-format -i src/main.c
    else
        nix-shell shell.nix --run 'clang-format -i src/main.c'
    fi

# Drop into the nix development shell
shell:
    nix-shell shell.nix --run bash

# Remove build output
clean:
    rm -rf build

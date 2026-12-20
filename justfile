binary := "zig-out/bin/eve-multiwaybox"

# Show this list
default:
    @just --list

# Build; drops into nix-shell when the toolchain is not already active
build:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v wayland-scanner >/dev/null 2>&1 && pkg-config --exists wayland-client cairo; then
        zig build
    else
        nix-shell shell.nix --run zig build
    fi

# Build and show the preview wall (args pass through, e.g. just run -- --cols 2)
run *args: build
    exec {{binary}} {{args}}

# Print the compositor window list (id, app_id, title, workspace, visible, active)
list: build
    {{binary}} --list

# Check formatting and run the tests
check:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v wayland-scanner >/dev/null 2>&1 && pkg-config --exists wayland-client cairo; then
        zig fmt --check build.zig src && zig build test
    else
        nix-shell shell.nix --run 'zig fmt --check build.zig src && zig build test'
    fi

# Format the sources in place
fmt:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v zig >/dev/null 2>&1; then
        zig fmt build.zig src
    else
        nix-shell shell.nix --run 'zig fmt build.zig src'
    fi

# Drop into the nix development shell
shell:
    nix-shell shell.nix --run bash

# Remove build output
clean:
    rm -rf zig-out .zig-cache
{ pkgs ? import <nixpkgs> { } }:

pkgs.mkShellNoCC {
  packages = with pkgs; [
    zig
    zls
    pkg-config
    wayland
    wayland-protocols
    wayland-scanner
    cairo
    just
  ];

  shellHook = ''
    export WAYLAND_PROTOCOLS_DIR="${pkgs.wayland-protocols}/share/wayland-protocols"
    case $- in
      *i*) echo "eve-multiwaybox dev shell: just build | just run --output NAME | just list" ;;
    esac
  '';
}
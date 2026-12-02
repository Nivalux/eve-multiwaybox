{ pkgs ? import <nixpkgs> { } }:

pkgs.mkShellNoCC {
  packages = with pkgs; [
    gcc
    pkg-config
    meson
    ninja
    wayland
    wayland-scanner
    cairo
    just
    clang-tools
    jq
    socat
  ];

  shellHook = ''
    case $- in
      *i*) echo "eve-multiwaybox dev shell: just build | just run --output NAME | just list" ;;
    esac
  '';
}

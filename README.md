# eve-multiwaybox

Live preview wall for several EVE Online clients, drawn in one ordinary window: every client keeps
running on its own workspace, the wall shows all of them at once and marks the one you are currently
in. Move it to a second monitor, tile it, float it. One small C program — no compositor fork, no
screen-cast portal, no PipeWire.

* Captures each window straight from the compositor with `ext-image-copy-capture-v1` +
  `ext-image-capture-source-v1` (shared memory, no GPU export, no permission dialog).
* Draws the tiles in one normal window (`xdg-shell` toplevel), so you can move it, tile it or float
  it next to other windows instead of needing an empty workspace.
* Reads titles, workspace, `visible` and `active` from the compositor IPC socket
  (`$XDG_RUNTIME_DIR/umbriel-$WAYLAND_DISPLAY.sock`) and highlights the active client.
* A click on a tile sends `{"cmd":"action","action":"window-focus","window":"<id>"}`, which raises
  that window on its own monitor.

## Requirements

A wlroots compositor that provides `xdg-shell`, `ext-image-copy-capture-v1` and the toplevel image
capture source, plus an IPC that can list and focus windows. Tested against
[umbriel](https://github.com/Nivalux/umbriel).

Building needs `gcc`, `pkg-config`, `wayland-scanner`, `wayland-client`, `wayland-cursor` and
`cairo` - or just Nix.

## Build

```sh
nix-shell -p gcc pkg-config wayland wayland-scanner cairo --run ./build.sh   # -> build/eve-multiwaybox
```

`just build` does the same and drops into `nix-shell` when the toolchain is not already active,
`just check` builds with `-Werror`, `just list` prints the window list, `just fmt` formats. A
`meson.build` is included for systems that ship the libraries (`meson setup build && ninja -C build`).

Protocol XMLs are vendored in `protocols/` because `ext-image-copy-capture-v1` still lives in the
`staging/` directory of `wayland-protocols`, which no release tarball ships. The other three could
come from a package instead; vendoring keeps the build to one command.

## Run

```sh
build/eve-multiwaybox --list                          # id, app_id, title, workspace, visible, active
build/eve-multiwaybox --size 1280x720 --cols 2 --fps 12 -v
```

| Option | Meaning |
| --- | --- |
| `--output NAME` | output the initial size and scale are read from (default: first output) |
| `--size WxH` | initial window size, `WxH` in pixels (default `960x540`) |
| `--cols N` | tiles per row, `0` = choose so the tile aspect fits the windows (default `0`) |
| `--fps N` | capture rate per window, clamped to 1..60 (default `12`) |
| `--gap N`, `--margin N` | pixels between tiles, around the grid (default `8`, `12`) |
| `--match STR` | title substring to preview, repeatable (default `EVE - `) |
| `--app-id STR` | `app_id` substring (default `8500`, i.e. EVE on Steam) |
| `--launcher` | also show the launcher tile, which shares the clients' `app_id` (off by default) |
| `--all` | preview every window |
| `--skip-active` | do not capture the window that is currently on screen (saves GPU) |
| `--no-click-focus` | do not focus a window when its tile is clicked |
| `--list` | print the compositor window list and exit |
| `-v`, `--verbose` | log every decision |

`--size` is only the starting size: after that the compositor decides, so the window can be floated,
resized, tiled or moved to another monitor, and the grid relayouts on every configure. A left click
on a tile focuses that client; a left click on the empty area between tiles drags the window itself
(`xdg_toplevel.move`). Pin the placement with a window rule instead of command-line geometry:

```toml
[[window_rule]]
match.app_id = "^eve-multiwaybox$"
default_output = "HDMI-A-1"
default_floating = true
default_floating_size_px = { width = 1000, height = 1400 }
```

`meson install` ships `share/applications/eve-multiwaybox.desktop`, so a launcher can start it
without a terminal.

## Why not the portal

`xdg-desktop-portal` plus PipeWire works on any wlroots compositor, but costs a permission dialog
per window, caps the frame rate inside the portal daemon, needs the portal and WirePlumber running,
and carries the frames through PipeWire back into the compositor. `ext-image-copy-capture-v1` is the
same pixels without the plumbing. XWayland grabbing is not an option either: these games run as
native Wayland clients.

## Limits worth knowing

* **Frames follow damage.** The compositor emits capture frames only when something was drawn, and a
  window that no output shows may get suspended and stop drawing. Give such windows a
  `background_render` rule:

  ```toml
  [[window_rule]]
  match.app_id = "^steam_app_8500$"
  background_render = true
  ```

  A tile that stops updating is labelled `[kein neues Bild]` and its session is reopened after a few
  seconds. Move clients to another workspace rather than minimising them.
* **Fullscreen is often blank.** Direct scanout sends a fullscreen window straight to the display
  plane, the output is not composited in those frames and the capture source sees no damage. Run the
  game windowed (fixed size), or turn off direct scanout for that output.
* **Windows opened later** may not have had content when the session was created, and a session is
  built with one fixed buffer size. A session that never got a buffer is recreated after 1.5 s
  (`kein bildpuffer für '…' - versuch N`).
* One request per tick and session; a request still outstanding is skipped instead of queued, so a
  slow window cannot back the wall up.
* Mouse only: no `xdg_keyboard` is ever created, so keys pressed while the window has focus go
  nowhere and the wall cannot steal input from the game.
* Scaled outputs are drawn in logical pixels, which is slightly soft on HiDPI.
* Windows the compositor refuses to expose (security exclusivity, `captureBlocked`) stay dark.

## Debugging

```sh
build/eve-multiwaybox --list
build/eve-multiwaybox -v --all --output <output>
printf '{"cmd":"windows"}\n' | socat - "$XDG_RUNTIME_DIR/umbriel-$WAYLAND_DISPLAY.sock"
```

`-v` logs matched and ignored windows, capture buffer sizes, `frame failed` with a reason, and
`capture session stopped for …` together with the automatic reopen after backoff.

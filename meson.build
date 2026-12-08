project('eve-multiwaybox', 'c',
  version: '0.1.0',
  default_options: ['c_std=c11', 'warning_level=2'])

wayland_scanner = find_program('wayland-scanner')
wayland_client = dependency('wayland-client')
wayland_cursor = dependency('wayland-cursor')
cairo_dep = dependency('cairo')
threads = dependency('threads', required: false)

protos = [
  'ext-image-capture-source-v1',
  'ext-image-copy-capture-v1',
  'ext-foreign-toplevel-list-v1',
  'xdg-shell',
]

proto_headers = []
proto_sources = []
foreach p : protos
  xml = 'protocols/' + p + '.xml'
  hdr = custom_target(p + '-header',
    input: xml, output: p + '-client-protocol.h',
    command: [wayland_scanner, 'client-header', '@INPUT@', '@OUTPUT@'])
  src = custom_target(p + '-code',
    input: xml, output: p + '-protocol.c',
    command: [wayland_scanner, 'private-code', '@INPUT@', '@OUTPUT@'])
  proto_headers += hdr
  proto_sources += src
endforeach

executable('eve-multiwaybox',
  ['src/main.c', 'src/cJSON.c'] + proto_sources + proto_headers,
  dependencies: [wayland_client, wayland_cursor, cairo_dep],
  install: true)

install_data('data/eve-multiwaybox.desktop',
  install_dir: get_option('datadir') / 'applications')

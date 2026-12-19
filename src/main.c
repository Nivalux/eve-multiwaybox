#define _GNU_SOURCE
#include "cJSON.h"
#include "ext-foreign-toplevel-list-v1-client-protocol.h"
#include "ext-image-capture-source-v1-client-protocol.h"
#include "ext-image-copy-capture-v1-client-protocol.h"
#include "xdg-shell-client-protocol.h"

#include <cairo/cairo.h>
#include <errno.h>
#include <linux/input-event-codes.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/timerfd.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client-core.h>
#include <wayland-client.h>
#include <wayland-cursor.h>

#define MAX_SLOTS 8
#define MAX_MATCH 6

struct cfg {
  char output_name[64];
  char app_id[96];
  int launcher;
  char match[MAX_MATCH][96];
  int n_match;
  int cols;
  int fps;
  int gap;
  int margin;
  int width, height;
  int skip_active;
  int verbose;
  int list_only;
  int click_focus;
};

struct out_info {
  struct wl_list link;
  struct wl_output* wl;
  char name[64];
  int width;
  int height;
  int scale;
  int got_mode;
};

struct cap {
  struct ext_image_capture_source_v1* source;
  struct ext_image_copy_capture_session_v1* session;
  struct ext_image_copy_capture_frame_v1* frame;
  uint32_t w, h, stride, fmt, req_w, req_h;
  int have_size, have_fmt, ready, transform, has_data, logged_geom;
  int fd;
  void* data;
  struct wl_buffer* buffer;
  cairo_surface_t* surface;
  int64_t backoff_ms, next_try, last_frame, opened_ms, watch_ms;
  int stall_count;
};

struct win {
  int used;
  struct ext_foreign_toplevel_handle_v1* handle;
  char id[64];
  char title[256];
  char app_id[128];
  char workspace[48];
  int win_w, win_h;
  int active, visible, has_ipc;
  int slot;
  int candidate;
  struct cap cap;
};

struct pbuf {
  struct wl_buffer* buffer;
  cairo_surface_t* surface;
  int busy;
};

struct app {
  struct cfg* cfg;
  struct wl_display* display;
  struct wl_compositor* compositor;
  struct wl_shm* shm;
  struct xdg_wm_base* wm_base;
  struct ext_foreign_toplevel_list_v1* toplevel_list;
  struct ext_image_copy_capture_manager_v1* cap_manager;
  struct ext_foreign_toplevel_image_capture_source_manager_v1* toplevel_cap_manager;
  struct wl_seat* seat;
  struct wl_pointer* pointer;
  struct wl_keyboard* keyboard;
  int shift_down;
  struct wl_cursor_theme* cursor_theme;
  struct wl_surface* cursor_surface;
  struct wl_list outputs;

  struct wl_surface* surface;
  struct xdg_surface* xdg_surface;
  struct xdg_toplevel* toplevel;
  int want_w, want_h;
  struct wl_shm_pool* pool;
  struct pbuf buf[2];
  int buf_next;
  int width, height, scale;
  int configured, dirty, need_frame;
  int64_t busy_since;

  struct win win[MAX_SLOTS * 4];
  int n_win;
  int n_slot;

  int timer_fd;
  struct out_info* target;
  int ipc_fd;
  int ipc_want;
  char ipc_rx[1 << 20];
  size_t ipc_len;
  int64_t ipc_next_try;

  double ptr_x, ptr_y;
  int hover;
  double crop;
  int hint_done;
  int raw_shown;
  int64_t start_ms;
  int64_t next_snapshot;
  uint32_t serial;
  int run;
};

static struct win* win_by_id(const char* id);
static void schedule_draw(struct app* a);
static void assign_slots(struct app* a);
static int pick_cols(struct app* a, int n);
static int is_candidate(struct app* a, struct win* w);
static void ipc_drain(struct app* a);
static void ipc_connect(struct app* a);
static const struct ext_foreign_toplevel_list_v1_listener list_listener;
static void bind_pointer(struct app* a);
static void buf_release(void* d, struct wl_buffer* b);

static int64_t now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void log_msg(struct app* a, const char* fmt, ...) {
  if (a && a->cfg && !a->cfg->verbose) {
    return;
  }
  va_list ap;
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
}

static void log_always(const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  vfprintf(stderr, fmt, ap);
  va_end(ap);
  fputc('\n', stderr);
  fflush(stderr);
}

static void* shm_alloc(size_t size, int* fd_out) {
  int fd = (int)syscall(SYS_memfd_create, "eve-multiwaybox", 0);
  if (fd < 0) {
    return NULL;
  }
  if (ftruncate(fd, (off_t)size) < 0) {
    close(fd);
    return NULL;
  }
  void* data = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
  if (data == MAP_FAILED) {
    close(fd);
    return NULL;
  }
  *fd_out = fd;
  return data;
}

static void out_handle_geometry(
    void* d, struct wl_output* o, int32_t x, int32_t y, int32_t pw, int32_t ph, int32_t sub, const char* make,
    const char* model, int32_t transform
) {
  (void)d;
  (void)o;
  (void)x;
  (void)y;
  (void)pw;
  (void)ph;
  (void)sub;
  (void)make;
  (void)model;
  (void)transform;
}

static void
out_handle_mode(void* d, struct wl_output* o, uint32_t flags, int32_t width, int32_t height, int32_t refresh) {
  (void)o;
  (void)refresh;
  struct out_info* out = d;
  if (flags & WL_OUTPUT_MODE_CURRENT) {
    out->width = width;
    out->height = height;
    out->got_mode = 1;
  }
}

static void out_handle_done(void* d, struct wl_output* o) {
  (void)o;
  (void)d;
}
static void out_handle_scale(void* d, struct wl_output* o, int32_t s) {
  (void)o;
  struct out_info* out = d;
  out->scale = s;
}
static void out_handle_name(void* d, struct wl_output* o, const char* name) {
  (void)o;
  struct out_info* out = d;
  snprintf(out->name, sizeof(out->name), "%s", name ? name : "");
}
static void out_handle_desc(void* d, struct wl_output* o, const char* text) {
  (void)d;
  (void)o;
  (void)text;
}

static const struct wl_output_listener output_listener = {
    .geometry = out_handle_geometry,
    .mode = out_handle_mode,
    .done = out_handle_done,
    .scale = out_handle_scale,
    .name = out_handle_name,
    .description = out_handle_desc,
};

static void
kb_mods(void* d, struct wl_keyboard* k, uint32_t serial, uint32_t dep, uint32_t lat, uint32_t lck, uint32_t group) {
  struct app* a = d;
  (void)k;
  (void)serial;
  (void)lat;
  (void)lck;
  (void)group;
  a->shift_down = (dep & 0x1) != 0;
}

static void kb_keymap(void* d, struct wl_keyboard* k, uint32_t format, int32_t fd, uint32_t size) {
  (void)d;
  (void)k;
  (void)format;
  (void)size;
  close(fd);
}

static void
kb_enter(void* d, struct wl_keyboard* k, uint32_t serial, struct wl_surface* surface, struct wl_array* keys) {
  (void)d;
  (void)k;
  (void)serial;
  (void)surface;
  (void)keys;
}

static void kb_key(void* d, struct wl_keyboard* k, uint32_t serial, uint32_t time, uint32_t key, uint32_t state) {
  (void)d;
  (void)k;
  (void)serial;
  (void)time;
  (void)key;
  (void)state;
}

static void kb_repeat_info(void* d, struct wl_keyboard* k, int32_t rate, int32_t delay) {
  (void)d;
  (void)k;
  (void)rate;
  (void)delay;
}

static void kb_leave(void* d, struct wl_keyboard* k, uint32_t serial, struct wl_surface* surface) {
  struct app* a = d;
  (void)k;
  (void)serial;
  (void)surface;
  a->shift_down = 0;
}

static const struct wl_keyboard_listener keyboard_listener = {
    .keymap = kb_keymap,
    .enter = kb_enter,
    .leave = kb_leave,
    .key = kb_key,
    .modifiers = kb_mods,
    .repeat_info = kb_repeat_info,
};

static void seat_handle_caps(void* d, struct wl_seat* seat, uint32_t caps) {
  struct app* a = d;
  if ((caps & WL_SEAT_CAPABILITY_POINTER) && !a->pointer) {
    a->pointer = wl_seat_get_pointer(seat);
    bind_pointer(a);
  }
  if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && !a->keyboard) {
    a->keyboard = wl_seat_get_keyboard(seat);
    wl_keyboard_add_listener(a->keyboard, &keyboard_listener, a);
  }
}
static void seat_handle_name(void* d, struct wl_seat* seat, const char* name) {
  (void)d;
  (void)seat;
  (void)name;
}
static const struct wl_seat_listener seat_listener = {
    .capabilities = seat_handle_caps,
    .name = seat_handle_name,
};

static void wm_base_ping(void* d, struct xdg_wm_base* wm, uint32_t serial) {
  (void)d;
  xdg_wm_base_pong(wm, serial);
}

static const struct xdg_wm_base_listener wm_base_listener = {
    .ping = wm_base_ping,
};

static void registry_global(void* d, struct wl_registry* registry, uint32_t name, const char* iface, uint32_t version) {
  struct app* a = d;
  if (!strcmp(iface, wl_compositor_interface.name)) {
    a->compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 4);
  } else if (!strcmp(iface, wl_shm_interface.name)) {
    a->shm = wl_registry_bind(registry, name, &wl_shm_interface, 1);
  } else if (!strcmp(iface, wl_seat_interface.name)) {
    a->seat = wl_registry_bind(registry, name, &wl_seat_interface, 5);
    wl_seat_add_listener(a->seat, &seat_listener, a);
  } else if (!strcmp(iface, xdg_wm_base_interface.name)) {
    a->wm_base = wl_registry_bind(registry, name, &xdg_wm_base_interface, 1);
    xdg_wm_base_add_listener(a->wm_base, &wm_base_listener, a);
  } else if (!strcmp(iface, ext_foreign_toplevel_list_v1_interface.name)) {
    a->toplevel_list = wl_registry_bind(registry, name, &ext_foreign_toplevel_list_v1_interface, 1);
    ext_foreign_toplevel_list_v1_add_listener(a->toplevel_list, &list_listener, a);
  } else if (!strcmp(iface, ext_image_copy_capture_manager_v1_interface.name)) {
    a->cap_manager = wl_registry_bind(registry, name, &ext_image_copy_capture_manager_v1_interface, 1);
  } else if (!strcmp(iface, ext_foreign_toplevel_image_capture_source_manager_v1_interface.name)) {
    a->toplevel_cap_manager =
        wl_registry_bind(registry, name, &ext_foreign_toplevel_image_capture_source_manager_v1_interface, 1);
  } else if (!strcmp(iface, wl_output_interface.name)) {
    struct out_info* out = calloc(1, sizeof(*out));
    out->wl = wl_registry_bind(registry, name, &wl_output_interface, 4);
    out->scale = 1;
    wl_output_add_listener(out->wl, &output_listener, out);
    wl_list_insert(&a->outputs, &out->link);
  }
}

static void registry_global_remove(void* d, struct wl_registry* registry, uint32_t name) {
  (void)d;
  (void)registry;
  (void)name;
}

static const struct wl_registry_listener registry_listener = {
    .global = registry_global,
    .global_remove = registry_global_remove,
};
static struct app* g_app;

static cairo_format_t cairo_fmt_for(uint32_t shm_fmt) {
  return shm_fmt == WL_SHM_FORMAT_ARGB8888 ? CAIRO_FORMAT_ARGB32 : CAIRO_FORMAT_RGB24;
}

static void cap_drop_buffer(struct app* a, struct win* w) {
  (void)a;
  if (w->cap.surface) {
    cairo_surface_destroy(w->cap.surface);
    w->cap.surface = NULL;
  }
  if (w->cap.buffer) {
    wl_buffer_destroy(w->cap.buffer);
    w->cap.buffer = NULL;
  }
  if (w->cap.data) {
    munmap(w->cap.data, w->cap.stride * w->cap.h);
    w->cap.data = NULL;
  }
  if (w->cap.fd >= 0) {
    close(w->cap.fd);
    w->cap.fd = -1;
  }
  w->cap.has_data = 0;
  w->cap.ready = 0;
}

static void cap_close(struct app* a, struct win* w) {
  struct cap* c = &w->cap;
  if (c->frame) {
    ext_image_copy_capture_frame_v1_destroy(c->frame);
    c->frame = NULL;
  }
  if (c->session) {
    ext_image_copy_capture_session_v1_destroy(c->session);
    c->session = NULL;
  }
  if (c->source) {
    ext_image_capture_source_v1_destroy(c->source);
    c->source = NULL;
  }
  cap_drop_buffer(a, w);
  c->ready = 0;
  c->have_size = c->have_fmt = 0;
  c->w = c->h = c->stride = 0;
}

static void cap_open(struct app* a, struct win* w) {
  if (w->cap.session || !w->handle || !a->cap_manager || !a->toplevel_cap_manager) {
    return;
  }
  w->cap.source =
      ext_foreign_toplevel_image_capture_source_manager_v1_create_source(a->toplevel_cap_manager, w->handle);
  if (!w->cap.source) {
    return;
  }
  w->cap.opened_ms = now_ms();
  w->cap.session = ext_image_copy_capture_manager_v1_create_session(a->cap_manager, w->cap.source, 0);
  if (!w->cap.session) {
    ext_image_capture_source_v1_destroy(w->cap.source);
    w->cap.source = NULL;
    return;
  }
}

static void cap_make_buffer(struct app* a, struct win* w) {
  struct cap* c = &w->cap;
  if (!c->have_size || !c->have_fmt) {
    return;
  }
  if (c->req_w == c->w && c->req_h == c->h && c->data) {
    c->ready = c->buffer && c->surface;
    return;
  }
  cap_drop_buffer(a, w);
  c->logged_geom = 0;
  c->w = c->req_w;
  c->h = c->req_h;
  c->stride = c->w * 4;
  size_t size = (size_t)c->stride * c->h;
  c->fd = -1;
  c->data = shm_alloc(size, &c->fd);
  if (!c->data) {
    log_msg(a, "shm alloc failed for %ux%u", c->w, c->h);
    return;
  }
  struct wl_shm_pool* pool = wl_shm_create_pool(a->shm, c->fd, (int32_t)size);
  c->buffer = wl_shm_pool_create_buffer(pool, 0, (int32_t)c->w, (int32_t)c->h, (int32_t)c->stride, c->fmt);
  wl_shm_pool_destroy(pool);
  c->surface = cairo_image_surface_create_for_data(
      (unsigned char*)c->data, cairo_fmt_for(c->fmt), (int)c->w, (int)c->h, (int)c->stride
  );
  c->ready = c->buffer && c->surface;
  log_always("Bildpuffer %ux%u für '%s'", c->w, c->h, w->title);
}

static void sess_buffer_size(void* d, struct ext_image_copy_capture_session_v1* s, uint32_t width, uint32_t height) {
  (void)s;
  struct win* w = d;
  struct app* a = g_app;
  /* auch bei gleicher größe melden: ein session-neu-aufbau setzt have_size zurück und der
     compositor schickt die größe womöglich unverändert */
  w->cap.have_size = 1;
  if (w->cap.req_w == width && w->cap.req_h == height) {
    return;
  }
  w->cap.req_w = width;
  w->cap.req_h = height;
  if (w->cap.w && (w->cap.w != width || w->cap.h != height)) {
    cap_drop_buffer(a, w);
  }
}

static void sess_shm_format(void* d, struct ext_image_copy_capture_session_v1* s, uint32_t format) {
  (void)s;
  struct win* w = d;
  if (w->cap.have_fmt) {
    return;
  }
  if (format != WL_SHM_FORMAT_ARGB8888 && format != WL_SHM_FORMAT_XRGB8888) {
    return;
  }
  w->cap.fmt = format;
  w->cap.have_fmt = 1;
}

static void sess_dmabuf_device(void* d, struct ext_image_copy_capture_session_v1* s, struct wl_array* dev) {
  (void)d;
  (void)s;
  (void)dev;
}
static void sess_dmabuf_format(void* d, struct ext_image_copy_capture_session_v1* s, uint32_t f, struct wl_array* m) {
  (void)d;
  (void)s;
  (void)f;
  (void)m;
}

static void sess_done(void* d, struct ext_image_copy_capture_session_v1* s) {
  (void)s;
  struct win* w = d;
  cap_make_buffer(g_app, w);
}

static void sess_stopped(void* d, struct ext_image_copy_capture_session_v1* s) {
  struct win* w = d;
  struct app* a = g_app;
  log_msg(a, "capture session stopped for %s", w->title);
  ext_image_copy_capture_session_v1_destroy(s);
  w->cap.session = NULL;
  if (w->cap.source) {
    ext_image_capture_source_v1_destroy(w->cap.source);
    w->cap.source = NULL;
  }
  cap_drop_buffer(a, w);
  w->cap.ready = 0;
  w->cap.have_size = w->cap.have_fmt = 0;
  w->cap.backoff_ms = 400;
  w->cap.next_try = now_ms() + 400;
}

static const struct ext_image_copy_capture_session_v1_listener session_listener = {
    .buffer_size = sess_buffer_size,
    .shm_format = sess_shm_format,
    .dmabuf_device = sess_dmabuf_device,
    .dmabuf_format = sess_dmabuf_format,
    .done = sess_done,
    .stopped = sess_stopped,
};

static void frame_transform(void* d, struct ext_image_copy_capture_frame_v1* f, uint32_t transform) {
  (void)f;
  ((struct win*)d)->cap.transform = (int)transform;
}
static void
frame_damage(void* d, struct ext_image_copy_capture_frame_v1* f, int32_t x, int32_t y, int32_t w, int32_t h) {
  (void)d;
  (void)f;
  (void)x;
  (void)y;
  (void)w;
  (void)h;
}
static void frame_pts(void* d, struct ext_image_copy_capture_frame_v1* f, uint32_t a, uint32_t b, uint32_t c) {
  (void)d;
  (void)f;
  (void)a;
  (void)b;
  (void)c;
}
static void frame_ready(void* d, struct ext_image_copy_capture_frame_v1* f) {
  struct win* w = d;
  ext_image_copy_capture_frame_v1_destroy(f);
  w->cap.frame = NULL;
  w->cap.has_data = 1;
  w->cap.last_frame = now_ms();
  w->cap.watch_ms = w->cap.last_frame;
  w->cap.backoff_ms = 0;
  w->cap.stall_count = 0;
  if (w->cap.surface) {
    cairo_surface_mark_dirty(w->cap.surface);
  }
  schedule_draw(g_app);
}
/* Wartezeit nach Fehlschlägen, hart gedeckelt: ohne Deckel wächst sie in Minuten und die
   Kacheln wirken eingefroren, obwohl nur sehr selten neu angefragt wird. */
static int64_t cap_next_backoff(int64_t prev) {
  int64_t next = prev < 100 ? 100 : prev * 2;
  return next > 1000 ? 1000 : next;
}

static void frame_failed(void* d, struct ext_image_copy_capture_frame_v1* f, uint32_t reason) {
  struct win* w = d;
  log_always(
      "capture frame abgelehnt (%u) bei '%s', neuer versuch in %lld ms", reason, w->title,
      (long long)(w->cap.backoff_ms < 100 ? 100 : w->cap.backoff_ms * 2)
  );
  ext_image_copy_capture_frame_v1_destroy(f);
  w->cap.frame = NULL;
  w->cap.backoff_ms = cap_next_backoff(w->cap.backoff_ms);
  w->cap.next_try = now_ms() + w->cap.backoff_ms;
}

static const struct ext_image_copy_capture_frame_v1_listener frame_listener = {
    .transform = frame_transform,
    .damage = frame_damage,
    .presentation_time = frame_pts,
    .ready = frame_ready,
    .failed = frame_failed,
};

static int cap_wanted(struct app* a, struct win* w) {
  if (w->slot < 0) {
    return 0;
  }
  if (a->cfg->skip_active && w->visible) {
    return 0;
  }
  return 1;
}

/* Hängende Frame-Anfrage verwerfen. Die Session selbst darf dabei nicht sterben: umbriel
   holt ein Fenster, das kein Monitor zeigt, aus der Suspension nur, solange es eine aktive
   Capture-Session hat (Server::viewCaptured). Session weg => Fenster suspendiert => es
   zeichnet nichts mehr und liefert damit auch keine Damage und keine Frames mehr. */
static void cap_unstick(struct app* a, struct win* w) {
  struct cap* c = &w->cap;
  (void)a;
  if (c->frame) {
    ext_image_copy_capture_frame_v1_destroy(c->frame);
    c->frame = NULL;
  }
  c->watch_ms = now_ms();
  c->next_try = c->watch_ms + 250;
}

static void cap_step(struct app* a, struct win* w) {
  struct cap* c = &w->cap;
  if (!cap_wanted(a, w)) {
    if (c->session) {
      cap_close(a, w);
    }
    return;
  }
  int64_t now = now_ms();
  /* Session ohne bildpuffer: das fenster hatte noch keinen inhalt, als wir die session
     angelegt haben, und der compositor schicktgröße und puffer einmal beim anlegen. Ohne
     neuen anlauf bleibt die kachel leer; gesunde sessions sind nach wenigen millisekunden
     ready und laufen nie hier rein. */
  if (c->session && !c->ready && now - c->opened_ms > 1500) {
    c->stall_count++;
    if (c->stall_count == 1 || c->stall_count % 5 == 0) {
      log_always(
          "kein bildpuffer für '%s' seit %lld ms — versuch %d", w->title, (long long)(now - c->opened_ms),
          c->stall_count
      );
    }
    cap_close(a, w);
    c->backoff_ms = 600;
    c->next_try = now + 600;
    c->watch_ms = now;
    return;
  }
  /* Kein Frame seit zwei Sekunden: einzelne Anfrage verwerfen und neu anstellen. Zuerst die
     Session abzureißen war falsch, weil umbriel das Fenster daraufhin suspendiert. */
  int64_t stale_ref = c->last_frame ? c->last_frame : c->opened_ms;
  if (c->session && c->frame && stale_ref && now - c->watch_ms > 2000) {
    c->stall_count++;
    if (c->stall_count == 1 || c->stall_count % 20 == 0) {
      log_always(
          "kein neues bild von '%s' seit %lld ms — anfrage %d verworfen", w->title, (long long)(now - stale_ref),
          c->stall_count
      );
    }
    cap_unstick(a, w);
    return;
  }
  if (now < c->next_try) {
    return;
  }
  if (!c->session) {
    cap_open(a, w);
    if (c->session) {
      ext_image_copy_capture_session_v1_add_listener(c->session, &session_listener, w);
    }
    return;
  }
  if (!c->ready || !c->buffer || c->frame) {
    return;
  }
  c->frame = ext_image_copy_capture_session_v1_create_frame(c->session);
  if (!c->frame) {
    return;
  }
  ext_image_copy_capture_frame_v1_add_listener(c->frame, &frame_listener, w);
  ext_image_copy_capture_frame_v1_attach_buffer(c->frame, c->buffer);
  ext_image_copy_capture_frame_v1_damage_buffer(c->frame, 0, 0, (int32_t)c->w, (int32_t)c->h);
  ext_image_copy_capture_frame_v1_capture(c->frame);
}
static struct win* win_by_id(const char* id) {
  struct app* a = g_app;
  if (!id || !id[0]) {
    return NULL;
  }
  for (int i = 0; i < a->n_win; i++) {
    if (a->win[i].used && a->win[i].id[0] && !strcmp(a->win[i].id, id)) {
      return &a->win[i];
    }
  }
  return NULL;
}

static void tl_closed(void* d, struct ext_foreign_toplevel_handle_v1* h) {
  struct app* a = g_app;
  struct win* w = d;
  log_msg(a, "window closed: %s", w->title);
  cap_close(a, w);
  ext_foreign_toplevel_handle_v1_destroy(h);
  memset(w, 0, sizeof(*w));
  w->slot = -1;
  w->cap.fd = -1;
  assign_slots(a);
  schedule_draw(a);
}

static void tl_done(void* d, struct ext_foreign_toplevel_handle_v1* h) {
  (void)h;
  struct app* a = g_app;
  struct win* w = d;
  int cand = is_candidate(a, w);
  if (cand != w->candidate) {
    log_always("%-9s Titel='%s' app_id='%s' id=%s", cand ? "VORSCHAU" : "ignorieren", w->title, w->app_id, w->id);
  }
  assign_slots(a);
  schedule_draw(a);
}

static void tl_title(void* d, struct ext_foreign_toplevel_handle_v1* h, const char* title) {
  (void)h;
  struct win* w = d;
  snprintf(w->title, sizeof(w->title), "%s", title ? title : "");
}

static void tl_app_id(void* d, struct ext_foreign_toplevel_handle_v1* h, const char* app_id) {
  (void)h;
  struct win* w = d;
  snprintf(w->app_id, sizeof(w->app_id), "%s", app_id ? app_id : "");
}

static void tl_identifier(void* d, struct ext_foreign_toplevel_handle_v1* h, const char* identifier) {
  (void)h;
  struct win* w = d;
  snprintf(w->id, sizeof(w->id), "%s", identifier ? identifier : "");
}

static const struct ext_foreign_toplevel_handle_v1_listener handle_listener = {
    .closed = tl_closed,
    .done = tl_done,
    .title = tl_title,
    .app_id = tl_app_id,
    .identifier = tl_identifier,
};

static void
tl_toplevel(void* d, struct ext_foreign_toplevel_list_v1* list, struct ext_foreign_toplevel_handle_v1* handle) {
  (void)list;
  struct app* a = d;
  struct win* w = NULL;
  for (int i = 0; i < (int)(sizeof(a->win) / sizeof(a->win[0])); i++) {
    if (!a->win[i].used) {
      w = &a->win[i];
      if (i >= a->n_win) {
        a->n_win = i + 1;
      }
      break;
    }
  }
  if (!w) {
    ext_foreign_toplevel_handle_v1_destroy(handle);
    return;
  }
  memset(w, 0, sizeof(*w));
  w->used = 1;
  w->handle = handle;
  w->slot = -1;
  w->cap.fd = -1;
  ext_foreign_toplevel_handle_v1_add_listener(handle, &handle_listener, w);
}

static void tl_finished(void* d, struct ext_foreign_toplevel_list_v1* list) {
  (void)d;
  (void)list;
}

static const struct ext_foreign_toplevel_list_v1_listener list_listener = {
    .toplevel = tl_toplevel,
    .finished = tl_finished,
};

static int is_candidate(struct app* a, struct win* w) {
  if (!a->cfg->launcher && w->title[0] && strcasestr(w->title, "launcher")) {
    return 0;
  }
  if (!a->cfg->n_match && !a->cfg->app_id[0]) {
    return 1;
  }
  if (a->cfg->app_id[0] && w->app_id[0] && strcasestr(w->app_id, a->cfg->app_id)) {
    return 1;
  }
  for (int i = 0; i < a->cfg->n_match; i++) {
    if (w->title[0] && strcasestr(w->title, a->cfg->match[i])) {
      return 1;
    }
  }
  return 0;
}

static int win_order(const void* pa, const void* pb) {
  const struct win* a = *(const struct win* const*)pa;
  const struct win* b = *(const struct win* const*)pb;
  int r = strcmp(a->workspace, b->workspace);
  if (r) {
    return r;
  }
  return strcmp(a->title, b->title);
}

static void assign_slots(struct app* a) {
  struct win* order[64];
  int n = 0;
  for (int i = 0; i < a->n_win; i++) {
    struct win* w = &a->win[i];
    if (!w->used) {
      continue;
    }
    w->candidate = is_candidate(a, w);
    if (w->candidate && n < (int)(sizeof(order) / sizeof(order[0]))) {
      order[n++] = w;
    }
  }
  qsort(order, (size_t)n, sizeof(order[0]), win_order);
  int slots = 0;
  for (int i = 0; i < n; i++) {
    struct win* w = order[i];
    w->slot = slots < MAX_SLOTS ? slots : -1;
    if (w->slot >= 0) {
      slots++;
    } else {
      cap_close(g_app, w);
    }
  }
  for (int i = 0; i < a->n_win; i++) {
    if (!a->win[i].used || a->win[i].candidate) {
      continue;
    }
    a->win[i].slot = -1;
    cap_close(a, &a->win[i]);
  }
  int new_n = slots < MAX_SLOTS ? slots : MAX_SLOTS;
  if (new_n != a->n_slot) {
    int cols = a->cfg->cols > 0 ? a->cfg->cols : pick_cols(a, new_n > 0 ? new_n : 1);
    int rows = (new_n + cols - 1) / (cols > 0 ? cols : 1);
    log_msg(a, "layout: %d Client(s) -> %dx%d", new_n, cols, rows);
  }
  a->n_slot = new_n;
}

static void ipc_send(struct app* a, const char* text) {
  if (a->ipc_fd < 0) {
    return;
  }
  if (write(a->ipc_fd, text, strlen(text)) < 0) {
    log_msg(a, "ipc write failed: %s", strerror(errno));
  }
}

static int ipc_apply_entry(struct app* a, cJSON* e) {
  cJSON* id = cJSON_GetObjectItemCaseSensitive(e, "id");
  if (!cJSON_IsString(id) || !id->valuestring) {
    return 0;
  }
  struct win* w = win_by_id(id->valuestring);
  if (!w) {
    return 0;
  }
  cJSON* t = cJSON_GetObjectItemCaseSensitive(e, "title");
  if (cJSON_IsString(t) && t->valuestring && strcmp(w->title, t->valuestring)) {
    snprintf(w->title, sizeof(w->title), "%s", t->valuestring);
  }
  cJSON* ai = cJSON_GetObjectItemCaseSensitive(e, "app_id");
  if (cJSON_IsString(ai) && ai->valuestring && strcmp(w->app_id, ai->valuestring)) {
    snprintf(w->app_id, sizeof(w->app_id), "%s", ai->valuestring);
  }
  cJSON* act = cJSON_GetObjectItemCaseSensitive(e, "active");
  w->active = cJSON_IsTrue(act);
  cJSON* vis = cJSON_GetObjectItemCaseSensitive(e, "visible");
  w->visible = cJSON_IsTrue(vis);
  cJSON* ws = cJSON_GetObjectItemCaseSensitive(e, "workspace");
  if (cJSON_IsString(ws) && ws->valuestring) {
    snprintf(w->workspace, sizeof(w->workspace), "%s", ws->valuestring);
  }
  cJSON* ww = cJSON_GetObjectItemCaseSensitive(e, "w");
  cJSON* hh = cJSON_GetObjectItemCaseSensitive(e, "h");
  if (cJSON_IsNumber(ww) && cJSON_IsNumber(hh)) {
    w->win_w = (int)ww->valuedouble;
    w->win_h = (int)hh->valuedouble;
  }
  w->has_ipc = 1;
  return 1;
}

static const char* ipc_path(char* buf, size_t cap) {
  const char* path = getenv("UMBRIEL_SOCKET");
  if (path && path[0]) {
    return path;
  }
  const char* rt = getenv("XDG_RUNTIME_DIR");
  const char* disp = getenv("WAYLAND_DISPLAY");
  if (!rt || !disp) {
    return NULL;
  }
  snprintf(buf, cap, "%s/umbriel-%s.sock", rt, disp);
  return buf;
}

static int ipc_open(const char* path, int nonblock, int timeout_ms) {
  int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | (nonblock ? SOCK_NONBLOCK : 0), 0);
  if (fd < 0) {
    return -1;
  }
  struct sockaddr_un addr;
  memset(&addr, 0, sizeof(addr));
  addr.sun_family = AF_UNIX;
  if (strlen(path) >= sizeof(addr.sun_path)) {
    close(fd);
    errno = ENAMETOOLONG;
    return -1;
  }
  snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path);
  if (connect(fd, (struct sockaddr*)&addr, sizeof(addr)) < 0) {
    close(fd);
    return -1;
  }
  if (timeout_ms > 0) {
    struct timeval tv = {timeout_ms / 1000, (timeout_ms % 1000) * 1000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
  }
  return fd;
}

/* umbriel beantwortet pro Verbindung genau ein Kommando; Aktionen darum kurzlebighalten. */
static void ipc_oneshot(struct app* a, const char* json) {
  char p[512];
  const char* path = ipc_path(p, sizeof(p));
  if (!path) {
    return;
  }
  int fd = ipc_open(path, 0, 500);
  if (fd < 0) {
    log_msg(a, "ipc oneshot: %s", strerror(errno));
    return;
  }
  if (write(fd, json, strlen(json)) < 0) {
    log_msg(a, "ipc oneshot write: %s", strerror(errno));
  }
  close(fd);
}

static cJSON* ipc_ask(const char* path, const char* cmd, char* raw, size_t rawcap, int show_raw);

static void ipc_apply_root(struct app* a, cJSON* root) {
  cJSON* arr = NULL;
  cJSON* ev = cJSON_GetObjectItemCaseSensitive(root, "event");
  if (cJSON_IsString(ev) && ev->valuestring && !strcmp(ev->valuestring, "windows")) {
    arr = cJSON_GetObjectItemCaseSensitive(root, "data");
  }
  if (!arr) {
    cJSON* ok = cJSON_GetObjectItemCaseSensitive(root, "ok");
    if (cJSON_IsArray(ok)) {
      arr = ok;
    }
  }
  if (!cJSON_IsArray(arr)) {
    cJSON* err = cJSON_GetObjectItemCaseSensitive(root, "err");
    if (cJSON_IsString(err) && err->valuestring) {
      log_always("meldung von umbriel: %s", err->valuestring);
    }
    return;
  }
  int known = 0, hits = 0;
  cJSON* e = NULL;
  cJSON_ArrayForEach(e, arr) {
    known++;
    if (ipc_apply_entry(a, e)) {
      hits++;
    }
  };
  log_msg(a, "ipc: %d fenster ubernommen (%d neu/gaendert)", known, hits);
  assign_slots(a);
  schedule_draw(a);
}

static void ipc_handle_line(struct app* a, char* line) {
  if (!a->raw_shown && line && line[0]) {
    a->raw_shown = 1;
    log_always("erste IPC-Nachricht: %.240s", line);
  }
  cJSON* root = cJSON_Parse(line);
  if (!root) {
    return;
  }
  ipc_apply_root(a, root);
  cJSON_Delete(root);
}

static void ipc_snapshot(struct app* a) {
  char p[512];
  const char* path = ipc_path(p, sizeof(p));
  if (!path) {
    return;
  }
  char* raw = malloc(1 << 20);
  if (!raw) {
    return;
  }
  cJSON* root = ipc_ask(path, "{\"cmd\":\"windows\"}\n", raw, 1 << 20, 0);
  free(raw);
  if (!root) {
    log_msg(a, "ipc: keine Antwort auf 'windows'");
    return;
  }
  ipc_apply_root(a, root);
  cJSON_Delete(root);
}

static void ipc_drain(struct app* a) {
  for (;;) {
    size_t space = sizeof(a->ipc_rx) - a->ipc_len - 1;
    if (space == 0) {
      a->ipc_len = 0;
      space = sizeof(a->ipc_rx) - 1;
    }
    ssize_t n = read(a->ipc_fd, a->ipc_rx + a->ipc_len, space);
    if (n == 0) {
      log_msg(a, "ipc closed by compositor");
      close(a->ipc_fd);
      a->ipc_fd = -1;
      a->ipc_next_try = (int64_t)now_ms() + 3000;
      return;
    }
    if (n < 0) {
      if (errno == EAGAIN || errno == EWOULDBLOCK) {
        return;
      }
      if (errno == EINTR) {
        continue;
      }
      close(a->ipc_fd);
      a->ipc_fd = -1;
      a->ipc_next_try = (int64_t)now_ms() + 3000;
      return;
    }
    a->ipc_len += (size_t)n;
    a->ipc_rx[a->ipc_len] = '\0';
    for (;;) {
      char* nl = memchr(a->ipc_rx, '\n', a->ipc_len);
      if (!nl) {
        break;
      }
      *nl = '\0';
      ipc_handle_line(a, a->ipc_rx);
      size_t used = (size_t)(nl - a->ipc_rx) + 1;
      memmove(a->ipc_rx, nl + 1, a->ipc_len - used);
      a->ipc_len -= used;
    }
  }
}

static void ipc_connect(struct app* a) {
  if (a->ipc_fd >= 0 || now_ms() < a->ipc_next_try) {
    return;
  }
  a->ipc_next_try = now_ms() + 3000;
  char p[512];
  const char* path = ipc_path(p, sizeof(p));
  if (!path) {
    return;
  }
  int fd = ipc_open(path, 1, 0);
  if (fd < 0) {
    log_always("umbriel-IPC nicht erreichbar (%s): %s", path, strerror(errno));
    return;
  }
  a->ipc_fd = fd;
  a->ipc_len = 0;
  log_always("umbriel-IPC verbunden: %s", path);
  ipc_send(a, "{\"cmd\":\"subscribe\",\"events\":[\"windows\"]}\n");
}

static void ipc_focus(struct app* a, struct win* w) {
  if (!a->cfg->click_focus || !w->id[0]) {
    return;
  }
  char msg[512];
  int n = snprintf(msg, sizeof(msg), "{\"cmd\":\"action\",\"action\":\"window-focus\",\"window\":\"%s\"}\n", w->id);
  if (n > 0) {
    ipc_oneshot(a, msg);
  }
}

/* Seitenverhältnis des ersten bekannten Fensterinhalts. */
static double content_aspect(struct app* a) {
  double f = 1.0 - a->crop;
  for (int i = 0; i < a->n_win; i++) {
    struct win* w = &a->win[i];
    if (w->used && w->slot >= 0) {
      if (w->win_w > 0 && w->win_h > 0) {
        return (double)w->win_w * f / (double)w->win_h;
      }
      if (w->cap.w > 0 && w->cap.h > 0) {
        return (double)w->cap.w * f / (double)w->cap.h;
      }
    }
  }
  return (16.0 / 9.0) * f;
}

/* Spaltenzahl, deren Kacheln am nächsten am Inhalt-Seitenverhältnis liegen. */
static int pick_cols(struct app* a, int n) {
  int area_w = a->width - 2 * a->cfg->margin;
  int area_h = a->height - 2 * a->cfg->margin;
  double ar = content_aspect(a);
  int best = 1;
  double best_score = 1e18;
  for (int cols = 1; cols <= n; cols++) {
    int rows = (n + cols - 1) / cols;
    double tw = (area_w - (double)(cols - 1) * a->cfg->gap) / cols;
    double th = (area_h - (double)(rows - 1) * a->cfg->gap) / rows;
    if (tw <= 1 || th <= 1) {
      continue;
    }
    double tar = tw / th;
    double score = fabs(log(tar / ar));
    if (tar < 0.6) {
      score += log(0.6 / tar);
    } else if (tar > 2.0) {
      score += log(tar / 2.0);
    }
    if (n % cols) {
      score += 0.5;
    }
    if (score < best_score) {
      best_score = score;
      best = cols;
    }
  }
  return best;
}

static void tile_rect(struct app* a, int i, int* x, int* y, int* w, int* h) {
  int cols = a->cfg->cols;
  int n = a->n_slot > 0 ? a->n_slot : 1;
  if (cols <= 0) {
    cols = pick_cols(a, n);
  }
  if (cols < 1) {
    cols = 1;
  }
  if (cols > n) {
    cols = n;
  }
  int rows = (n + cols - 1) / cols;
  int gap = a->cfg->gap;
  int area_w = a->width - 2 * a->cfg->margin;
  int area_h = a->height - 2 * a->cfg->margin;
  int tw = (area_w - (cols - 1) * gap) / cols;
  int th = (area_h - (rows - 1) * gap) / rows;
  int r = i / cols, c = i % cols;
  *x = a->cfg->margin + c * (tw + gap);
  *y = a->cfg->margin + r * (th + gap);
  *w = tw;
  *h = th;
}

static void paint_capture(struct app* a, cairo_t* cr, struct win* w, int dx, int dy, int dw, int dh) {
  struct cap* c = &w->cap;
  if (!c->surface || !c->w || !c->h) {
    return;
  }
  int rot = c->transform == WL_OUTPUT_TRANSFORM_90
      || c->transform == WL_OUTPUT_TRANSFORM_270
      || c->transform == WL_OUTPUT_TRANSFORM_FLIPPED_90
      || c->transform == WL_OUTPUT_TRANSFORM_FLIPPED_270;
  double sw = (double)c->w, sh = (double)c->h;
  double f = 1.0 - a->crop;
  double x0 = 0, y0 = 0, cw = sw, ch = sh;
  if (rot) {
    y0 = sh * (1.0 - f) / 2.0;
    ch = sh * f;
  } else {
    x0 = sw * (1.0 - f) / 2.0;
    cw = sw * f;
  }
  double vsw = rot ? ch : cw, vsh = rot ? cw : ch;
  double s = fmin((double)dw / vsw, (double)dh / vsh);
  double iw = vsw * s, ih = vsh * s;
  double ox = dx + (dw - iw) / 2.0, oy = dy + (dh - ih) / 2.0;
  if (!c->logged_geom) {
    c->logged_geom = 1;
    log_always(
        "kachel %dx%d -> bild %dx%d in (%d,%d), quellpixel %ux%u, transform %u", dw, dh, (int)iw, (int)ih, (int)ox,
        (int)oy, c->w, c->h, c->transform
    );
  }
  /* Matrix insurface-pixel -> zielkoordinaten. cairo_transform(), weil die Matrix eines
     Surface-Musters die umgekehrte Richtung erwartet. */
  cairo_matrix_t m;
  switch (c->transform) {
  case WL_OUTPUT_TRANSFORM_FLIPPED:
    cairo_matrix_init(&m, -s, 0, 0, s, iw, 0);
    break;
  case WL_OUTPUT_TRANSFORM_180:
    cairo_matrix_init(&m, -s, 0, 0, -s, iw, ih);
    break;
  case WL_OUTPUT_TRANSFORM_FLIPPED_180:
    cairo_matrix_init(&m, s, 0, 0, -s, 0, ih);
    break;
  case WL_OUTPUT_TRANSFORM_90:
    cairo_matrix_init(&m, 0, s, -s, 0, iw, 0);
    break;
  case WL_OUTPUT_TRANSFORM_FLIPPED_90:
    cairo_matrix_init(&m, 0, -s, -s, 0, iw, ih);
    break;
  case WL_OUTPUT_TRANSFORM_270:
    cairo_matrix_init(&m, 0, -s, s, 0, 0, ih);
    break;
  case WL_OUTPUT_TRANSFORM_FLIPPED_270:
    cairo_matrix_init(&m, 0, s, s, 0, 0, 0);
    break;
  default:
    cairo_matrix_init(&m, s, 0, 0, s, 0, 0);
    break;
  }
  cairo_save(cr);
  cairo_rectangle(cr, dx, dy, dw, dh);
  cairo_clip(cr);
  cairo_translate(cr, ox, oy);
  cairo_transform(cr, &m);
  cairo_translate(cr, -x0, -y0);
  cairo_set_source_surface(cr, c->surface, 0, 0);
  cairo_pattern_t* pat = cairo_get_source(cr);
  cairo_pattern_set_extend(pat, CAIRO_EXTEND_NONE);
  cairo_pattern_set_filter(pat, CAIRO_FILTER_BILINEAR);
  cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
  cairo_paint(cr);
  cairo_restore(cr);
}

static void label_workspace(char* out, size_t cap, const char* ws) {
  if (!strncasecmp(ws, "ws-", 3)) {
    snprintf(out, cap, "#%s", ws + 3);
  } else {
    snprintf(out, cap, "%s", ws);
  }
}

static void label_title(char* out, size_t cap, const char* title) {
  const char* p = title;
  if (!strncasecmp(p, "EVE - ", 6)) {
    p += 6;
  }
  while (*p == ' ') {
    p++;
  }
  snprintf(out, cap, "%s", p);
}

static void draw(struct app* a) {
  if (!a->configured || !a->toplevel) {
    return;
  }
  int idx = -1;
  for (int i = 0; i < 2; i++) {
    int next = (a->buf_next + i) % 2;
    if (!a->buf[next].busy) {
      idx = next;
      break;
    }
  }
  if (idx < 0) {
    /* Der Compositor hält unsere Puffer: während die Fläche von einem anderen Workspace
       verdeckt ist, kann es lange dauern, bis überhaupt einer zurückkommt. Nicht einfach
       kommentarlos Frames wegwerfen, sonst wirkt die Wand eingefroren. */
    int64_t now = now_ms();
    if (!a->busy_since) {
      a->busy_since = now;
    } else if (now - a->busy_since > 1000) {
      log_always(
          "panel-puffer seit %lld ms nicht freigegeben — freigabe zurückgesetzt", (long long)(now - a->busy_since)
      );
      a->buf[0].busy = 0;
      a->buf[1].busy = 0;
      a->busy_since = 0;
    }
    return;
  }
  a->busy_since = 0;
  a->dirty = 0;
  struct pbuf* pb = &a->buf[idx];
  cairo_t* cr = cairo_create(pb->surface);
  cairo_set_operator(cr, CAIRO_OPERATOR_SOURCE);
  cairo_set_source_rgb(cr, 0.07, 0.075, 0.09);
  cairo_paint(cr);
  cairo_set_operator(cr, CAIRO_OPERATOR_OVER);

  if (a->n_slot == 0) {
    cairo_select_font_face(cr, "sans", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(cr, 18);
    cairo_set_source_rgb(cr, 0.75, 0.78, 0.82);
    cairo_move_to(cr, a->cfg->margin + 10, a->cfg->margin + 28);
    cairo_show_text(cr, "Keine Fenster passen zum Filter.");
    cairo_move_to(cr, a->cfg->margin + 10, a->cfg->margin + 54);
    cairo_show_text(cr, "Terminal: just list   |   just run -- --all");
  }

  for (int i = 0; i < a->n_slot; i++) {
    struct win* w = NULL;
    for (int k = 0; k < a->n_win; k++) {
      if (a->win[k].used && a->win[k].slot == i) {
        w = &a->win[k];
        break;
      }
    }
    if (!w) {
      continue;
    }
    int x, y, tw, th;
    tile_rect(a, i, &x, &y, &tw, &th);
    if (w->cap.has_data) {
      paint_capture(a, cr, w, x, y, tw, th);
    } else {
      cairo_set_source_rgb(cr, 0.11, 0.12, 0.15);
      cairo_rectangle(cr, x, y, tw, th);
      cairo_fill(cr);
      cairo_set_source_rgb(cr, 0.5, 0.52, 0.56);
      cairo_select_font_face(cr, "sans", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
      cairo_set_font_size(cr, 14);
      const char* msg = w->cap.next_try > now_ms() ? "Capture neu versuchen …"
          : w->has_ipc                             ? "warte auf ein Bild vom Compositor"
                                                   : "warte auf umbriel-IPC";
      cairo_text_extents_t ex;
      cairo_text_extents(cr, msg, &ex);
      cairo_move_to(cr, x + (tw - ex.width) / 2 - ex.x_bearing, y + (th - ex.height) / 2 - ex.y_bearing);
      cairo_show_text(cr, msg);
    }

    int active = w->active;
    double lw = active ? 4.0 : 2.0;
    if (active) {
      cairo_set_source_rgb(cr, 0.2, 0.88, 1.0);
    } else if (a->hover == i) {
      cairo_set_source_rgb(cr, 0.85, 0.85, 0.9);
    } else {
      cairo_set_source_rgb(cr, 0.32, 0.34, 0.38);
    }
    cairo_set_line_width(cr, lw);
    cairo_rectangle(cr, x + lw / 2, y + lw / 2, tw - lw, th - lw);
    cairo_stroke(cr);

    char label[512];
    char extra[64];
    char ws[64];
    char title[256];
    extra[0] = '\0';
    if (w->cap.has_data && w->cap.last_frame && now_ms() - w->cap.last_frame > 2500) {
      snprintf(extra, sizeof(extra), "  [kein neues Bild]");
    }
    label_workspace(ws, sizeof(ws), w->workspace);
    label_title(title, sizeof(title), w->title);
    if (ws[0]) {
      snprintf(label, sizeof(label), "%s  %s%s", ws, title, extra);
    } else {
      snprintf(label, sizeof(label), "%s%s", title, extra);
    }

    cairo_select_font_face(cr, "sans", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
    cairo_set_font_size(cr, 15);
    cairo_rectangle(cr, x, y + th - 26, tw, 26);
    cairo_set_source_rgba(cr, 0, 0, 0, 0.55);
    cairo_fill(cr);
    cairo_set_source_rgb(cr, active ? 0.2 : 0.88, active ? 0.88 : 0.9, active ? 1.0 : 0.92);
    cairo_move_to(cr, x + 8, y + th - 8);
    cairo_show_text(cr, label);
  }

  cairo_surface_flush(pb->surface);
  wl_surface_attach(a->surface, pb->buffer, 0, 0);
  wl_surface_damage(a->surface, 0, 0, a->width, a->height);
  wl_surface_commit(a->surface);
  pb->busy = 1;
  a->buf_next = (idx + 1) % 2;
}

static void schedule_draw(struct app* a) { a->dirty = 1; }
static const struct wl_buffer_listener buffer_listener = {
    .release = buf_release,
};

static void panel_resize(struct app* a, int width, int height) {
  if (a->width == width && a->height == height && a->configured) {
    return;
  }
  for (int i = 0; i < 2; i++) {
    if (a->buf[i].surface) {
      cairo_surface_destroy(a->buf[i].surface);
      a->buf[i].surface = NULL;
    }
    if (a->buf[i].buffer) {
      wl_buffer_destroy(a->buf[i].buffer);
      a->buf[i].buffer = NULL;
    }
    a->buf[i].busy = 0;
  }
  if (a->pool) {
    wl_shm_pool_destroy(a->pool);
    a->pool = NULL;
  }
  a->width = width;
  a->height = height;
  if (a->width <= 0 || a->height <= 0) {
    return;
  }
  int stride = a->width * 4;
  int32_t size = stride * a->height * 2;
  int fd = -1;
  void* data = shm_alloc((size_t)size, &fd);
  if (!data) {
    fprintf(stderr, "panel shm failed\n");
    return;
  }
  a->pool = wl_shm_create_pool(a->shm, fd, size);
  for (int i = 0; i < 2; i++) {
    struct pbuf* pb = &a->buf[i];
    pb->buffer =
        wl_shm_pool_create_buffer(a->pool, i * stride * a->height, a->width, a->height, stride, WL_SHM_FORMAT_XRGB8888);
    wl_buffer_add_listener(pb->buffer, &buffer_listener, pb);
    pb->surface = cairo_image_surface_create_for_data(
        (unsigned char*)data + (size_t)i * stride * a->height, CAIRO_FORMAT_RGB24, a->width, a->height, stride
    );
  }
  a->configured = 1;
  a->dirty = 1;
  log_always("Fenster %dx%d", a->width, a->height);
}

static void xdg_surface_configure(void* d, struct xdg_surface* s, uint32_t serial) {
  struct app* a = d;
  xdg_surface_ack_configure(s, serial);
  if (a->want_w > 0 && a->want_h > 0 && (a->want_w != a->width || a->want_h != a->height)) {
    panel_resize(a, a->want_w, a->want_h);
  }
}

static const struct xdg_surface_listener xdg_surface_listener = {
    .configure = xdg_surface_configure,
};

static void xdg_tl_configure(void* d, struct xdg_toplevel* t, int32_t width, int32_t height, struct wl_array* states) {
  struct app* a = d;
  (void)t;
  (void)states;
  if (width > 0) {
    a->want_w = width;
  }
  if (height > 0) {
    a->want_h = height;
  }
}

static void xdg_tl_close(void* d, struct xdg_toplevel* t) {
  struct app* a = d;
  (void)t;
  a->run = 0;
}

static void xdg_tl_wm_capabilities(void* d, struct xdg_toplevel* t, struct wl_array* caps) {
  (void)d;
  (void)t;
  (void)caps;
}

static const struct xdg_toplevel_listener xdg_toplevel_listener = {
    .configure = xdg_tl_configure,
    .close = xdg_tl_close,
    .wm_capabilities = xdg_tl_wm_capabilities,
};

static void ensure_cursor(struct app* a) {
  if (a->cursor_theme || !a->shm) {
    return;
  }
  a->cursor_theme = wl_cursor_theme_load(NULL, 24, a->shm);
  a->cursor_surface = wl_compositor_create_surface(a->compositor);
}

static void apply_cursor(struct app* a, const char* name) {
  if (!a->pointer || !a->cursor_theme) {
    return;
  }
  struct wl_cursor* cursor = wl_cursor_theme_get_cursor(a->cursor_theme, name);
  if (!cursor || cursor->images[0] == NULL) {
    return;
  }
  struct wl_cursor_image* img = cursor->images[0];
  struct wl_buffer* b = wl_cursor_image_get_buffer(img);
  wl_surface_attach(a->cursor_surface, b, 0, 0);
  wl_surface_damage(a->cursor_surface, 0, 0, (int)img->width, (int)img->height);
  wl_surface_commit(a->cursor_surface);
  wl_pointer_set_cursor(a->pointer, a->serial, a->cursor_surface, (int32_t)img->hotspot_x, (int32_t)img->hotspot_y);
}

static void slot_at(struct app* a, double x, double y) {
  int hit = -1;
  for (int i = 0; i < a->n_slot; i++) {
    int tx, ty, tw, th;
    tile_rect(a, i, &tx, &ty, &tw, &th);
    if (x >= tx && x < tx + tw && y >= ty && y < ty + th) {
      int found = 0;
      for (int k = 0; k < a->n_win; k++) {
        if (a->win[k].used && a->win[k].slot == i) {
          found = 1;
        }
      }
      if (found) {
        hit = i;
        break;
      }
    }
  }
  if (hit != a->hover) {
    a->hover = hit;
    a->dirty = 1;
  }
}

static void
ptr_enter(void* d, struct wl_pointer* p, uint32_t serial, struct wl_surface* surface, wl_fixed_t sx, wl_fixed_t sy) {
  struct app* a = d;
  a->serial = serial;
  if (surface != a->surface) {
    return;
  }
  ensure_cursor(a);
  apply_cursor(a, "left_ptr");
  a->ptr_x = wl_fixed_to_double(sx);
  a->ptr_y = wl_fixed_to_double(sy);
  slot_at(a, a->ptr_x, a->ptr_y);
}

static void ptr_leave(void* d, struct wl_pointer* p, uint32_t serial, struct wl_surface* surface) {
  struct app* a = d;
  (void)p;
  a->serial = serial;
  if (surface != a->surface) {
    return;
  }
  if (a->hover != -1) {
    a->hover = -1;
    a->dirty = 1;
  }
}

static void ptr_motion(void* d, struct wl_pointer* p, uint32_t time, wl_fixed_t sx, wl_fixed_t sy) {
  struct app* a = d;
  (void)p;
  (void)time;
  a->ptr_x = wl_fixed_to_double(sx);
  a->ptr_y = wl_fixed_to_double(sy);
  slot_at(a, a->ptr_x, a->ptr_y);
}

static void ptr_button(void* d, struct wl_pointer* p, uint32_t serial, uint32_t time, uint32_t button, uint32_t state) {
  struct app* a = d;
  (void)p;
  (void)time;
  a->serial = serial;
  if (button != BTN_LEFT || state != WL_POINTER_BUTTON_STATE_PRESSED) {
    return;
  }
  if (a->hover < 0) {
    if (a->toplevel && a->seat) {
      xdg_toplevel_move(a->toplevel, a->seat, serial);
    }
    return;
  }
  for (int k = 0; k < a->n_win; k++) {
    if (a->win[k].used && a->win[k].slot == a->hover) {
      log_msg(a, "focus %s", a->win[k].title);
      ipc_focus(a, &a->win[k]);
      break;
    }
  }
}

static void ptr_axis(void* d, struct wl_pointer* p, uint32_t t, uint32_t axis, wl_fixed_t v) {
  struct app* a = d;
  (void)p;
  (void)t;
  if (axis != WL_POINTER_AXIS_VERTICAL_SCROLL || !a->shift_down) {
    return;
  }
  double delta = wl_fixed_to_double(v);
  if (delta == 0) {
    return;
  }
  double step = -delta * 0.05;
  if (step > 0.05) {
    step = 0.05;
  }
  if (step < -0.05) {
    step = -0.05;
  }
  double c = a->crop + step;
  if (c < 0) {
    c = 0;
  }
  if (c > 0.5) {
    c = 0.5;
  }
  if (c != a->crop) {
    a->crop = c;
    a->dirty = 1;
    log_msg(a, "crop global: %.0f%%", c * 100);
  }
}
static void ptr_frame(void* d, struct wl_pointer* p) {
  (void)d;
  (void)p;
}
static void ptr_axis_stop(void* d, struct wl_pointer* p, uint32_t t, uint32_t axis) {
  (void)d;
  (void)p;
  (void)t;
  (void)axis;
}
static void ptr_axis_discrete(void* d, struct wl_pointer* p, uint32_t axis, int32_t v) {
  (void)d;
  (void)p;
  (void)axis;
  (void)v;
}
static void ptr_axis_source(void* d, struct wl_pointer* p, uint32_t src) {
  (void)d;
  (void)p;
  (void)src;
}
static void ptr_axis_value120(void* d, struct wl_pointer* p, uint32_t axis, int32_t v) {
  (void)d;
  (void)p;
  (void)axis;
  (void)v;
}
static void ptr_axis_rel_dir(void* d, struct wl_pointer* p, uint32_t axis, uint32_t dir) {
  (void)d;
  (void)p;
  (void)axis;
  (void)dir;
}
static void ptr_warp(void* d, struct wl_pointer* p, wl_fixed_t x, wl_fixed_t y) {
  (void)p;
  struct app* a = d;
  a->ptr_x = wl_fixed_to_double(x);
  a->ptr_y = wl_fixed_to_double(y);
  slot_at(a, a->ptr_x, a->ptr_y);
}

static const struct wl_pointer_listener pointer_listener = {
    .enter = ptr_enter,
    .leave = ptr_leave,
    .motion = ptr_motion,
    .button = ptr_button,
    .axis = ptr_axis,
    .frame = ptr_frame,
    .axis_source = ptr_axis_source,
    .axis_stop = ptr_axis_stop,
    .axis_discrete = ptr_axis_discrete,
    .axis_value120 = ptr_axis_value120,
    .axis_relative_direction = ptr_axis_rel_dir,
    .warp = ptr_warp,
};

static void handle_tick(struct app* a) {
  uint64_t drops;
  while (read(a->timer_fd, &drops, sizeof(drops)) > 0)
    ;
  ipc_connect(a);
  for (int i = 0; i < a->n_win; i++) {
    if (a->win[i].used) {
      cap_step(a, &a->win[i]);
    }
  }
  if (a->dirty) {
    draw(a);
  }
  if (now_ms() >= a->next_snapshot) {
    a->next_snapshot = now_ms() + (a->n_win > 0 ? 4000 : 1500);
    ipc_snapshot(a);
  }
  if (!a->hint_done && a->configured && a->n_slot == 0 && now_ms() > a->start_ms + 2000) {
    int known = 0;
    for (int i = 0; i < a->n_win; i++) {
      known += a->win[i].used ? 1 : 0;
    }
    a->hint_done = 1;
    log_always("Keine Kacheln: %d Fenster bekannt, aber keins passt zum Filter.", known);
    log_always("'eve-multiwaybox --list' zeigt Titel und app_id; '--all' zeigt jedes Fenster als Kachel.");
  }
}

static void usage(const char* prog) {
  printf(
      "usage: %s [options]\n"
      "  --output NAME      monitor to size the window for (default: first)\n"
      "  --cols N           tiles per row (0 = auto)\n"
      "  --fps N            capture rate per window (default 12)\n"
      "  --gap N            pixels between tiles (default 8)\n"
      "  --margin N         pixels around the grid (default 12)\n"
      "  --match STR        title substring to preview (repeatable, default "
      "'EVE - ')\n"
      "  --app-id STR       app_id substring to preview (default '8500')\n"
      "  --launcher         also show the EVE launcher (hidden by default)\n"
      "  --all              preview every window\n"
      "  --skip-active      skip capturing the window that is currently shown\n"
      "  --size WxH         initial window size (default 960x540)\n"
      "  --no-click-focus   do not focus a client when its tile is clicked\n"
      "                     (shift+scroll crops all tiles symmetrically, up to 50%%)\n"
      "  --list             print the compositor window list and exit\n"
      "  -v, --verbose      debug output\n",
      prog
  );
}

static int parse_cfg(int argc, char** argv, struct cfg* cfg) {
  memset(cfg, 0, sizeof(*cfg));
  cfg->cols = 0;
  cfg->fps = 12;
  cfg->gap = 8;
  cfg->margin = 12;
  cfg->width = 960;
  cfg->height = 540;
  cfg->click_focus = 1;
  snprintf(cfg->match[0], sizeof(cfg->match[0]), "EVE - ");
  cfg->n_match = 1;
  snprintf(cfg->app_id, sizeof(cfg->app_id), "8500");
  for (int i = 1; i < argc; i++) {
    const char* s = argv[i];
    const char* v = i + 1 < argc ? argv[i + 1] : NULL;
    if (!strcmp(s, "-h") || !strcmp(s, "--help")) {
      usage(argv[0]);
      exit(0);
    } else if (!strcmp(s, "--")) {
      continue;
    } else if (!strcmp(s, "--output") && v) {
      snprintf(cfg->output_name, sizeof(cfg->output_name), "%s", v);
      i++;
    } else if (!strcmp(s, "--cols") && v) {
      cfg->cols = atoi(v);
      i++;
    } else if (!strcmp(s, "--fps") && v) {
      cfg->fps = atoi(v);
      i++;
    } else if (!strcmp(s, "--gap") && v) {
      cfg->gap = atoi(v);
      i++;
    } else if (!strcmp(s, "--margin") && v) {
      cfg->margin = atoi(v);
      i++;
    } else if (!strcmp(s, "--match") && v) {
      if (cfg->n_match < MAX_MATCH) {
        snprintf(cfg->match[cfg->n_match++], sizeof(cfg->match[0]), "%s", v);
      }
      i++;
    } else if (!strcmp(s, "--app-id") && v) {
      snprintf(cfg->app_id, sizeof(cfg->app_id), "%s", v);
      i++;
    } else if (!strcmp(s, "--launcher")) {
      cfg->launcher = 1;
    } else if (!strcmp(s, "--all")) {
      cfg->n_match = 0;
      cfg->app_id[0] = '\0';
      cfg->launcher = 1;
    } else if (!strcmp(s, "--skip-active")) {
      cfg->skip_active = 1;
    } else if (!strcmp(s, "--no-click-focus")) {
      cfg->click_focus = 0;
    } else if (!strcmp(s, "--size") && v) {
      if (sscanf(v, "%dx%d", &cfg->width, &cfg->height) != 2 || cfg->width < 1 || cfg->height < 1) {
        fprintf(stderr, "--size erwartet WxH, zum Beispiel --size 1280x720\n");
        return -1;
      }
      i++;
    } else if (!strcmp(s, "--list")) {
      cfg->list_only = 1;
    } else if (!strcmp(s, "-v") || !strcmp(s, "--verbose")) {
      cfg->verbose = 1;
    } else {
      fprintf(stderr, "unknown argument: %s\n", s);
      return -1;
    }
  }
  if (cfg->fps < 1) {
    cfg->fps = 1;
  }
  if (cfg->fps > 60) {
    cfg->fps = 60;
  }
  return 0;
}
static void bind_pointer(struct app* a) { wl_pointer_add_listener(a->pointer, &pointer_listener, a); }

static void buf_release(void* d, struct wl_buffer* b) {
  (void)b;
  struct pbuf* pb = d;
  pb->busy = 0;
}

static const char* json_str(cJSON* o, const char* key, char* buf, size_t len) {
  cJSON* v = cJSON_GetObjectItemCaseSensitive(o, key);
  buf[0] = '\0';
  if (cJSON_IsString(v) && v->valuestring) {
    snprintf(buf, len, "%s", v->valuestring);
  } else if (cJSON_IsNumber(v)) {
    snprintf(buf, len, "%d", (int)v->valuedouble);
  }
  return buf;
}

static void print_json_array(cJSON* root, const char* what) {
  cJSON* arr = cJSON_GetObjectItemCaseSensitive(root, "ok");
  if (!cJSON_IsArray(arr)) {
    char* txt = cJSON_PrintUnformatted(root);
    fprintf(stderr, "%s: unerwartete Antwort: %s\n", what, txt ? txt : "?");
    free(txt);
    return;
  }
  if (!strcmp(what, "outputs")) {
    printf("Monitore (--output NAME):\n");
    cJSON* e = NULL;
    char nb[64], sb[64], wb[32];
    cJSON_ArrayForEach(e, arr) {
      cJSON* size = cJSON_GetObjectItemCaseSensitive(e, "logical_size");
      sb[0] = '\0';
      if (cJSON_IsObject(size)) {
        snprintf(
            sb, sizeof(sb), "%dx%d", (int)cJSON_GetNumberValue(cJSON_GetObjectItemCaseSensitive(size, "width")),
            (int)cJSON_GetNumberValue(cJSON_GetObjectItemCaseSensitive(size, "height"))
        );
      }
      cJSON* ws = cJSON_GetObjectItemCaseSensitive(e, "active_workspace");
      wb[0] = '\0';
      if (cJSON_IsObject(ws)) {
        json_str(ws, "name", wb, sizeof(wb));
      } else if (cJSON_IsString(ws) && ws->valuestring) {
        snprintf(wb, sizeof(wb), "%s", ws->valuestring);
      }
      printf(
          "  %-14s %-11s aktiv_ws=%-4s enabled=%s\n", json_str(e, "name", nb, sizeof(nb)), sb, wb,
          cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(e, "enabled")) ? "ja" : "nein"
      );
    }
    return;
  }
  printf("\nFenster:\n%-8s %-18s %-28s %-10s %-6s %-4s %-4s\n", "id", "app_id", "title", "output", "ws", "vis", "act");
  cJSON* e = NULL;
  char idb[64], ab[128], tb[256], wb[32], ob[64];
  cJSON_ArrayForEach(e, arr) {
    printf(
        "%-8s %-18s %-28s %-10s %-6s %-4s %-4s\n", json_str(e, "id", idb, sizeof(idb)),
        json_str(e, "app_id", ab, sizeof(ab)), json_str(e, "title", tb, sizeof(tb)),
        json_str(e, "output", ob, sizeof(ob)), json_str(e, "workspace", wb, sizeof(wb)),
        cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(e, "visible")) ? "ja" : "nein",
        cJSON_IsTrue(cJSON_GetObjectItemCaseSensitive(e, "active")) ? "ja" : "nein"
    );
  }
}

static cJSON* ipc_ask(const char* path, const char* cmd, char* raw, size_t rawcap, int show_raw) {
  int fd = ipc_open(path, 0, 2000);
  if (fd < 0) {
    fprintf(stderr, "%s: %s\n", path, strerror(errno));
    return NULL;
  }
  if (write(fd, cmd, strlen(cmd)) < 0) {
    fprintf(stderr, "schreiben nach %s: %s\n", path, strerror(errno));
    close(fd);
    return NULL;
  }
  cJSON* root = NULL;
  size_t len = 0;
  raw[0] = '\0';
  while (len + 1 < rawcap) {
    ssize_t n = read(fd, raw + len, rawcap - len - 1);
    if (n <= 0) {
      break;
    }
    len += (size_t)n;
    raw[len] = '\0';
    char* nl = memchr(raw, '\n', len);
    if (!nl) {
      continue;
    }
    size_t line_len = (size_t)(nl - raw);
    char* line = malloc(line_len + 1);
    if (!line) {
      break;
    }
    memcpy(line, raw, line_len);
    line[line_len] = '\0';
    if (show_raw) {
      printf("antwort: %.300s%s\n", line, line_len > 300 ? " …" : "");
    }
    root = cJSON_Parse(line);
    free(line);
    break;
  }
  close(fd);
  return root;
}

static int list_windows(struct cfg* cfg) {
  char p[512];
  const char* path = ipc_path(p, sizeof(p));
  if (!path) {
    fprintf(stderr, "kein XDG_RUNTIME_DIR/WAYLAND_DISPLAY; UMBRIEL_SOCKET setzen\n");
    return 1;
  }
  printf("umbriel-IPC: %s\n", path);
  char* raw = malloc(1 << 20);
  if (!raw) {
    return 1;
  }
  cJSON* root = ipc_ask(path, "{\"cmd\":\"outputs\"}\n", raw, 1 << 20, 0);
  if (root) {
    print_json_array(root, "outputs");
    cJSON_Delete(root);
  }
  root = ipc_ask(path, "{\"cmd\":\"windows\"}\n", raw, 1 << 20, 1);
  if (root) {
    print_json_array(root, "windows");
    cJSON_Delete(root);
  }
  free(raw);
  if (cfg && cfg->n_match > 0) {
    printf(
        "\nVorschau-Kachel = Titel enthält '%s' oder app_id enthält '%s'; Launcher%s eine Kachel\n", cfg->match[0],
        cfg->app_id, cfg->launcher ? " bekommt auch" : " bekommt keine"
    );
  }
  return 0;
}

int main(int argc, char** argv) {
  signal(SIGPIPE, SIG_IGN);
  struct cfg cfg;
  if (parse_cfg(argc, argv, &cfg) < 0) {
    return 1;
  }
  if (cfg.list_only) {
    return list_windows(&cfg);
  }

  struct app* a = calloc(1, sizeof(*a));
  a->cfg = &cfg;
  a->hover = -1;
  a->ipc_fd = -1;
  a->run = 1;
  g_app = a;
  wl_list_init(&a->outputs);

  a->display = wl_display_connect(NULL);
  if (!a->display) {
    fprintf(stderr, "cannot connect to wayland compositor\n");
    return 1;
  }
  struct wl_registry* registry = wl_display_get_registry(a->display);
  wl_registry_add_listener(registry, &registry_listener, a);
  wl_display_roundtrip(a->display);
  wl_display_roundtrip(a->display);

  if (!a->compositor || !a->shm || !a->wm_base) {
    fprintf(stderr, "missing compositor interface (compositor/shm/xdg-shell)\n");
    return 1;
  }
  if (!a->toplevel_cap_manager) {
    fprintf(
        stderr,
        "compositor lacks "
        "ext_foreign_toplevel_image_capture_source_manager_v1\n"
    );
    return 1;
  }
  if (!a->cap_manager) {
    fprintf(stderr, "compositor lacks ext_image_copy_capture_manager_v1\n");
    return 1;
  }

  struct out_info *target = NULL, *out;
  wl_list_for_each(out, &a->outputs, link) {
    if (cfg.output_name[0] && !strcmp(out->name, cfg.output_name)) {
      target = out;
      break;
    }
    if (!target) {
      target = out;
    }
  }
  if (!target) {
    fprintf(stderr, "no outputs found\n");
    return 1;
  }
  if (cfg.output_name[0] && strcmp(target->name, cfg.output_name)) {
    fprintf(stderr, "output '%s' not found, available:", cfg.output_name);
    wl_list_for_each(out, &a->outputs, link) fprintf(stderr, " %s", out->name[0] ? out->name : "(unnamed)");
    fprintf(stderr, "\n");
    return 1;
  }
  a->target = target;
  a->scale = target->scale > 0 ? target->scale : 1;
  log_always("Vorschau-Fenster auf Monitor '%s' (%dx%d)", target->name, target->width, target->height);
  if (cfg.n_match || cfg.app_id[0]) {
    log_always(
        "Filter: Titel enthält '%s'%s, oder app_id enthält '%s'%s", cfg.n_match ? cfg.match[0] : "-",
        cfg.n_match > 1 ? " (u. a.)" : "", cfg.app_id, cfg.launcher ? "" : ", Launcher ohne Kachel"
    );
  } else {
    log_always("Filter: alle Fenster");
  }
  fprintf(stderr, "Monitore:");
  wl_list_for_each(out, &a->outputs, link) {
    fprintf(stderr, " %s(%dx%d)", out->name[0] ? out->name : "(ohne Namen)", out->width, out->height);
  }
  fputc('\n', stderr);
  fflush(stderr);

  a->surface = wl_compositor_create_surface(a->compositor);
  a->xdg_surface = xdg_wm_base_get_xdg_surface(a->wm_base, a->surface);
  xdg_surface_add_listener(a->xdg_surface, &xdg_surface_listener, a);
  a->toplevel = xdg_surface_get_toplevel(a->xdg_surface);
  xdg_toplevel_add_listener(a->toplevel, &xdg_toplevel_listener, a);
  xdg_toplevel_set_app_id(a->toplevel, "eve-multiwaybox");
  xdg_toplevel_set_title(a->toplevel, "EVE Multiwaybox");
  xdg_toplevel_set_min_size(a->toplevel, 320, 180);
  a->want_w = cfg.width;
  a->want_h = cfg.height;
  panel_resize(a, cfg.width, cfg.height);
  wl_surface_commit(a->surface);

  if (!a->toplevel_list) {
    fprintf(stderr, "Compositor bietet keine ext_foreign_toplevel_list_v1\n");
  }

  a->timer_fd = (int)syscall(SYS_timerfd_create, CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
  if (a->timer_fd < 0) {
    a->timer_fd = timerfd_create(CLOCK_MONOTONIC, TFD_NONBLOCK | TFD_CLOEXEC);
  }
  struct itimerspec its;
  long ns = 1000000000L / cfg.fps;
  its.it_interval.tv_sec = ns / 1000000000L;
  its.it_interval.tv_nsec = ns % 1000000000L;
  its.it_value = its.it_interval;
  timerfd_settime(a->timer_fd, 0, &its, NULL);

  ipc_connect(a);
  ipc_snapshot(a);
  a->start_ms = now_ms();
  a->next_snapshot = a->start_ms + 2000;
  int wl_fd = wl_display_get_fd(a->display);

  while (a->run) {
    while (wl_display_prepare_read(a->display) != 0) {
      if (errno == EAGAIN) {
        continue;
      }
      wl_display_dispatch_pending(a->display);
    }
    if (wl_display_flush(a->display) < 0 && errno != EAGAIN) {
      wl_display_cancel_read(a->display);
      fprintf(stderr, "wayland flush failed\n");
      break;
    }
    struct pollfd p[3];
    int n = 0;
    p[n++] = (struct pollfd){wl_fd, POLLIN, 0};
    p[n++] = (struct pollfd){a->timer_fd, POLLIN, 0};
    if (a->ipc_fd >= 0) {
      p[n++] = (struct pollfd){a->ipc_fd, POLLIN, 0};
    }
    if (poll(p, (nfds_t)n, 100) < 0 && errno != EINTR) {
      wl_display_cancel_read(a->display);
      break;
    }
    if (p[0].revents) {
      wl_display_read_events(a->display);
    } else {
      wl_display_cancel_read(a->display);
    }
    if (wl_display_dispatch_pending(a->display) < 0) {
      fprintf(stderr, "wayland connection lost\n");
      break;
    }
    if (p[1].revents) {
      handle_tick(a);
    }
    if (n > 2 && p[2].revents) {
      if (p[2].revents & (POLLHUP | POLLERR)) {
        close(a->ipc_fd);
        a->ipc_fd = -1;
        a->ipc_next_try = now_ms() + 3000;
      } else {
        ipc_drain(a);
      }
    }
  }
  return 0;
}

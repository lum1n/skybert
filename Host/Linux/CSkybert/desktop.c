#include <errno.h>
#include <fcntl.h>
#include <linux/input-event-codes.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <xkbcommon/xkbcommon.h>

#include "data-control.h"
#include "image-capture-source.h"
#include "image-copy-capture.h"
#include "output-power.h"
#include "shared.h"
#include "virtual-keyboard.h"
#include "virtual-pointer.h"
#include "xdg-output.h"

typedef struct output {
    struct output *next;
    sky_desktop *desktop;
    uint32_t global;
    struct wl_output *output;
    struct zxdg_output_v1 *xdg;
    struct zwlr_virtual_pointer_v1 *pointer;
    sky_display info, reported;
    int pixel_width, pixel_height, transform;

    // The pointer on this display.
    struct ext_image_copy_capture_cursor_session_v1 *cursor;
    struct ext_image_copy_capture_session_v1 *cursor_images;
    struct ext_image_copy_capture_frame_v1 *cursor_frame;
    sky_buffer cursor_buffer;
    uint8_t *cursor_last;  // the pixels last reported
    size_t cursor_last_size;
    int cursor_last_x, cursor_last_y;
    int cursor_width, cursor_height, hotspot_x, hotspot_y;
    uint32_t cursor_format;
    bool cursor_format_known, cursor_constraints_known;
} output;

typedef struct offer {
    struct offer *next;
    struct ext_data_control_offer_v1 *offer;
    const char *type;  // the best text type so far
    int rank;
    bool secret;
} offer;

struct sky_desktop {
    sky_events events;
    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_seat *seat;
    struct wl_pointer *seat_pointer;
    struct wl_keyboard *seat_keyboard;
    struct wl_shm *shm;
    struct zxdg_output_manager_v1 *xdg_outputs;
    struct zwlr_virtual_pointer_manager_v1 *pointers;
    struct zwp_virtual_keyboard_manager_v1 *keyboards;
    struct zwlr_output_power_manager_v1 *power;
    struct ext_output_image_capture_source_manager_v1 *sources;
    struct ext_image_copy_capture_manager_v1 *captures;
    struct ext_data_control_manager_v1 *clipboards;
    output *outputs;
    bool open;  // the first round of announcements is over

    struct zwlr_virtual_pointer_v1 *pointer;  // the one that moved last

    // One keyboard has the user's layout. The other gets a new layout for text that one can't type.
    struct zwp_virtual_keyboard_v1 *keyboard, *typist;
    struct xkb_context *xkb;
    struct xkb_keymap *keymap;
    struct xkb_state *state;

    struct ext_data_control_device_v1 *clipboard;
    struct ext_data_control_source_v1 *copied;  // ours, while it is on the clipboard
    offer *offers;
    bool clipboard_seen;  // the first selection was there before us
};

static uint32_t milliseconds(void) { return (uint32_t)(uint64_t)(sky_now() * 1000); }

// MARK: Pointer shape and position

static void cursor_capture(output *o);

static void cursor_frame_transform(void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t t) {}
static void cursor_frame_damage(
    void *d, struct ext_image_copy_capture_frame_v1 *f, int32_t x, int32_t y, int32_t w, int32_t h) {}
static void cursor_frame_time(
    void *d, struct ext_image_copy_capture_frame_v1 *f, uint32_t h, uint32_t l, uint32_t n) {}
static void cursor_frame_ready(void *data, struct ext_image_copy_capture_frame_v1 *f) {
    output *o = data;
    sky_buffer *b = &o->cursor_buffer;
    ext_image_copy_capture_frame_v1_destroy(f);
    o->cursor_frame = NULL;
    bool same = o->cursor_last_size == b->size && o->cursor_last_x == o->hotspot_x && o->cursor_last_y == o->hotspot_y
        && !memcmp(o->cursor_last, b->data, b->size);
    if (!same) {
        free(o->cursor_last);
        o->cursor_last = malloc(b->size);
        o->cursor_last_size = o->cursor_last ? b->size : 0;
        if (o->cursor_last) memcpy(o->cursor_last, b->data, b->size);
        o->cursor_last_x = o->hotspot_x;
        o->cursor_last_y = o->hotspot_y;
        size_t size;
        uint8_t *png = sky_png(b->data, b->stride, b->width, b->height, &size);
        double scale = o->info.scale > 0 ? o->info.scale : 1;
        if (png)
            o->desktop->events.cursor_shape(
                o->desktop->events.context, png, size, b->width / scale, b->height / scale, o->hotspot_x / scale,
                o->hotspot_y / scale);
        free(png);
    }
    cursor_capture(o);
}
static void cursor_frame_failed(void *data, struct ext_image_copy_capture_frame_v1 *f, uint32_t reason) {
    // New constraints, or the pointer entering again, start the next one.
    output *o = data;
    ext_image_copy_capture_frame_v1_destroy(f);
    o->cursor_frame = NULL;
}
static const struct ext_image_copy_capture_frame_v1_listener cursor_frame_listener = {
    cursor_frame_transform, cursor_frame_damage, cursor_frame_time, cursor_frame_ready, cursor_frame_failed,
};

static void cursor_capture(output *o) {
    if (o->cursor_frame || !o->cursor_constraints_known || !o->cursor_format_known) return;
    if (!sky_buffer_make(&o->cursor_buffer, o->desktop->shm, o->cursor_width, o->cursor_height, o->cursor_format)) return;
    o->cursor_frame = ext_image_copy_capture_session_v1_create_frame(o->cursor_images);
    ext_image_copy_capture_frame_v1_add_listener(o->cursor_frame, &cursor_frame_listener, o);
    ext_image_copy_capture_frame_v1_attach_buffer(o->cursor_frame, o->cursor_buffer.buffer);
    ext_image_copy_capture_frame_v1_damage_buffer(o->cursor_frame, 0, 0, o->cursor_width, o->cursor_height);
    ext_image_copy_capture_frame_v1_capture(o->cursor_frame);
}

// They come in any order, and `done` ends each batch.
static void new_cursor_constraints(output *o) {
    if (o->cursor_constraints_known) o->cursor_constraints_known = o->cursor_format_known = false;
}
static void cursor_size(void *data, struct ext_image_copy_capture_session_v1 *s, uint32_t width, uint32_t height) {
    output *o = data;
    new_cursor_constraints(o);
    o->cursor_width = width;
    o->cursor_height = height;
}
static void cursor_shm(void *data, struct ext_image_copy_capture_session_v1 *s, uint32_t format) {
    output *o = data;
    new_cursor_constraints(o);
    if (format != WL_SHM_FORMAT_ARGB8888) return;
    o->cursor_format = format;
    o->cursor_format_known = true;
}
static void cursor_device(void *d, struct ext_image_copy_capture_session_v1 *s, struct wl_array *a) {}
static void cursor_dmabuf(void *d, struct ext_image_copy_capture_session_v1 *s, uint32_t f, struct wl_array *a) {}
static void cursor_done(void *data, struct ext_image_copy_capture_session_v1 *s) {
    ((output *)data)->cursor_constraints_known = true;
    cursor_capture(data);
}
static void cursor_stopped(void *data, struct ext_image_copy_capture_session_v1 *s) {
    ((output *)data)->cursor_constraints_known = false;
}
static const struct ext_image_copy_capture_session_v1_listener cursor_images_listener = {
    cursor_size, cursor_shm, cursor_device, cursor_dmabuf, cursor_done, cursor_stopped,
};

static void cursor_enter(void *data, struct ext_image_copy_capture_cursor_session_v1 *s) { cursor_capture(data); }
static void cursor_leave(void *data, struct ext_image_copy_capture_cursor_session_v1 *s) {}
static void cursor_position(void *data, struct ext_image_copy_capture_cursor_session_v1 *s, int32_t x, int32_t y) {
    output *o = data;
    double scale = o->info.scale > 0 ? o->info.scale : 1;
    o->desktop->events.cursor(o->desktop->events.context, o->info.id, x / scale, y / scale);
}
static void cursor_hotspot(void *data, struct ext_image_copy_capture_cursor_session_v1 *s, int32_t x, int32_t y) {
    output *o = data;
    o->hotspot_x = x;
    o->hotspot_y = y;
}
static const struct ext_image_copy_capture_cursor_session_v1_listener cursor_listener = {
    cursor_enter, cursor_leave, cursor_position, cursor_hotspot,
};

static void watch_cursor(output *o) {
    sky_desktop *d = o->desktop;
    if (o->cursor || !d->captures || !d->sources || !d->seat_pointer || !d->shm) return;
    struct ext_image_capture_source_v1 *source =
        ext_output_image_capture_source_manager_v1_create_source(d->sources, o->output);
    o->cursor = ext_image_copy_capture_manager_v1_create_pointer_cursor_session(d->captures, source, d->seat_pointer);
    ext_image_capture_source_v1_destroy(source);
    ext_image_copy_capture_cursor_session_v1_add_listener(o->cursor, &cursor_listener, o);
    o->cursor_images = ext_image_copy_capture_cursor_session_v1_get_capture_session(o->cursor);
    ext_image_copy_capture_session_v1_add_listener(o->cursor_images, &cursor_images_listener, o);
}

static void unwatch_cursor(output *o) {
    if (o->cursor_frame) ext_image_copy_capture_frame_v1_destroy(o->cursor_frame);
    if (o->cursor_images) ext_image_copy_capture_session_v1_destroy(o->cursor_images);
    if (o->cursor) ext_image_copy_capture_cursor_session_v1_destroy(o->cursor);
    o->cursor_frame = NULL;
    o->cursor_images = NULL;
    o->cursor = NULL;
    o->cursor_format_known = o->cursor_constraints_known = false;
    sky_buffer_free(&o->cursor_buffer);
    free(o->cursor_last);
    o->cursor_last = NULL;
    o->cursor_last_size = 0;
}

// MARK: Displays

static void output_geometry(
    void *data, struct wl_output *w, int32_t x, int32_t y, int32_t mm_w, int32_t mm_h, int32_t subpixel,
    const char *make, const char *model, int32_t transform) {
    ((output *)data)->transform = transform;
}
static void output_mode(void *data, struct wl_output *w, uint32_t flags, int32_t width, int32_t height, int32_t r) {
    output *o = data;
    if (!(flags & WL_OUTPUT_MODE_CURRENT)) return;
    o->pixel_width = width;
    o->pixel_height = height;
}
static void output_scale(void *data, struct wl_output *w, int32_t scale) {}
static void output_name(void *data, struct wl_output *w, const char *name) {
    output *o = data;
    snprintf(o->info.name, sizeof o->info.name, "%s", name);
    uint32_t hash = 2166136261u;  // FNV-1a
    for (const char *c = name; *c; c++) hash = (hash ^ (uint8_t)*c) * 16777619u;
    o->info.id = hash;
}
static void output_description(void *data, struct wl_output *w, const char *description) {}
// Every change to a display ends with this, those of its xdg_output included.
static void output_done(void *data, struct wl_output *w) {
    output *o = data;
    if (o->info.width <= 0 || o->pixel_width <= 0) return;
    o->info.scale = (o->transform & 1 ? o->pixel_height : o->pixel_width) / o->info.width;
    if (!memcmp(&o->info, &o->reported, sizeof o->info)) return;
    o->reported = o->info;
    if (o->desktop->open) o->desktop->events.displays_changed(o->desktop->events.context);
}
static const struct wl_output_listener output_listener = {
    output_geometry, output_mode, output_done, output_scale, output_name, output_description,
};

static void xdg_position(void *data, struct zxdg_output_v1 *x, int32_t left, int32_t top) {
    ((output *)data)->info.x = left;
    ((output *)data)->info.y = top;
}
static void xdg_size(void *data, struct zxdg_output_v1 *x, int32_t width, int32_t height) {
    ((output *)data)->info.width = width;
    ((output *)data)->info.height = height;
}
static void xdg_done(void *data, struct zxdg_output_v1 *x) {}
static void xdg_name(void *data, struct zxdg_output_v1 *x, const char *name) {}
static void xdg_description(void *data, struct zxdg_output_v1 *x, const char *description) {}
static const struct zxdg_output_v1_listener xdg_listener = {
    xdg_position, xdg_size, xdg_done, xdg_name, xdg_description,
};

static void describe_output(output *o) {
    if (o->xdg || !o->desktop->xdg_outputs) return;
    o->xdg = zxdg_output_manager_v1_get_xdg_output(o->desktop->xdg_outputs, o->output);
    zxdg_output_v1_add_listener(o->xdg, &xdg_listener, o);
}

static void free_output(output *o) {
    unwatch_cursor(o);
    if (o->pointer) {
        if (o->desktop->pointer == o->pointer) o->desktop->pointer = NULL;
        zwlr_virtual_pointer_v1_destroy(o->pointer);
    }
    if (o->xdg) zxdg_output_v1_destroy(o->xdg);
    wl_output_destroy(o->output);
    free(o);
}

// Made before it is needed: on a computer without a mouse, apps only start to listen for one now.
static void add_pointer(output *o) {
    o->pointer = zwlr_virtual_pointer_manager_v1_create_virtual_pointer_with_output(
        o->desktop->pointers, o->desktop->seat, o->output);
}

static output *find_output(sky_desktop *d, uint32_t id) {
    for (output *o = d->outputs; o; o = o->next)
        if (o->reported.id == id && o->reported.width > 0) return o;
    return NULL;
}

// MARK: Keyboard

static int keymap_file(const char *text, size_t size) {
    int fd = memfd_create("skybert-keymap", MFD_CLOEXEC);
    if (fd < 0) return -1;
    size_t written = 0;
    while (written < size) {
        ssize_t n = write(fd, text + written, size - written);
        if (n <= 0) {
            close(fd);
            return -1;
        }
        written += n;
    }
    return fd;
}

static void send_keymap(struct zwp_virtual_keyboard_v1 *keyboard, const char *text) {
    int fd = keymap_file(text, strlen(text) + 1);
    if (fd < 0) return;
    zwp_virtual_keyboard_v1_keymap(keyboard, WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1, fd, strlen(text) + 1);
    close(fd);
}

static void use_keymap(sky_desktop *d, struct xkb_keymap *keymap) {
    char *text = xkb_keymap_get_as_string(keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
    char *old = d->keymap ? xkb_keymap_get_as_string(d->keymap, XKB_KEYMAP_FORMAT_TEXT_V1) : NULL;
    // Our own typist's layout comes back from the compositor too, as does our keyboard's.
    bool ours = text && strstr(text, "\"skybert\"");
    if (!text || ours || (old && !strcmp(text, old))) {
        xkb_keymap_unref(keymap);
    } else {
        xkb_state_unref(d->state);
        xkb_keymap_unref(d->keymap);
        d->keymap = keymap;
        d->state = xkb_state_new(keymap);
        if (d->keyboard) send_keymap(d->keyboard, text);
    }
    free(text);
    free(old);
}

static void keyboard_keymap(void *data, struct wl_keyboard *k, uint32_t format, int32_t fd, uint32_t size) {
    sky_desktop *d = data;
    char *text = MAP_FAILED;
    if (format == WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1) text = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (text == MAP_FAILED) return;
    struct xkb_keymap *keymap = xkb_keymap_new_from_buffer(
        d->xkb, text, strnlen(text, size), XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
    munmap(text, size);
    if (keymap) use_keymap(d, keymap);
}
static void keyboard_enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *w, struct wl_array *a) {}
static void keyboard_leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *w) {}
static void keyboard_key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t key, uint32_t state) {}
static void keyboard_modifiers(
    void *d, struct wl_keyboard *k, uint32_t s, uint32_t depressed, uint32_t latched, uint32_t locked, uint32_t g) {}
static void keyboard_repeat(void *d, struct wl_keyboard *k, int32_t rate, int32_t delay) {}
static const struct wl_keyboard_listener keyboard_listener = {
    keyboard_keymap, keyboard_enter, keyboard_leave, keyboard_key, keyboard_modifiers, keyboard_repeat,
};

static void send_modifiers(sky_desktop *d) {
    zwp_virtual_keyboard_v1_modifiers(
        d->keyboard, xkb_state_serialize_mods(d->state, XKB_STATE_MODS_DEPRESSED),
        xkb_state_serialize_mods(d->state, XKB_STATE_MODS_LATCHED),
        xkb_state_serialize_mods(d->state, XKB_STATE_MODS_LOCKED),
        xkb_state_serialize_layout(d->state, XKB_STATE_LAYOUT_EFFECTIVE));
}

void sky_desktop_key(sky_desktop *d, uint32_t key, bool down) {
    zwp_virtual_keyboard_v1_key(
        d->keyboard, milliseconds(), key, down ? WL_KEYBOARD_KEY_STATE_PRESSED : WL_KEYBOARD_KEY_STATE_RELEASED);
    // The compositor leaves working out the modifiers to us.
    if (xkb_state_update_key(d->state, key + 8, down ? XKB_KEY_DOWN : XKB_KEY_UP)) send_modifiers(d);
    wl_display_flush(d->display);
}

static void tap(struct zwp_virtual_keyboard_v1 *keyboard, uint32_t key) {
    zwp_virtual_keyboard_v1_key(keyboard, milliseconds(), key, WL_KEYBOARD_KEY_STATE_PRESSED);
    zwp_virtual_keyboard_v1_key(keyboard, milliseconds(), key, WL_KEYBOARD_KEY_STATE_RELEASED);
}

// How the user's layout types a character, with as few modifiers as it can.
static bool find_stroke(sky_desktop *d, uint32_t character, uint32_t *key, xkb_mod_mask_t *mods) {
    if (character == '\n' || character == '\t') {
        *key = character == '\n' ? KEY_ENTER : KEY_TAB;
        *mods = 0;
        return true;
    }
    xkb_keysym_t wanted = xkb_utf32_to_keysym(character);
    xkb_layout_index_t layout = xkb_state_serialize_layout(d->state, XKB_STATE_LAYOUT_EFFECTIVE);
    int best = 99;
    xkb_keycode_t last = xkb_keymap_max_keycode(d->keymap);
    for (xkb_keycode_t code = xkb_keymap_min_keycode(d->keymap); code <= last && code < 256; code++) {
        if (layout >= xkb_keymap_num_layouts_for_key(d->keymap, code)) continue;
        xkb_level_index_t levels = xkb_keymap_num_levels_for_key(d->keymap, code, layout);
        for (xkb_level_index_t level = 0; level < levels; level++) {
            const xkb_keysym_t *symbols;
            if (xkb_keymap_key_get_syms_by_level(d->keymap, code, layout, level, &symbols) != 1) continue;
            if (symbols[0] != wanted) continue;
            xkb_mod_mask_t masks[16];
            size_t count = xkb_keymap_key_get_mods_for_level(d->keymap, code, layout, level, masks, 16);
            for (size_t i = 0; i < count; i++) {
                int bits = __builtin_popcount(masks[i]);
                if (bits >= best) continue;
                best = bits;
                *key = code - 8;
                *mods = masks[i];
            }
        }
    }
    return best < 99;
}

// Letter, digit and punctuation keys: some apps give the others a meaning whatever they type.
static size_t typist_key(size_t i) {
    static const struct { int first, count; } rows[] = {{KEY_1, 12}, {KEY_Q, 12}, {KEY_A, 12}, {KEY_BACKSLASH, 11}};
    for (size_t row = 0; row < 4; row++) {
        if (i < (size_t)rows[row].count) return rows[row].first + i;
        i -= rows[row].count;
    }
    return 0;
}
#define TYPIST_KEYS 47

static void type_anything(sky_desktop *d, const uint32_t *characters, size_t count) {
    uint32_t distinct[TYPIST_KEYS];
    while (count) {
        size_t used = 0, n = 0;
        for (; n < count; n++) {
            size_t i = 0;
            while (i < used && distinct[i] != characters[n]) i++;
            if (i < used) continue;
            if (used == TYPIST_KEYS) break;
            distinct[used++] = characters[n];
        }
        char *text;
        size_t size;
        FILE *f = open_memstream(&text, &size);
        if (!f) return;
        fprintf(f, "xkb_keymap {\nxkb_keycodes \"skybert\" {\nminimum = 8;\nmaximum = 255;\n");
        for (size_t i = 0; i < used; i++) fprintf(f, "<K%zu> = %zu;\n", i, typist_key(i) + 8);
        fprintf(f, "};\nxkb_types \"skybert\" { include \"complete\" };\n"
                   "xkb_compatibility \"skybert\" { include \"complete\" };\nxkb_symbols \"skybert\" {\n");
        for (size_t i = 0; i < used; i++)
            fprintf(f, "key <K%zu> { [ 0x%x ] };\n", i, xkb_utf32_to_keysym(distinct[i]));
        fprintf(f, "};\n};\n");
        fclose(f);
        // The includes are resolved here: a keymap on the wire has to stand alone.
        struct xkb_keymap *keymap =
            xkb_keymap_new_from_string(d->xkb, text, XKB_KEYMAP_FORMAT_TEXT_V1, XKB_KEYMAP_COMPILE_NO_FLAGS);
        free(text);
        if (!keymap) return;
        text = xkb_keymap_get_as_string(keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
        xkb_keymap_unref(keymap);
        if (!text) return;
        send_keymap(d->typist, text);
        free(text);
        zwp_virtual_keyboard_v1_modifiers(d->typist, 0, 0, 0, 0);
        for (size_t c = 0; c < n; c++) {
            size_t i = 0;
            while (distinct[i] != characters[c]) i++;
            tap(d->typist, typist_key(i));
        }
        characters += n;
        count -= n;
    }
}

void sky_desktop_type(sky_desktop *d, const uint32_t *characters, size_t count) {
    uint32_t key;
    xkb_mod_mask_t mods;
    xkb_layout_index_t layout = xkb_state_serialize_layout(d->state, XKB_STATE_LAYOUT_EFFECTIVE);
    for (size_t i = 0; i < count;) {
        // Control characters would be keys such as Escape and Delete.
        if (characters[i] < 32 && characters[i] != '\n' && characters[i] != '\t') {
            i++;
            continue;
        }
        if (find_stroke(d, characters[i], &key, &mods)) {
            zwp_virtual_keyboard_v1_modifiers(d->keyboard, mods, 0, 0, layout);
            tap(d->keyboard, key);
            i++;
            continue;
        }
        size_t end = i + 1;
        while (end < count && characters[end] >= 32 && !find_stroke(d, characters[end], &key, &mods)) end++;
        type_anything(d, characters + i, end - i);
        i = end;
    }
    send_modifiers(d);
    wl_display_flush(d->display);
}

// MARK: Pointer

void sky_desktop_move(sky_desktop *d, uint32_t display, double x, double y) {
    output *o = find_output(d, display);
    if (!o || !o->pointer) return;
    d->pointer = o->pointer;
    double w = o->reported.width, h = o->reported.height;
    x = x < 0 ? 0 : x > w - 1 ? w - 1 : x;
    y = y < 0 ? 0 : y > h - 1 ? h - 1 : y;
    // In 64ths of a point.
    zwlr_virtual_pointer_v1_motion_absolute(o->pointer, milliseconds(), x * 64, y * 64, w * 64, h * 64);
    zwlr_virtual_pointer_v1_frame(o->pointer);
    wl_display_flush(d->display);
}

void sky_desktop_button(sky_desktop *d, uint32_t button, bool down) {
    if (!d->pointer) return;
    zwlr_virtual_pointer_v1_button(
        d->pointer, milliseconds(), button, down ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED);
    zwlr_virtual_pointer_v1_frame(d->pointer);
    wl_display_flush(d->display);
}

void sky_desktop_scroll(sky_desktop *d, double dx, double dy) {
    if (!d->pointer || (dx == 0 && dy == 0)) return;
    uint32_t now = milliseconds();
    zwlr_virtual_pointer_v1_axis_source(d->pointer, WL_POINTER_AXIS_SOURCE_CONTINUOUS);
    if (dy != 0)
        zwlr_virtual_pointer_v1_axis(d->pointer, now, WL_POINTER_AXIS_VERTICAL_SCROLL, wl_fixed_from_double(dy));
    if (dx != 0)
        zwlr_virtual_pointer_v1_axis(d->pointer, now, WL_POINTER_AXIS_HORIZONTAL_SCROLL, wl_fixed_from_double(dx));
    zwlr_virtual_pointer_v1_frame(d->pointer);
    wl_display_flush(d->display);
}

// MARK: Clipboard

static void offer_type(void *data, struct ext_data_control_offer_v1 *x, const char *type) {
    offer *o = data;
    static const char *const types[] = {"text/plain", "UTF8_STRING", "text/plain;charset=utf-8"};
    for (int i = 0; i < 3; i++) {
        if (strcmp(type, types[i]) || o->rank > i) continue;
        o->type = types[i];
        o->rank = i + 1;
    }
    // Password managers mark what shouldn't be passed on.
    if (!strcmp(type, "x-kde-passwordManagerHint")) o->secret = true;
}
static const struct ext_data_control_offer_v1_listener offer_listener = {offer_type};

static void free_offers(sky_desktop *d) {
    while (d->offers) {
        offer *o = d->offers;
        d->offers = o->next;
        ext_data_control_offer_v1_destroy(o->offer);
        free(o);
    }
}

static void clipboard_offer(void *data, struct ext_data_control_device_v1 *c, struct ext_data_control_offer_v1 *x) {
    sky_desktop *d = data;
    offer *o = calloc(1, sizeof *o);
    o->offer = x;
    o->next = d->offers;
    d->offers = o;
    ext_data_control_offer_v1_add_listener(x, &offer_listener, o);
}
static void clipboard_selection(void *data, struct ext_data_control_device_v1 *c, struct ext_data_control_offer_v1 *x) {
    sky_desktop *d = data;
    bool first = !d->clipboard_seen;
    d->clipboard_seen = true;
    // What was copied before stays here, and what a client sent doesn't go back to it.
    for (offer *o = first || d->copied ? NULL : d->offers; o; o = o->next) {
        if (o->offer != x || !o->type || o->secret) continue;
        int fds[2];
        if (pipe2(fds, O_CLOEXEC) < 0) break;
        ext_data_control_offer_v1_receive(x, o->type, fds[1]);
        close(fds[1]);
        wl_display_flush(d->display);
        d->events.copied(d->events.context, fds[0]);
    }
    free_offers(d);
}
static void clipboard_finished(void *data, struct ext_data_control_device_v1 *c) {
    sky_desktop *d = data;
    ext_data_control_device_v1_destroy(d->clipboard);
    d->clipboard = NULL;
}
static void clipboard_primary(void *data, struct ext_data_control_device_v1 *c, struct ext_data_control_offer_v1 *x) {
    // Selected, not copied.
    sky_desktop *d = data;
    for (offer **o = &d->offers; *o; o = &(*o)->next) {
        if ((*o)->offer != x) continue;
        offer *gone = *o;
        *o = gone->next;
        ext_data_control_offer_v1_destroy(gone->offer);
        free(gone);
        break;
    }
}
static const struct ext_data_control_device_v1_listener clipboard_listener = {
    clipboard_offer, clipboard_selection, clipboard_finished, clipboard_primary,
};

static void source_send(void *data, struct ext_data_control_source_v1 *s, const char *type, int32_t fd) {
    sky_desktop *d = data;
    d->events.pasting(d->events.context, fd);
}
static void source_cancelled(void *data, struct ext_data_control_source_v1 *s) {
    sky_desktop *d = data;
    if (d->copied == s) d->copied = NULL;
    ext_data_control_source_v1_destroy(s);
}
static const struct ext_data_control_source_v1_listener source_listener = {source_send, source_cancelled};

void sky_desktop_copy(sky_desktop *d) {
    if (!d->clipboard) return;
    // The compositor cancels the one this replaces.
    struct ext_data_control_source_v1 *s = ext_data_control_manager_v1_create_data_source(d->clipboards);
    ext_data_control_source_v1_add_listener(s, &source_listener, d);
    ext_data_control_source_v1_offer(s, "text/plain;charset=utf-8");
    ext_data_control_source_v1_offer(s, "text/plain");
    ext_data_control_source_v1_offer(s, "UTF8_STRING");
    d->copied = s;
    ext_data_control_device_v1_set_selection(d->clipboard, s);
    wl_display_flush(d->display);
}

bool sky_desktop_owns_clipboard(sky_desktop *d) { return d->copied != NULL; }

// MARK: Connection

static void seat_capabilities(void *data, struct wl_seat *seat, uint32_t capabilities) {
    sky_desktop *d = data;
    bool pointer = capabilities & WL_SEAT_CAPABILITY_POINTER, keyboard = capabilities & WL_SEAT_CAPABILITY_KEYBOARD;
    if (pointer && !d->seat_pointer) {
        d->seat_pointer = wl_seat_get_pointer(seat);
        for (output *o = d->outputs; o && d->open; o = o->next) watch_cursor(o);
    } else if (!pointer && d->seat_pointer) {
        for (output *o = d->outputs; o; o = o->next) unwatch_cursor(o);
        wl_pointer_destroy(d->seat_pointer);
        d->seat_pointer = NULL;
    }
    if (keyboard && !d->seat_keyboard) {
        d->seat_keyboard = wl_seat_get_keyboard(seat);
        wl_keyboard_add_listener(d->seat_keyboard, &keyboard_listener, d);
    } else if (!keyboard && d->seat_keyboard) {
        wl_keyboard_destroy(d->seat_keyboard);
        d->seat_keyboard = NULL;
    }
}
static void seat_name(void *data, struct wl_seat *seat, const char *name) {}
static const struct wl_seat_listener seat_listener = {seat_capabilities, seat_name};

static void global(void *data, struct wl_registry *r, uint32_t name, const char *interface, uint32_t version) {
    sky_desktop *d = data;
#define BIND(field, type, max)                                                                     \
    if (!strcmp(interface, type##_interface.name)) {                                               \
        if (!d->field) d->field = wl_registry_bind(r, name, &type##_interface, version < max ? version : max); \
        return;                                                                                    \
    }
    BIND(shm, wl_shm, 1)
    BIND(xdg_outputs, zxdg_output_manager_v1, 3)
    BIND(pointers, zwlr_virtual_pointer_manager_v1, 2)
    BIND(keyboards, zwp_virtual_keyboard_manager_v1, 1)
    BIND(power, zwlr_output_power_manager_v1, 1)
    BIND(sources, ext_output_image_capture_source_manager_v1, 1)
    BIND(captures, ext_image_copy_capture_manager_v1, 1)
    BIND(clipboards, ext_data_control_manager_v1, 1)
#undef BIND
    if (!strcmp(interface, wl_seat_interface.name) && !d->seat) {
        d->seat = wl_registry_bind(r, name, &wl_seat_interface, version < 5 ? version : 5);
        wl_seat_add_listener(d->seat, &seat_listener, d);
    } else if (!strcmp(interface, wl_output_interface.name) && version >= 4) {
        output *o = calloc(1, sizeof *o);
        o->desktop = d;
        o->global = name;
        o->output = wl_registry_bind(r, name, &wl_output_interface, 4);
        wl_output_add_listener(o->output, &output_listener, o);
        output **last = &d->outputs;
        while (*last) last = &(*last)->next;
        *last = o;
        if (d->open) {
            describe_output(o);
            add_pointer(o);
            watch_cursor(o);
        }
    }
}
static void global_remove(void *data, struct wl_registry *r, uint32_t name) {
    sky_desktop *d = data;
    for (output **o = &d->outputs; *o; o = &(*o)->next) {
        if ((*o)->global != name) continue;
        output *gone = *o;
        *o = gone->next;
        free_output(gone);
        if (d->open) d->events.displays_changed(d->events.context);
        return;
    }
}
static const struct wl_registry_listener registry_listener = {global, global_remove};

sky_desktop *sky_desktop_open(const char *socket, sky_events events, char *error) {
    sky_desktop *d = calloc(1, sizeof *d);
    d->events = events;
    d->xkb = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
    d->display = wl_display_connect(socket);
    if (!d->display) {
        sky_fail(error, "can't connect to the Wayland session");
        goto failed;
    }
    d->registry = wl_display_get_registry(d->display);
    wl_registry_add_listener(d->registry, &registry_listener, d);
    wl_display_roundtrip(d->display);
    if (!d->seat || !d->shm || !d->xdg_outputs || !d->pointers || !d->keyboards || !d->sources || !d->captures) {
        sky_fail(
            error, "this compositor lacks the protocols for remote control, which Hyprland and Sway 1.11 have");
        goto failed;
    }
    for (output *o = d->outputs; o; o = o->next) describe_output(o);
    // One round for the seat's devices, one for the keyboard's layout.
    wl_display_roundtrip(d->display);
    wl_display_roundtrip(d->display);
    if (!d->keymap) {
        struct xkb_keymap *keymap = xkb_keymap_new_from_names(d->xkb, NULL, XKB_KEYMAP_COMPILE_NO_FLAGS);
        if (keymap) use_keymap(d, keymap);
    }
    if (!d->keymap) {
        sky_fail(error, "can't read the keyboard layout");
        goto failed;
    }
    d->keyboard = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(d->keyboards, d->seat);
    d->typist = zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(d->keyboards, d->seat);
    char *text = xkb_keymap_get_as_string(d->keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
    if (text) send_keymap(d->keyboard, text);
    free(text);
    if (d->clipboards) {
        d->clipboard = ext_data_control_manager_v1_get_data_device(d->clipboards, d->seat);
        ext_data_control_device_v1_add_listener(d->clipboard, &clipboard_listener, d);
    }
    d->open = true;
    for (output *o = d->outputs; o; o = o->next) {
        add_pointer(o);
        watch_cursor(o);
    }
    if (wl_display_roundtrip(d->display) < 0) {
        sky_fail(error, "the compositor refused remote control");
        goto failed;
    }
    return d;
failed:
    sky_desktop_close(d);
    return NULL;
}

void sky_desktop_close(sky_desktop *d) {
    free_offers(d);
    while (d->outputs) {
        output *o = d->outputs;
        d->outputs = o->next;
        free_output(o);
    }
    if (d->keyboard) zwp_virtual_keyboard_v1_destroy(d->keyboard);
    if (d->typist) zwp_virtual_keyboard_v1_destroy(d->typist);
    xkb_state_unref(d->state);
    xkb_keymap_unref(d->keymap);
    xkb_context_unref(d->xkb);
    // Takes everything else bound on this connection with it.
    if (d->registry) wl_registry_destroy(d->registry);
    if (d->display) {
        wl_display_flush(d->display);
        wl_display_disconnect(d->display);
    }
    free(d);
}

int sky_desktop_fd(sky_desktop *d) { return wl_display_get_fd(d->display); }

bool sky_desktop_dispatch(sky_desktop *d) {
    while (wl_display_prepare_read(d->display) != 0)
        if (wl_display_dispatch_pending(d->display) < 0) return false;
    wl_display_flush(d->display);
    struct pollfd fd = {wl_display_get_fd(d->display), POLLIN, 0};
    if (poll(&fd, 1, 0) > 0) {
        if (wl_display_read_events(d->display) < 0) return false;
    } else {
        wl_display_cancel_read(d->display);
    }
    if (wl_display_dispatch_pending(d->display) < 0) return false;
    wl_display_flush(d->display);
    return wl_display_get_error(d->display) == 0;
}

size_t sky_desktop_displays(sky_desktop *d, sky_display *displays, size_t capacity) {
    size_t n = 0;
    for (output *o = d->outputs; o && n < capacity; o = o->next)
        if (o->reported.width > 0) displays[n++] = o->reported;
    return n;
}

void sky_desktop_wake_displays(sky_desktop *d) {
    if (!d->power) return;
    for (output *o = d->outputs; o; o = o->next) {
        struct zwlr_output_power_v1 *power = zwlr_output_power_manager_v1_get_output_power(d->power, o->output);
        zwlr_output_power_v1_set_mode(power, ZWLR_OUTPUT_POWER_V1_MODE_ON);
        zwlr_output_power_v1_destroy(power);
    }
    wl_display_flush(d->display);
}

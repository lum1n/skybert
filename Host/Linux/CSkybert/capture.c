#include <errno.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

#include "image-capture-source.h"
#include "image-copy-capture.h"
#include "shared.h"

// Only outputs seen at the start matter; the session stops when ours goes away.
#define MAX_OUTPUTS 16

typedef struct {
    struct wl_output *output;
    char name[64];
    int refresh;  // mHz
} candidate;

struct sky_capture {
    struct wl_display *display;
    struct wl_registry *registry;
    struct wl_shm *shm;
    struct ext_output_image_capture_source_manager_v1 *sources;
    struct ext_image_copy_capture_manager_v1 *manager;
    candidate outputs[MAX_OUTPUTS];
    size_t output_count;
    struct ext_image_copy_capture_session_v1 *session;
    struct ext_image_copy_capture_frame_v1 *frame;
    int wake;
    double pause;  // between a picture and asking for the next, to stay under the frame rate
    double next_start;

    // What the compositor wants buffers to be.
    int width, height;
    uint32_t format;
    bool format_known, constraints_known, stopped;

    // One is being filled while the other is encoded.
    sky_buffer buffers[2];
    int filling;
    bool ready, failed;
    int failures;
    uint32_t transform;
    double time;
    uint8_t *upright;  // the picture of a rotated display, turned
    size_t upright_size;
};

static void output_geometry(
    void *data, struct wl_output *o, int32_t x, int32_t y, int32_t w, int32_t h, int32_t s, const char *make,
    const char *model, int32_t transform) {}
static void output_mode(void *data, struct wl_output *o, uint32_t flags, int32_t w, int32_t h, int32_t refresh) {
    if (flags & WL_OUTPUT_MODE_CURRENT) ((candidate *)data)->refresh = refresh;
}
static void output_done(void *data, struct wl_output *o) {}
static void output_scale(void *data, struct wl_output *o, int32_t scale) {}
static void output_name(void *data, struct wl_output *o, const char *name) {
    snprintf(((candidate *)data)->name, sizeof ((candidate *)data)->name, "%s", name);
}
static void output_description(void *data, struct wl_output *o, const char *description) {}
static const struct wl_output_listener output_listener = {
    output_geometry, output_mode, output_done, output_scale, output_name, output_description,
};

static void global(void *data, struct wl_registry *r, uint32_t name, const char *interface, uint32_t version) {
    sky_capture *c = data;
    if (!strcmp(interface, wl_shm_interface.name)) {
        c->shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
    } else if (!strcmp(interface, ext_output_image_capture_source_manager_v1_interface.name)) {
        c->sources = wl_registry_bind(r, name, &ext_output_image_capture_source_manager_v1_interface, 1);
    } else if (!strcmp(interface, ext_image_copy_capture_manager_v1_interface.name)) {
        c->manager = wl_registry_bind(r, name, &ext_image_copy_capture_manager_v1_interface, 1);
    } else if (!strcmp(interface, wl_output_interface.name) && version >= 4 && c->output_count < MAX_OUTPUTS) {
        candidate *o = &c->outputs[c->output_count++];
        o->output = wl_registry_bind(r, name, &wl_output_interface, 4);
        wl_output_add_listener(o->output, &output_listener, o);
    }
}
static void global_remove(void *data, struct wl_registry *r, uint32_t name) {}
static const struct wl_registry_listener registry_listener = {global, global_remove};

typedef struct ext_image_copy_capture_session_v1 session;

// They come in any order, and `done` ends each batch.
static void new_constraints(sky_capture *c) {
    if (c->constraints_known) c->constraints_known = c->format_known = false;
}
static void session_size(void *data, session *s, uint32_t width, uint32_t height) {
    sky_capture *c = data;
    new_constraints(c);
    c->width = width;
    c->height = height;
}
static void session_shm(void *data, session *s, uint32_t format) {
    sky_capture *c = data;
    new_constraints(c);
    if (sky_pixel_format(format) < 0) return;
    // The first we can read, but rather one with eight bits per channel, which encoders take as it is.
    bool deep = format == WL_SHM_FORMAT_XRGB2101010 || format == WL_SHM_FORMAT_XBGR2101010;
    if (c->format_known && deep) return;
    c->format = format;
    c->format_known = true;
}
static void session_device(void *data, session *s, struct wl_array *device) {}
static void session_dmabuf(void *data, session *s, uint32_t format, struct wl_array *modifiers) {}
static void session_done(void *data, session *s) { ((sky_capture *)data)->constraints_known = true; }
static void session_stopped(void *data, session *s) { ((sky_capture *)data)->stopped = true; }
static const struct ext_image_copy_capture_session_v1_listener session_listener = {
    session_size, session_shm, session_device, session_dmabuf, session_done, session_stopped,
};

typedef struct ext_image_copy_capture_frame_v1 frame;

static void frame_transform(void *data, frame *f, uint32_t transform) { ((sky_capture *)data)->transform = transform; }
static void frame_damage(void *data, frame *f, int32_t x, int32_t y, int32_t w, int32_t h) {}
static void frame_time(void *data, frame *f, uint32_t high, uint32_t low, uint32_t nanoseconds) {
    ((sky_capture *)data)->time = (double)((uint64_t)high << 32 | low) + nanoseconds / 1e9;
}
static void frame_ready(void *data, frame *f) { ((sky_capture *)data)->ready = true; }
static void frame_failed(void *data, frame *f, uint32_t reason) {
    sky_capture *c = data;
    c->failed = true;
    if (reason == EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED) c->stopped = true;
}
static const struct ext_image_copy_capture_frame_v1_listener frame_listener = {
    frame_transform, frame_damage, frame_time, frame_ready, frame_failed,
};

sky_capture *sky_capture_open(const char *socket, const char *name, int max_fps, char *error) {
    sky_capture *c = calloc(1, sizeof *c);
    c->wake = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    c->display = wl_display_connect(socket);
    if (!c->display) {
        sky_fail(error, "can't connect to the Wayland session");
        goto failed;
    }
    c->registry = wl_display_get_registry(c->display);
    wl_registry_add_listener(c->registry, &registry_listener, c);
    wl_display_roundtrip(c->display);
    wl_display_roundtrip(c->display);
    if (!c->shm || !c->sources || !c->manager) {
        sky_fail(error, "this compositor can't capture the screen (no ext-image-copy-capture)");
        goto failed;
    }
    candidate *output = NULL;
    for (size_t i = 0; i < c->output_count; i++)
        if (!strcmp(c->outputs[i].name, name)) output = &c->outputs[i];
    if (!output) {
        sky_fail(error, "the display %s is gone", name);
        goto failed;
    }
    // Asking right after a picture gets the next refresh, so only the rest needs waiting for.
    double refresh = output->refresh > 0 ? 1000.0 / output->refresh : 1 / 60.0;
    double interval = 1.0 / max_fps - refresh;
    c->pause = interval > refresh / 4 ? interval : 0;

    struct ext_image_capture_source_v1 *source =
        ext_output_image_capture_source_manager_v1_create_source(c->sources, output->output);
    c->session = ext_image_copy_capture_manager_v1_create_session(c->manager, source, 0);  // without the pointer
    ext_image_capture_source_v1_destroy(source);
    ext_image_copy_capture_session_v1_add_listener(c->session, &session_listener, c);
    return c;
failed:
    sky_capture_close(c);
    return NULL;
}

// Rotated displays are captured as the panel lies.
static void turn_upright(sky_capture *c, sky_picture *p) {
    if (c->transform == WL_OUTPUT_TRANSFORM_NORMAL || c->transform > WL_OUTPUT_TRANSFORM_FLIPPED_270) return;
    size_t size = (size_t)p->width * p->height * 4;
    if (size > c->upright_size) {
        free(c->upright);
        c->upright = malloc(size);
        c->upright_size = c->upright ? size : 0;
        if (!c->upright) return;
    }
    int w = p->width, h = p->height, quarter = c->transform & 3;
    bool flipped = c->transform & 4;
    int out_w = quarter & 1 ? h : w, out_h = quarter & 1 ? w : h;
    uint32_t *out = (uint32_t *)c->upright;
    for (int y = 0; y < out_h; y++) {
        for (int x = 0; x < out_w; x++) {
            // Where this pixel of the upright picture lies on the panel.
            int u = flipped ? out_w - 1 - x : x, sx, sy;
            switch (quarter) {
                case 0: sx = u, sy = y; break;
                case 1: sx = y, sy = h - 1 - u; break;
                case 2: sx = w - 1 - u, sy = h - 1 - y; break;
                default: sx = w - 1 - y, sy = u; break;
            }
            out[(size_t)y * out_w + x] = *(const uint32_t *)(p->data + (size_t)sy * p->stride + (size_t)sx * 4);
        }
    }
    p->data = c->upright;
    p->stride = out_w * 4;
    p->width = out_w;
    p->height = out_h;
}

static bool start_frame(sky_capture *c) {
    sky_buffer *b = &c->buffers[c->filling];
    if (!sky_buffer_make(b, c->shm, c->width, c->height, c->format)) return false;
    c->time = 0;
    c->transform = WL_OUTPUT_TRANSFORM_NORMAL;
    c->ready = c->failed = false;
    c->frame = ext_image_copy_capture_session_v1_create_frame(c->session);
    ext_image_copy_capture_frame_v1_add_listener(c->frame, &frame_listener, c);
    ext_image_copy_capture_frame_v1_attach_buffer(c->frame, b->buffer);
    ext_image_copy_capture_frame_v1_damage_buffer(c->frame, 0, 0, b->width, b->height);
    ext_image_copy_capture_frame_v1_capture(c->frame);
    return true;
}

sky_capture_result sky_capture_next(sky_capture *c, sky_picture *picture) {
    while (true) {
        if (c->stopped) return SKY_CAPTURE_FAILED;
        double now = sky_now();
        if (c->frame && (c->ready || c->failed)) {
            ext_image_copy_capture_frame_v1_destroy(c->frame);
            c->frame = NULL;
            if (c->failed) {
                // Usually a mode change; its new constraints come along.
                if (++c->failures > 50) return SKY_CAPTURE_FAILED;
                c->next_start = now + 0.05;
            } else {
                c->failures = 0;
                sky_buffer *b = &c->buffers[c->filling];
                *picture = (sky_picture){
                    b->data, b->stride, b->width, b->height, sky_pixel_format(b->format),
                    // Nothing promises that the compositor reports a useful time.
                    c->time > now - 1 && c->time <= now ? c->time : now,
                };
                turn_upright(c, picture);
                c->filling = !c->filling;
                c->next_start = now + c->pause;
                if (c->pause == 0) {
                    if (!start_frame(c)) return SKY_CAPTURE_FAILED;
                    wl_display_flush(c->display);
                }
                return SKY_CAPTURE_PICTURE;
            }
        }
        if (!c->frame && c->constraints_known) {
            if (!c->format_known) return SKY_CAPTURE_FAILED;
            if (now >= c->next_start && !start_frame(c)) return SKY_CAPTURE_FAILED;
        }

        while (wl_display_prepare_read(c->display) != 0)
            if (wl_display_dispatch_pending(c->display) < 0) return SKY_CAPTURE_FAILED;
        // Dispatching may just have brought what we would wait for.
        if (c->stopped || (c->frame && (c->ready || c->failed)) || (!c->frame && c->constraints_known && now >= c->next_start)) {
            wl_display_cancel_read(c->display);
            continue;
        }
        bool blocked = wl_display_flush(c->display) < 0 && errno == EAGAIN;
        struct pollfd fds[] = {
            {wl_display_get_fd(c->display), POLLIN | (blocked ? POLLOUT : 0), 0}, {c->wake, POLLIN, 0},
        };
        int timeout = -1;
        if (!c->frame && c->constraints_known) timeout = (int)((c->next_start - now) * 1000) + 1;
        int n = poll(fds, 2, timeout);
        if (n > 0 && fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            if (wl_display_read_events(c->display) < 0) return SKY_CAPTURE_FAILED;
        } else {
            wl_display_cancel_read(c->display);
        }
        if (wl_display_dispatch_pending(c->display) < 0) return SKY_CAPTURE_FAILED;
        if (n > 0 && fds[1].revents) {
            uint64_t count;
            (void)!read(c->wake, &count, sizeof count);
            return SKY_CAPTURE_WOKEN;
        }
    }
}

void sky_capture_wake(sky_capture *c) {
    uint64_t one = 1;
    (void)!write(c->wake, &one, sizeof one);
}

void sky_capture_close(sky_capture *c) {
    if (c->frame) ext_image_copy_capture_frame_v1_destroy(c->frame);
    if (c->session) ext_image_copy_capture_session_v1_destroy(c->session);
    for (int i = 0; i < 2; i++) sky_buffer_free(&c->buffers[i]);
    free(c->upright);
    // Takes everything else bound on this connection with it.
    if (c->registry) wl_registry_destroy(c->registry);
    if (c->display) wl_display_disconnect(c->display);
    close(c->wake);
    free(c);
}

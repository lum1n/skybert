#include <stdlib.h>
#include <string.h>

#include "foreign-toplevel-management.h"
#include "shared.h"

// The compositor's view of the windows: apps don't reliably say which of theirs has the keyboard.

#define MAX_TOPLEVELS 128

typedef struct zwlr_foreign_toplevel_handle_v1 handle;

typedef struct {
    handle *handle;
    sky_toplevel info;
    bool closed;
} toplevel;

typedef struct {
    struct zwlr_foreign_toplevel_manager_v1 *manager;
    struct wl_seat *seat;
    toplevel *list[MAX_TOPLEVELS];
    size_t count;
} view;

static void copy(char *to, size_t size, const char *from) { snprintf(to, size, "%s", from); }
static void top_title(void *data, handle *h, const char *title) {
    copy(((toplevel *)data)->info.title, sizeof ((toplevel *)data)->info.title, title);
}
static void top_app(void *data, handle *h, const char *app) {
    copy(((toplevel *)data)->info.app, sizeof ((toplevel *)data)->info.app, app);
}
static void top_enter(void *data, handle *h, struct wl_output *o) {}
static void top_leave(void *data, handle *h, struct wl_output *o) {}
static void top_state(void *data, handle *h, struct wl_array *states) {
    toplevel *t = data;
    uint32_t *state;
    t->info.active = false;
    wl_array_for_each(state, states)
        if (*state == ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_ACTIVATED) t->info.active = true;
}
static void top_done(void *data, handle *h) {}
static void top_closed(void *data, handle *h) { ((toplevel *)data)->closed = true; }
static void top_parent(void *data, handle *h, handle *parent) {}
static const struct zwlr_foreign_toplevel_handle_v1_listener top_listener = {
    top_title, top_app, top_enter, top_leave, top_state, top_done, top_closed, top_parent,
};

static void manager_toplevel(void *data, struct zwlr_foreign_toplevel_manager_v1 *m, handle *h) {
    view *v = data;
    toplevel *t = v->count < MAX_TOPLEVELS ? calloc(1, sizeof *t) : NULL;
    if (!t) return zwlr_foreign_toplevel_handle_v1_destroy(h);
    t->handle = h;
    v->list[v->count++] = t;
    zwlr_foreign_toplevel_handle_v1_add_listener(h, &top_listener, t);
}
static void manager_finished(void *data, struct zwlr_foreign_toplevel_manager_v1 *m) {}
static const struct zwlr_foreign_toplevel_manager_v1_listener manager_listener = {manager_toplevel, manager_finished};

static void global(void *data, struct wl_registry *r, uint32_t name, const char *interface, uint32_t version) {
    view *v = data;
    if (!strcmp(interface, zwlr_foreign_toplevel_manager_v1_interface.name)) {
        v->manager = wl_registry_bind(
            r, name, &zwlr_foreign_toplevel_manager_v1_interface, version < 3 ? version : 3);
        zwlr_foreign_toplevel_manager_v1_add_listener(v->manager, &manager_listener, v);
    } else if (!strcmp(interface, wl_seat_interface.name) && !v->seat) {
        v->seat = wl_registry_bind(r, name, &wl_seat_interface, 1);
    }
}
static void global_remove(void *data, struct wl_registry *r, uint32_t name) {}
static const struct wl_registry_listener registry_listener = {global, global_remove};

// Calls `use` with everything the compositor has said.
static int with_view(const char *socket, int (*use)(view *, void *), void *context) {
    struct wl_display *display = wl_display_connect(socket);
    if (!display) return -1;
    view v = {0};
    struct wl_registry *registry = wl_display_get_registry(display);
    wl_registry_add_listener(registry, &registry_listener, &v);
    // The globals, then the windows, then what they are.
    for (int i = 0; i < 3; i++) wl_display_roundtrip(display);
    int result = v.manager ? use(&v, context) : -1;
    wl_display_roundtrip(display);
    for (size_t i = 0; i < v.count; i++) {
        zwlr_foreign_toplevel_handle_v1_destroy(v.list[i]->handle);
        free(v.list[i]);
    }
    if (v.manager) zwlr_foreign_toplevel_manager_v1_destroy(v.manager);
    if (v.seat) wl_seat_destroy(v.seat);
    wl_registry_destroy(registry);
    wl_display_disconnect(display);
    return result;
}

typedef struct {
    sky_toplevel *out;
    int capacity;
} listing;

static int list(view *v, void *context) {
    listing *l = context;
    int count = 0;
    for (size_t i = 0; i < v->count && count < l->capacity; i++)
        if (!v->list[i]->closed) l->out[count++] = v->list[i]->info;
    return count;
}

int sky_toplevels(const char *socket, sky_toplevel *out, int capacity) {
    return with_view(socket, list, &(listing){out, capacity});
}

static int activate(view *v, void *title) {
    toplevel *found = NULL;
    for (size_t i = 0; i < v->count; i++) {
        if (v->list[i]->closed || strcmp(v->list[i]->info.title, title)) continue;
        // Two with one title: which was meant?
        if (found) return 0;
        found = v->list[i];
    }
    if (!found || !v->seat) return 0;
    zwlr_foreign_toplevel_handle_v1_activate(found->handle, v->seat);
    return 1;
}

bool sky_toplevel_activate(const char *socket, const char *title) {
    return with_view(socket, activate, (void *)title) == 1;
}

#ifndef SKY_SHARED_H
#define SKY_SHARED_H

#include <stdarg.h>
#include <stdio.h>
#include <time.h>
#include <wayland-client.h>

#include "sky.h"

static inline void *sky_fail(char *error, const char *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(error, SKY_ERROR_SIZE, format, arguments);
    va_end(arguments);
    return NULL;
}

static inline double sky_now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

// Shared memory the compositor draws into.
typedef struct {
    struct wl_buffer *buffer;
    uint8_t *data;
    size_t size;
    int stride, width, height;
    uint32_t format;
} sky_buffer;

bool sky_buffer_make(sky_buffer *, struct wl_shm *, int width, int height, uint32_t format);
void sky_buffer_free(sky_buffer *);

// The AVPixelFormat of a wl_shm format; -1 for those we don't read. All have four bytes per pixel.
int sky_pixel_format(uint32_t shm_format);

#endif

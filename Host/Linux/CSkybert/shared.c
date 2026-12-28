#include "shared.h"

#include <libavutil/pixfmt.h>
#include <sys/mman.h>
#include <unistd.h>

const int sky_pixel_format_xrgb = AV_PIX_FMT_BGR0;

bool sky_buffer_make(sky_buffer *b, struct wl_shm *shm, int width, int height, uint32_t format) {
    if (b->buffer && b->width == width && b->height == height && b->format == format) return true;
    sky_buffer_free(b);
    if (width <= 0 || height <= 0 || width > 16384 || height > 16384) return false;
    int stride = width * 4;
    size_t size = (size_t)stride * height;
    int fd = memfd_create("skybert", MFD_CLOEXEC);
    if (fd < 0) return false;
    void *data = MAP_FAILED;
    if (ftruncate(fd, size) == 0) data = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (data == MAP_FAILED) {
        close(fd);
        return false;
    }
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
    b->buffer = wl_shm_pool_create_buffer(pool, 0, width, height, stride, format);
    wl_shm_pool_destroy(pool);
    close(fd);
    b->data = data;
    b->size = size;
    b->stride = stride;
    b->width = width;
    b->height = height;
    b->format = format;
    return true;
}

void sky_buffer_free(sky_buffer *b) {
    if (b->buffer) wl_buffer_destroy(b->buffer);
    if (b->data) munmap(b->data, b->size);
    *b = (sky_buffer){0};
}

int sky_pixel_format(uint32_t format) {
    // wl_shm names little-endian words, libav bytes.
    switch (format) {
        case WL_SHM_FORMAT_XRGB8888:
        case WL_SHM_FORMAT_ARGB8888: return AV_PIX_FMT_BGR0;
        case WL_SHM_FORMAT_XBGR8888:
        case WL_SHM_FORMAT_ABGR8888: return AV_PIX_FMT_RGB0;
        case WL_SHM_FORMAT_XRGB2101010: return AV_PIX_FMT_X2RGB10LE;
        case WL_SHM_FORMAT_XBGR2101010: return AV_PIX_FMT_X2BGR10LE;
        default: return -1;
    }
}

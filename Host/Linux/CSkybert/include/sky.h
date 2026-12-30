// Wayland and libavcodec for the Linux host, behind plain C types that Swift can use.
#ifndef SKY_H
#define SKY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define SKY_ERROR_SIZE 256

// MARK: Desktop: displays, input, the pointer and the clipboard. Use one from one thread at a time.

typedef struct sky_desktop sky_desktop;

typedef struct {
    uint32_t id;  // from the name, so it survives replugging
    char name[64];
    double x, y, width, height;  // in points
    double scale;                // pixels per point
} sky_display;

// Called from sky_desktop_dispatch.
typedef struct {
    void *context;
    void (*displays_changed)(void *context);
    // Points on a display.
    void (*cursor)(void *context, uint32_t display, double x, double y);
    // A PNG, and its size and hotspot in points.
    void (*cursor_shape)(
        void *context, const uint8_t *png, size_t size, double width, double height, double hotspot_x,
        double hotspot_y);
    // Someone copied text; read it from `fd` and close that.
    void (*copied)(void *context, int fd);
    // Someone pastes what sky_desktop_copy offered; write it to `fd` and close that.
    void (*pasting)(void *context, int fd);
} sky_events;

// `error` holds SKY_ERROR_SIZE bytes.
sky_desktop *sky_desktop_open(const char *socket, sky_events events, char *error);
void sky_desktop_close(sky_desktop *);
int sky_desktop_fd(sky_desktop *);
// Handles what has arrived without waiting. False once the compositor is gone.
bool sky_desktop_dispatch(sky_desktop *);
size_t sky_desktop_displays(sky_desktop *, sky_display *displays, size_t capacity);
void sky_desktop_wake_displays(sky_desktop *);

void sky_desktop_move(sky_desktop *, uint32_t display, double x, double y);
// `button` is an evdev code.
void sky_desktop_button(sky_desktop *, uint32_t button, bool down);
// Wayland's directions: positive is down and right.
void sky_desktop_scroll(sky_desktop *, double dx, double dy);
// `key` is an evdev code, typed on the user's own layout.
void sky_desktop_key(sky_desktop *, uint32_t key, bool down);
void sky_desktop_type(sky_desktop *, const uint32_t *characters, size_t count);
// Offers text to paste; `pasting` asks for it.
void sky_desktop_copy(sky_desktop *);
// Whether what sky_desktop_copy offered is still on the clipboard, which it leaves on closing.
bool sky_desktop_owns_clipboard(sky_desktop *);

// MARK: Capture. One thread calls sky_capture_next; any may call sky_capture_wake.

typedef struct sky_capture sky_capture;

typedef struct {
    // Valid until the next call to sky_capture_next.
    const uint8_t *data;
    int stride, width, height;
    int format;   // an AVPixelFormat
    double time;  // seconds on the monotonic clock
} sky_picture;

// The AVPixelFormat of XRGB8888, which most compositors use.
extern const int sky_pixel_format_xrgb;

typedef enum { SKY_CAPTURE_PICTURE, SKY_CAPTURE_WOKEN, SKY_CAPTURE_FAILED } sky_capture_result;

sky_capture *sky_capture_open(const char *socket, const char *display, int max_fps, char *error);
// Waits until the screen has changed or someone calls sky_capture_wake.
sky_capture_result sky_capture_next(sky_capture *, sky_picture *);
void sky_capture_wake(sky_capture *);
void sky_capture_close(sky_capture *);

// MARK: Encoder. Use one from one thread.

typedef struct sky_encoder sky_encoder;

// Tries the encoders for the codec, hardware first, unless SKYBERT_ENCODER names one.
sky_encoder *sky_encoder_open(
    bool hevc, const sky_picture *input, int width, int height, int max_fps, int bitrate, char *error);
const char *sky_encoder_name(const sky_encoder *);
// The picture in Annex B, valid until the next call. False on failure.
bool sky_encoder_encode(
    sky_encoder *, const sky_picture *, bool keyframe, int bitrate, const uint8_t **data, size_t *size,
    bool *is_keyframe);
void sky_encoder_close(sky_encoder *);

// Premultiplied BGRA to PNG. Free the result with free().
uint8_t *sky_png(const uint8_t *bgra, int stride, int width, int height, size_t *size);
// Part of a captured picture as a PNG, scaled to the output size. Free the result with free().
uint8_t *sky_picture_png(
    const sky_picture *, int x, int y, int width, int height, int output_width, int output_height, size_t *size);

// MARK: Windows, as the compositor knows them.

typedef struct {
    char title[1024];
    char app[256];
    bool active;  // has the keyboard
} sky_toplevel;

// How many it put in `out`; -1 if the compositor doesn't tell.
int sky_toplevels(const char *socket, sky_toplevel *out, int capacity);
// Brings the window to the front. False if there isn't exactly one with that title.
bool sky_toplevel_activate(const char *socket, const char *title);

// MARK: Accessibility: apps' contents as they tell screen readers. Use one from one thread.

typedef struct sky_accessibility sky_accessibility;

// Something an app describes. Unused bytes are zero.
typedef struct {
    char bus[64];
    char path[256];
} sky_accessible;

typedef struct {
    char role[64];
    uint64_t states;  // a bit for each AtspiStateType
    char *name;       // may be NULL
    // From sky_accessible_content:
    char *text;  // may be NULL; never a password
    double value;
    bool has_text, has_editable_text, has_value, is_password;
} sky_accessible_info;

// Whether apps are asked to describe themselves. False if that can't be known or changed.
bool sky_accessibility_enabled(bool *enabled);
bool sky_accessibility_enable(bool enabled);

sky_accessibility *sky_accessibility_open(char *error);
void sky_accessibility_close(sky_accessibility *);
// Its children are the apps, and theirs the windows.
void sky_accessibility_root(sky_accessible *);
// How many it put in `children`, or -1.
int sky_accessible_children(sky_accessibility *, const sky_accessible *, sky_accessible *children, int capacity);
// False if it is gone. Free what it points to with sky_accessible_free.
bool sky_accessible_describe(sky_accessibility *, const sky_accessible *, sky_accessible_info *);
// Adds the rest, which takes longer.
void sky_accessible_content(sky_accessibility *, const sky_accessible *, sky_accessible_info *);
void sky_accessible_free(sky_accessible_info *);
bool sky_accessible_press(sky_accessibility *, const sky_accessible *);
bool sky_accessible_focus(sky_accessibility *, const sky_accessible *);
bool sky_accessible_set_text(sky_accessibility *, const sky_accessible *, const char *text);

#endif

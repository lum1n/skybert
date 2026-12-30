// AT-SPI, what Linux apps tell screen readers, over plain D-Bus. The usual library for it ends the
// process when the bus has a problem, which a service can't have.
#include <stdlib.h>
#include <string.h>
#include <systemd/sd-bus.h>

#include "shared.h"

#define ACCESSIBLE "org.a11y.atspi.Accessible"
#define ACTION "org.a11y.atspi.Action"
#define COMPONENT "org.a11y.atspi.Component"
#define EDITABLE "org.a11y.atspi.EditableText"
#define TEXT "org.a11y.atspi.Text"
#define VALUE "org.a11y.atspi.Value"

#define ROLE_PASSWORD_TEXT 40
// An app that takes longer hangs.
#define TIMEOUT_US 1000000
#define MAX_CHARACTERS 4000

struct sky_accessibility {
    sd_bus *bus;
    int silent;  // calls in a row without an answer
};

static int call(
    sky_accessibility *a, const sky_accessible *o, const char *interface, const char *method, sd_bus_message **reply,
    const char *types, ...) {
    sd_bus_message *m = NULL;
    // After a few of those, waiting for the rest would take forever.
    if (a->silent >= 3) return -ETIMEDOUT;
    int r = sd_bus_message_new_method_call(a->bus, &m, o->bus, o->path, interface, method);
    if (r >= 0 && types) {
        va_list values;
        va_start(values, types);
        r = sd_bus_message_appendv(m, types, values);
        va_end(values);
    }
    if (r >= 0) r = sd_bus_call(a->bus, m, TIMEOUT_US, NULL, reply);
    sd_bus_message_unref(m);
    if (r == -ETIMEDOUT) a->silent++;
    else if (r >= 0) a->silent = 0;
    return r;
}

static int property(
    sky_accessibility *a, const sky_accessible *o, const char *interface, const char *name, const char *type,
    void *value, sd_bus_message **reply) {
    int r = call(a, o, "org.freedesktop.DBus.Properties", "Get", reply, "ss", interface, name);
    if (r >= 0) r = sd_bus_message_enter_container(*reply, 'v', type);
    if (r >= 0) r = sd_bus_message_read_basic(*reply, type[0], value);
    return r;
}

static bool status(bool set, bool *enabled) {
    sd_bus *bus = NULL;
    int value = *enabled, r = sd_bus_open_user(&bus);
    if (r >= 0 && set)
        r = sd_bus_set_property(
            bus, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Status", "IsEnabled", NULL, "b", value);
    else if (r >= 0)
        r = sd_bus_get_property_trivial(
            bus, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Status", "IsEnabled", NULL, 'b', &value);
    *enabled = value;
    sd_bus_flush_close_unref(bus);
    return r >= 0;
}

bool sky_accessibility_enabled(bool *enabled) {
    *enabled = false;
    return status(false, enabled);
}
bool sky_accessibility_enable(bool enabled) { return status(true, &enabled); }

sky_accessibility *sky_accessibility_open(char *error) {
    sky_accessibility *a = calloc(1, sizeof *a);
    sd_bus *session = NULL;
    sd_bus_message *reply = NULL;
    const char *address = NULL;
    int r = sd_bus_open_user(&session);
    if (r >= 0)
        r = sd_bus_call_method(
            session, "org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress", NULL, &reply, NULL);
    if (r >= 0) r = sd_bus_message_read(reply, "s", &address);
    if (r >= 0) r = sd_bus_new(&a->bus);
    if (r >= 0) r = sd_bus_set_address(a->bus, address);
    if (r >= 0) r = sd_bus_set_bus_client(a->bus, 1);
    if (r >= 0) r = sd_bus_start(a->bus);
    sd_bus_message_unref(reply);
    sd_bus_flush_close_unref(session);
    if (r >= 0) return a;
    sky_fail(error, "The accessibility service (at-spi2-core) can't be reached: %s", strerror(-r));
    sky_accessibility_close(a);
    return NULL;
}

void sky_accessibility_close(sky_accessibility *a) {
    sd_bus_flush_close_unref(a->bus);
    free(a);
}

void sky_accessibility_root(sky_accessible *o) {
    snprintf(o->bus, sizeof o->bus, "org.a11y.atspi.Registry");
    snprintf(o->path, sizeof o->path, "/org/a11y/atspi/accessible/root");
}

int sky_accessible_children(sky_accessibility *a, const sky_accessible *o, sky_accessible *children, int capacity) {
    sd_bus_message *reply = NULL;
    int count = 0, r = call(a, o, ACCESSIBLE, "GetChildren", &reply, NULL);
    if (r >= 0) r = sd_bus_message_enter_container(reply, 'a', "(so)");
    const char *bus, *path;
    while (r >= 0 && count < capacity && (r = sd_bus_message_read(reply, "(so)", &bus, &path)) > 0) {
        sky_accessible *child = &children[count];
        if (strlen(bus) >= sizeof child->bus || strlen(path) >= sizeof child->path) continue;
        if (!strcmp(path, "/org/a11y/atspi/null")) continue;
        // Compared and hashed as bytes.
        memset(child, 0, sizeof *child);
        strcpy(child->bus, bus);
        strcpy(child->path, path);
        count++;
    }
    sd_bus_message_unref(reply);
    return r < 0 ? -1 : count;
}

static void interfaces(sky_accessibility *a, const sky_accessible *o, sky_accessible_info *info) {
    sd_bus_message *reply = NULL;
    const char *name;
    if (call(a, o, ACCESSIBLE, "GetInterfaces", &reply, NULL) >= 0 && sd_bus_message_enter_container(reply, 'a', "s") >= 0)
        while (sd_bus_message_read(reply, "s", &name) > 0) {
            if (!strcmp(name, TEXT)) info->has_text = true;
            if (!strcmp(name, VALUE)) info->has_value = true;
            if (!strcmp(name, EDITABLE)) info->has_editable_text = true;
        }
    sd_bus_message_unref(reply);
}

bool sky_accessible_describe(sky_accessibility *a, const sky_accessible *o, sky_accessible_info *info) {
    *info = (sky_accessible_info){0};
    sd_bus_message *reply = NULL;
    const char *text = NULL;

    const uint32_t *states;
    size_t size;
    int r = call(a, o, ACCESSIBLE, "GetState", &reply, NULL);
    if (r >= 0) r = sd_bus_message_read_array(reply, 'u', (const void **)&states, &size);
    if (r >= 0 && size >= 8) info->states = states[0] | (uint64_t)states[1] << 32;
    reply = sd_bus_message_unref(reply);
    if (r < 0) return false;

    if ((r = call(a, o, ACCESSIBLE, "GetRoleName", &reply, NULL)) >= 0) r = sd_bus_message_read(reply, "s", &text);
    if (r >= 0) snprintf(info->role, sizeof info->role, "%s", text);
    reply = sd_bus_message_unref(reply);
    if (r < 0) return false;

    if (property(a, o, ACCESSIBLE, "Name", "s", &text, &reply) >= 0) info->name = strdup(text);
    reply = sd_bus_message_unref(reply);
    return true;
}

void sky_accessible_content(sky_accessibility *a, const sky_accessible *o, sky_accessible_info *info) {
    sd_bus_message *reply = NULL;
    const char *text = NULL;
    interfaces(a, o, info);
    if (info->has_text) {
        // Whatever can't say what it is might be a password.
        uint32_t role = ROLE_PASSWORD_TEXT;
        if (call(a, o, ACCESSIBLE, "GetRole", &reply, NULL) < 0 || sd_bus_message_read(reply, "u", &role) < 0)
            role = ROLE_PASSWORD_TEXT;
        reply = sd_bus_message_unref(reply);
        info->is_password = role == ROLE_PASSWORD_TEXT || strstr(info->role, "password");
        if (!info->is_password) {
            // Not all apps take -1 for the end.
            int32_t length = 0;
            if (property(a, o, TEXT, "CharacterCount", "i", &length, &reply) < 0) length = 0;
            reply = sd_bus_message_unref(reply);
            if (length > MAX_CHARACTERS) length = MAX_CHARACTERS;
            if (length > 0 && call(a, o, TEXT, "GetText", &reply, "ii", 0, length) >= 0 &&
                sd_bus_message_read(reply, "s", &text) >= 0)
                info->text = strdup(text);
            reply = sd_bus_message_unref(reply);
        }
    }
    if (info->has_value) {
        info->has_value = property(a, o, VALUE, "CurrentValue", "d", &info->value, &reply) >= 0;
        reply = sd_bus_message_unref(reply);
    }
}

void sky_accessible_free(sky_accessible_info *info) {
    free(info->name);
    free(info->text);
}

static bool confirmed(sd_bus_message *reply, int r) {
    int ok = 0;
    if (r >= 0) r = sd_bus_message_read(reply, "b", &ok);
    sd_bus_message_unref(reply);
    return r >= 0 && ok;
}

bool sky_accessible_press(sky_accessibility *a, const sky_accessible *o) {
    sd_bus_message *reply = NULL;
    const char *name, *description, *binding;
    int chosen = -1;
    if (call(a, o, ACTION, "GetActions", &reply, NULL) >= 0 && sd_bus_message_enter_container(reply, 'a', "(sss)") >= 0)
        for (int i = 0; chosen < 0 && sd_bus_message_read(reply, "(sss)", &name, &description, &binding) > 0; i++)
            // The first is what a click does, unless there is only a menu.
            if (!strcasestr(name, "menu") || !strcasestr(name, "context")) chosen = i;
    reply = sd_bus_message_unref(reply);
    if (chosen < 0) return false;
    int r = call(a, o, ACTION, "DoAction", &reply, "i", chosen);
    return confirmed(reply, r);
}

bool sky_accessible_focus(sky_accessibility *a, const sky_accessible *o) {
    sd_bus_message *reply = NULL;
    int r = call(a, o, COMPONENT, "GrabFocus", &reply, NULL);
    return confirmed(reply, r);
}

bool sky_accessible_set_text(sky_accessibility *a, const sky_accessible *o, const char *text) {
    sd_bus_message *reply = NULL;
    int r = call(a, o, EDITABLE, "SetTextContents", &reply, "s", text);
    return confirmed(reply, r);
}

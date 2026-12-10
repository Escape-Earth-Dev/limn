/* Drives a page through Limn's C interface: fonts, a view, frames (the
 * display list as bytes and patches), input, events, the DOM, bindings and
 * dialogs. Exits with 1 on the first failed check. Run: zig build capi-test */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "limn.h"

static int failures = 0;
#define CHECK(cond, what) do { if (!(cond)) { fprintf(stderr, "FAIL: %s (line %d)\n", what, __LINE__); failures++; } } while (0)

/* Font files from the Windows fonts folder (the WINDOWS profile's names). */
static const uint8_t *load_font(void *user, const char *name, size_t len, size_t *size) {
    (void)user;
    char path[512];
    snprintf(path, sizeof path, "C:/Windows/Fonts/%.*s", (int)len, name);
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *data = malloc((size_t)n);
    if (!data || fread(data, 1, (size_t)n, f) != (size_t)n) { fclose(f); free(data); return NULL; }
    fclose(f);
    *size = (size_t)n;
    return data;
}

static void free_font(void *user, const uint8_t *data, size_t size) {
    (void)user; (void)size;
    free((void *)data);
}

static const char page[] =
    "<!doctype html><style>body{margin:0;font:16px Arial} button{position:absolute;left:10px;top:10px;width:100px;height:30px}"
    " #name{position:absolute;left:10px;top:60px}</style>"
    "<button id=open type=button commandfor=dlg command=show-modal data-action=opened>Open</button>"
    "<p id=name data-text=user.name>nobody</p>"
    "<dialog id=dlg><input id=field data-model=user.email><button id=close type=button commandfor=dlg command=close>Close</button></dialog>";

static LimnPointer mouse(float x, float y, double t) {
    LimnPointer p;
    memset(&p, 0, sizeof p);
    p.id = 1; p.x = x; p.y = y; p.time = t;
    return p;
}

static int has_event(LimnView *v, const char *type, LimnNode target, LimnEvent *found) {
    uint32_t n = limn_event_count(v);
    for (uint32_t i = 0; i < n; i++) {
        LimnEvent e;
        if (limn_event(v, i, &e) != 0) continue;
        LimnStr name = limn_event_type_name(e.type);
        if (name.len == strlen(type) && memcmp(name.ptr, type, name.len) == 0 && (target == 0 || e.target == target)) {
            if (found) *found = e;
            return 1;
        }
    }
    return 0;
}

int main(void) {
    LimnFonts *fonts = limn_fonts_create(LIMN_PROFILE_WINDOWS, load_font, free_font, NULL);
    CHECK(fonts != NULL, "fonts");

    LimnViewOptions opts;
    memset(&opts, 0, sizeof opts);
    opts.width = 800;
    opts.height = 600;
    LimnView *v = limn_view_create(fonts, page, sizeof page - 1, &opts);
    CHECK(v != NULL, "view");
    if (!v) return 1;

    /* The first frame: the whole list. */
    LimnFrame f;
    CHECK(limn_frame(v, &f) == 0, "frame");
    CHECK(f.kind == LIMN_FRAME_LIST && f.full, "first frame is a whole list");
    CHECK(f.size > 28 && memcmp(f.data, "LMDL", 4) == 0, "list header");
    uint32_t count;
    memcpy(&count, f.data + 24, 4);
    CHECK(count > 0, "list has commands");
    printf("first frame: %zu bytes, %u commands\n", f.size, count);

    LimnStr schema = limn_display_list_schema();
    CHECK(schema.len > 100 && schema.ptr[0] == '{', "schema");

    LimnNode open = limn_element_by_id(v, "open", 4);
    LimnNode dlg = limn_element_by_id(v, "dlg", 3);
    LimnNode name = limn_element_by_id(v, "name", 4);
    CHECK(open && dlg && name, "elements by id");
    LimnStr tag = limn_tag_name(v, dlg);
    CHECK(tag.len == 6 && memcmp(tag.ptr, "dialog", 6) == 0, "tag name");

    /* Hit testing and the cursor. */
    uint32_t cursor = 99;
    CHECK(limn_hit_test(v, 50, 25, &cursor) == open, "hit test finds the button");

    /* Hover: a patch or nothing (no full list). */
    LimnPointer p = mouse(50, 25, 1.0);
    limn_pointer_move(v, &p);
    CHECK(limn_frame(v, &f) == 0, "hover frame");
    CHECK(!f.full, "hover is not a full frame");
    limn_events_clear(v);

    /* A click opens the modal dialog (commandfor) and reports the action. */
    limn_pointer_down(v, &p);
    p.time = 1.05;
    limn_pointer_up(v, &p);
    CHECK(limn_frame(v, &f) == 0, "click frame");
    LimnEvent e;
    CHECK(has_event(v, "click", open, NULL), "click event");
    CHECK(has_event(v, "command", dlg, &e) && e.related == open, "command event from the button");
    CHECK(has_event(v, "action", open, &e) && e.value.len == 6 && memcmp(e.value.ptr, "opened", 6) == 0, "action event");
    CHECK(has_event(v, "toggle", dlg, NULL), "toggle event");
    LimnStr attr;
    CHECK(limn_get_attribute(v, dlg, "open", 4, &attr) == 0, "dialog is open");
    LimnNode field = limn_element_by_id(v, "field", 5);
    CHECK(limn_focused(v) == field, "focus moved into the dialog");
    limn_events_clear(v);

    /* Typing into the bound field reports model events. */
    limn_key_down(v, "a", 1, "KeyA", 4, 0, 0);
    limn_text_input(v, "a", 1);
    limn_key_up(v, "a", 1, "KeyA", 4, 0);
    CHECK(limn_frame(v, &f) == 0, "typing frame");
    CHECK(has_event(v, "model", field, &e) && e.data.len == 1 && e.data.ptr[0] == 'a', "model event");
    limn_events_clear(v);

    /* An input method's edits: replacements of the field's own text. */
    LimnTextInputState ts;
    CHECK(limn_text_input_state(v, &ts) == 1 && ts.field == field && ts.value.len == 1 && ts.selection_start == 1, "text input state");
    CHECK(limn_replace_text(v, 0, 1, "teh", 3, 3, 3) == 0, "replace text");
    LimnTextReplacement r = limn_text_replacement("teh", 3, 3, "the", 3);
    CHECK(r.start == 1 && r.end == 3 && r.text.len == 2 && memcmp(r.text.ptr, "he", 2) == 0, "text replacement");
    CHECK(limn_replace_text(v, r.start, r.end, r.text.ptr, r.text.len, 3, 3) == 0, "autocorrect");
    CHECK(limn_text_input_state(v, &ts) == 1 && ts.value.len == 3 && memcmp(ts.value.ptr, "the", 3) == 0 && ts.selection_start == 3, "autocorrected");
    limn_events_clear(v);

    /* Escape closes it; the focus goes back. */
    limn_key_down(v, "Escape", 6, "Escape", 6, 0, 0);
    limn_key_up(v, "Escape", 6, "Escape", 6, 0);
    CHECK(limn_frame(v, &f) == 0, "escape frame");
    CHECK(has_event(v, "cancel", dlg, NULL) && has_event(v, "close", dlg, NULL), "cancel and close");
    CHECK(limn_get_attribute(v, dlg, "open", 4, &attr) == 1, "dialog closed");
    CHECK(limn_focused(v) == open, "focus restored");
    limn_events_clear(v);

    /* Bindings and DOM changes. */
    CHECK(limn_bind_text(v, "user.name", 9, "Ann", 3) == 1, "bind text");
    CHECK(limn_frame(v, &f) == 0, "binding frame");
    LimnNode text = limn_first_child(v, name);
    CHECK(text != 0, "bound text node");
    LimnNode div = limn_create_element(v, "div", 3);
    CHECK(div != 0 && limn_set_attribute(v, div, "id", 2, "added", 5) == 0, "create element");
    CHECK(limn_insert_before(v, limn_parent(v, name), div, 0) == 0, "insert");
    CHECK(limn_frame(v, &f) == 0 && limn_element_by_id(v, "added", 5) == div, "inserted element found");
    CHECK(limn_show_modal(v, name) == LIMN_E_WRONG_KIND, "showModal on a paragraph fails");

    /* A glyph for the renderer. */
    LimnGlyph g;
    int64_t need = limn_glyph(fonts, 0, 'A', NULL, 0, 32, 0, &g, NULL, 0);
    CHECK(need > 0 && g.width > 0 && g.height > 0, "glyph size");
    uint8_t *bm = malloc((size_t)need);
    CHECK(limn_glyph(fonts, 0, 'A', NULL, 0, 32, 0, &g, bm, (size_t)need) == need, "glyph bitmap");
    int ink = 0;
    for (int64_t i = 0; i < need; i++) ink |= bm[i];
    CHECK(ink != 0, "glyph has ink");
    free(bm);

    limn_view_destroy(v);
    limn_fonts_destroy(fonts);
    if (failures) { fprintf(stderr, "%d check(s) failed\n", failures); return 1; }
    printf("C interface: all checks passed\n");
    return 0;
}

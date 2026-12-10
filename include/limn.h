/* Limn: a headless HTML/CSS engine (no JavaScript). The C interface.
 *
 * The application owns the window, the input and the renderer. Each frame:
 * forward input (limn_pointer_*, limn_key_*, limn_text_input, limn_wheel),
 * set the time (limn_view_set_time), call limn_frame(), draw what it returns
 * (the display list as bytes, see docs/renderer.md, `limn schema`), then read
 * the events (limn_event_count/limn_event) and react: change the document
 * (limn_set_attribute, limn_bind_*, ...), run actions, navigate.
 *
 * Strings are UTF-8 with a length (not NUL-terminated). Nodes are numbers
 * (0: none) valid for the view's life. Functions returning int return 0 on
 * success and a negative LIMN_E_* code on failure. Strings Limn returns stay
 * valid until the next call that changes the view (copy them).
 */
#ifndef LIMN_H
#define LIMN_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32) && !defined(LIMN_STATIC)
#define LIMN_API __declspec(dllimport)
#else
#define LIMN_API
#endif

typedef struct LimnFonts LimnFonts;
typedef struct LimnView LimnView;
typedef uint32_t LimnNode;

typedef struct LimnStr {
    const char *ptr;
    size_t len;
} LimnStr;

enum {
    LIMN_OK = 0,
    LIMN_E_FAILED = -1,      /* out of memory, or the operation failed */
    LIMN_E_NO_NODE = -2,     /* no such node, or not an element */
    LIMN_E_WRONG_KIND = -3,  /* e.g. showModal on something not a dialog */
};

/* ---------------------------------------------------------------- Fonts */

/* Font profiles: which fonts generic families and fallback mean. */
enum {
    LIMN_PROFILE_NONE = 0,    /* only the fonts the application adds */
    LIMN_PROFILE_WINDOWS = 1, /* Edge on Windows (Segoe UI, Arial, ...) */
};

/* Reads a font file by name (e.g. "arial.ttf") for the WINDOWS profile;
 * returns NULL when it has none. The data must stay valid until `free`. */
typedef const uint8_t *(*LimnFontLoad)(void *user, const char *name, size_t name_len, size_t *size);
typedef void (*LimnFontFree)(void *user, const uint8_t *data, size_t size);

LIMN_API LimnFonts *limn_fonts_create(int profile, LimnFontLoad load, LimnFontFree free_fn, void *user);
LIMN_API void limn_fonts_destroy(LimnFonts *fonts);
/* Registers font data (copied) under a name, and a family using it. */
LIMN_API int limn_fonts_add(LimnFonts *fonts, const char *family, size_t family_len, const uint8_t *data, size_t size, uint16_t weight, int italic);

typedef struct LimnFontMetrics {
    float ascent, descent, line_gap, x_height, cap_height, underline_position, underline_thickness;
} LimnFontMetrics;
LIMN_API int limn_font_metrics(LimnFonts *fonts, uint32_t font, float size, LimnFontMetrics *out);

typedef struct LimnGlyph {
    int32_t width, height; /* the bitmap's size */
    int32_t x, y;          /* its top-left corner relative to the pen (y down) */
    uint32_t glyph;        /* the glyph index in its face */
    uint32_t face;         /* the face drawn (fallback fonts differ from `font`) */
    uint32_t flags;        /* bit 0: synthetic bold (embolden it) */
} LimnGlyph;

/* The glyph a text command draws for a code point: its 8-bit coverage
 * bitmap at `size` px with a horizontal subpixel offset. With `bitmap` NULL
 * (or too small) only `out` is filled; returns the bitmap's byte size. */
LIMN_API int64_t limn_glyph(LimnFonts *fonts, uint32_t font, uint32_t codepoint, const uint32_t *features, size_t feature_count,
                            float size, float subpixel_x, LimnGlyph *out, uint8_t *bitmap, size_t bitmap_size);

/* ---------------------------------------------------------------- Views */

/* Reads a resource (a style sheet) by URL, resolved against the base URL;
 * NULL: none. The data is copied before the call returns. */
typedef const uint8_t *(*LimnResourceLoad)(void *user, const char *url, size_t url_len, size_t *size);
/* The natural size of an image (CSS px); returns 0 when it has one. */
typedef int (*LimnImageSize)(void *user, const char *url, size_t url_len, float *width, float *height);

typedef struct LimnViewOptions {
    float width, height;          /* the viewport, CSS px */
    float device_pixel_ratio;     /* 0: 1 */
    const char *base_url;         /* for relative URLs (may be NULL) */
    size_t base_url_len;
    LimnResourceLoad load;        /* may be NULL */
    LimnImageSize image_size;     /* may be NULL: images have no size */
    void *user;                   /* passed to the callbacks */
    int prefers_dark;
} LimnViewOptions;

LIMN_API LimnView *limn_view_create(LimnFonts *fonts, const char *html, size_t html_len, const LimnViewOptions *options);
LIMN_API void limn_view_destroy(LimnView *view);
LIMN_API int limn_view_resize(LimnView *view, float width, float height);
LIMN_API void limn_view_set_time(LimnView *view, double seconds);
/* Whether animations or transitions are running (frames keep changing). */
LIMN_API int limn_view_animating(LimnView *view);

/* ---------------------------------------------------------------- Input */

enum { LIMN_POINTER_MOUSE = 0, LIMN_POINTER_PEN = 1, LIMN_POINTER_TOUCH = 2 };
enum { LIMN_BUTTON_LEFT = 0, LIMN_BUTTON_MIDDLE = 1, LIMN_BUTTON_RIGHT = 2, LIMN_BUTTON_BACK = 3, LIMN_BUTTON_FORWARD = 4 };
enum { LIMN_MOD_SHIFT = 1, LIMN_MOD_CTRL = 2, LIMN_MOD_ALT = 4, LIMN_MOD_META = 8 };

typedef struct LimnPointer {
    uint32_t id;           /* 1 for the mouse; touches: any id per finger */
    uint8_t pointer_type;  /* LIMN_POINTER_* */
    uint8_t button;        /* LIMN_BUTTON_* (down/up) */
    uint8_t mods;          /* LIMN_MOD_* */
    uint8_t click_count;   /* 0: Limn counts clicks itself */
    float x, y;            /* viewport CSS px */
    double time;           /* seconds */
} LimnPointer;

LIMN_API int limn_pointer_down(LimnView *view, const LimnPointer *p);
LIMN_API int limn_pointer_move(LimnView *view, const LimnPointer *p);
LIMN_API int limn_pointer_up(LimnView *view, const LimnPointer *p);
LIMN_API int limn_pointer_leave(LimnView *view);
/* Keys by their DOM names: key ("a", "Enter", "ArrowLeft") and code
 * ("KeyA", "Enter"). Text typed comes separately (limn_text_input). */
LIMN_API int limn_key_down(LimnView *view, const char *key, size_t key_len, const char *code, size_t code_len, uint8_t mods, int repeat);
LIMN_API int limn_key_up(LimnView *view, const char *key, size_t key_len, const char *code, size_t code_len, uint8_t mods);
LIMN_API int limn_text_input(LimnView *view, const char *text, size_t len);
/* The answer to a clipboard_read event. */
LIMN_API int limn_paste(LimnView *view, const char *text, size_t len);

/* Text input methods (on-screen keyboards, autocorrect, IMEs): see "Text
 * input" in docs/interaction.md. They edit the text a field has, so give
 * them the field's own state and send their edits as replacements, never
 * as Backspace keys and text worked out from a copy kept elsewhere.
 *
 * limn_replace_text: bytes [start, end) of the focused field's value
 * become `text`, then the selection is [selection_start, selection_end)
 * of the result (byte offsets). */
LIMN_API int limn_replace_text(LimnView *view, uint32_t start, uint32_t end, const char *text, size_t len, uint32_t selection_start, uint32_t selection_end);

/* The focused text field as the input method should have it: after each
 * frame, tell the input method again when this differs from what it last
 * had (Limn's own edits, keys, clicks, limn_set_value and focus moves
 * change it). Returns 1, or 0 when no text field has the focus. `value`
 * lasts until the field changes. */
typedef struct LimnTextInputState {
    LimnNode field;
    LimnStr value;
    uint32_t selection_start, selection_end; /* byte offsets */
} LimnTextInputState;
LIMN_API int limn_text_input_state(LimnView *view, LimnTextInputState *out);

/* The replacement that turns `old` into `new_text`, for platforms that
 * report the whole text after an edit (Android's InputConnection): pass it
 * to limn_replace_text with the new selection. `caret`: the caret in
 * `old`. `text` points into `new_text`. */
typedef struct LimnTextReplacement {
    uint32_t start, end;
    LimnStr text;
} LimnTextReplacement;
LIMN_API LimnTextReplacement limn_text_replacement(const char *old, size_t old_len, uint32_t caret, const char *new_text, size_t new_len);
/* mode: 0 pixels, 1 lines, 2 pages. */
LIMN_API int limn_wheel(LimnView *view, float x, float y, float dx, float dy, uint8_t mode, uint8_t mods);

/* ---------------------------------------------------------------- Frames */

enum {
    LIMN_FRAME_UNCHANGED = 0, /* nothing to draw again */
    LIMN_FRAME_LIST = 1,      /* data: the whole list ("LMDL") */
    LIMN_FRAME_PATCH = 2,     /* data: parts of the previous list replaced ("LMDP") */
};

typedef struct LimnFrame {
    int kind;                 /* LIMN_FRAME_* */
    int full;                 /* everything must be drawn again */
    uint32_t damage_count;    /* when not full: areas to draw again */
    const float *damage;      /* x, y, w, h per area (document CSS px) */
    const uint8_t *data;      /* the list or the patch */
    size_t size;
} LimnFrame;

/* Brings styles, layout and the display list up to date. */
LIMN_API int limn_frame(LimnView *view, LimnFrame *out);
/* The whole current list ("LMDL"). */
LIMN_API int limn_display_list(LimnView *view, const uint8_t **data, size_t *size);
/* The JSON schema of the list's encoding. */
LIMN_API LimnStr limn_display_list_schema(void);

/* ---------------------------------------------------------------- Events */

typedef struct LimnEvent {
    uint32_t type;            /* see limn_event_type_name */
    LimnNode target;
    LimnNode related;         /* relatedTarget; command: the button */
    uint32_t pointer_id;
    uint8_t pointer_type;
    int8_t button;
    uint8_t buttons;
    uint8_t mods;
    float x, y;
    uint32_t detail;          /* click count */
    float delta_x, delta_y;   /* wheel */
    uint32_t input_type;      /* see limn_input_type_name */
    uint8_t repeat;
    uint8_t prevented;
    uint8_t has_data;
    uint8_t reserved;
    LimnStr key, code;        /* keyboard events */
    LimnStr data;             /* input events; model: the new value */
    LimnStr value;            /* action: data-action; navigate: href; toggle: new state; command; model: the key */
} LimnEvent;

LIMN_API uint32_t limn_event_count(LimnView *view);
LIMN_API int limn_event(LimnView *view, uint32_t index, LimnEvent *out);
LIMN_API void limn_events_clear(LimnView *view);
/* "click", "keydown", "action", "navigate", "model", ... (empty: unknown). */
LIMN_API LimnStr limn_event_type_name(uint32_t type);
LIMN_API LimnStr limn_input_type_name(uint32_t input_type);

/* ---------------------------------------------------------------- Document */

LIMN_API LimnNode limn_document_element(LimnView *view);
LIMN_API LimnNode limn_element_by_id(LimnView *view, const char *id, size_t len);
LIMN_API LimnNode limn_parent(LimnView *view, LimnNode node);
LIMN_API LimnNode limn_first_child(LimnView *view, LimnNode node);
LIMN_API LimnNode limn_next_sibling(LimnView *view, LimnNode node);
/* The element's tag name (lower case), or empty for other nodes. */
LIMN_API LimnStr limn_tag_name(LimnView *view, LimnNode node);
LIMN_API int limn_get_attribute(LimnView *view, LimnNode node, const char *name, size_t name_len, LimnStr *out); /* 1: absent */
LIMN_API int limn_set_attribute(LimnView *view, LimnNode node, const char *name, size_t name_len, const char *value, size_t value_len);
LIMN_API int limn_remove_attribute(LimnView *view, LimnNode node, const char *name, size_t name_len);
LIMN_API int limn_set_text_content(LimnView *view, LimnNode node, const char *text, size_t len);
LIMN_API LimnNode limn_create_element(LimnView *view, const char *tag, size_t len);
LIMN_API LimnNode limn_create_text(LimnView *view, const char *text, size_t len);
/* Inserts `child` into `parent` before `ref` (0: at the end). */
LIMN_API int limn_insert_before(LimnView *view, LimnNode parent, LimnNode child, LimnNode ref);
LIMN_API int limn_remove(LimnView *view, LimnNode node);

/* Form controls. */
LIMN_API int limn_get_value(LimnView *view, LimnNode node, LimnStr *out);
LIMN_API int limn_set_value(LimnView *view, LimnNode node, const char *value, size_t len);
LIMN_API int limn_set_checked(LimnView *view, LimnNode node, int checked);
LIMN_API int limn_is_checked(LimnView *view, LimnNode node);
/* Selects an option of a <select> (the answer to a picker event; no events). */
LIMN_API int limn_select_option(LimnView *view, LimnNode select, LimnNode option);

/* Focus and activation. */
LIMN_API LimnNode limn_focused(LimnView *view);
LIMN_API int limn_focus(LimnView *view, LimnNode node); /* 0: the document */
LIMN_API int limn_click(LimnView *view, LimnNode node);

/* Data binding (data-text, data-model, data-visible, data-enabled,
 * data-class): every element bound to `key` follows. Returns how many
 * bindings use the key. */
LIMN_API int limn_bind_text(LimnView *view, const char *key, size_t key_len, const char *value, size_t value_len);
LIMN_API int limn_bind_bool(LimnView *view, const char *key, size_t key_len, int value);
LIMN_API int limn_bind_number(LimnView *view, const char *key, size_t key_len, double value);

/* Dialogs and popovers. */
LIMN_API int limn_show_modal(LimnView *view, LimnNode dialog);
LIMN_API int limn_show_dialog(LimnView *view, LimnNode dialog);
LIMN_API int limn_close_dialog(LimnView *view, LimnNode dialog, const char *return_value, size_t len);
LIMN_API int limn_show_popover(LimnView *view, LimnNode popover);
LIMN_API int limn_hide_popover(LimnView *view, LimnNode popover);
LIMN_API int limn_toggle_popover(LimnView *view, LimnNode popover);

/* Scrolling (node 0: the viewport). */
LIMN_API int limn_scroll_to(LimnView *view, LimnNode node, float x, float y);
LIMN_API int limn_scroll_offset(LimnView *view, LimnNode node, float *x, float *y);

/* The element at a viewport point (0: none) and the cursor to show there
 * (CSS cursor keyword index; see limn_cursor_name). */
LIMN_API LimnNode limn_hit_test(LimnView *view, float x, float y, uint32_t *cursor);
LIMN_API LimnStr limn_cursor_name(uint32_t cursor);

#ifdef __cplusplus
}
#endif
#endif

// stb_truetype's working memory goes through limn_text (text/root.zig:
// glyph_scratch), so a renderer can give each of its threads an allocator.
#include <stddef.h>
void *limn_stbtt_malloc(size_t size);
void limn_stbtt_free(void *ptr);
#define STBTT_malloc(x, u) ((void)(u), limn_stbtt_malloc(x))
#define STBTT_free(x, u) ((void)(u), limn_stbtt_free(x))
#define STB_TRUETYPE_IMPLEMENTATION
#include "stb_truetype.h"

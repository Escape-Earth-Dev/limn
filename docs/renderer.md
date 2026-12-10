# Writing a renderer

Limn doesn't draw. Each frame produces a **display list**: drawing commands
in painting order, in CSS px document coordinates. Your renderer (OpenGL,
Vulkan, Direct3D, Metal, Skia, a game engine's 2D layer...) draws it.
`harness/raster.zig` is a complete CPU reference that the reference tests
compare with Edge; when in doubt, it is the specification.

## Getting the list

- **From Zig:** `View.frame()` returns `Frame{list, full, damage, replaced,
  rewritten}`. Use `list.commands` (`src/paint/display_list.zig`) directly.
- **From C, C# or anything else:** `limn_frame()` (include/limn.h) returns
  bytes:
  - `LIMN_FRAME_LIST`: the whole list (`"LMDL"`). Take it as your copy.
  - `LIMN_FRAME_PATCH`: parts of your copy are replaced (`"LMDP"`). Apply
    the parts from the last to the first: replace commands
    `old_start..old_end` with the part's commands.
  - `LIMN_FRAME_UNCHANGED`: keep your copy.

  `damage` lists the areas to draw again when not `full`.
  `limn_display_list()` returns the current list at any time.

The byte format is defined by `src/wire.zig` and described by a schema:
`limn schema` or `limn_display_list_schema()`. The schema is JSON, every
type with its fields in order, and you can generate a decoder from it. Its
`hash` is in each header: check it, or regenerate when it changes.

- Values are little-endian with no padding.
- Floats are f32.
- Colors are u32 RGBA (`r | g << 8 | b << 16 | a << 24`), not
  premultiplied, in sRGB.
- Enums are u8 indices into the schema's name lists.
- Lists are a u32 count followed by the items.
- Optionals are a u8 flag followed by the value.

## Coordinates and frames

- **Units:** coordinates are CSS px. Multiply by the device pixel ratio for
  device pixels.
- **The page:** the list covers the document (`width` x `height`, at least
  the viewport). Draw the viewport's part, starting at (0, 0) of the
  canvas.
- **Scrolling** is in the list. The first command is a `push_transform`
  translating by minus the viewport's scroll offset. Scroll containers push
  their own translations, tagged with the element. Content fixed to the
  viewport undoes the viewport's translation.
- **Background:** fill the canvas with `background` before drawing.
- **Damage:** when a frame isn't `full`, only `damage` areas changed. Clip to
  their union, clear to the background, and draw the commands that
  intersect them. Or just draw everything: lists are small.

## The commands

The stack commands nest like a canvas save/restore:

- `push_clip` / `pop_clip`: intersect the clip with a shape:
  - `rrect`: a rectangle with elliptical corner radii (top-left, top-right,
    bottom-right, bottom-left; x and y each);
  - `rrect_outside`: everything outside a rounded rectangle;
  - `polygon`: with an even-odd or non-zero fill rule;
  - `ellipse`.
- `push_layer` / `pop_layer`: draw what's inside into an offscreen group,
  then composite it:
  - multiply by `opacity`;
  - apply `filters` in order (blur, brightness, contrast, drop-shadow,
    grayscale, hue-rotate, invert, opacity, saturate, sepia; as in CSS);
  - multiply by the `masks` (images or gradients tiled like backgrounds,
    by alpha or luminance) or by the coverage of `text_mask` (for
    `background-clip: text`);
  - blend with `blend`.

  `backdrop` filters apply to what is already drawn behind
  `backdrop_shape`, before the group.
- `push_transform` / `pop_transform`: multiply the current transform by `m`
  (3x3, row-major, projective: perspective is the bottom row).

The drawing commands:

| Command | Draw |
|---|---|
| `rect` | fill a rounded rectangle with a color |
| `border` | the four sides of a box (`rect` is the border box, `radii` its outer radii). Each side has a width, a color and a style: solid, dashed, dotted, double, groove, ridge, inset or outset. Shade groove, ridge, inset and outset as CSS describes (`legacy_shading`: darken or lighten the color rather than use fixed grays). |
| `shadow` | a box-shadow. Outer shadows: the shape (`shape` grown by `spread`, moved by `dx`/`dy`) blurred with a Gaussian whose standard deviation is `blur / 2`, only outside the border box. Inset: inside the padding box, around the hole. |
| `text` | the glyphs of `text` (code points) from `font` (or `fonts[i]`, the fallback font of code point i) at `size` px. Glyph i's pen position is `x` plus the sum of `advances[0..i]`, on `baseline`. `blur`: a text shadow (standard deviation `blur / 2`). `features`: the OpenType features the glyphs were shaped with. |
| `line` | a text decoration from `x0` to `x1` at `y`: solid, double, dotted, dashed or wavy |
| `image` | the image at `url` scaled into `rect`, or tiled per `tiling` (the first tile `tile`, repeated with steps `step_x`/`step_y` where `repeat_x`/`repeat_y`, within `area`). `pixelated`: nearest-neighbour sampling. |
| `gradient` | linear, radial or conic gradient (stops, color space, hue interpolation; `repeating`) tiled per `tiling` |
| `border_image` | the nine-slice of an image or gradient into `area` |
| `marker` | a list bullet or disclosure triangle in `rect` |
| `control` | a native form control's widget: text field, checkbox, radio, button, select, meter, progress, range, color well or textarea (`checked`, `disabled`, `value`, `accent`, `dark`). Its text is in separate `text` commands. Draw the platform's look; the reference raster draws Edge's. |
| `video` | a video's area |

## Glyphs

Fonts come from `limn_text` (`FontEngine`). Layout measured with its faces,
so draw the same glyphs:

- **Zig:** `engine.glyph(font, codepoint, features)` gives the face and the
  glyph index. Rasterize it with `limn_text.stbtt` (as `harness/raster.zig`
  does) or with your own rasterizer from the face's data.
- **C:** `limn_glyph()` returns an 8-bit coverage bitmap and its offset
  from the pen (y down). It takes a subpixel x offset: quarter pixels
  usually look right.
- **Synthetic bold** faces (`flags & 1`) must be emboldened: draw the
  bitmap twice, one device pixel apart.
- **Caching:** cache bitmaps by (face, glyph, size, subpixel offset).

## Input, events, cursor

These aren't part of drawing; see docs/interaction.md. Show the cursor
`View.cursor()` (or `limn_hit_test`) names. Forward your platform's input
by DOM key names and pointer ids. Answer `clipboard_read` events with a
paste.

# Supported CSS

The CSS this library will support: properties, selectors, at-rules, values and
functions. It is based on the
[MDN CSS reference](https://developer.mozilla.org/en-US/docs/Web/CSS/Reference),
**modern CSS only**. Deprecated and legacy features, vendor-prefixed
(`-webkit-*` / `-moz-*`) and non-standard features, experimental features
that aren't in all major engines, and features that are very uncommon on real
pages are all left out. See [Excluded](#excluded) at the end.

The same rules apply as for [HTML](html-elements.md):

- **No JavaScript.** Anything that needs scripts (`::highlight()`,
  `:state()`, Web Components / shadow DOM, `paint()`) is out.
- **The library computes styles and layout. The consumer draws.** The
  library produces boxes and a display list (backgrounds, borders, text runs,
  images, shadows, transforms, clips). The consumer rasterizes it and supplies
  fonts and decoded images.
- **Dynamic state comes from the consumer.** Hover, focus, active, scroll
  offsets, the current time (for transitions and animations), the viewport
  size and user preferences (`prefers-color-scheme`, ...) are inputs. The
  library restyles and relayouts when they change.

## How to read this document

| Column  | Meaning |
|---------|---------|
| Initial | Initial value from the spec. |
| Inh.    | `Y` if the property is inherited by default. |
| Tier    | **1** = needed by nearly every page (do first). **2** = common modern CSS. **3** = less common, do later. |
| Have    | `✓` = implemented: parsed from author CSS, cascaded, computed, laid out and painted, with a reference test page comparing it to Edge (`tests/css/<property>.html` for properties, `tests/css-features/` for selectors, at-rules, values and functions). Empty = parsed and computed but not (fully) rendered yet; see [Implementation status](#implementation-status). |

Shorthands are listed alongside their longhands. A shorthand has no initial
value of its own: it sets all of its longhands.

---

## Implementation status

Everything in the tables below is implemented and tested against headless Edge
(see [testing.md](testing.md)): every property has a page in `tests/css/`
and every selector, pseudo-class, pseudo-element, at-rule, media feature,
unit, colour syntax, image and function has one in `tests/css-features/`.
The full Destiny 2 test page (`tests/pages/destiny2-inventory.html` with
`tests/pages/assets/destiny2.css`) combines them and matches Edge's layout and
computed styles at all six test widths.

Partial:

- **Vertical writing modes**: a block whose `writing-mode` is `vertical-rl`,
  `vertical-lr`, `sideways-rl` or `sideways-lr` inside horizontal content (an
  orthogonal flow root) is laid out with its height as the inline size and
  its content rotated into place, with the descendants' box properties mapped
  to the rotated sides. Glyphs are always set sideways (as Latin text is with
  `text-orientation: mixed`); upright CJK glyphs, `text-combine-upright` and
  vertical flex/grid containers aren't supported.
- **Bidirectional text**: a simplified UAX #9 (character types, weak and
  neutral resolution, implicit levels, line reordering, right-to-left glyph
  order) on lines without inline box edges; explicit embeddings and
  isolates (`unicode-bidi`) aren't applied.

Not done yet (the tests for them are the ones that still fail):

- **`@font-face` `unicode-range`** and `url()` font sources: `local()`
  sources, `size-adjust` and the descriptors that select a face work; the
  consumer loads font data, and the test harness only has system fonts.
- **3D rendering details**: `transform-style: preserve-3d` doesn't split
  intersecting planes; sub-pixel differences remain in some scaled /
  perspective transforms, image resampling (`object-fit`),
  `background-attachment: fixed` tile phase in scroll containers, CJK
  line-breaking widths and `space`/`round` border-image and mask tiling.
- Native form controls are drawn to look like Chromium's Windows controls; a
  few details (e.g. some `accent-color` shades, petite capitals) differ
  slightly.

---

## Cascade & syntax

| Feature | Tier | Notes |
|---------|------|-------|
| Style sources: `<style>`, `style=""`, `<link rel="stylesheet">` | 1 | The consumer fetches linked sheets (and `@import`s) and hands us the text. |
| Origins & `!important` | 1 | UA, then author normal, then author important. No user style sheets. |
| Specificity & source order | 1 | Already implemented for the UA sheet. |
| Global keywords: `initial`, `inherit`, `unset`, `revert` | 1 | Valid on every property. |
| `revert-layer` | 2 | Comes with `@layer`. |
| Custom properties `--*` + `var()` | 1 | Modern pages depend heavily on these. Includes fallbacks, cycle detection and invalid-at-computed-value-time. |
| CSS nesting (`&`, nested rules) | 2 | Supported by all major browsers and common in new CSS. |
| `all` | 2 | Shorthand that resets every property except `direction`/`unicode-bidi`. |
| Error recovery | 1 | Unknown properties, values or rules are skipped as the CSS Syntax spec says. |

## Selectors

### Basic selectors & combinators

| Selector | Tier | Have | Notes |
|----------|------|------|-------|
| Type `p`, universal `*` | 1 | ✓ | |
| Class `.a`, ID `#a` | 1 | ✓ | Quirks mode makes these case-insensitive. |
| Attribute `[a]` `[a=v]` `[a~=v]` `[a\|=v]` `[a^=v]` `[a$=v]` `[a*=v]` and the `i` flag | 1 | ✓ | The `s` flag is rejected, as in Blink. |
| Selector list `a, b` | 1 | ✓ | |
| Descendant `a b`, child `a > b` | 1 | ✓ | |
| Next sibling `a + b`, subsequent sibling `a ~ b` | 1 | ✓ | |
| Nesting selector `&` | 2 | ✓ | See CSS nesting above. |

### Pseudo-classes

| Pseudo-class | Tier | Have | Notes |
|--------------|------|------|-------|
| `:root`, `:empty` | 1 | ✓ | |
| `:first-child`, `:last-child`, `:only-child` | 1 | ✓ | |
| `:first-of-type`, `:last-of-type`, `:only-of-type` | 1 | ✓ | |
| `:nth-child()`, `:nth-last-child()`, `:nth-of-type()`, `:nth-last-of-type()` | 1 | ✓ | `An+B`, `odd`/`even`. The `of S` form is Tier 2. |
| `:is()`, `:where()`, `:not()` | 1 | ✓ | Selector-list arguments. |
| `:has()` | 2 | ✓ | Relational selector. Needs efficient invalidation. |
| `:link`, `:any-link` | 1 | ✓ | |
| `:visited` | 2 | ✓ | The consumer decides what's visited. Only colour properties may change (privacy rule). |
| `:hover`, `:active` | 1 | ✓ | Hover and pressed state from consumer input. |
| `:focus`, `:focus-visible`, `:focus-within` | 1 | ✓ | Focus from consumer input. |
| `:target` | 3 | ✓ | The consumer supplies the URL fragment. |
| `:enabled`, `:disabled` | 1 | ✓ | |
| `:checked` | 1 | ✓ | |
| `:read-only`, `:read-write` | 2 | ✓ | |
| `:placeholder-shown` | 2 | ✓ | |
| `:indeterminate`, `:default` | 2 | ✓ |  |
| `:required`, `:optional` | 2 | ✓ |  |
| `:valid`, `:invalid`, `:user-valid`, `:user-invalid` | 2 | ✓ | Needs constraint validation (`required`, `pattern`, `min`/`max`, `type=email`, ...). The `:user-*` forms only match after interaction. |
| `:in-range`, `:out-of-range` | 3 | ✓ |  |
| `:open` | 2 | ✓ | `<details open>`, `<dialog open>`, open `<select>`. |
| `:lang()` | 2 | ✓ | Inherited `lang` attribute. |
| `:dir()` | 3 | ✓ | Always `ltr` until bidi is supported. |
| `:defined` | 3 | ✓ | Matches every element (no custom elements without JS). |
| `:scope` | 3 | ✓ | Same as `:root` outside `@scope`. |

### Pseudo-elements

| Pseudo-element | Tier | Have | Notes |
|----------------|------|------|-------|
| `::before`, `::after` | 1 | ✓ | Generated content (`content`). Used by the UA sheet for `<q>`. |
| `::marker` | 1 | ✓ | List item and `<summary>` markers. |
| `::placeholder` | 2 | ✓ | Placeholder text of `<input>`/`<textarea>`. |
| `::first-line`, `::first-letter` | 2 | ✓ | Only some properties apply. `::first-line` depends on line breaking. |
| `::selection` | 2 | ✓ | The consumer supplies the selection range. |
| `::file-selector-button` | 3 | ✓ | The button inside `<input type=file>`. |
| `::backdrop` | 3 | ✓ | Only for top-layer elements, which need JS (`showModal()`). Listed for completeness. |
| `::details-content` | 3 | ✓ | The collapsible part of `<details>`. |

## At-rules

| At-rule | Tier | Notes |
|---------|------|-------|
| `@charset` | 1 | Only affects decoding of external sheets. Otherwise ignored. |
| `@media` | 1 | Media types `all`/`screen`/`print`, `and`/`not`/`only`/`,`, and range syntax (`width >= 600px`). Features below. |
| `@import` | 1 | With optional `layer()`, `supports()` and media query list. The consumer fetches the file. |
| `@font-face` | 2 | Descriptors: `font-family`, `src`, `font-weight`, `font-style`, `font-stretch`, `unicode-range`, `font-display` (ignored), `size-adjust`, `ascent-override`, `descent-override`, `line-gap-override`. The consumer loads the font data. |
| `@supports` | 2 | `property: value`, `selector()`, `not`/`and`/`or`. Answered from what we actually support. |
| `@keyframes` | 2 | Needed for `animation`. |
| `@layer` | 2 | Cascade layers: statement and block forms, anonymous layers. |
| `@container` | 2 | Size container queries (`width`, `height`, `inline-size`, `aspect-ratio`, `orientation`). Style queries are Tier 3. |
| `@namespace` | 3 | Only relevant for SVG/MathML selectors. |
| `@property` | 3 | Registered custom properties (`syntax`, `inherits`, `initial-value`). |
| `@counter-style` | 3 | Custom list marker styles. |
| `@scope` | 3 | Scoped styles with `:scope` and an optional lower bound. |
| `@starting-style` | 3 | Starting values for entry transitions. Only useful once transitions exist. |

### Media features

| Feature | Tier | Notes |
|---------|------|-------|
| `width`, `height` (and `min-`/`max-`) | 1 | The viewport size. |
| `aspect-ratio`, `orientation` | 1 | |
| `prefers-color-scheme` | 2 | The consumer sets light or dark. |
| `prefers-reduced-motion` | 2 | |
| `hover`, `any-hover`, `pointer`, `any-pointer` | 2 | The consumer describes its input devices. |
| `resolution` | 2 | Device pixel ratio from the consumer. |
| `prefers-contrast`, `forced-colors`, `prefers-reduced-transparency` | 3 | |
| `color`, `color-gamut`, `dynamic-range` | 3 | |
| `display-mode`, `scripting` | 3 | `scripting` is always `none`. |

---

## Values & units

### Basic types

| Type | Tier | Notes |
|------|------|-------|
| `<number>`, `<integer>`, `<percentage>` | 1 | |
| `<string>`, `<custom-ident>`, `<dashed-ident>` | 1 | |
| `<url>` (`url()`, `src()`) | 1 | Resolved against the stylesheet URL. The consumer fetches the resource. |
| `<ratio>` | 2 | `16 / 9`, for `aspect-ratio`. |
| `<flex>` (`fr`) | 2 | Grid only. |
| `<angle>`: `deg`, `rad`, `grad`, `turn` | 2 | Gradients, transforms, hues. |
| `<time>`: `s`, `ms` | 2 | Transitions and animations. |
| `<resolution>`: `dppx`, `x`, `dpi`, `dpcm` | 2 | Media queries, `image-set()`. |

### Length units

| Unit | Tier | Notes |
|------|------|-------|
| `px` | 1 | |
| `em`, `rem` | 1 | `em` is already used internally by the UA sheet. |
| `%` | 1 | Relative to different bases depending on the property. |
| `vw`, `vh`, `vmin`, `vmax` | 1 | Viewport from the consumer. |
| `ch`, `ex` | 2 | From font metrics (`0` advance, x-height). |
| `lh`, `rlh` | 2 | Computed `line-height` of the element / root. |
| `svw`/`svh`/`lvw`/`lvh`/`dvw`/`dvh` (+ `vi`/`vb` and the `min`/`max` variants) | 2 | Small, large and dynamic viewport units are all equal (no browser UI), and `vi`/`vb` map to `vw`/`vh` in horizontal writing. |
| `cqw`, `cqh`, `cqi`, `cqb`, `cqmin`, `cqmax` | 2 | Container query units, with `@container`. |
| `cm`, `mm`, `Q`, `in`, `pt`, `pc` | 2 | Fixed ratios to `px` (1in = 96px). `pt` is common in older CSS. |
| `cap`, `ic`, `rcap`, `rch`, `rex`, `ric` | 3 | Rare font-relative units. |

### Colours

| Syntax | Tier | Have | Notes |
|--------|------|------|-------|
| Named colours, `transparent`, `currentColor` | 1 | ✓ | `src/css/named_colors.zig`. |
| Hex `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa` | 1 | ✓ | |
| `rgb()`/`rgba()`, `hsl()`/`hsla()` | 1 | ✓ | Both the modern space-separated syntax (`rgb(0 0 0 / 50%)`) and the comma syntax. |
| `hwb()` | 2 | ✓ |  |
| `lab()`, `lch()`, `oklab()`, `oklch()`, `color()` | 2 | ✓ | Wide-gamut spaces, converted to sRGB for output. `oklch()` is common in modern design systems. |
| `color-mix()` | 2 | ✓ |  |
| `light-dark()` | 2 | ✓ | Uses `color-scheme` and the consumer's colour scheme. |
| System colours: `Canvas`, `CanvasText`, `LinkText`, `VisitedText`, `ButtonFace`, `ButtonText`, `Field`, `FieldText`, `Highlight`, `HighlightText`, `GrayText`, `Mark`, `MarkText`, `AccentColor`, `AccentColorText`, ... | 2 | ✓ | The UA sheet needs these for form controls and dark mode. |
| Relative colour syntax (`rgb(from var(--c) r g b / 50%)`) | 3 | ✓ |  |

### Images

| Syntax | Tier | Notes |
|--------|------|-------|
| `url()` | 1 | The consumer decodes it and gives us the intrinsic size. |
| `linear-gradient()`, `radial-gradient()` | 1 | Gradients are very common in modern UI. Includes colour hints and the interpolation colour space (`in oklch`). |
| `repeating-linear-gradient()`, `repeating-radial-gradient()` | 2 | |
| `conic-gradient()`, `repeating-conic-gradient()` | 2 | |
| `image-set()` | 3 | Picks a resolution using the device pixel ratio. |

### Functions

| Group | Functions | Tier | Notes |
|-------|-----------|------|-------|
| Math | `calc()` | 1 | Mixing units, percentages that resolve at layout time. |
| Comparison | `min()`, `max()`, `clamp()` | 1 | Common for responsive sizing. |
| Stepped / sign | `round()`, `mod()`, `rem()`, `abs()`, `sign()` | 3 | |
| Trig / exponential | `sin()`, `cos()`, `tan()`, `asin()`, `acos()`, `atan()`, `atan2()`, `pow()`, `sqrt()`, `hypot()`, `log()`, `exp()` | 3 | Cheap once `calc()` exists. |
| Reference | `var()` | 1 | |
| Reference | `attr()` | 2 | Only the classic form inside `content`. |
| Reference | `env()` | 3 | `safe-area-inset-*` are `0`. Other values come from the consumer. |
| Counters | `counter()`, `counters()` | 2 | Inside `content`. |
| Grid | `repeat()`, `minmax()`, `fit-content()` | 2 | |
| Easing | `linear`, `ease`, `ease-in`, `ease-out`, `ease-in-out`, `cubic-bezier()`, `steps()`, `step-start`, `step-end`, `linear()` | 2 | Transitions and animations. |
| Transform | see [Transforms](#transforms) | 2 | |
| Filter | see [Effects](#effects) | 3 | |
| Shapes | `inset()`, `circle()`, `ellipse()`, `polygon()`, `path()`, `rect()`, `xywh()` | 3 | For `clip-path`. |

---

## Properties

### Display & box generation

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `display` | `inline` | | 1 | ✓ | `none`, `block`, `inline`, `inline-block`, `flow-root`, `list-item`, `contents`, `table` and its internal values, `flex`, `inline-flex`, `grid`, `inline-grid`. Also the two-value syntax (`inline flex`, `block flow-root`). |
| `visibility` | `visible` | Y | 1 | ✓ | `visible`, `hidden`, `collapse` (table rows and columns). |
| `box-sizing` | `content-box` | | 1 | ✓ | |

### Sizing

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `width`, `height` | `auto` | | 1 | ✓ | Plus `min-content`, `max-content`, `fit-content`, `fit-content()` (Tier 2). |
| `min-width`, `min-height` | `auto` | | 1 | ✓ | `auto` matters for flex and grid items. |
| `max-width`, `max-height` | `none` | | 1 | ✓ | |
| `aspect-ratio` | `auto` |  | 2 | ✓ |  |
| `inline-size`, `block-size`, `min-inline-size`, `min-block-size`, `max-inline-size`, `max-block-size` | as physical |  | 2 | ✓ | Logical properties, mapped to physical ones because we only support `horizontal-tb` / `ltr`. |

### Margin & padding

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `margin`, `margin-top`, `margin-right`, `margin-bottom`, `margin-left` | `0` | | 1 | ✓ | Margin collapsing is already implemented. |
| `padding`, `padding-top`, `padding-right`, `padding-bottom`, `padding-left` | `0` | | 1 | ✓ | |
| `margin-block`, `margin-block-start`, `margin-block-end`, `margin-inline`, `margin-inline-start`, `margin-inline-end` | `0` |  | 2 | ✓ | Logical, mapped to physical. The UA sheet already uses these internally. |
| `padding-block`, `padding-block-start`, `padding-block-end`, `padding-inline`, `padding-inline-start`, `padding-inline-end` | `0` |  | 2 | ✓ | Logical, mapped to physical. |

### Borders & outline

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `border`, `border-top`, `border-right`, `border-bottom`, `border-left` | | | 1 | ✓ | Shorthands. |
| `border-width` + `border-*-width` | `medium` (3px) | | 1 | ✓ | `thin`/`medium`/`thick` = 1/3/5px. Widths snap to device pixels. |
| `border-style` + `border-*-style` | `none` | | 1 | ✓ | `none`, `hidden`, `solid`, `dashed`, `dotted`, `double`, `groove`, `ridge`, `inset`, `outset`. |
| `border-color` + `border-*-color` | `currentColor` | | 1 | ✓ | |
| `border-radius` + `border-top-left-radius`, `border-top-right-radius`, `border-bottom-right-radius`, `border-bottom-left-radius` | `0` |  | 1 | ✓ | Elliptical radii (`10px / 20px`). Also clips backgrounds, and content when `overflow` isn't `visible`. |
| `border-block`, `border-inline` and their `-start`/`-end`/`-width`/`-style`/`-color` longhands | | | 2 | ✓ | Logical, mapped to physical. |
| `border-start-start-radius`, `border-start-end-radius`, `border-end-start-radius`, `border-end-end-radius` | `0` |  | 3 | ✓ | Logical radii. |
| `border-image` + `border-image-source`, `-slice`, `-width`, `-outset`, `-repeat` | `none` / `100%` / `1` / `0` / `stretch` | | 3 | ✓ | Nine-slice images. |
| `outline` + `outline-color`, `outline-style`, `outline-width` | `auto` / `none` / `medium` |  | 2 | ✓ | Drawn outside the border box, doesn't affect layout, follows `border-radius`. Focus rings. |
| `outline-offset` | `0` |  | 2 | ✓ |  |
| `box-shadow` | `none` |  | 2 | ✓ | Outer and `inset` shadows, spread, multiple shadows. The consumer does the blur. Very common. |

### Backgrounds

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `background` |  |  | 1 | ✓ | Shorthand, including multiple layers. |
| `background-color` | `transparent` | | 1 | ✓ | Propagates from `<body>`/`<html>` to the canvas (already done). |
| `background-image` | `none` |  | 1 | ✓ | `url()` and gradients. Multiple layers. |
| `background-position`, `background-position-x`, `background-position-y` | `0% 0%` |  | 1 | ✓ | Including edge offsets (`right 10px bottom 5px`). |
| `background-size` | `auto` |  | 1 | ✓ | `cover`, `contain`, lengths. |
| `background-repeat` | `repeat` |  | 1 | ✓ | `repeat-x`, `repeat-y`, `space`, `round`, and two-value forms. |
| `background-origin` | `padding-box` |  | 2 | ✓ |  |
| `background-clip` | `border-box` |  | 2 | ✓ | `text` is Tier 3. |
| `background-attachment` | `scroll` |  | 3 | ✓ | `fixed` and `local` depend on scroll offsets. |
| `background-blend-mode` | `normal` |  | 3 | ✓ | The consumer blends. |

### Colour & compositing

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `color` | `CanvasText` | Y | 1 | ✓ | |
| `opacity` | `1` |  | 1 | ✓ | Creates a stacking context. The consumer composites the group. |
| `color-scheme` | `normal` | Y | 2 | ✓ | `light`/`dark`. Affects system colours, `light-dark()` and form controls. |
| `accent-color` | `auto` | Y | 3 | ✓ | Checkbox, radio, range and progress colour. |
| `mix-blend-mode` | `normal` |  | 3 | ✓ |  |
| `isolation` | `auto` |  | 3 | ✓ |  |

### Fonts

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `font` |  | Y | 1 | ✓ | Shorthand, including system font keywords (`caption`, `menu`, ...). |
| `font-family` | UA (serif) | Y | 1 | ✓ | Generic families `serif`, `sans-serif`, `monospace`, `cursive`, `fantasy`, `system-ui`, `ui-sans-serif`, `ui-serif`, `ui-monospace`, `ui-rounded`, `emoji`, `math`. |
| `font-size` | `medium` | Y | 1 | ✓ | Keywords, `smaller`/`larger`, lengths, %. The monospace size quirk is done. |
| `font-weight` | `normal` | Y | 1 | ✓ | `bolder`/`lighter`, 1–1000. |
| `font-style` | `normal` | Y | 1 | ✓ | `italic`, `oblique <angle>`. |
| `line-height` | `normal` | Y | 1 | ✓ | |
| `font-variant-numeric` | `normal` | Y | 2 | ✓ | `tabular-nums` is common. Passed to the shaper as OpenType features. |
| `font-stretch` (alias `font-width`) | `normal` | Y | 3 | ✓ |  |
| `font-variant`, `font-variant-caps` | `normal` | Y | 3 | ✓ | `small-caps` (synthesized when the font lacks it). |
| `font-variant-ligatures` | `normal` | Y | 3 | ✓ |  |
| `font-feature-settings` | `normal` | Y | 3 | ✓ | Raw OpenType features, passed to the consumer's shaper. |
| `font-variation-settings` | `normal` | Y | 3 | ✓ | Variable font axes. |
| `font-kerning` | `auto` | Y | 3 | ✓ |  |
| `font-optical-sizing` | `auto` | Y | 3 | ✓ |  |
| `font-synthesis` + `font-synthesis-weight`, `-style`, `-small-caps` | `weight style small-caps` | Y | 3 | ✓ | Already synthesizes bold internally. |
| `font-size-adjust` | `none` | Y | 3 | ✓ |  |

### Text

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `text-align` | `start` | Y | 1 | ✓ | `start`, `end`, `left`, `right`, `center`, `justify`, `match-parent`. |
| `text-indent` | `0` | Y | 1 | ✓ | `each-line`/`hanging` are Tier 3. |
| `text-transform` | `none` | Y | 1 | ✓ | `uppercase`, `lowercase`, `capitalize`, `full-width`. |
| `letter-spacing` | `normal` | Y | 1 | ✓ | |
| `word-spacing` | `normal` | Y | 1 | ✓ | |
| `white-space` | `normal` | Y | 1 | ✓ | Shorthand for `white-space-collapse` + `text-wrap-mode` in modern CSS. All classic values are done. |
| `white-space-collapse` | `collapse` | Y | 2 | ✓ | `preserve-breaks`, `break-spaces`, ... |
| `text-wrap` + `text-wrap-mode`, `text-wrap-style` | `wrap` / `auto` | Y | 2 | ✓ | `nowrap`, `balance` (headings), `pretty`, `stable`. |
| `overflow-wrap` | `normal` | Y | 1 | ✓ | `break-word`, `anywhere`. |
| `word-break` | `normal` | Y | 2 | ✓ | `break-all`, `keep-all`. |
| `line-break` | `auto` | Y | 3 | ✓ | Mostly matters for CJK. |
| `tab-size` | `8` | Y | 2 | ✓ | Inside `pre`. |
| `hyphens` | `manual` | Y | 3 | ✓ | `manual` (soft hyphens) is doable. `auto` needs hyphenation dictionaries. |
| `hyphenate-character` | `auto` | Y | 3 | ✓ |  |
| `text-overflow` | `clip` |  | 1 | ✓ | `ellipsis`. Very common together with `overflow: hidden; white-space: nowrap`. |
| `line-clamp` | `none` |  | 3 | ✓ | Standard replacement for `-webkit-line-clamp`. |
| `vertical-align` | `baseline` | | 1 | ✓ | Keywords and lengths/%. Applies to inline boxes and table cells. |
| `text-decoration` |  |  | 1 | ✓ | Shorthand. |
| `text-decoration-line` | `none` | | 1 | ✓ | `underline`, `overline`, `line-through`. Propagates to descendants without being inherited. |
| `text-decoration-style` | `solid` | | 1 | ✓ | `double`, `dotted`, `dashed`, `wavy`. |
| `text-decoration-color` | `currentColor` | | 1 | ✓ | |
| `text-decoration-thickness` | `auto` |  | 2 | ✓ |  |
| `text-underline-offset` | `auto` | Y | 2 | ✓ |  |
| `text-underline-position` | `auto` | Y | 3 | ✓ |  |
| `text-decoration-skip-ink` | `auto` | Y | 3 | ✓ | The consumer can skip descenders when it draws. We pass the flag through. |
| `text-shadow` | `none` | Y | 2 | ✓ | Multiple shadows. The consumer does the blur. |
| `text-rendering` | `auto` | Y | 3 | ✓ | A hint passed to the consumer. |
| `text-align-last` | `auto` | Y | 3 | ✓ |  |
| `text-box`, `text-box-trim`, `text-box-edge` | `none` / `auto` |  | 3 | ✓ | Trims half-leading for precise vertical centring. Now in all major engines. |
| `quotes` | `auto` | Y | 2 | ✓ | Used by `<q>` and `open-quote`/`close-quote`. Language-based quotes already exist. |
| `user-select` | `auto` |  | 3 | ✓ | Exposed to the consumer for text selection. |

### Lists & generated content

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `content` | `normal` | | 1 | ✓ | Strings, `counter()`, `attr()`, `open-quote`/`close-quote`, `url()`, `none`. Alt text after `/` is Tier 3. |
| `list-style` |  | Y | 1 | ✓ | Shorthand. |
| `list-style-type` | `disc` | Y | 1 | ✓ | Including a `<string>` value. Built-in counter styles: `disc`, `circle`, `square`, `decimal`, `decimal-leading-zero`, `lower/upper-roman`, `lower/upper-alpha`, `lower/upper-latin`, `lower-greek`, `none`, `disclosure-open/closed`. |
| `list-style-position` | `outside` | Y | 1 | ✓ | |
| `list-style-image` | `none` | Y | 3 | ✓ |  |
| `counter-reset`, `counter-increment`, `counter-set` | `none` |  | 2 | ✓ | CSS counters. List items already use the implicit `list-item` counter. |

### Positioning & stacking

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `position` | `static` | | 1 | ✓ | `relative`, `absolute`, `fixed` (to the viewport). `sticky` is Tier 2 and needs scroll offsets. |
| `top`, `right`, `bottom`, `left` | `auto` | | 1 | ✓ | |
| `inset` | `auto` |  | 1 | ✓ | Shorthand. |
| `inset-block`, `inset-inline`, `inset-block-start`, `inset-block-end`, `inset-inline-start`, `inset-inline-end` | `auto` |  | 2 | ✓ | Logical. |
| `z-index` | `auto` |  | 1 | ✓ | Stacking contexts and the full CSS painting order. |
| `float` | `none` | | 1 | ✓ | `left`, `right`, `inline-start`, `inline-end`. Float layout is done. |
| `clear` | `none` | | 1 | ✓ | |

### Overflow & scrolling

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `overflow`, `overflow-x`, `overflow-y` | `visible` | | 1 | ✓ | `hidden`, `clip`, `scroll`, `auto`. Scroll containers report scrollable overflow. The consumer owns scroll offsets and draws scrollbars, and we reserve their space. |
| `overflow-clip-margin` | `0px` |  | 3 | ✓ |  |
| `scrollbar-gutter` | `auto` |  | 3 | ✓ | `stable`. |
| `scrollbar-width` | `auto` |  | 3 | ✓ | `thin`, `none`. |
| `scrollbar-color` | `auto` | Y | 3 | ✓ | Passed to the consumer. |
| `scroll-behavior` | `auto` |  | 3 | ✓ | A hint to the consumer. |

### Flexbox

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `flex-direction` | `row` |  | 1 | ✓ |  |
| `flex-wrap` | `nowrap` |  | 1 | ✓ |  |
| `flex-flow` |  |  | 1 | ✓ | Shorthand. |
| `flex-grow` | `0` |  | 1 | ✓ |  |
| `flex-shrink` | `1` |  | 1 | ✓ |  |
| `flex-basis` | `auto` |  | 1 | ✓ | `content` and sizing keywords. |
| `flex` |  |  | 1 | ✓ | Shorthand (`flex: 1` = `1 1 0%`). |
| `order` | `0` |  | 1 | ✓ | Also applies to grid items. |

### Box alignment (flex, grid, and block where applicable)

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `justify-content` | `normal` |  | 1 | ✓ | `flex-start`, `center`, `space-between`, `space-around`, `space-evenly`, ... |
| `align-items` | `normal` |  | 1 | ✓ | `stretch`, `center`, `baseline`, `first`/`last baseline`, ... |
| `align-self` | `auto` |  | 1 | ✓ |  |
| `align-content` | `normal` |  | 1 | ✓ | Multi-line flex containers and grid. Also on blocks (vertical centring, now in all engines). |
| `justify-items`, `justify-self` | `legacy` / `auto` |  | 2 | ✓ | Grid (and absolute positioning). |
| `place-content`, `place-items`, `place-self` |  |  | 2 | ✓ | Shorthands. |
| `gap`, `row-gap`, `column-gap` | `normal` |  | 1 | ✓ | Flex, grid and multi-column. |

### Grid

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `grid-template-columns`, `grid-template-rows` | `none` |  | 2 | ✓ | Track lists, `repeat()` (incl. `auto-fill`/`auto-fit`), `minmax()`, `fr`, named lines. `subgrid` is Tier 3. |
| `grid-template-areas` | `none` |  | 2 | ✓ |  |
| `grid-template` |  |  | 2 | ✓ | Shorthand. |
| `grid-auto-columns`, `grid-auto-rows` | `auto` |  | 2 | ✓ | Implicit tracks. |
| `grid-auto-flow` | `row` |  | 2 | ✓ | `column`, `dense`. |
| `grid-row-start`, `grid-row-end`, `grid-column-start`, `grid-column-end` | `auto` |  | 2 | ✓ | Line numbers, names, `span`. |
| `grid-row`, `grid-column`, `grid-area` |  |  | 2 | ✓ | Shorthands. |
| `grid` |  |  | 2 | ✓ | Shorthand. |

### Multi-column

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `columns`, `column-count`, `column-width` | `auto` |  | 3 | ✓ |  |
| `column-rule` + `column-rule-width`, `-style`, `-color` | `medium` / `none` / `currentColor` | | 3 | ✓ | |
| `column-span` | `none` |  | 3 | ✓ |  |
| `column-fill` | `balance` |  | 3 | ✓ |  |

### Tables

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `border-collapse` | `separate` | Y | 1 | ✓ | `collapse` needs the conflict resolution algorithm for collapsed borders. |
| `border-spacing` | `0` | Y | 1 | ✓ | |
| `caption-side` | `top` | Y | 1 | ✓ | |
| `table-layout` | `auto` | | 1 | ✓ | `fixed`. |
| `empty-cells` | `show` | Y | 3 | ✓ |  |

### Replaced elements

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `object-fit` | `fill` |  | 1 | ✓ | `contain`, `cover`, `none`, `scale-down`. We compute the image rect and the consumer draws it, clipped. |
| `object-position` | `50% 50%` |  | 2 | ✓ |  |
| `image-rendering` | `auto` | Y | 3 | ✓ | `pixelated`, `crisp-edges`. A hint to the consumer. |

### Transforms

Transforms don't affect layout. They produce a matrix per stacking context in
the display list, used for painting and hit-testing.

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `transform` | `none` |  | 2 | ✓ | `translate()`, `translateX/Y()`, `scale()`, `scaleX/Y()`, `rotate()`, `skew()`, `skewX/Y()`, `matrix()`. 3D functions (`translate3d()`, `rotate3d()`, `perspective()`, `matrix3d()`, ...) are Tier 3. |
| `transform-origin` | `50% 50% 0` |  | 2 | ✓ |  |
| `translate`, `rotate`, `scale` | `none` |  | 2 | ✓ | Individual transform properties. |
| `transform-box` | `view-box` |  | 3 | ✓ |  |
| `perspective`, `perspective-origin` | `none` / `50% 50%` |  | 3 | ✓ | 3D. |
| `transform-style` | `flat` |  | 3 | ✓ | 3D. |
| `backface-visibility` | `visible` |  | 3 | ✓ | 3D. |

### Effects

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `filter` | `none` |  | 3 | ✓ | `blur()`, `brightness()`, `contrast()`, `drop-shadow()`, `grayscale()`, `hue-rotate()`, `invert()`, `opacity()`, `saturate()`, `sepia()`. The consumer applies them. |
| `backdrop-filter` | `none` |  | 3 | ✓ | Same functions, applied to what's behind the element. |
| `clip-path` | `none` |  | 3 | ✓ | Basic shapes and `<geometry-box>`. Also affects hit-testing. |
| `mask` + `mask-image`, `mask-mode`, `mask-repeat`, `mask-position`, `mask-clip`, `mask-origin`, `mask-size`, `mask-composite` | `none` / ... |  | 3 | ✓ | Often used for icon masks. Works like the background layers. |

### Transitions & animations

The library interpolates computed values for a timestamp the consumer
supplies, and reports whether anything is still running so the consumer knows
to keep rendering frames.

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `transition` |  |  | 3 | ✓ | Shorthand. |
| `transition-property` | `all` |  | 3 | ✓ |  |
| `transition-duration`, `transition-delay` | `0s` |  | 3 | ✓ |  |
| `transition-timing-function` | `ease` |  | 3 | ✓ |  |
| `transition-behavior` | `normal` |  | 3 | ✓ | `allow-discrete` (e.g. `display`). |
| `animation` |  |  | 3 | ✓ | Shorthand. Needs `@keyframes`. |
| `animation-name` | `none` |  | 3 | ✓ |  |
| `animation-duration` | `auto` |  | 3 | ✓ |  |
| `animation-timing-function` | `ease` |  | 3 | ✓ |  |
| `animation-delay` | `0s` |  | 3 | ✓ |  |
| `animation-iteration-count` | `1` |  | 3 | ✓ |  |
| `animation-direction` | `normal` |  | 3 | ✓ |  |
| `animation-fill-mode` | `none` |  | 3 | ✓ |  |
| `animation-play-state` | `running` |  | 3 | ✓ |  |
| `animation-composition` | `replace` |  | 3 | ✓ |  |

### Interaction (exposed to the consumer)

These have little or no effect on layout or paint, but the consumer needs
them for input handling.

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `cursor` | `auto` | Y | 2 | ✓ | Keyword (or `url()`) reported for the element under the pointer. |
| `pointer-events` | `auto` | Y | 2 | ✓ | `none` excludes the element from hit-testing. |
| `appearance` | `none` |  | 2 | ✓ | `none` removes native form control styling. Very common in modern CSS. `auto` is the UA default for controls. |
| `caret-color` | `auto` | Y | 3 | ✓ |  |
| `resize` | `none` |  | 3 | ✓ | The `<textarea>` resize handle. |

### Containment & performance

| Property | Initial | Inh. | Tier | Have | Notes |
|----------|---------|------|------|------|-------|
| `container`, `container-type`, `container-name` | `normal` / `none` |  | 2 | ✓ | Needed for `@container`. `inline-size` and `size` add size containment. |
| `contain` | `none` |  | 3 | ✓ | `layout`, `paint`, `size`, `inline-size`, `style`, `content`, `strict`. |
| `content-visibility` | `visible` |  | 3 | ✓ | `hidden`, `auto`. |
| `contain-intrinsic-size` + `contain-intrinsic-width`, `-height`, `-inline-size`, `-block-size` | `none` | | 3 | ✓ | |
| `will-change` | `auto` |  | 3 | ✓ | Only its stacking-context side effect matters here. |
| `zoom` | `1` |  | 3 | ✓ | Standardized in 2024. Scales lengths of the element and its descendants. |

---

## Count

| Group | Test pages |
|-------|-----------|
| Properties | one per property: 321 pages in `tests/css/` |
| Selectors, at-rules, values, functions, cascade | 139 pages in `tests/css-features/` |

---

## Excluded

### Deprecated / legacy

| Feature | Use instead |
|---------|-------------|
| `clip` | `clip-path` |
| `page-break-before`, `page-break-after`, `page-break-inside` | `break-*` (also excluded, print only) |
| `box-align`, `box-direction`, `box-flex`, `box-flex-group`, `box-lines`, `box-ordinal-group`, `box-orient`, `box-pack` (2009 flexbox) | Flexbox |
| `word-wrap` | `overflow-wrap`. A cheap alias to add if real pages need it. |
| `grid-gap`, `grid-row-gap`, `grid-column-gap` | `gap`, `row-gap`, `column-gap`. Same as above. |
| `font-smooth`, `user-modify`, `line-height-step`, `background-repeat-x/y` | Non-standard or abandoned. |
| All `-webkit-*` / `-moz-*` properties, pseudo-classes and pseudo-elements (e.g. `-webkit-line-clamp`, `-webkit-text-stroke`, `::-webkit-scrollbar`) | Standard equivalents (`line-clamp`, `scrollbar-*`, ...). |
| `:host-context()` | Removed from the spec. |
| Legacy media features: `device-width`, `device-height`, `device-aspect-ratio` | `width`, `height`, `aspect-ratio`. |

### Uncommon, experimental or out of scope

| Feature | Reason |
|---------|--------|
| `text-combine-upright` | Needs upright vertical glyphs. `direction`, `unicode-bidi`, `writing-mode` and `text-orientation` are supported (see [Implementation status](#implementation-status)). |
| `ruby-align`, `ruby-position`, `ruby-overhang`, `text-emphasis*`, `text-spacing-trim`, `text-autospace` | CJK typography, like `<ruby>`. |
| `math-depth`, `math-shift`, `math-style` | MathML. |
| SVG presentation properties: `fill*`, `stroke*`, `marker*`, `stop-*`, `flood-*`, `lighting-color`, `clip-rule`, `color-interpolation*`, `cx`, `cy`, `r`, `rx`, `ry`, `x`, `y`, `d`, `paint-order`, `vector-effect`, `shape-rendering`, `text-anchor`, `dominant-baseline`, `alignment-baseline`, `baseline-shift`, `mask-type`, `path-length` | SVG is out of scope. |
| Anchor positioning: `anchor-name`, `anchor-scope`, `position-anchor`, `position-area`, `position-try*`, `position-visibility`, `anchor()`, `anchor-size()`, `@position-try` | New and mostly used with popovers, which need JS. |
| Scroll-driven animations: `animation-timeline`, `animation-range*`, `scroll-timeline*`, `view-timeline*`, `timeline-scope`, `scroll()`, `view()`, `animation-trigger` | Experimental or partly supported. |
| View transitions: `view-transition-name`, `view-transition-class`, `@view-transition`, `::view-transition*`, `:active-view-transition*` | Need navigations or JS. |
| Scroll snap & scroll markers: `scroll-snap-*`, `scroll-margin*`, `scroll-padding*`, `overscroll-behavior*`, `scroll-marker-group`, `scroll-target-group`, `scroll-initial-target`, `::scroll-*`, `:target-*` | Scroll physics belongs to the consumer. Could expose snap points later. |
| Fragmentation & print: `break-before`, `break-after`, `break-inside`, `orphans`, `widows`, `page`, `print-color-adjust`, `box-decoration-break`, `@page`, `:first`/`:left`/`:right`/`:blank` (page) | No paged media. |
| Motion path: `offset`, `offset-*` | Uncommon. |
| Floats with shapes: `shape-outside`, `shape-margin`, `shape-image-threshold` | Uncommon. |
| `mask-border*`, `initial-letter`, `hanging-punctuation`, `text-justify`, `hyphenate-limit-chars`, `text-size-adjust`, `text-decoration-skip`, `text-decoration-inset`, `font-language-override`, `font-palette`, `@font-palette-values`, `font-variant-alternates`, `@font-feature-values`, `font-variant-east-asian`, `font-variant-position`, `font-variant-emoji`, `font-synthesis-position`, `image-orientation`, `image-resolution`, `object-view-box`, `baseline-source`, `margin-trim`, `forced-color-adjust`, `overflow-anchor`, `overflow-block`, `overflow-inline`, `touch-action`, `field-sizing`, `interpolate-size`, `overlay` | Very uncommon, single-engine or experimental. |
| Brand new / experimental: `corner-shape` family, `border-shape`, `reading-flow`, `reading-order`, `interactivity`, `interest-delay*`, `caret-animation`, `caret-shape`, `column-height`, `column-wrap`, `column-rule-*-break/inset/visibility`, `flex-line-count`, `dynamic-range-limit`, `speak-as`, `@function`, `if()`, `random()`, `sibling-index()`, `sibling-count()`, `progress()`, `calc-size()`, `contrast-color()`, `alpha()`, `superellipse()`, `ray()`, `shape()`, `@custom-media`, `@color-profile`, `device-cmyk()` | Not in all major engines yet. Revisit as they ship. |
| Image functions: `image()`, `cross-fade()`, `element()`, `paint()` | Single-engine or need JS. |
| Shadow DOM & components: `:host`, `:host()`, `:has-slotted`, `:state()`, `::part()`, `::slotted()`, `:defined` for custom elements | Need JS to attach shadow roots. |
| JS-driven states: `::highlight()`, `:popover-open`, `:modal`, `:fullscreen`, `:picture-in-picture`, `:autofill`, `:interest-source`, `:interest-target` | Need JS or browser-level features. |
| Media element states: `:playing`, `:paused`, `:seeking`, `:buffering`, `:stalled`, `:muted`, `:volume-locked`; WebVTT `::cue`, `:current`, `:past`, `:future` | Media playback belongs to the consumer. |
| Customizable `<select>`: `::picker()`, `::picker-icon`, `::checkmark` | Experimental, like `<selectedcontent>`. |
| `::spelling-error`, `::grammar-error`, `::target-text`, `::column` | Browser features or experimental. |
| `:local-link`, `:blank` (input), `:heading`, `:heading()`, `:xr-overlay` | Experimental or very uncommon. |
| Column combinator `\|\|` | Never shipped. |

## Testing

Each feature has reference tests that compare our output with headless Edge
(see [testing.md](testing.md)): computed styles (`getComputedStyle` of every
supported longhand), the client rects of every element and text fragment, and
the rendering with text hidden. `tools/gen-css-tests.mjs` generates the
per-property pages and `tools/gen-css-feature-tests.mjs` the per-feature
pages.

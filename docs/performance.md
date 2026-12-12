# Performance

How fast the pipeline is, how to measure it, and what makes it fast. Every
optimization here keeps the output identical: the same DOM, computed
styles, layout and (byte-for-byte) pixels, checked on all test pages, plus
the reference tests against the browser.

## Measuring

```
zig build -Doptimize=ReleaseFast
zig-out/bin/limn bench <page.html> [--width W] [--iters N]
zig-out/bin/limn bench <page.html> --profile        # raster time per display-list command kind
zig-out/bin/limn bench <page.html> --serial         # style, lay out and rasterize on one thread
zig-out/bin/limn bench <page.html> --sample STAGE   # sampling profile of a stage
zig-out/bin/limn bench <page.html> --frame          # rasterize one viewport (an interactive frame)
zig-out/bin/limn bench <page.html> --warm           # keep the renderer, images and canvas between iterations (a redraw)
zig-out/bin/limn render <page.html> -o out.png --timings
zig-out/bin/limn render <page.html> --hash [--serial]   # canvas size and a hash of its pixels, no PNG
zig-out/bin/limn stylebench <page.html> [--iters N] [--serial] [--plain] [--full-measure] [--sample]
zig-out/bin/limn cqcheck <page.html> [--width W]
zig-out/bin/limn interbench <page.html> <plan.json> [--raster] [--sample] [--why]
```

`interbench` replays a plan of inputs (`tools/edgeinteract.mjs` makes them
in a browser) or of an application's DOM and binding calls
(`tools/appgrid-plans.mjs`) through a live document (`View`) and prints the
time per action with its stages: input (hit testing, events, the
application's calls), style, layout, display list, and with `--raster` the
redraw of what each frame damaged. `--sample` profiles the actions, `--why`
says why an update needed a new layout or a new list.

`bench` runs the whole pipeline N times (default 5) and prints the best time
of each stage: `ua-sheet` (parsing the user-agent style sheet), `parse+css`
(HTML and the page's style sheets), `styles` (cascade; with container
queries this includes the layout pass that measures the containers),
`layout`, `paint` (display list) and `raster` (pixels, harness only).

`stylebench` parses the page once and times only the style stage (best and
median of N runs): `--serial` styles on one thread, `--plain` runs a single
cascade (no container-query handling), `--full-measure` measures
containers with a complete layout (see below), `--sample` profiles it.
`cqcheck` measures the size containers with the trimmed and with a full
layout and counts the containers that measure differently (must be 0).

Every `bench` iteration starts cold, as a page load does: the glyphs are
rasterized, the images decoded, the gradient tables built and the canvas
allocated again. With `--warm` those are kept between the iterations, as
an app redrawing a page keeps them, and the best time is a redraw.
`render --hash` prints a hash of the canvas instead of writing a PNG
(`--serial`: rasterized on one thread, the per-command path): the check
that a change leaves every pixel as it was is the hashes of all test
pages, before and after, in both modes.

`tests/bench/paint-stress.html` (`node tools/gen-paint-stress.mjs`; with
`--split <dir>` also one page per section) draws each primitive at scale:
box shadows, gradients, borders of every style, overflow clips, opacity
groups, transforms, filters, text with shadows and decorations, images,
and a full-viewport application screen ("realistic UI").

`--sample <stage>` (Windows, x86-64) samples the main thread about every
millisecond while that stage runs and prints the functions and source lines
with the most samples, resolved through the PDB with dbghelp
(`harness/sampler.zig`). With `LIMN_SAMPLE_CALLERS=alloc,memcpyFast`
(any function names) it also prints, for each of them, the call chains
above it with the most samples. `--timings` prints the stages of a single
`render`/`layout`/`styles` command, including PNG encoding.

## Numbers

Release build, 1366 px wide, Windows 11, 16 hardware threads. `d1` is
`tests/pages/destiny2-inventory.html`; `d20` is the same page with its body
repeated 20 times (a 95 Mpx canvas).

| Stage | d1 before | d1 now | d20 before | d20 now |
|---|---:|---:|---:|---:|
| parse (HTML + CSS) | 1.8 ms | 1.3 ms | 9.4 ms | 7.0 ms |
| styles | 20.2 ms | 0.6 ms | 419 ms | 5 ms |
| layout | 4.9 ms | 2.0 ms | 71 ms | 23 ms |
| raster | 555 ms | 6.0 ms | 24 413 ms | 95 ms |
| total (in process) | 586 ms | 13 ms | 24 920 ms | 166 ms |

The styles figures are `stylebench` bests on a quiet machine; `bench`,
which parses the page anew for each run, showed 1.1 ms and 6.8 ms on a
busy one (where its other stages were slower too).

The raster changes of the second pass (the last nine entries under
[Raster](#raster-harnessrasterzig)), measured back to back on a busy
machine (`bench`, best of 3 runs of 15 iterations; before → after):

| Page | whole page, 16 threads | whole page, 1 thread | one viewport, cold | one viewport, redraw (`--warm`) |
|---|---:|---:|---:|---:|
| `d1` | 5.7 → 4.3 ms | 30.6 → 24.9 ms | 2.8 → 2.4 ms | 1.9 ms |
| `d20` | 97 → 83 ms | 586 → 464 ms | 3.5 → 3.1 ms | 2.6 ms |
| `dashboard` | 13.8 → 8.8 ms | 75 → 42 ms | 1.7 → 1.35 ms | 1.1 ms |
| `article` | 8.9 → 7.0 ms | 15.4 → 15.1 ms | 0.84 → 0.66 ms | 0.42 ms |
| `app` | 1.12 → 0.73 ms | 4.5 → 2.7 ms | 1.04 → 0.67 ms | 0.42 ms |
| stress page, "realistic UI" section | 4.9 → 2.4 ms | 27 → 11.2 ms | 4.7 → 2.4 ms | 2.05 ms |
| stress page (`tests/bench/paint-stress.html`, 22 Mpx) | 123 → 60 ms | 908 → 475 ms | 10.1 → 5.1 ms | 4.5 ms |

Per primitive (the stress page's sections, whole page, 16 threads / 1
thread): box shadows 17.1 → 8.1 / 110 → 46 ms, gradients 4.9 → 2.3 /
25 → 16 ms, borders 18.5 → 5.1 / 131 → 34 ms, overflow clips 9.7 → 4.4 /
59 → 28 ms, opacity groups 1.6 → 1.3 / 8.0 → 5.6 ms, scaled content
44 → 14 / 306 → 112 ms, text 9.1 → 7.9 ms (16 threads), images 12.1 →
10.4 / 49 → 36 ms; rotated content, filters and backdrop filters are
unchanged.

An interactive frame (`bench --frame`: style, layout and paint of the
page, raster of one 1366x900 viewport) takes about 10 ms for `d1`; the
raster part is about 3 ms for both pages (off-canvas commands are not
prepared), so scrolling cost doesn't grow with the page.

Also:

- Process start-up: about 95 ms → about 32 ms (an empty Zig program takes
  about 28 ms here).
- `limn render` of the Destiny page, including writing the PNG: about
  800 ms → about 65 ms (about 30 ms of which is starting the process).
- `zig build reftest` (588 pages): 25 s → 1.6 s.

### Compared with Edge

The style stage against Edge's own style recalculation (its trace's
`UpdateLayoutTree` events, `node tools/edgebench.mjs <page>`: a full restyle and
relayout per frame, averaged over 30 frames), run back to back on the same
machine under the same (busy) conditions:

| Style stage | Edge | ours (16 threads) best / median | ours (1 thread) best |
|---|---:|---:|---:|
| `d1` | 0.70 ms | 0.40 / 0.49 ms | 0.94 ms |
| `d20` | 6.3 ms | 2.0 / 2.2 ms | 6.5 ms |

Edge evaluates container queries during layout, so its number leaves that
work out; ours includes it. (Earlier, busier runs: Edge 1.30 / 11.9 ms.)

**Across pages** (`node tools/vsedge.mjs <out> <runs> <page.html>...`):
every page is run 3 times; each run measures ours (`limn bench`, best
of 10; `render --viewport --timings` for memory, the whole process after
raster; `mutbench --kind text|remove`) and Edge in a fresh browser
session (`tools/edgeprofile.mjs`: its trace on load, best of 5 loads;
the page's renderer process for memory; 60 elements spread over the body
changed with layout forced after each, median of 5). The table shows the
medians of the 3 runs, ours / Edge, for the pages `node
tools/benchpages.mjs <dir>` makes (`d20`, and the synthetic `flat1000`,
`article`, `bigtable`, `dashboard` and `deepnest`), `d1` and every page in
`tests/pages`:

| page | parse + CSS (ms) | styles at load (ms) | layout at load (ms) | paint at load (ms) | text change (ms) | remove / put back (ms) | private working set (MB) | peak committed (MB) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| d1.html | 1.2 / 1.7 | 0.700 / 0.839 | 0.560 / 3.9 | 0.250 / 3.1 | 0.021 / 0.069 | 0.032 / 0.071 | 20.0 / 22.9 | 26.8 / 31.3 |
| d20.html | 4.0 / 15.7 | 2.4 / 3.5 | 9.2 / 57.6 | 3.2 / 12.1 | 0.051 / 0.070 | 0.081 / 0.100 | 48.9 / 71.6 | 69.1 / 83.3 |
| flat1000.html | 0.370 / 0.575 | 0.560 / 0.727 | 1.6 / 4.8 | 0.360 / 2.7 | 0.096 / 0.191 | 0.096 / 0.213 | 12.3 / 17.9 | 17.8 / 30.4 |
| article.html | 0.480 / 0.617 | 0.270 / 0.906 | 2.8 / 3.6 | 0.410 / 3.1 | 0.038 / 0.085 | 0.037 / 0.106 | 13.3 / 19.5 | 19.2 / 28.8 |
| bigtable.html | 1.1 / 1.3 | 0.620 / 3.0 | 5.9 / 17.3 | 1.6 / 7.1 | 1.2 / 4.4 | 1.1 / 4.0 | 21.3 / 29.3 | 27.8 / 49.9 |
| dashboard.html | 1.0 / 1.2 | 0.540 / 2.2 | 7.6 / 12.0 | 1.1 / 6.0 | 0.166 / 0.317 | 0.163 / 0.316 | 22.4 / 23.9 | 29.0 / 35.3 |
| deepnest.html | 0.540 / 0.647 | 1.1 / 1.6 | 1.6 / 5.4 | 0.860 / 2.8 | 0.018 / 0.020 | 0.026 / 0.047 | 13.0 / 21.3 | 18.4 / 32.0 |
| blocks-lists.html | 0.060 / 0.175 | 0.200 / 0.380 | 0.260 / 0.887 | 0.070 / 2.0 | 0.011 / 0.016 | 0.013 / 0.025 | 9.2 / 14.7 | 14.4 / 22.8 |
| destiny2-inventory-unstyled.html | 0.220 / 1.1 | 0.260 / 1.0 | 1.1 / 1.6 | 0.200 / 3.1 | 0.018 / 0.027 | 0.020 / 0.039 | 14.8 / 18.2 | 19.2 / 27.2 |
| destiny2-inventory.html | 1.3 / 2.1 | 0.730 / 0.924 | 0.640 / 4.0 | 0.240 / 3.5 | 0.022 / 0.064 | 0.032 / 0.077 | 20.1 / 25.4 | 26.8 / 33.6 |
| fallback-fonts.html | 0.060 / 0.143 | 0.090 / 0.293 | 0.110 / 0.575 | 0.020 / 1.4 | 0.008 / 0.019 | 0.008 / 0.022 | 8.6 / 19.8 | 14.0 / 29.6 |
| floats.html | 0.050 / 0.216 | 0.120 / 0.212 | 0.370 / 0.459 | 0.030 / 2.5 | 0.013 / 0.022 | 0.014 / 0.033 | 12.8 / 15.2 | 16.4 / 23.6 |
| forms.html | 0.070 / 0.311 | 0.190 / 0.841 | 0.160 / 0.647 | 0.060 / 1.5 | 0.010 / 0.017 | 0.011 / 0.038 | 9.0 / 16.5 | 14.5 / 24.6 |
| inline-formatting.html | 0.070 / 0.242 | 0.190 / 0.442 | 0.170 / 0.551 | 0.050 / 1.9 | 0.016 / 0.023 | 0.015 / 0.027 | 11.0 / 14.8 | 15.8 / 24.1 |
| misc-elements.html | 0.040 / 0.528 | 0.110 / 0.347 | 0.140 / 0.385 | 0.020 / 1.5 | 0.010 / 0.010 | 0.009 / 0.019 | 9.5 / 14.9 | 14.4 / 24.4 |
| parser-edge.html | 0.050 / 0.188 | 0.120 / 0.383 | 0.130 / 0.476 | 0.030 / 1.1 | 0.012 / 0.014 | 0.013 / 0.021 | 8.9 / 15.4 | 14.0 / 24.2 |
| quirks-lines.html | 0.050 / 0.206 | 0.150 / 0.302 | 0.110 / 0.451 | 0.040 / 1.6 | 0.010 / 0.015 | 0.009 / 0.018 | 9.3 / 17.0 | 14.6 / 25.2 |
| tables.html | 0.060 / 0.155 | 0.220 / 0.283 | 0.250 / 0.497 | 0.050 / 1.5 | 0.009 / 0.023 | 0.012 / 0.025 | 9.2 / 14.1 | 14.3 / 22.2 |
| text-whitespace.html | 0.040 / 0.108 | 0.050 / 0.135 | 0.100 / 0.337 | 0.020 / 0.988 | 0.009 / 0.014 | 0.008 / 0.016 | 8.3 / 13.7 | 13.6 / 21.9 |

Ours / Edge (medians of 3 runs); ✗ marks where Edge is lower.

| metric | pages ours lower | pages Edge lower | pages where every run of ours beat every run of Edge | highest ours / Edge |
|---|---:|---:|---:|---:|
| parse + CSS (ms) | 19 | 0 | 19 | 0.86 |
| styles at load (ms) | 19 | 0 | 19 | 0.83 |
| layout at load (ms) | 19 | 0 | 19 | 0.81 |
| paint at load (ms) | 19 | 0 | 19 | 0.31 |
| text change (ms) | 19 | 0 | 18 | 0.93 |
| remove / put back (ms) | 19 | 0 | 19 | 0.81 |
| private working set (MB) | 19 | 0 | 19 | 0.94 |
| peak committed (MB) | 19 | 0 | 19 | 0.86 |

Latest run (2026-12-11, 22 pages: the ones above without `d1`, with
`portal`, `app` and the newer `tests/pages`; Edge measured again in the
same run): ours is lower on every page and every metric, and every run
of ours beat every run of Edge. The highest ratios: parse + CSS 0.72,
styles 0.72, layout 0.68, paint 0.44, text change 0.54, remove 0.60,
private working set 0.83, peak 0.74. On WebKit's grid pages (2 000 grid
items, each with its own inline style) the private working set went
from 31.0 to 14.8 MB against Edge's 17.3, with the two changes at the
end of "Styles" and "Layout and text" below; `portal` is at 55.6 / 66.8 MB. The last three cells to fall:
`portal`'s private working set (74.8 → 60.0 / 68.0 MB: kept inline
content and flex lists now live in a per-layout temporary arena, and
layout records hold 32-bit lengths), `flat1000`'s styles at load (0.700
→ 0.190 / 0.633 ms: parallel styling hands out runs of about 16 siblings,
as Stylo does, instead of a task per element), and `deepnest`'s text
change (0.018 → 0.008 / 0.018 ms: a text-only change keeps the box tree
and lays out the chain above the text). `portal` parse + CSS 6.5 / 9.1
ms (10.3 before lazy declarations, 7.0 before the HTML tokenizer read
UTF-8 directly).

`tools/benchpages.mjs` also makes `portal.html` (612 KB, 14 500
elements), for what those pages leave out of the first render: a 240 KB
style sheet of 3 800 rules of which most match nothing (BEM classes,
attribute selectors, `:is()`/`:where()`/`:not()`/`:nth-child()`/`:has()`,
long descendant chains, custom properties with `var()` chains and
`calc()`), a long article of mixed inline content (nested spans, links,
inline-blocks, emoji, Hebrew and Arabic runs), 160 panels of nested grid
and flex containers and a table of 370 rows with row and column spans.

Edge's numbers leave out what it does elsewhere (raster in the GPU
process, image decoding and loading in other threads and processes, the
browser process's ~200 MB); ours are the whole process, including the
viewport's raster canvas (4.9 MB). Stage by stage, Edge's "Paint" is its
pre-paint, paint and layerization; ours is the display list. A run of this
takes about an hour on this machine; results are in the JSON with every
run's numbers.

Other Chromium browsers are measured the same way in the same run with
`--browser "Name=C:\path\to\browser.exe"`. Against Opera GX 136
(Chromium 152; `--browser "Opera GX=C:\Program Files\Opera GX\136.0.6008.111\opera.exe"`)
ours was lower on all 8 metrics on all 19 pages too, every run of ours
below every Opera GX run in 151 of 152; highest ours / Opera GX per
metric: parse 0.63, styles 0.85, layout 0.84, paint 0.36, text 0.93,
remove 0.70, private working set 0.90, peak commit 0.86 (`d20`: 4.0 / 14.6
ms parse, 9.0 / 55.4 ms layout, 47 / 70.5 MB private working set). Opera GX
starts extension and spare renderers as a page loads, so
`tools/edgeprofile.mjs` finds the page's renderer by allocating 64 MB in
the page and seeing which process grows.

What changed to get there (from the earlier run, where Edge was ahead on
some pages): HTML text, tag names and attribute values are tokenized as
runs, not one character at a time (parse 2-3x faster on text-heavy
pages); the user-agent sheet's selector index is built once with the
sheet; layout reuses the content layout of blocks in a formatting context
with floats when the floats reaching them are the same relative to them
(`article`: 2.0 → 0.04 ms per mutation; a float at the top of a page made
every later block lay out again); collapsed table borders find
neighbouring cells through a slot map (`bigtable` relayout: quadratic
before, 6.0 → 1.2 ms); kept subtrees that moved get a shift instead of
their descendants' positions being recomputed (see below); and the
harness reads image files in parallel while styling, as a browser's
preload scanner fetches them while parsing (image-file I/O was half of
layout on pages with images).

Recoloring (style + display list; `limn attrs --like-edge` against
`tools/edgebench.mjs`, measured earlier): `d1` 0.05 ms (Edge 0.23 ms),
`d20` 0.11 ms (0.22 ms); with the raster of the viewport, `d1` 0.23 ms
(0.37 ms).

Memory (`render --viewport --timings` and `tools/edgemem.mjs`; Edge's
figure is its renderer process for the page, the rest of the browser
takes another ~200 MB in 15 processes, eight of them renderers of about
20 MB committed each):

| | empty page | `d1` | `d20` |
|---|---:|---:|---:|
| ours (whole process): private working set | 6.3 MB | 20 MB | 49 MB |
| Edge renderer process: private working set | 10.5 MB | 23 MB | 72 MB |
| ours: committed, peak (before the PNG is encoded) | 15 MB | 27 MB | 69 MB |
| Edge renderer process: committed, peak | ~20 MB | 31 MB | 83 MB |

Committed memory came down with three changes: font files are mapped
read-only (a copy-on-write view is charged to the commit limit in full),
layouts, display lists, styles and inline layout scratch use
`ChunkArena` (`std.heap.ArenaAllocator` grows each buffer by half of
everything before it: a layout of 18 MB committed 42 MB), and parallel
grid items take the layout's memory in chunks per thread (threads growing
the shared arena at once each committed a larger buffer).

What brought ours down from 34 / 150 MB: thread stacks committed at
256 KiB instead of 16 MB (the harness sets std's `Threaded.stack_size`),
font files mapped instead of read, computed styles interned by value
across the parallel cascade's workers (`d20`: 183 objects instead of
6 600; hint blocks too), anonymous boxes' styles shared, inline layout's
temporaries in a per-thread scratch arena (results copied out), rarely used
box fields moved to `Box.extra` (528 → 368 bytes), and the display list's
growing lists kept out of the arena. Rendering the whole of `d20` into one
PNG still needs a 95 Mpx canvas.

### Paint and raster compared with Edge

`node tools/vspaint.mjs <out> <runs> [--browser Name=exe]... <pages>`
measures the display list build and the rasterizer against a browser's
own trace (`tools/browserpaint.mjs`, whose header says what each number
is). The browser runs with `--disable-gpu`, so its tiles are rasterized
by Skia on the CPU in the renderer process (its GPU feature status
reports `rasterization: disabled_software`), which is what the trace's
`RasterTask` events time: comparable work to this software rasterizer.
Two viewports: one as tall as the document, so the browser rasterizes
every tile of the page (compare with `bench`), and 1366x900 (compare with
`bench --frame`; the browser also rasterizes tiles around the viewport).
Medians of 3 runs (each the best of 10 iterations of ours, of 5 loads of
the browser's), Edge 157 and Opera GX 138 (Chromium 154,
`--browser "Opera GX=C:\Program Files\Opera GX\<version>\opera.exe"`), ms:

| page | Mpx | display list: ours | `Paint`: Edge / Opera GX | raster, 1 thread: ours cold / redraw | raster CPU: Edge / Opera GX | raster wall: ours cold / redraw (16 threads) | raster wall: Edge / Opera GX |
|---|---:|---:|---:|---:|---:|---:|---:|
| stress page | 22.3 | 1.3 | 5.9 / 7.1 | 472 / 452 | 233 / 252 | 62.6 / 61.8 | 64.3 / 69.6 |
| "realistic UI" section | 1.3 | 0.17 | 0.98 / 1.1 | 11.4 / 9.3 | 8.7 / 8.2 | 2.6 / 2.2 | 3.1 / 2.6 |
| `d1` | 4.5 | 0.25 | 1.0 / 1.1 | 25.0 / 20.6 | 38.5 / 36.5 | 4.4 / 4.0 | 11.2 / 10.2 |
| `dashboard` | 16.9 | 1.1 | 5.7 / 6.1 | 41.7 / 43.6 | 52.7 / 50.9 | 8.8 / 9.6 | 14.6 / 13.7 |
| `app` | 1.2 | 0.72 | 1.4 / 1.4 | 2.7 / 2.2 | 3.7 / 3.2 | 0.78 / 0.62 | 1.7 / 1.1 |

One 1366x900 viewport (ours: wall on 16 threads, cold / redraw; the
browsers: raster CPU / wall, Edge then Opera GX): stress page 5.2 / 4.7
against 20.8 / 10.7 and 21.6 / 10.2, "realistic UI" 2.5 / 2.1 against
8.5 / 2.7 and 8.1 / 2.7, `d1` 2.5 / 1.9 against 17.0 / 7.1 and 16.9 /
6.9, `dashboard` 1.5 / 1.2 against 6.2 / 3.0 and 5.7 / 2.3, `app` 0.71 /
0.56 against 3.8 / 1.5 and 3.2 / 1.1, `article` 0.69 / 0.45 against
3.8 / 1.7 and 3.3 / 1.5.

What the numbers do and don't say:

- The browsers' `Paint` is the main thread recording display items; with
  pre-paint, layerization and commit (what `tools/vsedge.mjs` calls
  paint) it is 3.1 to 12.4 ms on these pages.
- "Raster CPU" is the sum of the raster tasks over a browser's raster
  threads; "1 thread" is our whole rasterizer on one thread (the
  per-command path, not the band renderer the wall columns time). On one
  thread ours takes about twice the browsers' CPU time on the stress page
  (rotated content, shadows, text shadows and filters per pixel; 3.9
  times before the second pass) and 1.3 to 1.4 times on the "realistic
  UI" section (3.1 to 3.3 times before); on `d1`, `dashboard` and `app` it takes
  less. In wall time ours is at or below both browsers' on every page
  (before the second pass it was above on the stress page and the
  "realistic UI" section: 123 and 4.9 ms); the browsers rasterize on
  about four threads, ours on sixteen.
- A browser's loads after the first reuse the renderer process (its glyph
  caches are warm; its image decodes are separate `ImageDecodeTask`s, 0.6
  to 1.7 ms on the pages with images). Ours cold includes rasterizing
  the glyphs, decoding the images and allocating the canvas; the redraw
  column keeps them (and clears the canvas on one thread, which on a
  17 Mpx canvas costs more than the parallel first touch saves).
- Not in the browsers' numbers: tiles they find to be one color (not
  rasterized), the display compositor drawing the tiles, anything in
  other processes. A page taller than 24 000 px (`article`, `d20`) is not
  rasterized whole by a browser: no whole-page numbers.
- Opera GX rasterizes what its window shows, whatever viewport is
  emulated (headless, the window is 660x310: its raster tasks then add up
  to 2.4 ms on the stress page); `tools/browserpaint.mjs` resizes the window to
  the viewport and reports it, and `tools/vspaint.mjs` leaves out raster
  numbers of a window that doesn't cover the viewport.

### Interactions compared with Edge

Time per user action: what a live document (`View`) does to react to input,
until the next frame's display list is ready. Measured with
`node tools/vsedge-interact.mjs <out> 3 <pages...>` (see docs/interaction.md),
on the same inputs in both. Edge's time is its main-thread trace time after
each input (hit testing, event dispatch, style, layout, paint, layerization).
Limn's is `View.input()` + `View.frame()`. Neither includes rasterizing.
Edge scrolls on its compositor, so scroll has no Edge column. Pages: the full
website test page (`tests/interact/site.html`), the generated pages of
`tools/benchpages.mjs` and the Destiny page (also repeated 20 times, d20).
1366x900.

| page | scenario | actions | Limn (ms, median) | Edge (ms, median) | Limn / Edge |
|---|---|---:|---:|---:|---:|
| site.html | hover | 52 | 0.116 | 1.230 | 0.09 |
| site.html | click | 12 | 0.0871 | 1.223 | 0.07 |
| site.html | scroll | 20 | 0.0777 | – | – |
| site.html | tab | 30 | 0.103 | 0.783 | 0.13 |
| site.html | overlay | 60 | 0.384 | 2.198 | 0.17 |
| site.html | animate | 60 | 0.0567 | 0.259 | 0.22 |
| app.html | hover | 60 | 0.0969 | 0.840 | 0.12 |
| app.html | click | 14 | 0.295 | 1.349 | 0.22 |
| app.html | type | 30 | 0.0154 | 0.975 | 0.02 |
| app.html | scroll | 20 | 0.0189 | – | – |
| app.html | tab | 30 | 0.360 | 0.778 | 0.46 |
| app.html | overlay | 60 | 1.060 | 4.691 | 0.23 |
| dashboard.html | hover | 60 | 0.0120 | 0.0320 | 0.38 |
| dashboard.html | click | 20 | 0.0558 | 0.121 | 0.46 |
| dashboard.html | scroll | 20 | 0.187 | – | – |
| dashboard.html | tab | 30 | 0.647 | 1.146 | 0.56 |
| article.html | hover | 43 | 0.0030 | 0.0390 | 0.08 |
| article.html | scroll | 20 | 0.0281 | – | – |
| article.html | tab | 30 | 0.218 | 0.768 | 0.28 |
| flat1000.html | hover | 40 | 0.0061 | 0.0640 | 0.10 |
| flat1000.html | scroll | 20 | 0.0579 | – | – |
| flat1000.html | tab | 30 | 0.0067 | 0.928 | 0.01 |
| destiny2-inventory.html | hover | 60 | 0.0119 | 0.0780 | 0.15 |
| destiny2-inventory.html | click | 1 | 0.138 | 0.427 | 0.32 |
| destiny2-inventory.html | scroll | 20 | 0.0344 | – | – |
| destiny2-inventory.html | tab | 30 | 0.127 | 0.402 | 0.32 |
| destiny2-inventory.html | animate | 60 | 0.0000 | 0.0060 | 0.00 |
| d20.html | hover | 60 | 0.0377 | 0.194 | 0.19 |
| d20.html | click | 1 | 0.503 | 1.641 | 0.31 |
| d20.html | scroll | 20 | 0.498 | – | – |
| d20.html | tab | 30 | 1.669 | 1.914 | 0.87 |

Per action: Limn's View.input() + View.frame() (best of 5 passes); Edge's main-thread hit testing, event dispatch, style, layout, paint and layerization after the input (best median of 3 runs). Neither includes rasterizing.

What made the difference:

- Hit testing walks the runs topmost first, rejecting by rectangle before
  corner radii.
- Each run's canvas rectangle is cached for the list until something
  scrolls (`hit.Cache`). Before this, d20 hover was 0.46 ms and dashboard
  hover 0.085 ms.
- Display-list builds reuse their growing buffers (`paint.BuildBuffers`):
  about 2x on every relayout.
- Opening and closing dialogs and popovers restyles what depends on
  `[open]`, `:open`, `:modal` and `:popover-open`, not the document.
- Restyle and layout chains start over based on the memory they hold, not
  every 64 updates.

### Animation frames

`tests/bench/animations.html` (made by `node tools/gen-anim-bench.mjs`) is
an animation stress page: 320 boxes animating `transform` and `opacity`,
320 animating colours, borders and shadows, 168 animating `width`,
`height`, `margin` and `padding`, 240 with transitions (started twice a
second by toggling a class) and a mixed screen (`#ui`: spinners, progress
bars, pulsing badges, skeleton lines, typing dots, sliding panels, toasts,
a marquee, among ordinary text), with keyframes of several stops, eight
easings and staggered delays. Each section is measured alone (everything
else removed from the document) and all together, 240 frames at 60 per
second, 1366x900:

```
zig-out/bin/limn animbench tests/bench/animations.html [--only compositor|paint|layout|transitions|ui]
                 [--raster] [--serial] [--sample] [--check] [--chain-mb N]
node tools/browseranim.mjs tests/bench/animations.html [--only ID] [--all-threads]   # BROWSER=<exe>
```

`animbench` times `View.setTime()` + `View.frame()` per frame (best of 5
passes per frame) and, with `--raster`, the redraw of the frame's damage;
`--check` compares every frame's display list with one built from scratch
and its damage redraw with a full render. `tools/browseranim.mjs` sums a
Chromium browser's main-thread work per frame from a trace (style, layout,
pre-paint, paint, layerization), as `tools/edgeinteract.mjs` does.

Time per frame, medians (ms); the browsers' are the medians of 3 runs:

| section | animated elements | Limn before | Limn now | Edge 157 | Opera GX 138 |
|---|---:|---:|---:|---:|---:|
| everything | 1 137 | 5.84 | 2.29 | 5.43 | 5.08 |
| `#compositor` (transform, opacity) | 320 | 1.88 | 0.64 | 0.72 | 0.60 |
| `#paint` (colours, borders, shadows) | 320 | 2.19 | 0.64 | 1.13 | 1.09 |
| `#layout` (width, height, margin, padding) | 168 | 0.77 | 0.31 | 0.98 | 0.95 |
| `#transitions` | 240 | 0.80 | 0.52 | 0.96 | 1.40 |
| `#ui` (a mixed screen) | 89 | 0.42 | 0.21 | 0.70 | 0.73 |

Limn's figure is everything up to the display list (and what changed in
it), on one thread. The browsers' is their main thread only: they animate
`transform` and `opacity` on the compositor thread and rasterize on
others, which the main-thread figure leaves out (with `--all-threads`, the
tasks of all threads of the renderer and GPU processes per frame: 3.1 to
5.1 ms for `#compositor`, 13 to 21 ms for everything, tracing overhead
included).

What made the difference:

- **The animation cache** (`src/style/anim_cache.zig`). An animated
  element's style at a frame was computed in full: its selectors matched,
  its style attribute parsed, the cascade run, 219 properties computed,
  both keyframes of every animated property computed from a copy of the
  style, pseudo-elements collected. Time changes none of that. The view
  now keeps, per element with animations or transitions, the style before
  they apply and the computed values of its keyframes; a frame copies that
  style and interpolates (the same operations on the same values). An
  entry is made whenever the element's style is computed in full and
  dropped when an incremental restyle visits the element again, which is
  what every change of its inputs brings about. Not cached: the root,
  elements with pseudo-element styles, styles with container query units,
  documents with container queries.
- The entries are also made by the complete computation a view starts
  over with (on all its threads), so the frame after it is as fast as the
  others; an animation that holds still (a `steps()` easing, a keyframe
  that repeats a value) makes no new style object, so the memory that
  makes the view start over grows more slowly.
- `paint.updateDamage` found the runs to replace and shifted the positions
  after them with a scan of the parts per run (hundreds of parts and
  thousands of runs on the stress page: quadratic); it bisects now, and
  boxes painted again every frame no longer walk the chain of their dead
  runs.
- The damage rectangle of an outer box shadow was too small for its blur
  (`spread + blur`; renderers reach `spread + 1.5 blur`): an animated
  glow left pixels behind when only the damage was redrawn (59 of 70
  frames of `#paint` differed from a full render; none now).

On one thread (`--serial`) the figures are the same within a tenth: an
animation frame's restyle runs on the calling thread. The page of
`tests/interact/site.html` (a spinner, a pulsing badge, a blob, a progress
bar, a marquee): 0.051 → 0.041 ms per frame.

Redrawing a frame's damage (`--raster`, the harness renderer): hundreds
of small damage rectangles, one `renderRect()` each, cost more than a full
render (14.8 ms per frame for `#compositor`, 17.0 ms for `#paint`: every
call goes through the list). `Renderer.renderRects()` merges them into
rows first: 2.0 ms and 1.2 ms.

Still full frames (the list built anew, everything redrawn): every frame
with a layout-affecting animation (a relayout reports no damage), the
frames in which the view starts over because of the memory its updates
hold (each frame makes a new style object per element whose style
changed; `view.min_chain_bytes`, 4 MB, is the floor: 25 of 240 frames of
`#compositor`), and the frames in which an element becomes or stops being
a stacking context because its opacity or transform reaches its initial
value (23 of 240 there, with `steps()` easings).

### Application updates compared with Edge and Opera GX

A large application UI (`tests/interact/appgrid.html`, 31 000 elements,
see docs/interaction.md; `-boards` and `-form`: the same document with
another tab shown), with the scenarios above and what an application does
to the document (`tools/appgrid-plans.mjs`), measured with `node
tools/vsbrowsers-interact.mjs <out> 3 --browser "Edge=..." --browser
"Opera GX=..." --raster --ops <plan>... <pages>`: Edge 142 and Opera GX
138 headless, the best median of 3 runs each; Limn on the same inputs.
1366x900, ms per action, median (best action). "Before": Limn before the
changes of points 6 to 10 below.

| page | scenario | actions | Limn before | Limn | Edge | Opera GX | Limn / Edge | Limn / Opera GX |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| appgrid | hover | 60 | 89.71 (0.170) | 0.614 (0.142) | 2.810 (0.277) | 3.210 (0.258) | 0.22 | 0.19 |
| appgrid | click | 21 | 94.43 (86.01) | 1.266 (1.060) | 6.412 (3.690) | 6.656 (3.488) | 0.20 | 0.19 |
| appgrid | type | 30 | 0.0677 (0.0628) | 0.0550 (0.0520) | 6.270 (5.161) | 7.560 (5.789) | 0.01 | 0.01 |
| appgrid | scroll | 20 | 2.088 (1.565) | 0.512 (0.354) | – | – | – | – |
| appgrid | tab | 30 | 10.24 (9.916) | 0.907 (0.826) | 6.296 (4.833) | 7.387 (6.108) | 0.14 | 0.12 |
| appgrid | overlay | 60 | 130.78 (11.23) | 37.62 (10.06) | 31.49 (7.505) | 32.68 (6.941) | 1.19 | 1.15 |
| appgrid | bind | 30 | 168.02 (151.19) | 2.429 (2.378) | 6.632 (5.443) | 8.506 (5.911) | 0.37 | 0.29 |
| appgrid | status | 30 | 148.13 (134.51) | 1.983 (1.921) | 5.768 (4.931) | 7.692 (5.796) | 0.34 | 0.26 |
| appgrid | select | 30 | 98.30 (88.75) | 9.741 (9.008) | 6.188 (4.821) | 7.516 (5.479) | 1.57 | 1.30 |
| appgrid | feed | 30 | 100.78 (89.24) | 11.28 (10.67) | 6.750 (5.522) | 8.083 (5.901) | 1.67 | 1.40 |
| appgrid | filter | 30 | 210.16 (164.86) | 9.266 (6.656) | 17.87 (15.18) | 18.77 (14.64) | 0.52 | 0.49 |
| appgrid | tabs | 30 | 27.00 (19.06) | 11.18 (3.268) | 21.16 (7.995) | 23.08 (8.669) | 0.53 | 0.48 |
| appgrid-boards | hover | 60 | 10.38 (0.0201) | 1.151 (0.0194) | 1.816 (0.0220) | 1.864 (0.0230) | 0.63 | 0.62 |
| appgrid-boards | click | 30 | 10.15 (0.0462) | 2.200 (0.0461) | 0.0840 (0.0370) | 0.0940 (0.0560) | 26 | 23 |
| appgrid-boards | scroll | 20 | 0.203 (0.0949) | 0.0359 (0.0245) | – | – | – | – |
| appgrid-boards | tab | 30 | 1.076 (1.028) | 0.507 (0.480) | 1.653 (1.523) | 2.134 (1.763) | 0.31 | 0.24 |
| appgrid-form | hover | 60 | 10.40 (0.0167) | 0.0893 (0.0157) | 1.010 (0.0280) | 1.143 (0.0270) | 0.09 | 0.08 |
| appgrid-form | click | 5 | 15.89 (15.00) | 0.944 (0.869) | 2.677 (2.307) | 3.067 (2.698) | 0.35 | 0.31 |
| appgrid-form | type | 30 | 0.0185 (0.0170) | 0.0163 (0.0144) | 1.581 (1.343) | 1.816 (1.547) | 0.01 | 0.01 |
| appgrid-form | scroll | 20 | 0.132 (0.123) | 0.0302 (0.0208) | – | – | – | – |
| appgrid-form | tab | 30 | 1.046 (0.988) | 0.502 (0.478) | 1.405 (1.225) | 1.700 (1.326) | 0.36 | 0.30 |

The browsers' time is their main thread's hit testing, event dispatch,
style, layout, pre-paint, paint and layerization from a trace; the
script that applies an application update isn't counted. Limn's is
`View.input()` (or the application's calls) plus `View.frame()`. Neither
includes rasterizing; the browsers scroll on their compositor. (On
`tests/interact/site.html` the changes moved nothing: 0.08 to 0.47 ms an
action, 0.11 to 0.29 of the browsers'.)

Where Limn's time goes on `appgrid` (ms per action, means; the damage
raster, not part of the action's time, is the harness redrawing what the
frame damaged in a 1366x900 canvas):

| scenario | input | style | layout | display list | damage raster | frames built anew | before: style | layout | display list | damage raster |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| hover | 0.216 | 0.589 | 0.0448 | 0.618 | 2.565 | 2/60 | 3.641 | 45.40 | 4.737 | 6.172 |
| click | 1.581 | 0.485 | 0.0063 | 0.687 | 2.717 | 0/21 | 4.117 | 72.39 | 8.217 | 6.137 |
| type | 0.0056 | 0.0149 | 0.0414 | 0.381 | 2.519 | 1/30 | 0.0229 | 0.0349 | 0.329 | 4.861 |
| scroll | 0.619 | 0 | 0 | 0 | 4.930 | 0/20 | 0 | 0 | 0 | 6.899 |
| tab | 0.949 | 0.0366 | 0.0039 | 0.337 | 2.551 | 0/30 | 0.100 | 0.958 | 8.858 | 5.755 |
| overlay | 15.62 | 4.669 | 2.391 | 23.66 | 6.430 | 60/60 | 4.519 | 78.18 | 24.23 | 6.761 |
| bind | 0.0315 | 0.136 | 1.392 | 0.981 | 7.686 | 0/30 | 64.94 | 79.40 | 8.029 | 6.240 |
| status | 0.0034 | 0.0919 | 1.162 | 0.803 | 4.892 | 0/30 | 49.26 | 78.60 | 8.142 | 6.272 |
| select | 0.0022 | 0.130 | 1.243 | 8.794 | 5.770 | 30/30 | 6.795 | 78.69 | 8.130 | 6.264 |
| feed | 0.0060 | 1.501 | 1.174 | 9.043 | 5.852 | 30/30 | 7.816 | 76.05 | 8.228 | 6.197 |
| filter | 0.0104 | 0.739 | 2.032 | 6.812 | 5.134 | 30/30 | 125.71 | 69.48 | 6.756 | 5.498 |
| tabs | 0.0028 | 1.507 | 26.21 | 3.293 | 2.779 | 30/30 | 12.38 | 30.86 | 3.088 | 2.838 |

(Style, layout and display list also run inside input handling, which
brings the layout up to date before it hit tests: the input column
includes them there.) With every thread of the process on one core the
application updates take the same (bind 2.5, status 2.0, select 7.6, feed
9.5, filter 8.2, tabs 10.8 ms): they run on one thread but for a relayout
with many new boxes.

Where the browsers' goes for the application updates (means):

| scenario | browser | style | layout | pre-paint | paint | layerize |
|---|---|---:|---:|---:|---:|---:|
| bind | Edge | 0.190 | 0.965 | 3.297 | 1.904 | 0.560 |
| status | Edge | 0.135 | 0.774 | 2.709 | 1.865 | 0.510 |
| select | Edge | 0.0953 | 0.722 | 3.534 | 1.963 | 0.530 |
| feed | Edge | 0.445 | 0.339 | 3.625 | 2.249 | 0.594 |
| filter | Edge | 0.619 | 1.098 | 14.35 | 2.452 | 0.585 |
| tabs | Edge | 14.92 | 21.18 | 8.374 | 2.234 | 0.351 |
| bind | Opera GX | 0.192 | 1.194 | 4.077 | 2.391 | 0.577 |
| select | Opera GX | 0.0830 | 0.726 | 4.012 | 2.345 | 0.554 |
| feed | Opera GX | 0.443 | 0.555 | 4.231 | 2.621 | 0.586 |

Before, every class change on this page computed all styles again (its
sheet has `:has(.class)` rules) and with them the layout and the list:
100 to 200 ms a frame, and 90 ms a hover (`:has(:hover)`).

The cases that were slower than Edge (2026-12-11, ms an action, the same
plans replayed, best of two rounds; Edge's median of 3 runs):

| case | Edge | before | now | what did it |
|---|---:|---:|---:|---|
| appgrid select | 5.82 | 7.71 | 1.78 | list copies unchanged subtrees (point 12) |
| appgrid feed | 6.77 | 9.18 | 2.91 | the same |
| appgrid overlay | 30.4 | 33.3 | 9.10 | one list a frame (point 11) |
| appgrid-boards overlay | 4.18 | 9.76 | 0.79 | state inside `:not()` (point 6) |
| appgrid-form overlay | 5.20 | 9.72 | 0.74 | the same |
| appgrid-boards click | 0.086 | 2.05 | 0.103 | `:has()` results unchanged, own keys (point 6) |

Still slower: **click on appgrid-boards** (1.2x). Some 30 elements are
restyled per click, mostly children recomputed because their parent's
color changed (Blink's matched-properties cache avoids most of that);
hit testing walks every run and the list update shifts every run's
position.

## What makes it fast

### Start-up

- The executable doesn't import `opengl32.dll`: loading it cost every
  command about 60 ms. GLFW loads OpenGL at run time and the viewer gets its
  OpenGL 1.1 functions through `glfwGetProcAddress`.

### Parsing HTML (`src/html/tokenizer.zig`, `src/html/parser.zig`)

- **The tokenizer reads the page's UTF-8 bytes.** It decoded the whole
  page into code points first (4 bytes a character: 23 MB for the HTML5
  spec), validated it as UTF-8 a second time, and encoded each text run
  back into the document. Now `preprocess` borrows the input when it is
  valid UTF-8 with no CR (`utf8.isValidNoCr`: 64-byte SIMD blocks,
  all-ASCII blocks skipped); otherwise it normalizes line endings and
  replaces invalid bytes as before. The tokenizer decodes a character only
  where the state machine looks at one, finds the end of a text run with
  a SIMD scan, and gives the parser slices of the input, which go into
  the document as they are (`dom.appendValidText`). Text in tables,
  which can be moved out by foster parenting, still goes through a
  buffer. `JapaneseLineLayout` parse + CSS 1.28 → 0.11 ms (Edge 0.36),
  `chinese-line-breaking` 0.15 → 0.03 ms, the HTML5 spec 51 → 41.6 ms,
  `article` 0.40 → 0.27 ms, the grid pages 0.97 → 0.77 ms. Profiled
  before it, `JapaneseLineLayout`'s parse was 39% decoding, 14% UTF-8
  validation and 8% copying.

### Parsing style sheets (`src/css/parser.zig`, `src/style/stylesheet.zig`)

- **Declarations parsed when a rule first matches.** Most rules of a large
  sheet match nothing (89 of `portal`'s 3 711). As Blink does
  (`CSSParserImpl::ConsumeStyleRule` keeps the offset of a style rule's
  block when `FindLengthOfDeclarationList` delimits it; the properties are
  parsed by `ParseDeclarationListForLazyStyle` when first asked for), the
  tokenizer of a sheet finds the `}` closing a block with a scan of its
  bytes (`tokenizer.lazyBlockEnd`: no `{`, `@` or escape inside,
  parentheses and brackets paired, strings, comments and `url()`s
  skipped) and gives the contents as one `lazy_block` token. A style rule
  of the sheet's rule lists (group rules such as `@media` are read as rule
  lists where they are) keeps the text; the cascade parses it the first
  time the rule matches (`Block.ensure`, one thread per block, the others
  wait), into an arena of its own. A block that holds nested rules, and
  every other block (`@font-face`, keyframes), is tokenized and parsed at
  once.
- **Selectors from the source text.** A rule's selector is parsed from
  its text (when it has no comment or escape; runs of whitespace become
  one space) instead of from its tokens serialized again, and its prelude
  is not made into component values.
- **Lists at their size.** Selectors' lists are built on the stack and
  copied into the sheet's arena at their size, and the rule lists are
  sized beforehand: grown in the arena they left each smaller copy
  behind. Sheets and documents use `ChunkArena` (no half-empty last
  buffer). `portal`: the sheet's arena 19.3 MB → 2.9 MB (+0.4 MB of
  blocks parsed as they matched), parse + CSS 10.2 → 6.9 ms (−32%;
  10 to 20% on the other bench pages, a little of it moved into styles),
  private working set after raster 90.7 → 74.8 MB, peak 102 → 86 MB (`limn memstat <page> --alloc-sheets`
  shows the sheets' allocations by caller).
- The document keeps its `<style>` and `<link>` elements: with at most one
  in the tree, the tree isn't walked to find the sheets.

### Styles (`src/style/cascade.zig`)

- **Selector index.** Each style sheet's selectors (not whole rules: a
  rule like `address, blockquote, div, ... { display: block }` would
  otherwise have all its selectors matched for every `div`) are bucketed by
  the subject compound's id, class or type (or "universal"), and
  pseudo-element selectors by pseudo-element, so an element is only
  matched against candidate selectors. Keys compare ASCII
  case-insensitively (a superset of matches in quirks mode); the buckets
  are merged in cascade order. On `d20` this cut selector matches from
  78 to about 10 per element.
- **Nesting.** `&` (and the implicit `& ` of nested rules) is `:is(<parent>)`;
  when the parent is a single complex selector and the `:is()` sits in the
  leftmost compound, the parser splices the parent in (`selector.zig:
  flattenIs`; the same matches, the specificity computed before). Nested
  selectors are then indexed by their subjects and filtered by their
  ancestors like flat ones (`d20` serial styles 8.0 → 6.9 ms).
- **Ancestor filter.** As in browsers, a counting Bloom filter holds the
  (lowercased) tags, ids and classes of the ancestors of the element being
  styled; a selector whose ancestor compounds (through child and
  descendant combinators) need a name that no ancestor has is rejected
  without matching.
- **Style sharing.** Elements with the same parent style, the same matched
  declaration blocks (in cascade order, with importance) and the same
  element-specific inputs (table cell, checkbox/radio, container sizes for
  `cq` units) get the same computed style object. Style attributes are
  parsed once per distinct text, so elements with equal ones share too;
  elements with presentational hints don't share. Pseudo-element styles
  share the same way (their key: the element's style, the matches and the
  container sizes). Parallel workers share one lock-free table of these
  entries (`ShareTable`; with a table per worker each worker resolved
  the same styles again: `d20` parallel styles 1.95 → 1.41 ms), and the
  entries are kept with the result (`Styles.share`) for restyles from it
  with the same inputs (a re-inserted subtree finds its styles there).
- **`var()` substitution cache.** A declaration with `var()` depends only on
  the element's custom properties, which elements inherit by pointer; each
  (declaration, custom properties) pair is substituted and parsed once, and
  a shorthand's parse fills in all its longhands.
- `::before`/`::after` styles are only resolved when a matching rule
  declares `content` (or an animation); `*::before { box-sizing: ... }` no
  longer resolves two extra styles per element.
- The winning-declaration table (3.5 KB) is passed by pointer instead of
  being copied for each of the 219 properties; undeclared properties and
  plain specified values skip the general cascaded-value path (which
  returned a 360-byte union per property), and styles are resolved in
  place instead of being returned by value.
- Table cells without hint attributes of their own (`width`, `align`,
  `bgcolor`, ...) take the presentational-hint block of the last such
  cell of their table (`cellpadding` and `border` are the table's):
  every cell used to build four padding declarations, hash them and
  compare them with the cached block (`bigtable` serial styles 2.0 →
  1.5 ms).
- Whether an attribute's value matches case-insensitively in HTML
  (`[type=...]` and 45 others) is a perfect-hash lookup instead of 46
  string comparisons per attribute selector matched (`portal`, where
  every link is a candidate of 190 `a[href$=...]` selectors: serial
  styles 18.9 → 14.5 ms).
- **Parallel styling.** With `Context.io` set, large documents are styled
  in parallel: subtrees are tasks of a shared queue, and a worker taking a
  large one styles its root and queues its children instead (so no
  thread styles the tops of the tree alone first). Workers have their own
  caches, ancestor filters and arenas; the results are merged. Calls into
  the text backend (font metrics for `ex`, `ch`, ...) are serialized.
- **Rarely set properties are shared** (`computed.RareStyle`), as Blink's
  `ComputedStyle` shares its `DataRef` groups: 72 properties that few
  elements set live in an interned part that a style points to, so a
  style is 1 240 bytes instead of 2 936 and elements that differ only in,
  say, colour and position share the rest. Code that walks every property
  goes through `get`/`ptr`/`field_names`; writers copy the rare part
  first. Large specified values (clip-path shapes, origins, translate)
  are stored by pointer, so a declaration is 64 bytes instead of 376, and
  a `style` attribute is tokenized and parsed in a temporary arena that
  only its compiled block outlives. WebKit's grid pages: style memory
  17.5 → about 5 MB, styles at load 1.34 → 0.69 ms.

### Container queries (`src/style/containers.zig`)

`@container` rules and `cq` units depend on laid-out container sizes:
styles are computed, a layout measures the containers, and the styles
that depend on them are computed again. That used to be two full
cascades and a full layout (2.6 ms of `d1`'s 2.9 ms style stage).

- **Only dependent elements are restyled.** The first pass records the
  elements a container-conditional rule matches (whatever the condition)
  and those whose styles use `cq` units (such styles aren't shared); only
  their subtrees are restyled with the sizes, every other element keeps
  its first-pass style (it would compute the same). With none, the
  measuring layout is skipped.
- **Trimmed measuring layout.** An innermost inline-size container's width
  doesn't depend on its contents (containment), so the measuring layout
  leaves the contents of innermost block containers out, and in a block
  whose width comes from its containing block it also leaves out the
  block-level children that contain no container. Those only change
  block sizes and positions, which can't reach any width unless the page
  has a float (also one escaping a container that isn't a formatting
  context root), a vertical writing mode, a block-size container, a
  wrapping column flexbox, a box with an aspect ratio whose height layout
  makes definite (percentage heights, positioned insets) or, for the
  dropped children, `::first-line`/`::first-letter` boxes; then the
  layout is complete (`measure.zig: trimForMeasure`). The left-out contents
  aren't even built as boxes: their counter and quote effects are applied
  (`box_element.zig: skipChildren`, the same traversal as `buildChildren`) and
  their floats noted. The trimmed layout runs on one thread (it is small).
- Grid items in columns whose sizes don't follow from contents (a fixed
  minimum, a fixed or flexible maximum; placed in the explicit grid, row
  flow, stretched) without containers inside lose their contents in the
  measuring layout (they only change row heights) and are sealed like
  innermost containers; block-level subtrees the measuring layout leaves
  out whole aren't built (verified afterwards, else it is built in full).
  The cascade notes, per node, whether it or its descendants hold size
  containers, counter changes that can reach outside (list items only up
  to a list-item reset), floats or pseudo-element effects
  (`Styles.subtree`, atomic ORs from the workers); the builder skips the
  walks over containers' contents when nothing there matters.
  `d20`: measuring layout 0.56 → 0.25 ms. One scan of the tree finds the
  containers, the leaves, whether trimming is safe and the first-line
  guard.
- Second passes (restyles with container sizes after a state, attribute
  or DOM change) take an element's first-pass style when it doesn't depend
  on containers and its parent's style is its first-pass one
  (`Context.first_pass`).
- `cqcheck` compares trimmed and full measurements: all 588 test pages at
  six widths (433 containers) and adversarial pages for each guard
  (counters and quotes crossing containers, escaping floats, a first line
  moving into a container's ancestor, positioned boxes with aspect ratios,
  wrapping column flexboxes) measure the same, and disabling the counter,
  quote, float or first-line handling makes the corresponding page fail.

### Layout and text

- **Intrinsic widths are memoized** per box within a layout (keyed with the
  context they depend on: multicol, containing-block height, forced
  height). Flex, grid, tables and shrink-to-fit ask for the same boxes
  repeatedly; this was over half of layout time.
- Each font face caches the glyph index of BMP code points (the `cmap`
  lookup was the top layout cost).
- Image sizes for layout come from the file header (`stbi_info`); pixels
  are decoded when drawn, all images of a display list in parallel.
- **Parallel grid items.** With `Viewport.io` set, the items of a
  top-level grid (both the row-sizing and the final pass) are laid out on
  forked contexts in parallel: each fork has its own lists and new memo
  entries and reads the parent's memo tables; forks are joined in item
  order (static positions, out-of-flow boxes, markers), which reproduces the
  sequential state. Font and image backend calls are serialized. Nested
  parallel grids were measured and gave nothing; what remains is limited by
  that lock (the font backend is not thread-safe).
- Shaping results are memoized in the harness font backend (identical
  runs in the measuring and final layouts, and across documents).
- UTF-8 decoding (HTML input, CSS tokens, text in inline layout) has an
  ASCII fast path (16 bytes at a time for the HTML input).
- **HTML runs.** In the data state the tokenizer hands the tree builder
  the run of text up to the next `&`, `<` or NUL, which is inserted at
  once in body, cell and caption modes (and appended to pending table
  text), with the same result as one character token each; tag names and
  attribute names and values take runs of ASCII the same way. The
  contents of `<style>`, `<script>`, `<title>` and `<textarea>` (the
  RAWTEXT, script data and RCDATA states, in the text insertion mode) are
  runs too: a style sheet in the page used to go through the tokenizer's
  queue one character token at a time (`portal`: 240 KB of CSS in a
  `<style>`, parse 20.6 → 10.4 ms with the CSS parser changes below).
- **CSS parsing** (`src/css/parser.zig`, `tokenizer.zig`). A rule's block
  is read as declarations and nested rules from its tokens where they are
  (the closing `}` found by pairing brackets as component values do);
  it used to be made into component values, flattened back into tokens
  and parsed again. The token list of a sheet is sized from the text and
  freed after parsing (it was grown step by step in the sheet's arena,
  each smaller copy left there: ~40 bytes per token, several times over),
  value and prelude lists get their size up front, and so do the
  declaration lists of blocks (a declaration is 376 bytes; a block of
  three used to leave copies of one, two and four behind). The tokenizer
  takes ASCII names, white space and its look-ahead as bytes.
- **Line breaking** (`src/layout/inline.zig`). `measure()` is asked for
  the width of the line up to each break opportunity in turn and added
  the line up from its start every time (quadratic in the length of a
  line: a fifth of layout on `article`); it now carries on from the last
  call: the items wholly before the position add the same for every
  later one, and the sum of the advances of the text item the position
  is in continues in the same order (so the same floats). Lines with tabs
  (whose advances depend on the position) are added up as before.
- **Intrinsic sizes of inline content** are two layouts (unlimited and no
  room) of content that is collected, shaped and scanned for break
  opportunities once (`layoutInlineMinMax`); they were two complete
  inline layouts.
- **Collecting inline content.** The text, DOM-position and
  collapsible-space lists are sized by a walk of the content first; plain
  text (collapsible white space, no case mapping) is appended in one
  loop without per-character growth checks; break opportunities are
  found item by item instead of through per-character style arrays; the
  per-line lists of `buildLine()` are kept from line to line; lines
  without a right-to-left character anywhere in the content skip the
  bidi scan; `Ctx.fontFor()` remembers the last style it was asked for.
- The per-thread scratch arena of inline layout allocates without atomic
  operations (`ChunkArena.unshared`).

  Layout with these (best of 5 interleaved runs of `bench --iters 20`,
  before → after; one thread in brackets): `article` 2.58 → 1.68 ms
  (2.44 → 1.68), `dashboard` 8.42 → 6.66 (7.20 → 5.86), `bigtable` 5.95
  → 4.82 (6.00 → 4.88), `d20` 8.57 → 7.46 (13.1 → 11.3), `flat1000` 1.51
  → 1.21, `app` 2.97 → 2.30, `portal` 30.3 → 21.9 (42.3 → 33.6).
- The user-agent sheet's selector index is built with the sheet
  (`cascade.indexSheet`) and shared by every document.
- **Floats and the layout cache.** A block's content layout record keeps
  the floats that reach it (bottom below its tentative top), relative to
  its origin, and the floats it placed (`FloatIO`): with the same floats
  around it, it is reused and its own floats are put back in the
  formatting context's space (Blink keeps the exclusion space with its
  layout results the same way). Not for boxes with negative vertical
  margins inside (`Box.has_neg_margin`), whose content can reach above
  their top.
- Collapsed table borders find neighbouring cells through a slot map
  (was a scan of all cells per side of each cell).
- Collapsible white space between block-level siblings is not built as
  boxes (the builder looks ahead in the DOM; `fixBlockContainer` would
  drop it), which was most of the boxes built anew per DOM mutation on
  `d20`.
- **Flex measure layouts are complete layouts** (`flex.contentHeightAt`).
  A column flex item's content height was measured with a reduced
  layout (`intrinsic_pass`: no alignment, floats taken as atomic inlines,
  no text-box-trim), so its record could not answer the final layout of
  anything inside it. It is now a full layout flagged `measuring`, as in
  Blink, where the flex algorithm lays a column item out in the
  `kMeasure` cache slot: the final layout of the item's content hits the
  layout cache. This also fixed the measured heights of column items with
  floats or `text-box-trim` inside, which now match Edge.
- **Block-size-only changes resize instead of laying out**
  (`resizeKept`). A block formatting context root laid out before with
  inputs that differ only in its forced heights (a flex or grid item
  measured, then stretched) keeps its content layout and only gets its
  new height, when nothing in its content reads its definite height
  (`contentIgnoresOwnHeight`: percentage heights or offsets, replaced and
  aspect-ratio children, through inline boxes and anonymous blocks) and
  `align-content` doesn't move the content. Flex, grid, multi-column
  containers, fieldsets, table cells and list items are laid out again,
  as in Blink's `CalculateSizeBasedLayoutCacheStatusWithGeometry`.
- **Marker styles are memoized** by the list item's style and its
  `::marker` style (they were filled in and interned by value, a hash
  and a deep comparison of a whole style, for every list item).

  With these three (layout cache misses on `portal` 27 859 → 16 154,
  `dashboard` 5 431 → 3 930), layout (best of interleaved runs, before →
  after; one thread in brackets): `dashboard` 6.46 → 5.12 ms (5.85 →
  4.57), `portal` 22.7 → 20.9 (31.8 → 25.2), `d20` 9.15 → 8.37 (9.25 →
  8.42), `d1` 0.55 → 0.50, `article` 1.63 → 1.54; `bigtable`, `deepnest`,
  `flat1000` and `app` unchanged. Output identical on every test page
  (layout dumps at three widths, pixel hashes in both raster modes).
- **The shaping cache hashes code points as u32** (`text/engine.zig`).
  It hashed the bytes of the run's `[]u21`; a u21's fourth byte is
  padding that a store may leave as it was, so identical runs hashed
  differently, missed (on `portal` 22 458 of 28 498 misses were runs
  already cached) and were added again: the cache grew without bound
  (~1.5 MB per relayout on `portal`). Entries are now one map from the
  hash, one allocation each.
- **Inline content prepared while measuring is kept for the layout**
  (`inline.Kept` on the box's intrinsic memo, for that layout's
  `Ctx.gen`), as Blink keeps `InlineNodeData` between
  `ComputeMinMaxSizes` and `Layout`. Stored on the box rather than in a
  per-context cache (the earlier attempt, below), so forked grid items
  use it too and `d20` doesn't regress.
- **Flex and grid containers are resized too** when only their forced
  heights change and that can't alter their layout (`resizeKept`:
  `flexKeptContentHeight`, `gridKeptContentHeight`).

  These three together (best of interleaved runs, before → after; one
  thread in brackets): `dashboard` 5.11 → 4.28 ms (4.62 → 4.01), `portal`
  21.0 → 18.4 (25.2 → 22.1), `d1` 0.53 → 0.47, `app` 2.27 → 2.14, `d20`
  8.37 → 7.94, `bigtable` 4.64 → 4.47; the others within 3%. Output
  identical on every test page.
- **Grid scratch lives for one layout.** A parallel grid hands out runs
  of consecutive items, one forked context per run (joined in run order),
  rather than a fork per item, and its item lists, tracks and occupancy
  go in the per-layout temporary arena, as Blink's `GridItems` and track
  collections live only for the layout pass. Whitespace text in flex,
  grid and table boxes, which the fix-up steps always dropped, is no longer
  built (Blink's `CanHaveWhitespaceChildren`), and an empty block shares
  one empty inline layout. WebKit's grid pages: about 3 MB less, layout
  1.17 → 0.64 ms.

### Raster (`harness/raster.zig`)

- **Band-parallel rendering.** The canvas is split into bands of 16 to 64
  rows; threads take bands from a counter and run every command restricted
  to the band (commands whose bounds miss the band are skipped). Everything
  whose result depends on a whole area is computed for the whole canvas
  first, exactly as drawing would compute it, by replaying the transform,
  layer and clip state: outer and inset shadow masks, text-shadow masks,
  layers with blur/drop-shadow filters, masks or text masks (drawn and
  filtered whole, then composited band by band), image colors, glyphs and
  gradient tables. Commands that can't reach the canvas are not prepared
  (a viewport frame of a long page costs the same as of a short one).
  Display lists with `backdrop-filter` use the per-command path below.
- **Layers sized to their content.** A pre-pass over the display list
  computes each layer's device bounds (drawn content plus filter spread);
  layers used to be full-canvas buffers (380 MB each on `d20`).
- **Parallel pixel loops** (when band rendering doesn't apply, and for
  large whole-canvas work). Large fills, border bands, shadow masks, blurs,
  clip masks, layer compositing and PNG compression are split into bands
  that run on the `std.Io` thread pool. Each band writes only its own rows
  and computes every pixel exactly as before.
- **Inside spans.** Pixels whose square lies entirely inside a convex shape
  (rect, rounded rect) skip coverage computation; opaque solid fills write
  whole runs, shadow masks fill `255`, clip masks copy the parent clip.
  Pixels entirely inside a border's inner edge or an outer shadow's box are
  skipped.
- **Blend cache.** Blending remembers its last (destination, color,
  coverage) → result, and opaque full-coverage pixels are stored directly.
- **Shadows.** An outer box shadow's blur is computed on its distinct rows
  and columns only (a box's coverage mask repeats in its interior), with
  exactly the original box-blur operations; the cost follows the shadow's
  edges, not its area. Before drawing, the blurred masks of all outer
  shadows (up to 1 Mpx) are computed in parallel, one shadow per task, with
  the device areas the transforms, layers and clips will give them. Painting
  is split into bands of equal work (the rows above and below the box).
- **Gradients.** Vertical and horizontal linear gradients compute a color
  per row or column (opaque rows are stored as one run); other linear and
  radial gradients compute their LUT indices 8 pixels at a time (SIMD, same
  IEEE operations per lane). Fully transparent colors are skipped. Angles
  that are multiples of 90deg use exact directions (this moved a few
  gradient pixels by 1/255 on four test pages, which still match the
  browser). Equal gradients share one color table, built in parallel.
- **Images.** The sampled colors of an unclipped image draw are cached and
  reused by later draws of the same image whose sample coordinates are
  bitwise the same (repeated icons).
- **Glyphs.** The glyphs the display list needs are rasterized in parallel
  before drawing.
- **Borders.** When all sides with a width are solid in one color, pixels
  entirely between the edges use the precomputed 16-sample sum instead of
  16 color lookups.
- Glyph gamma is a 256-entry table instead of `pow()` per pixel.
- Large fills use ntdll's vectorized `RtlFillMemory`; compiler-rt's
  `memset` (what `@memset` becomes) stores one byte at a time, so the
  harness exports a strong `memset` that uses it.
- **PNG.** Rows use the cheapest of the None/Sub/Up filters and are deflated
  at the fastest level, in parallel chunks (each byte-aligned, combined into
  one zlib stream with `adler32_combine`).
- **Rect clips without masks.** A clip rect that contains the square of
  every pixel of its bounds (`overflow: hidden` on a box at whole pixels)
  keeps no coverage mask: drawing is restricted to the bounds, and what is
  drawn inside takes the unclipped paths (opaque runs stored, row colors of
  vertical gradients) instead of a mask lookup and a blend per pixel.
- **Corners without sampling.** A pixel square touching a corner box of a
  rounded rect used to be sampled 16 times. When its four outermost samples
  take the same branch of `rrectContains()`, the farthest sample from the
  corner's center being inside puts all 16 inside, and the nearest being
  outside puts all outside (`rrectAll`: each branch condition is a
  threshold test per coordinate, and the ellipse sum grows with the
  distance along each axis, also as rounded); only pixels the arc crosses
  are sampled. Fills, clip masks, shadow masks and borders use it.
- **Row limits.** The run of a row's pixels entirely inside a shape was
  found by classifying pixels from both ends, so every row of a shadow's
  mask classified its blur margin twice. The pixel edges grow with x, so
  the pixels whose squares don't reach the shape's rect (coverage 0) or
  touch a corner box of the row (not fully inside) form a prefix and a
  suffix found by binary search (`rowLimits`); shadow masks fill them with
  zeros, and blending a shadow skips the per-pixel test of the box there.
- **Borders.** The colors of inset, outset, groove and ridge sides (a
  luminance computation with `pow` per sample before) and dash periods are
  computed once per border. A pixel whose samples all lie between the
  edges and belong to one side (its largest relative distance below every
  other side's smallest) gets the sum of that side's color without
  sampling: solid sides of different colors, inset/outset, groove/ridge
  halves, double bands, dashes and square dots (four tests along the
  side).
- **Scaled content.** Under a scale and translation a pixel's samples
  form a grid in local coordinates (x depends on the device x only):
  four `apply()` calls instead of sixteen, rect coverage as a product of
  two counts, and the rounded-rect and border shortcuts above.
- **Gradient tables** missing from the cache are built in one parallel
  pass during planning instead of one fork-join each.
- **Opacity groups.** Compositing a layer remembers its last (source,
  destination, factor) and result, so flat areas skip the float math, and
  walks the rows by pointer.
- **Glyph planning.** Placing a text run's glyphs asked two hash maps per
  glyph (is it cached? then, after rasterizing, the bitmap): a fifth of a
  text page's raster. A 512-entry table of the glyphs placed last answers
  repeats, and a placed glyph keeps the cached bitmap or the index of its
  pending one.
- **Glyph rasterization memory.** stb_truetype takes several allocations
  per glyph, up to tens of kilobytes; with all threads rasterizing the
  glyphs of a cold page they queued for the heap. Its allocations go
  through `limn_text.glyph_scratch`, which the raster threads set to a
  per-thread cache of freed blocks (`harness/block_cache.zig`) for the
  pass.

### Interactive updates (hover, attributes, DOM mutations)

An app keeps the styles (`containers.Kept`, with the sheets' selector
index `cascade.RuleIndex`), the layout and the display list, and updates
them for each change:

1. **Restyle only what can change** (`cascade.restyleSeeds`), like a
   browser's invalidation sets. For each kind of change, what selectors
   depend on it is worked out once per sheet set (`Dependents`): only the
   element itself (the input is in subject compounds), or also its
   descendants / later siblings, of which only those with the selectors'
   subject keys can match differently. Seeded elements are restyled; below
   them an element is restyled only when its parent's style changed or it
   can match differently, and a new style equal to the old one (custom
   properties included) keeps the old object and stops there. The style
   tables are copy-on-write by pages (`style/node_map.zig`), so a restyle
   copies only the pages it writes. It reports the changed elements.
   - `:hover` (`restyleHover`): the elements whose state flips.
   - `class`, `style`, `data-*` (`restyleAttribute`).
   - Inserted or removed nodes and text changes (`restyleMutations`): new
     subtrees are styled; parents (`:empty`) and siblings (`:nth-child`
     and the like, sibling combinators) when selectors depend on
     structure; for `:has()`, the ancestors of the change that can be its
     anchors (and their subtrees or siblings when the selector needs).
     With container queries, the containers are measured again unless the
     change and every changed style are inside containers left out of the
     measurement (sealed formatting contexts, or block subtrees without
     containers when nothing becomes a float).
2. **No layout for paint-only changes** (`layout.restyle.applyPaintOnly`):
   when every change is paint-only (`style/diff.zig`), the boxes of the
   changed elements (indexed by element during layout) are pointed at the
   new styles.
3. **Display list updated in place** (`paint.update`): the list records
   the commands each unit (stacking contexts, positioned boxes, floats,
   atomic inlines) and each run (a box's decorations, an inline formatting
   context, outlines, markers, replaced content, with the stacking context
   and clips it starts in) produced; the runs and units of the changed
   boxes (and what depends on them: descendants' text decorations, legend
   backdrops) are painted again and spliced in, positions shifting by
   painting-sequence order. It reports the replaced parts.
4. **Only the damaged area redrawn** (harness `Renderer.renderDamage`):
   the area the old and new commands of the replaced parts reach is
   cleared and drawn again (band rendering restricted to its rows, with
   only what reaches it prepared; narrower than the canvas, each band is
   drawn into a buffer of its columns and copied in): the same pixels as a
   full render.
5. **Incremental layout after DOM mutations**
   (`layout.engine.relayoutDocument` with the previous layout, its styles
   and the touched nodes):
   - The box tree keeps the boxes of unchanged subtrees (block, replaced,
     control and table boxes whose node, style and children did not
     change; counter-dependent ones only when the counters they read are
     the same); only the path to each change is rebuilt.
   - Each block remembers its last two content layouts with their inputs
     (width, edges, forced and percentage-basis heights, viewport) and the
     static positions of out-of-flow boxes inside them. A kept box whose
     inputs are the same returns the result without laying its subtree
     out again. Laying out a box marks its ancestors' records stale.
     Measuring layouts (grid row sizing, flex items laid out again after
     stretching, intrinsic sizes) can use either record.
   - Only boxes whose layout cannot reach outside them are skipped: no
     sticky, vertical-writing-mode or multi-column descendants, not
     table cells or multi-column content, and either a new formatting
     context or no floats around or inside. Pending list markers prevent
     skipping.
   - Sticky offsets and absolute positions are computed again only when
     something moved (sticky offsets only in subtrees with sticky boxes,
     `Box.sticky_below`).
   - Out-of-flow boxes whose containing block, static position and
     style are the same keep their layout (`OofMemo`); static positions
     are kept on the boxes (stamped with the layout's generation) instead
     of a hash map.
   - DOM mutations restyle only the siblings that a selector depending on
     position (structural pseudo-classes, sibling combinators, `:default`
     and the like) can match (`Dependents.subj_keys`): removing an element
     from 1 000 siblings no longer restyles the other 999.
   - Measuring relayouts reuse the boxes the previous measuring layout
     left out (`Builder.reusableDropped`) instead of building them again.
   - A box whose only content is one line of start-aligned inline content
     that fits both widths keeps its layout when only its width changes
     (`sameLayoutAtWidth`: table cells after their columns changed).
   - Content of multi-column containers is cached like any other; what the
     container splits across columns is marked stale and not kept
     (`multicol.zig: split`).
   - Counter logs add up consecutive increments of a counter in their
     summaries (`CounterLog.summarize`): a reused subtree replays one
     event per counter instead of one per increment.
   - A restyle's temporary tables live in a per-thread arena kept between
     restyles instead of the heap.
   - Inserting or removing inside a sealed container still measures again
     when counters or quotes inside it can reach past it
     (`Styles.subtree`; this was a bug).
   - **Lazy positions.** A kept subtree that moved as a whole keeps its
     descendants' absolute positions and gets a shift (`Box.shift_x/y`;
     its ancestors are flagged `shift_below`); `resolvePositions` passes
     the shifts down from the root before painting or geometry queries,
     and layout reads positions through `trueAbs` (out-of-flow
     containing blocks and static positions). A removal and its re-insert
     cancel out without walking the subtrees (`deepnest` positions 0.010
     → 0.0005 ms per mutation). Off with `position: sticky` in the tree.
     `limn mutate --every-other` checks it: every other relayout is
     carried on unpainted.
   - The relayout's box index marks the nodes it entered in bit sets by
     node id instead of hash sets (`deepnest` index 0.004 → 0.002 ms).

   The old layout and old styles are read by the new ones (boxes are
   shared), so their memory has to outlive them; an app does a full
   layout now and then to let old ones go.

6. **What a class, a state or an attribute reaches** (a live document's
   updates, `View`; found on `tests/interact/appgrid.html`, where every
   class change computed all styles again and laid the page out anew,
   100 to 200 ms a frame):
   - **`:has()` is followed to its anchors.** A class, an attribute or a
     state (`:hover`, `:focus`, `:checked`...) used inside `:has()`
     restyles the ancestors of the changed element that can hold that
     `:has()` (`cascade.seedAnchors`, `Dependents.has_entries`), with their
     subtrees or later siblings when the selector goes on from there. Only
     form states were followed before: with one `.row:has(.sel)` rule in a
     sheet, any class change anywhere restyled the document, and with
     `:has(:hover)` every move of the mouse did. Still computed in full:
     `:has()` with sibling arguments, `:has()` in `:has()`, arguments that
     reach above the anchor (`:has(:is(.dark .x))`), `:has()` inside
     `:nth-child(of)` (`cascade.hasFollowed`).
   - **Class names one by one.** A `class` attribute restyles what the
     selectors naming the classes it gained or lost reach
     (`cascade.restyleAttributes`, `Feature.class`), as a browser's class
     invalidation sets do, not what any class selector reaches: `.on`
     toggled on a tab's panel doesn't match the 22 000 elements under it
     again because the sheet has `.a .b` rules, and a class no selector
     names restyles nothing.
   - **`+` reaches one sibling.** `.sel + .row` restyles the next sibling
     of the element that gained `.sel`, `~` all the later ones
     (`Dependents.span`); every later sibling was restyled for either
     (2 000 rows for one).
   - **A frame's attribute changes are one restyle** (they were one each:
     the chain of styles a view keeps grew by one per class change, and a
     view starts over when it is 1 024 long).
   - `hidden` restyles the element (it is a presentational hint; with
     container queries in play, the document as before), and `disabled`
     the element with what's in it, what `:disabled`, `:enabled`,
     `:read-only` and `[disabled]` selectors relate it to and the validity
     of the forms and fieldsets around it; both restyled the document.
   - `:has()` is worked out once per anchor in a restyle
     (`selector.HasCache`): `.cards:has(.card:hover) .card .meta` walked
     the cards' subtree for each `.meta`.
   - **A state inside `:not()` or `:is()` keeps its compound's keys**
     (`featureDependents`, `Dependents.rel_keys`): with
     `.card:not(:hover) .meta`, only a `.card` whose hover flips restyles
     what's below it, as for `.card:hover .meta` (Blink: only elements
     that matching tested `:hover` on, `ChildrenOrSiblingsAffectedByHover`).
     Any element did before: opening or closing a modal dialog on
     `appgrid-boards` and `-form` takes the hover from the page (`<html>`
     and `<body>` too), and each did a walk of the 31 000 elements
     restyling the 5 000 with a hover selector's subject (style 9.6 → 0.4
     ms an action).
   - **A state change leaves out the anchors whose `:has()` finds the
     same** (`cascade.hasStateUnchanged`): for an argument of one compound
     below the anchor, only the elements whose state flips can match it
     differently, so when one of them matches before and one after (the
     pointer moving from card to card under `.cards:has(.card:hover)`), or
     none either time, the anchor and what depends on it aren't restyled
     (480 elements on `appgrid-boards`). Blink invalidates such anchors
     with their dependents (`StyleEngine::InvalidateElementAffectedByHas`).
   - **A flipped state restyles the element only if a selector can use it
     there** (`Dependents.own_keys`): the keys of the subject compounds
     using the state, as Blink's `AffectedByHover`/`AffectedByActive`
     flags; a press flipped `:active` for every ancestor of the button and
     restyled them all for `.btn:active`. `:focus` and `:focus-visible`
     (the UA's focus ring rule) only reach the focused elements, which are
     always restyled.
7. **More changes are paint-only** (`style/diff.zig`): outlines (a focus
   ring: every Tab laid the page out and built its list again), `visibility`
   between hidden and visible (row actions shown on hover), text decoration
   lines (links underlined on hover; the inline content below the element
   repaints, `restyle.appendInlineContexts`), `cursor`, `pointer-events`
   and `user-select`, and the background of a button, field or select
   (point 11). For that:
   - An outline's run leaves the clips pushed as it found them
     (`Painter.restoreClips`): a focus ring that comes or goes in a
     scroller changes no command after it, so its run is painted again by
     itself. (Lists with outlines in clipped boxes have a few more clip
     commands than before; the pixels are the same.)
   - Parts of changed sizes are spliced into the list in place, each kept
     stretch of commands moving by the changes before it
     (`paint.updateDamage`): hovering from one row to the next hides two
     buttons and shows two, and only the commands between them move. With
     more than one part the whole list was copied into a new array, in the
     list's arena, at every update.
   - Under a transform these still lay out and build the list anew: what
     the harness's renderer draws of a scaled outline through a damage
     rectangle differs in rounding from drawing it whole. Inside a filtered
     box the damage is everything (a blur spreads the change).
8. **The display list survives a relayout that moves nothing**
   (`paint.updateRelayout`). Text that changes and still fits where it was
   (a counter, a price, a clock, a status with its class) needs a layout,
   which builds new boxes for the changed elements and their ancestors and
   reuses the rest. When every box built anew stands where the previous box
   of its node stood, as large, and what was reused didn't move
   (`layout.Track`: the relayout notes what it reused, as it was), the new
   boxes take the previous ones' places in the list's records and the
   inline content they hold is painted again in place, as for a paint-only
   change: the frame reports damage, not a new list. Otherwise the list is
   built anew, as before. Not updated in place: inserted or removed nodes,
   boxes that moved or changed size (inline boxes and atomic inlines may:
   they are painted with their line; anonymous blocks of inline content
   are matched by their place), table parts, markers, sticky boxes on the
   path.
9. **Bindings by key.** `View.setBinding` finds a key's bindings in a table
   (`View.bind_groups`); it copied and scanned all of them for every key
   set (4 000 bindings, 96 keys a frame: 0.8 ms).
10. **Scrolling a scroll container** rewrites the list's scroll and sticky
    translations through an index of where they are (it read every command
    at every scroll), and moves the hit-test cache's rectangles of what
    scrolled (`hit.Cache.scrolled`) instead of forgetting all of them: the
    hit test after a wheel turn worked every run's rectangle out again.
11. **One display list a frame for overlays** (`View.flushLayout`).
    - What updates between frames to read the layout (a dialog or popover
      opening or closing before its focus moves, `focusElement`, `click`,
      Tab, scrolling into view) brings the styles and the layout up to
      date; a list that has to be built anew is marked stale
      (`View.list_stale`) and built at the frame or at the next hit test
      (hit testing reads the list's runs), not at each step. As in Blink,
      where focus and script need a clean layout, hit tests stop before
      paint (`LocalFrameView::UpdateAllLifecyclePhasesExceptPaint`) and
      only the frame's lifecycle update paints. Updates while the list is
      stale don't update it in place.
    - A button's, field's or select's background is paint-only
      (`restyle.Checker.compute`): it decides whether the native look is
      drawn (`control.isStyledControl`), which only painting reads, in the
      control's own decorations. Hovering and pressing a styled button laid
      the page out and built its list anew (`appgrid`: 8 ms of list each
      time). An `<option>`'s still builds the list (its select draws it).
12. **A list built again copies what didn't change** (`paint.buildWith`
    with the list before; Chromium's paint controller copies the cached
    display items of an unchanged subsequence, `PaintController::
    UseCachedSubsequenceIfPossible`). A build records, for each box with
    more than one text in it, what its subtree painted in each phase of
    its stacking context's painting (`Span`: the commands, runs, units
    and painting events of its backgrounds and borders, of its inline
    content and of its outlines; the clips pushed as it began and ended;
    the floats and the positioned descendants it holds). After a relayout
    (a row's border appears, an item is inserted), the next build copies a
    part instead of painting it when the subtree was reused by the layout
    with its content layout kept (`Box.gen`, `clean_gen`), is as large,
    and begins with the same clips (only the subtree's own are pushed and
    popped in it): the commands (moved with the box when that is exact: in
    one binade below 2^17 px, whole pixels for pixel-snapped clips and
    tiles), the runs given back to their boxes with the clips around them,
    the units with their ranges. Not copied: parts painting what depends on
    more than the subtree (fixed backgrounds, legends' backdrops), boxes
    to repaint (form states, carets), outlines that paint something, the
    root's children; nothing after an update in place, or when images or
    non-style attributes changed. The list's arrays are the build's
    buffers (two, alternating) instead of a copy in its arena, and the
    arenas of the lists copied from are kept (32 at most, then a list is
    painted anew). On `appgrid` `select` and `feed` 99% of the commands are
    copied: an action went from 7.7 / 9.2 ms to 1.8 / 2.9 ms (see
    `interbench --why`, `--no-reuse` and `--verify`, which compares each
    frame's list and its records with one built from scratch).

Per change, style + layout + display list (and raster):

| Change | Page | full | fast |
|---|---|---:|---:|
| hover | `d1` | 3.8 ms (raster 8.3) | 0.10 ms (raster 0.07) |
| hover | `d20` | 54 ms (raster 142) | 0.25 ms (raster ~0) |
| attribute | `d1` | 3.0 ms | 0.07 ms |
| attribute | `d20` | 49 ms | 0.48 ms |
| mutation: styles | `d1` | 0.45 ms | 0.085 ms |
| mutation: styles | `d20` | 5.5 ms | 1.0 ms |
| mutation: layout | `d1` | 1.14 ms | 0.28 ms |
| mutation: layout | `d20` | 26.7 ms | 2.6 ms |

(Mutations: `limn mutate`, 2 500 on `d1`, 393 on `d20` with `--limit
60`; under host load, so the absolute numbers are a little high.)

Checks (each fast result against a full computation): `limn hover
<page> [--chain]` (`--chain` carries the fast results on, as an app
does), `limn attrs <page>` and `limn mutate <page>` (removes and
re-inserts each element, inserts and removes a copy, changes text; the
styles of every element must equal a full computation's, and the display
list of the incremental layout a fresh layout's). Over all test pages:
16 387 hover moves, 39 061 attribute changes (10 321 with paint changes,
9 124 updated in place, 13 126 damage redraws) and 78 808 mutations
(styles and layout, including adversarial container-query, float and
positioning pages; again with `--every-other`), all
identical.

### Tests

- `tests/reftest.zig` checks each page at each width as a separate job on
  all hardware threads (each worker has its own fonts) and reports in page
  order; comparison images are compressed in parallel.

## Measured and not worth doing

Upper bounds measured with temporary instrumentation (best case = the
whole cost disappears):

- Restyling only size-container subtrees in the second style pass: 71 of
  398 elements of `d1` are outside containers, so at most ~0.16 ms (the
  second cascade is ~0.9 ms); at most ~1 ms on `d20`.
- Reusing blurred masks of identical shadows: all outer-shadow work is
  ~0.5 ms of wall time on `d1` and at most ~8 ms (5%) on `d20`.
- Font loading on a cold run: ~6 MB of font files, at most ~2-3 ms.
- More parallel layout: the remaining time is the font-backend lock; at
  most ~1 ms on `d1` would need a thread-safe font backend.
- Keeping the prepared inline content (items, text, advances, break
  opportunities) of a box from its intrinsic sizing for the layout of
  the box that follows (a cache per layout context, read by forks, the
  content checked to be unchanged; output identical): layout −8% on
  `portal` and −3 to −6% on `dashboard`, nothing on `bigtable` (short
  cells: the copies cost what collecting does) and +6% on `d20` in
  parallel (a cache per forked grid item), for 30 bytes per character of
  transient memory. Not kept.

- Keeping the content layouts of the ancestors of sticky boxes
  (`Box.has_uncontained`; a sticky header in a scroller makes the scroller
  and everything around it lay out its children at every pass of the flex
  and grid containers above): tried on `tests/interact/appgrid.html`, the
  layout of an update stayed at 1.2 to 1.6 ms either way.

Not done for live documents: a list updated in place when boxes move
(it is built again, copying what didn't change: point 12; the commands
hold absolute positions and the clips between runs belong to no run),
text changes in table cells (cells are laid out with their table),
a relayout that only changes a box's forced height (a block with 2 000
reused children is still walked once per flex or grid pass above it), and
a command list that isn't one array (a part that changes size moves every
command after it: 0.3 to 0.6 ms of a focus ring's frame on that page).

Raster experiments built behind a switch, measured with it on and off in
the same executable, and removed (stress page sections and `d1`,
`dashboard`, `article`, whole page on 16 threads / 1 thread):

- Remembering the blend of each glyph coverage byte on the pixel it last
  met (text lands on flat backgrounds): text section 9.3 / 42.8 ms with,
  8.9 / 42.0 ms without; `article` redraw 0.43 ms both ways.
- The same for a shadow's mask values: shadows section 7.9 / 46.5 ms
  with, 8.2 / 46.7 ms without.
- Per-row runs of full coverage in rounded clip masks, so fills inside
  take the unclipped paths: clips section 4.5 / 27.2 ms with, 5.0 / 29.1
  and 4.5 / 28.0 ms without (two runs); gradients and images within 2%.
- A per-thread cache of freed blocks for the band renderers' clip masks
  and layers, and for the planning tasks' coverage masks and blur
  planes: within the noise on every page (the per-thread cache is kept
  for stb_truetype's memory only, where it gives 7-10% on cold text).

Raster changes measured against the build before them (whole page, 16
threads, best of interleaved runs) and not kept:

- Clearing each band just before drawing it (canvas allocated uncleared,
  as cc clears each tile at playback): `portal` −22%, `d20` −18%,
  `dashboard` −11%, but `app` +16% and `flat1000` +13% (mostly blank
  canvases, where one large parallel fill was cheaper).
- Skipping whole push/pop groups whose drawn bounds miss a band (cc's
  R-tree search of op rects): `portal` −4.5%, `d20` −3%, `app` +10%,
  `bigtable` +7%.
- An 8-lane glyph blit with the same per-lane IEEE operations: −21% on
  `article` with one thread, nothing measurable on 16.

Also measured, for later: keeping arena chunks across documents (a
process-wide chunk cache; page faults on fresh memory are 18-30% of
layout) gives −17 to −30% layout from the second document on; the
layout arena's atomic bump protects nothing (no concurrent allocations:
forks use `ForkAllocator`), worth −2 to −5%.

Not done: evaluating container queries during layout as browsers do
(container subtrees styled when the container is laid out; it needs
boxes rebuilt during layout), incremental layout inside the boxes that
must be laid out again (an inline formatting context is laid out whole;
anything that can reach outside its box, such as floats next to it,
sticky or multi-column content, is laid out with its ancestors) and a GPU
renderer for consumers.

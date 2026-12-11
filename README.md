# Limn

An HTML and CSS engine in Zig, for building UIs inside your own app.

Limn lays out the page and gives you a list of drawing commands. You draw
them with your own renderer. No JavaScript.

## Build

Needs Zig 0.16.0+.

```sh
zig build test                                              # run the tests
zig build run -- view tests/pages/destiny2-inventory.html   # open a page
zig build lib                                               # build the C library
```

## Performance

The usual browser benchmarks (Speedometer, MotionMark, JetStream,
StyleBench) do their work in JavaScript, so they can't run on Limn. The
closest standard workloads with no JavaScript are the pages of WebKit's
own [PerformanceTests](https://github.com/WebKit/WebKit/tree/main/PerformanceTests):
`Parser/html5-full-render` (the HTML5 spec on one page) and the `Layout`
tests. WebKit's runner lays those pages out repeatedly from a script; we
load the same pages with their scripts removed (`node tools/webkitperf.mjs
<dir>` fetches them and makes the static versions) and time one load in
each engine with `node tools/vsedge.mjs`. These are WebKit's pages measured
our way, not WebKit's official scores.

Limn against Edge 158 on a Ryzen 7 9800X3D (16 threads), Windows 11,
December 2026; medians of 3 runs. Time is one load of the page: parse +
CSS, style, layout and paint (lower is better).

| page | Limn (ms) | Edge (ms) | Limn vs Edge | Limn (MB) | Edge (MB) | memory |
|---|---:|---:|---|---:|---:|---|
| html5-full-render (HTML5 spec) | 338 | 714 | **2.1× faster** | 395 | 502 | **1.3× less** |
| fixed-grid-lots-of-data | 3.26 | 8.40 | **2.6× faster** | 14.8 | 17.3 | **1.2× less** |
| fixed-grid-lots-of-stretched-data | 3.30 | 8.16 | **2.5× faster** | 15.4 | 16.8 | **1.1× less** |
| auto-grid-lots-of-data | 3.34 | 9.43 | **2.8× faster** | 14.9 | 17.4 | **1.2× less** |
| flexbox-lots-of-data ¹ | 1.06 | 2.17 | **2.1× faster** | 8.30 | 15.5 | **1.9× less** |
| chapter-reflow | 1.40 | 3.69 | **2.6× faster** | 8.10 | 15.0 | **1.9× less** |
| complex-columns | 1.51 | 4.13 | **2.7× faster** | 8.20 | 16.2 | **2.0× less** |
| fixed-pitch-arbitrary-break-long-text | 2.01 | 3.66 | **1.8× faster** | 8.10 | 16.7 | **2.1× less** |
| JapaneseLineLayout ² | 10.7 | 579 | **54.2× faster** | 13.7 | 32.9 | **2.4× less** |
| LineLayoutJapanese ² | 0.62 | 3.98 | **6.4× faster** | 7.20 | 16.9 | **2.3× less** |
| chinese-line-breaking ² | 1.18 | 2.86 | **2.4× faster** | 7.20 | 14.8 | **2.1× less** |
| ArabicLineLayout ² | 0.56 | 2.91 | **5.2× faster** | 7.30 | 13.9 | **1.9× less** |

Limn loads every page faster, 1.8× to 2.8× on the pages where both
engines draw the same text, and uses less memory on all 12.

¹ The test's rows sit in a `display: none` element, so neither engine
lays much out.
² Limn's fallback font for these scripts can differ from Edge's (on
`JapaneseLineLayout` it does, with tighter lines), so the text isn't
laid out identically, and the ratios on these pages say less.

<details>
<summary>By stage (Limn / Edge, ms; the lower in bold)</summary>

| page | parse + CSS | style | layout | paint |
|---|---:|---:|---:|---:|
| html5-full-render (HTML5 spec) | **52.8** / 68.5 | **25.3** / 146 | **194** / 334 | **65.9** / 165 |
| fixed-grid-lots-of-data | **1.01** / 2.63 | **0.88** / 2.33 | **0.68** / 1.43 | **0.69** / 2.00 |
| fixed-grid-lots-of-stretched-data | **1.00** / 2.71 | **0.79** / 2.36 | **0.81** / 1.44 | **0.70** / 1.66 |
| auto-grid-lots-of-data | **1.02** / 2.76 | **0.94** / 2.34 | **0.68** / 2.62 | **0.70** / 1.72 |
| flexbox-lots-of-data ¹ | **0.70** / 0.96 | 0.35 / **0.11** | – | – |
| chapter-reflow | **0.12** / 0.16 | **0.10** / 0.16 | **1.03** / 1.52 | **0.15** / 1.84 |
| complex-columns | **0.08** / 0.13 | **0.03** / 0.09 | **1.37** / 2.44 | **0.03** / 1.47 |
| fixed-pitch-arbitrary-break-long-text | **0.11** / 0.15 | **0.06** / 0.08 | **1.66** / 1.73 | **0.18** / 1.69 |
| JapaneseLineLayout ² | 1.30 / **0.28** | **0.06** / 0.12 | **8.62** / 567 | **0.71** / 12.1 |
| LineLayoutJapanese ² | **0.09** / 0.10 | **0.05** / 0.10 | **0.42** / 2.09 | **0.06** / 1.69 |
| chinese-line-breaking ² | 0.16 / **0.09** | **0.06** / 0.08 | **0.84** / 1.27 | **0.12** / 1.41 |
| ArabicLineLayout ² | **0.10** / 0.12 | **0.05** / 0.11 | **0.38** / 1.11 | **0.03** / 1.57 |

Edge is faster at parsing the CJK pages and at styling content inside
`display: none` (it skips it; Limn doesn't).

</details>

Edge's times come from its main thread's trace events (best of 5 loads);
Limn's from `limn bench` (best of 10). Memory is the private working set
of the whole Limn process after drawing, against Edge's renderer process.
[docs/performance.md](docs/performance.md) has more pages, interaction
timings and how each stage is made fast.

## Docs

- [Drawing the display list](docs/renderer.md)
- [Input and events](docs/interaction.md)
- [Supported CSS](docs/css-properties.md) and [HTML](docs/html-elements.md)

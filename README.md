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
zig build lint                                              # zig fmt + zlinter + house rules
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
| html5-full-render (HTML5 spec) | 343 | 751 | **2.2× faster** | 395 | 507 | **1.3× less** |
| fixed-grid-lots-of-data | 2.85 | 10.6 | **3.7× faster** | 14.8 | 17.3 | **1.2× less** |
| fixed-grid-lots-of-stretched-data | 2.96 | 9.32 | **3.2× faster** | 15.6 | 16.8 | **1.1× less** |
| auto-grid-lots-of-data | 2.91 | 11.2 | **3.9× faster** | 15.0 | 17.3 | **1.1× less** |
| flexbox-lots-of-data ¹ | 0.95 | 2.33 | **2.5× faster** | 8.40 | 12.8 | **1.5× less** |
| chapter-reflow | 1.34 | 4.51 | **3.4× faster** | 8.10 | 14.9 | **1.8× less** |
| complex-columns | 1.47 | 4.89 | **3.3× faster** | 8.00 | 18.9 | **2.4× less** |
| fixed-pitch-arbitrary-break-long-text | 1.87 | 4.52 | **2.4× faster** | 8.30 | 16.8 | **2.0× less** |
| JapaneseLineLayout ² | 9.14 | 602 | **65.8× faster** | 13.6 | 32.0 | **2.4× less** |
| LineLayoutJapanese ² | 0.53 | 5.09 | **9.6× faster** | 7.30 | 14.2 | **1.9× less** |
| chinese-line-breaking ² | 1.00 | 3.29 | **3.3× faster** | 7.20 | 14.9 | **2.1× less** |
| ArabicLineLayout ² | 0.49 | 2.86 | **5.8× faster** | 7.30 | 13.7 | **1.9× less** |

Limn loads every page faster, 2.2× to 3.9× on the pages where both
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
| html5-full-render (HTML5 spec) | **43.5** / 74.7 | **28.0** / 149 | **201** / 352 | **69.8** / 175 |
| fixed-grid-lots-of-data | **0.78** / 3.37 | **0.72** / 2.45 | **0.68** / 1.50 | **0.67** / 3.30 |
| fixed-grid-lots-of-stretched-data | **0.79** / 3.05 | **0.72** / 2.40 | **0.78** / 1.53 | **0.67** / 2.35 |
| auto-grid-lots-of-data | **0.78** / 3.41 | **0.74** / 2.51 | **0.71** / 2.73 | **0.68** / 2.58 |
| flexbox-lots-of-data ¹ | **0.57** / 0.95 | 0.37 / **0.13** | – | – |
| chapter-reflow | **0.07** / 0.26 | **0.10** / 0.18 | **1.03** / 1.98 | **0.14** / 2.09 |
| complex-columns | **0.02** / 0.18 | **0.03** / 0.11 | **1.39** / 2.81 | **0.03** / 1.80 |
| fixed-pitch-arbitrary-break-long-text | **0.03** / 0.19 | **0.06** / 0.12 | **1.62** / 1.93 | **0.16** / 2.29 |
| JapaneseLineLayout ² | **0.11** / 0.36 | **0.06** / 0.14 | **8.27** / 588 | **0.70** / 12.9 |
| LineLayoutJapanese ² | **0.02** / 0.17 | **0.05** / 0.14 | **0.40** / 2.54 | **0.06** / 2.25 |
| chinese-line-breaking ² | **0.03** / 0.13 | **0.06** / 0.11 | **0.80** / 1.38 | **0.11** / 1.67 |
| ArabicLineLayout ² | **0.02** / 0.16 | **0.05** / 0.15 | **0.39** / 1.17 | **0.03** / 1.38 |

Edge is faster only at styling content inside `display: none` (it skips
it; Limn doesn't).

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
- [Lint rules](docs/linting.md)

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
| html5-full-render (HTML5 spec) | 341 | 724 | **2.1× faster** | 401 | 499 | **1.2× less** |
| fixed-grid-lots-of-data | 4.30 | 8.10 | **1.9× faster** | 31.0 | 17.4 | 1.8× more |
| fixed-grid-lots-of-stretched-data | 4.67 | 8.04 | **1.7× faster** | 31.8 | 16.9 | 1.9× more |
| auto-grid-lots-of-data | 4.21 | 9.32 | **2.2× faster** | 30.8 | 20.1 | 1.5× more |
| flexbox-lots-of-data ¹ | 1.00 | 2.12 | **2.1× faster** | 8.90 | 13.1 | **1.5× less** |
| chapter-reflow | 1.35 | 3.74 | **2.8× faster** | 8.50 | 14.8 | **1.7× less** |
| complex-columns | 1.51 | 4.27 | **2.8× faster** | 8.30 | 16.3 | **2.0× less** |
| fixed-pitch-arbitrary-break-long-text | 1.94 | 3.55 | **1.8× faster** | 8.40 | 16.8 | **2.0× less** |
| JapaneseLineLayout ² | 10.4 | 584 | **56.3× faster** | 14.0 | 32.4 | **2.3× less** |
| LineLayoutJapanese ² | 0.59 | 4.02 | **6.8× faster** | 7.60 | 14.2 | **1.9× less** |
| chinese-line-breaking ² | 1.09 | 2.80 | **2.6× faster** | 7.60 | 15.0 | **2.0× less** |
| ArabicLineLayout ² | 0.58 | 2.58 | **4.5× faster** | 7.60 | 13.8 | **1.8× less** |

Limn loads every page faster, 1.7× to 2.8× on the pages where both
engines draw the same text. It uses less memory on 9 of the 12; Edge uses
less on the three grid pages (17 to 20 MB against 31).

¹ The test's rows sit in a `display: none` element, so neither engine
lays much out.
² Limn's fallback font for these scripts can differ from Edge's (on
`JapaneseLineLayout` it does, with tighter lines), so the text isn't
laid out identically, and the ratios on these pages say less.

<details>
<summary>By stage (Limn / Edge, ms; the lower in bold)</summary>

| page | parse + CSS | style | layout | paint |
|---|---:|---:|---:|---:|
| html5-full-render (HTML5 spec) | **51.7** / 70.8 | **24.6** / 147 | **197** / 343 | **67.1** / 163 |
| fixed-grid-lots-of-data | **1.01** / 2.70 | **1.35** / 2.34 | **1.17** / 1.43 | **0.77** / 1.63 |
| fixed-grid-lots-of-stretched-data | **1.03** / 2.64 | **1.44** / 2.32 | 1.44 / **1.41** | **0.76** / 1.68 |
| auto-grid-lots-of-data | **1.01** / 2.71 | **1.27** / 2.36 | **1.17** / 2.59 | **0.76** / 1.66 |
| flexbox-lots-of-data ¹ | **0.68** / 0.94 | 0.31 / **0.11** | – | – |
| chapter-reflow | **0.11** / 0.17 | **0.09** / 0.17 | **1.01** / 1.52 | **0.14** / 1.88 |
| complex-columns | **0.08** / 0.14 | **0.02** / 0.10 | **1.38** / 2.46 | **0.03** / 1.58 |
| fixed-pitch-arbitrary-break-long-text | **0.11** / 0.14 | **0.05** / 0.08 | **1.62** / 1.69 | **0.16** / 1.64 |
| JapaneseLineLayout ² | 1.29 / **0.29** | **0.06** / 0.12 | **8.34** / 569 | **0.68** / 13.8 |
| LineLayoutJapanese ² | **0.09** / 0.11 | **0.04** / 0.11 | **0.40** / 2.02 | **0.06** / 1.78 |
| chinese-line-breaking ² | 0.15 / **0.09** | **0.04** / 0.08 | **0.79** / 1.28 | **0.11** / 1.36 |
| ArabicLineLayout ² | **0.10** / 0.11 | **0.05** / 0.11 | **0.40** / 1.13 | **0.03** / 1.23 |

Edge is faster at laying out `fixed-grid-lots-of-stretched-data`, at
parsing the CJK pages, and at styling content inside `display: none`
(it skips it; Limn doesn't).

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

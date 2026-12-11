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
| html5-full-render (HTML5 spec) | 344 | 715 | **2.1× faster** | 422 | 503 | **1.2× less** |
| fixed-grid-lots-of-data | 4.35 | 8.05 | **1.9× faster** | 31.1 | 17.4 | 1.8× more |
| fixed-grid-lots-of-stretched-data | 4.70 | 8.09 | **1.7× faster** | 32.5 | 16.9 | 1.9× more |
| auto-grid-lots-of-data | 4.61 | 9.35 | **2.0× faster** | 31.4 | 17.4 | 1.8× more |
| flexbox-lots-of-data ¹ | 1.06 | 2.11 | **2.0× faster** | 8.70 | 12.8 | **1.5× less** |
| chapter-reflow | 1.36 | 3.72 | **2.7× faster** | 8.40 | 14.8 | **1.8× less** |
| complex-columns | 1.50 | 4.14 | **2.8× faster** | 8.40 | 16.2 | **1.9× less** |
| fixed-pitch-arbitrary-break-long-text | 1.91 | 3.64 | **1.9× faster** | 8.50 | 19.5 | **2.3× less** |
| JapaneseLineLayout ² | 10.6 | 580 | **54.8× faster** | 13.9 | 32.8 | **2.4× less** |
| LineLayoutJapanese ² | 0.61 | 3.92 | **6.4× faster** | 7.50 | 14.3 | **1.9× less** |
| chinese-line-breaking ² | 1.11 | 2.87 | **2.6× faster** | 7.50 | 15.0 | **2.0× less** |
| ArabicLineLayout ² | 0.58 | 2.90 | **5.0× faster** | 7.60 | 13.7 | **1.8× less** |

Limn loads every page faster, 1.7× to 2.8× on the pages where both
engines draw the same text. It uses less memory on 9 of the 12; Edge uses
less on the three grid pages (about 17 MB against 31).

¹ The test's rows sit in a `display: none` element, so neither engine
lays much out.
² Limn's fallback font for these scripts can differ from Edge's (on
`JapaneseLineLayout` it does, with tighter lines), so the text isn't
laid out identically, and the ratios on these pages say less.

<details>
<summary>By stage (Limn / Edge, ms; the lower in bold)</summary>

| page | parse + CSS | style | layout | paint |
|---|---:|---:|---:|---:|
| html5-full-render (HTML5 spec) | **52.3** / 69.8 | **25.0** / 144 | **198** / 340 | **69.0** / 161 |
| fixed-grid-lots-of-data | **1.02** / 2.63 | **1.35** / 2.38 | **1.23** / 1.44 | **0.75** / 1.60 |
| fixed-grid-lots-of-stretched-data | **1.02** / 2.65 | **1.38** / 2.30 | 1.56 / **1.41** | **0.74** / 1.73 |
| auto-grid-lots-of-data | **1.02** / 2.67 | **1.55** / 2.41 | **1.27** / 2.64 | **0.77** / 1.63 |
| flexbox-lots-of-data ¹ | **0.69** / 0.95 | 0.37 / **0.11** | – | – |
| chapter-reflow | **0.12** / 0.17 | **0.09** / 0.16 | **1.01** / 1.52 | **0.14** / 1.87 |
| complex-columns | **0.08** / 0.13 | **0.02** / 0.09 | **1.37** / 2.44 | **0.03** / 1.48 |
| fixed-pitch-arbitrary-break-long-text | **0.09** / 0.15 | **0.05** / 0.09 | **1.61** / 1.71 | **0.16** / 1.69 |
| JapaneseLineLayout ² | 1.29 / **0.29** | **0.07** / 0.12 | **8.56** / 567 | **0.66** / 12.1 |
| LineLayoutJapanese ² | **0.09** / 0.10 | **0.04** / 0.10 | **0.42** / 2.06 | **0.06** / 1.66 |
| chinese-line-breaking ² | 0.15 / **0.10** | **0.04** / 0.09 | **0.81** / 1.26 | **0.11** / 1.42 |
| ArabicLineLayout ² | **0.10** / 0.11 | **0.05** / 0.12 | **0.40** / 1.17 | **0.03** / 1.50 |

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

# Supported HTML Elements

The set of HTML elements this library supports. It is based on the
[MDN element reference](https://developer.mozilla.org/en-US/docs/Web/HTML/Reference/Elements),
minus deprecated/obsolete elements and ones that are very uncommon on real pages.

This library is HTML + CSS only: **no JavaScript**. That has a few consequences:

- Scripting is always disabled, so `<noscript>` content **is** rendered.
- `<script>` is parsed (so its contents don't leak into the page) but never executed.
- Interactive state (form values, `<details>` open/closed, focus) lives in the
  document and is changed by the consumer feeding input events in, not by scripts.

The "Default display" column is the `display` value from the user-agent
stylesheet, which is the first thing layout needs to know about an element.

## Document & metadata

| Element    | Default display | Notes |
|------------|-----------------|-------|
| `<html>`   | `block`         | Root element. |
| `<head>`   | `none`          | |
| `<title>`  | `none`          | Escapable raw text. Exposed to the consumer (window title). |
| `<base>`   | `none`          | Void. `href` sets the base URL for relative URL resolution. |
| `<link>`   | `none`          | Void. Only `rel="stylesheet"` matters; the consumer fetches the resource. |
| `<meta>`   | `none`          | Void. Only `charset` (and maybe `viewport`) matter. |
| `<style>`  | `none`          | Raw text. Source of author CSS. |
| `<body>`   | `block`         | UA `margin: 8px`. |

## Parsed but not rendered

| Element      | Default display | Notes |
|--------------|-----------------|-------|
| `<script>`   | `none`          | Raw text. Never executed. |
| `<template>` | `none`          | Contents are inert and never rendered. |
| `<noscript>` | `inline`        | Rendered like a normal element, since scripting is always off. |

## Content sectioning

All `block`. Most need nothing beyond the UA stylesheet.

| Element                     | Notes |
|-----------------------------|-------|
| `<article>`                 | |
| `<aside>`                   | |
| `<nav>`                     | |
| `<section>`                 | |
| `<main>`                    | |
| `<header>`                  | |
| `<footer>`                  | |
| `<address>`                 | UA `font-style: italic`. |
| `<h1>` – `<h6>`             | UA font sizes, bold, vertical margins. `<h1>` sizes change when nested in sectioning elements. |
| `<hgroup>`                  | |
| `<search>`                  | New but trivial: a plain block. |

## Text content

| Element        | Default display | Notes |
|----------------|-----------------|-------|
| `<div>`        | `block`         | |
| `<p>`          | `block`         | `1em` vertical margins. Optional end tag. |
| `<blockquote>` | `block`         | `margin: 1em 40px`. |
| `<pre>`        | `block`         | `white-space: pre`, monospace. A leading newline is dropped by the parser. |
| `<hr>`         | `block`         | Void. Inset border, `margin: 0.5em auto`. |
| `<ul>`         | `block`         | `list-style-type: disc`, `padding-inline-start: 40px`. |
| `<ol>`         | `block`         | `list-style-type: decimal`. `start`, `reversed`, `type` attributes. |
| `<menu>`       | `block`         | Rendered exactly like `<ul>`. |
| `<li>`         | `list-item`     | Generates a `::marker`. `value` attribute on `<ol>` items. |
| `<dl>`         | `block`         | |
| `<dt>`         | `block`         | |
| `<dd>`         | `block`         | `margin-inline-start: 40px`. |
| `<figure>`     | `block`         | `margin: 1em 40px`. |
| `<figcaption>` | `block`         | |

## Inline text semantics

All `inline` unless noted.

| Element    | Notes |
|------------|-------|
| `<a>`      | Link: underline and link color. `href` is exposed to the consumer for hit-testing/navigation. Supports `:link`, `:visited`, `:hover`, `:active`. |
| `<span>`   | |
| `<br>`     | Void. Forced line break. |
| `<wbr>`    | Void. Line-break opportunity. |
| `<strong>`, `<b>` | `font-weight: bold`. |
| `<em>`, `<i>`, `<cite>`, `<dfn>`, `<var>` | `font-style: italic`. |
| `<code>`, `<kbd>`, `<samp>` | Monospace font. |
| `<small>`  | `font-size: smaller`. |
| `<sub>`    | `vertical-align: sub`, `font-size: smaller`. |
| `<sup>`    | `vertical-align: super`, `font-size: smaller`. |
| `<mark>`   | Yellow background. |
| `<u>`      | Underline. |
| `<s>`      | Line-through. |
| `<q>`      | Inserts quotation marks via `::before` / `::after`. |
| `<abbr>`   | Dotted underline when it has a `title`. |
| `<time>`   | |
| `<data>`   | |

## Demarcating edits

| Element | Default display | Notes |
|---------|-----------------|-------|
| `<ins>` | `inline`        | Underline. |
| `<del>` | `inline`        | Line-through. |

## Images & media

These are **replaced elements**: the library lays out a box with an intrinsic
size, and the consumer draws what goes in it (decoded image, video frame, etc.).

| Element     | Default display | Notes |
|-------------|-----------------|-------|
| `<img>`     | `inline`        | Void, replaced. `src`, `alt`, `width`, `height`. Show `alt` text when there's no image. |
| `<picture>` | `inline`        | Wrapper. Picks a `<source>` by `media`/`type`, otherwise falls back to the inner `<img>`. |
| `<source>`  | `none`          | Void. Only meaningful inside `<picture>` / `<video>` / `<audio>`. |
| `<video>`   | `inline`        | Replaced, defaults to 300×150. Playback is entirely the consumer's job. |
| `<audio>`   | `inline`        | `display: none` without `controls`. |
| `<canvas>`  | `inline`        | Not replaced here: with scripting disabled the spec renders its fallback children like a normal inline element. |

## Tables

| Element      | Default display        | Notes |
|--------------|------------------------|-------|
| `<table>`    | `table`                | `border-spacing: 2px`. |
| `<caption>`  | `table-caption`        | Centered. |
| `<colgroup>` | `table-column-group`   | `span` attribute. |
| `<col>`      | `table-column`         | Void. `span` attribute. |
| `<thead>`    | `table-header-group`   | |
| `<tbody>`    | `table-row-group`      | Created implicitly by the parser if missing. |
| `<tfoot>`    | `table-footer-group`   | |
| `<tr>`       | `table-row`            | |
| `<th>`       | `table-cell`           | Bold, centered. `colspan`, `rowspan`. |
| `<td>`       | `table-cell`           | `colspan`, `rowspan`. |

## Forms

The library owns layout and the default look of controls. The consumer forwards
input events, and the library updates control state (value, checked, selected).

| Element      | Default display | Notes |
|--------------|-----------------|-------|
| `<form>`     | `block`         | `action`/`method` are exposed for the consumer to submit. |
| `<label>`    | `inline`        | Clicking it activates the associated control (`for` or nested). |
| `<input>`    | `inline-block`  | Void. Main types: `text`, `password`, `email`, `search`, `url`, `tel`, `number`, `checkbox`, `radio`, `submit`, `reset`, `button`, `hidden` (`display: none`). Others fall back to `text`. |
| `<button>`   | `inline-block`  | |
| `<textarea>` | `inline-block`  | Escapable raw text. `rows`, `cols`. A leading newline is dropped by the parser. |
| `<select>`   | `inline-block`  | Dropdown, or a list box with `multiple` / `size`. The popup is drawn by the consumer from data we provide. |
| `<option>`   | `block`         | Inside `<select>`. |
| `<optgroup>` | `block`         | Inside `<select>`. `label` attribute. |
| `<fieldset>` | `block`         | Groove border. Its first `<legend>` sits in the top border. |
| `<legend>`   | `block`         | |
| `<progress>` | `inline-block`  | `value`, `max`. |
| `<meter>`    | `inline-block`  | `value`, `min`, `max`, `low`, `high`, `optimum`. |
| `<output>`   | `inline`        | Without JS, just an inline container. |

## Interactive

| Element     | Default display | Notes |
|-------------|-----------------|-------|
| `<details>` | `block`         | Shows only `<summary>` unless it has `open`. Toggled by clicking the summary. |
| `<summary>` | `list-item`     | Disclosure-triangle `::marker`. |
| `<dialog>`  | `none` / `block`| Only rendered with `open`. Positioned absolutely and centered. No modal top layer (that needs JS). |

---

## Excluded

### Deprecated / obsolete

Not supported: `acronym`, `big`, `center`, `content`, `dir`, `fencedframe`,
`font`, `frame`, `frameset`, `image`, `marquee`, `menuitem`, `nobr`,
`noembed`, `noframes`, `param`, `plaintext`, `rb`, `rtc`, `shadow`, `strike`,
`tt`, `xmp`.

### Uncommon or out of scope

| Element                       | Reason |
|-------------------------------|--------|
| `<bdi>`, `<bdo>`              | Needs the bidirectional text algorithm. Revisit if RTL support is added. |
| `<ruby>`, `<rt>`, `<rp>`      | Needs ruby layout (CJK annotations). Revisit if CJK support matters. |
| `<map>`, `<area>`             | Image maps are rare on modern pages. |
| `<iframe>`                    | Nested browsing context. Could later be exposed as a replaced box the consumer fills. |
| `<embed>`, `<object>`         | Plugin content. |
| `<track>`                     | Timed text for media. Belongs to the consumer's media player. |
| `<svg>`                       | A whole separate rendering model. Could later be a replaced box the consumer fills. |
| `<math>`                      | MathML layout is very specialized. |
| `<slot>`                      | Web Components need JS to attach shadow roots. |
| `<datalist>`                  | Autocomplete suggestions. Rarely used. |
| `<selectedcontent>`           | Experimental (customizable `<select>`). |
| `<geolocation>`               | Experimental. |

## Parser notes

Excluded elements still have to be **parsed** correctly. An unknown or
unsupported tag becomes a generic element (`display: inline`) with its children
rendered normally. Some deprecated tags also change tokenizer state (`xmp`,
`noembed`, `noframes` are raw text; `plaintext` swallows the rest of the
document), so the tokenizer should keep handling them even though we don't
style them.

- **Void elements** (no end tag): `area`, `base`, `br`, `col`, `embed`, `hr`,
  `img`, `input`, `link`, `meta`, `source`, `track`, `wbr`.
- **Raw text elements**: `script`, `style`.
- **Escapable raw text elements**: `textarea`, `title`.

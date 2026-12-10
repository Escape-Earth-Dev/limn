# Interaction

Limn runs live documents without JavaScript. The application owns the
window, the renderer and the event loop. It forwards input to a `View`, then
draws the display list each frame returns. Behaviour is declarative: links,
buttons, forms, `<details>`, `<dialog>`, popovers, `commandfor` buttons and
`data-action` attributes. The application gets events back and changes the
document through the `View`'s DOM API.

## The View

```zig
const view = try limn.View.initHtml(gpa, html, .{ .width = 800, .height = 600, .text = fonts.backend(), .images = images.backend() });
defer view.deinit();

// Each frame:
try view.input(.{ .pointer_move = .{ .x = x, .y = y, .time = t } }); // as input arrives
view.setTime(t);                    // animations and transitions
const f = try view.frame();         // styles, layout and display list up to date
// draw f.list (all of it when f.full, else only f.damage rects)
for (view.events()) |e| { ... }     // what happened, in DOM order
view.clearEvents();
```

- **Input:** `pointer_down/move/up/leave/cancel` (mouse, pen or touch),
  `key_down/key_up`, `text`, `replace_text`, `wheel`, `composition`,
  `paste`. See [Text input](#text-input) for keyboards and input methods.
- **DOM changes:** `createElement`, `createText`, `setText`,
  `setTextContent`, `setAttribute`, `removeAttribute`, `insertBefore`,
  `appendChild`, `remove`. Changes are batched and applied at the next
  `frame()` (or `flush()`). Only what depends on them is restyled, laid out
  and repainted.
- **Form state:** `setChecked`, `controlValue`, `setControlValue`,
  `resetControl`, `selectOption`. A focused `<select>` takes arrows,
  Home, End and type-to-select itself, as Edge does on Windows.
- **Data binding:** `bindings`, `setBinding` (`data-text`, `data-model`,
  `data-visible`, `data-enabled`, `data-class`; see `src/bind.zig`).
  `limn bindings <page>` lists a page's bindings and their mistakes as
  JSON.
- **Focus:** `focused`, `focusElement`, `click`, `textInputState`.
- **Scrolling:** `scrollTo`, `scrollBy`, `scrollOffset`, `maxScroll`.
- **Queries:** `hitTest`, `cursor`, `elementById`.
- **Dialogs:** `showModal`, `showDialog`, `closeDialog(dialog, return_value)`,
  `requestClose`.
- **Popovers:** `showPopover`, `hidePopover`, `togglePopover`.
- **Listener:** `setListener` installs a synchronous listener that sees each
  event as it is dispatched and can prevent its default action (for
  example, a cancelable `submit`, `keydown`, `beforetoggle` or `cancel`).
  Otherwise events are queued and read with `events()`.

## Text input

Text fields (`<input>` text types and `<textarea>`) take text in two ways.

- **Keys:** send `key_down`/`key_up` for each key, and the text it types
  as `text`. Limn handles Backspace, the arrows, selection and shortcuts
  itself.
- **Input methods:** on-screen keyboards, autocorrect, suggestions, swipe
  and voice typing, and IMEs. These edit text the field already has. They
  replace a misspelt word, delete the word before the caret, or move the
  caret. So they need the field's real text and selection, and their edits
  must reach the field as edits of that text.

Hosting an input method takes three things:

1. **Give it the field's state.** After each frame, read
   `textInputState()` (`limn_text_input_state`). It gives the focused text
   field's value and selection, or null when no text field has the focus.
   When it differs from what the input method last had, tell the input
   method. On Android, that means replacing its text and calling
   `restartInput` when the text changed, or `updateSelection` when only
   the selection moved. The state changes with Limn's own edits, keys,
   clicks, `setControlValue` (an app clearing a field after sending) and
   focus moves.
2. **Send its edits as replacements.** Send `replace_text`
   (`limn_replace_text`): bytes `[start, end)` of the value become `text`,
   then the selection is set. Limn dispatches `beforeinput` and `input`
   (`insertReplacementText`, `insertText` or `deleteContentBackward`), and
   applies `readonly`, `maxlength` and the rule that an `<input>` has no
   line breaks. If the field refuses or changes the edit, its state no
   longer matches what the input method has, so step 1 corrects it. Some
   platforms report the whole text after each edit (Android's
   `InputConnection`). For those, `ReplaceText.between(old, caret, new, ...)`
   (`limn_text_replacement`) works out the replacement.
3. **On an asynchronous platform, drop stale edits.** Android's keyboard
   runs on its UI thread, so an edit can arrive after the app changed the
   field. Count the states you send in step 1. Drop edits the input method
   made against an older state, because it is about to get the new one.

Don't turn input-method edits into Backspace keys and `text` worked out
from a copy of the text kept by the host. That copy goes stale whenever
the field changes some other way. Autocorrect then replaces the wrong
text, and Backspace deletes from the copy instead of the field. SDL 3's
Android text input (`SDLInputConnection`) works like that, so SDL hosts
on Android need their own input connection that follows the three steps.

`composition` (IME preedit) is accepted but not yet drawn. Hosts whose
input methods compose text, as Android's do, can treat the composing text
as ordinary text sent with `replace_text`.

## Events

These are the DOM events a browser dispatches for the same input, in the
same order, with the same targets and related targets. They are checked
against Edge (see below):

- **Pointer and mouse:** `pointer*` and `mouse*` events (including over,
  out, enter and leave), `click`, `dblclick`, `auxclick`, `contextmenu`.
- **Focus:** `focus`, `blur`, `focusin`, `focusout`.
- **Keyboard:** `keydown`, `keypress`, `keyup`.
- **Editing:** `beforeinput`, `input`, `change`, `select`.
- **Forms:** `submit`, `reset`, `invalid`.
- **Toggling:** `toggle`, `beforetoggle`, `command`, `close`, `cancel`.
- **Wheel and scroll:** `wheel`, `scroll`, `scrollend`.

Limn adds events of its own for what a browser would do itself:

| Event | When | `value` |
|---|---|---|
| `action` | an element with `data-action` is activated | the attribute |
| `navigate` | a link is activated | its `href` |
| `clipboard_write` | text is copied or cut | the text |
| `clipboard_read` | the user pastes (answer with a `paste` input) | |
| `picker` | the user opens a `<select>` (a press, Alt+Down, F4): show its options, then answer with `View.selectOption` | |
| `model` | the user edits a control with `data-model` | the key (`data`: the value) |

Submitting a form only dispatches `submit`. The application decides what
to do with it, except for `method=dialog`, which closes its dialog with the
submit button's value.

## Dialogs and popovers

Everything is declarative. These buttons need no code:

```html
<button commandfor="login" command="show-modal">Sign in</button>
<dialog id="login">
  <form method="dialog"><input autofocus><button value="ok">OK</button></form>
</dialog>

<button popovertarget="menu">More</button>
<div id="menu" popover>...</div>

<button commandfor="panel" command="--refresh">Refresh</button>  <!-- a `command` event for the app -->
```

As in Chromium:

- **Top layer:** modal dialogs and popovers are rendered in the top layer,
  each with its `::backdrop`, and match `:modal` and `:popover-open`.
- **Modal dialogs** make the rest of the document inert: it can't be
  focused or clicked.
- **Focus** moves into a dialog when it opens (its `autofocus` element, or
  its first focusable one) and goes back when it closes.
- **Escape** sends a close request to the topmost modal dialog (`cancel`,
  then `close`) or hides the topmost auto popover.
- **Light dismiss:** pressing outside auto popovers hides them.
- **Toggle events:** `beforetoggle` (cancelable when opening) and `toggle`
  carry the new state in `value`.

## Checked against Edge

`tests/interact/*.html` pages carry an input script (a
`<script type="application/json" id="limn-input">` list of steps).
`node tools/capture-events.mjs` replays each script in headless Edge with
CDP input and records the events and the state after each step: the focused
and hovered elements, control values and selections, open elements and
scroll offsets. The recordings are in `tests/reference/interact/`.
`node tools/compare-events.mjs` replays the scripts through `limn interact`
and compares. Currently 13 pages and 246 steps all match. They cover hover
and clicks, checkboxes and radios, `<details>`, Tab order, the keyboard,
forms, text editing, `<select>`, scrolling, touch, dialogs and popovers, plus a full
website (`site.html`). That page has a sticky header, running animations,
24 cards with hover transitions, three modal dialogs, a popover menu, FAQ
`<details>` and a form.

`limn interact <page> --check` also compares the display list of every
frame with one built from scratch. `limn viewcheck <page>` does the same,
plus damage-only redraws against full renders, for generated changes on any
page. `limn animbench <page> --check` does it for animation frames (60 per
second, with a class toggled twice a second to start transitions). To
compare the look of a state with Edge, use `capture-events.mjs --shot` and
`limn interact --png`.

## Speed

`node tools/vsedge-interact.mjs <out> <runs> <pages...>` measures each
scenario on the same inputs:

| Scenario | What happens |
|---|---|
| hover | moves over 60 elements |
| click | 30 checkboxes or buttons |
| type | 30 characters typed |
| scroll | 20 wheel turns |
| tab | 30 Tab presses |
| overlay | modal dialogs and popovers opened, then closed with Escape |
| animate | 60 animation frames |

- **Edge:** its main-thread time per action, from a trace (hit testing,
  event dispatch, style, layout, paint and layerization).
- **Limn:** `View.input()` plus `View.frame()`, via `limn interbench`.
- Neither includes rasterizing. Edge's compositor threads aren't counted.

On the full website page (`tests/interact/site.html`, 1366×900), per action:

| Scenario | Limn (ms) | Edge (ms) | Limn / Edge |
|---|---:|---:|---:|
| hover | 0.116 | 1.230 | 0.09 |
| click | 0.087 | 1.223 | 0.07 |
| tab | 0.103 | 0.783 | 0.13 |
| overlay | 0.384 | 2.198 | 0.17 |
| animate (per frame) | 0.057 | 0.259 | 0.22 |

Limn is faster on every page and scenario measured. See
`docs/performance.md` for the other pages, and for animation frames on a
stress page (`tests/bench/animations.html`, `limn animbench`,
`tools/browseranim.mjs`): hundreds of elements animating at once.

### Application updates

`tests/interact/appgrid.html` (made by `node tools/gen-appgrid.mjs`) is an
application UI for stressing updates: a data grid of 2 000 rows in a
scroller with a sticky header (rows that show buttons when hovered,
`:has(:checked)`, bound cells), a sidebar tree with scrollers nested in it,
tiles with `data-text` / `data-class` bindings, tabs shown by a class, a
long form, cards with `:has()` and sibling hover effects, a zebra-striped
feed, a dialog and a popover: 31 000 elements. `appgrid-boards.html` and
`appgrid-form.html` are the same document with another tab shown.

`node tools/appgrid-plans.mjs <dir>` writes what an application does to it,
one list of operations a frame (`bind`: 96 bound values; `status`: text and
class of 20 cells; `select`: a class moving down the rows; `feed`: an item
inserted and one removed; `filter`: 40 rows hidden; `tabs`: the next panel
shown). `limn interbench <page> <plan>` replays a plan through the View's
DOM and binding calls, `tools/edgeinteract.mjs <page> ops:<name> <plan>` in
a browser through a script (its own time not counted), and
`node tools/vsbrowsers-interact.mjs <out> <runs> --browser "Name=exe"...
--ops <plan>... <pages>` puts Limn and several browsers side by side, with
Limn's time by stage (input, style, layout, display list, and with
`--raster` the redraw of what each frame damaged).

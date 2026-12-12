# Lint rules

`zig build lint` runs three gates. Every rule is an **error**: there are no
warnings to scroll past. The rules are the same as Bionic's.

1. **`zig fmt --check`** on `build.zig`, `src/`, `text/`, `capi/`, `harness/`,
   `tools/` and `tests/`.
2. **zlinter** ([KurtWagner/zlinter](https://github.com/KurtWagner/zlinter),
   0.16.x branch) on the same folders: AST rules, configured in `build.zig`.
   It is a lazy dependency, so applications that depend on Limn never fetch it.
3. **`tools/house_rules/`**: text rules for failure modes zlinter can't see.
   Its own tests (`tests/tools/house_rules_test.zig`) run as part of the gate,
   and also with `zig build unit` and `zig build test`.

The compiler already rejects unused locals and parameters, unused results of
non-void calls and implicit error swallowing, so a whole class of sloppy code
never reaches the linter.

Limn passes with zero findings; keep it that way.

## Where the tests live

Unit tests are in `tests/unit/`, one `<name>_test.zig` per source file
(`src/css/color.zig` -> `tests/unit/css/color_test.zig`), collected by an
aggregator per area (`tests/unit/css_core.zig`, ...) that `tests/root.zig`
imports. They reach the code only through the `limn`, `limn_text` and
`harness` modules, so they test the public API: a helper with no public
caller is tested through the public code that calls it. `zig build unit`
runs them (with the house rules' own tests).

## Why these rules

Code written in a hurry, or by a model, fails in recognisable ways. It looks
complete while not being complete: swallowed errors, hollow blocks, fake uses
of parameters to silence the compiler, tests that assert nothing, and
functions that grow without structure. Each rule below targets one of those
patterns.

### zlinter rules (all errors)

| Rule | What it stops |
|---|---|
| `no_swallow_error` (catch unreachable, `catch {}`, empty else, else unreachable) | errors silently dropped so the code "works" |
| `no_orelse_unreachable` | crashing on null instead of handling it |
| `no_panic` | panics standing in for error handling |
| `no_empty_block` (if/for/while/catch/defer/errdefer/fn) | hollow bodies |
| `no_literal_only_bool_expression` | `if (true)` style dead branches |
| `no_comment_out_code` | dead code kept "just in case" |
| `no_unused` | declarations nothing uses |
| `no_deprecated` | APIs from older Zig releases |
| `no_undefined` | uninitialised memory; buffers named `*buf`/`*buffer` are exempt |
| `no_hidden_allocations` | allocating with a global allocator instead of the caller's |
| `no_global_vars` | hidden shared state |
| `require_errdefer_dealloc` | leaks on error paths |
| `max_positional_args` (6) | ambiguous call sites (use a struct) |
| `require_exhaustive_enum_switch` | `else` swallowing new enum cases |
| `require_labeled_continue` | ambiguous `continue` in nested loops |
| `switch_case_ordering` (else last) | readability |
| naming rules (`function_naming`, `field_naming`, `declaration_naming`, `file_naming`) | consistent Zig style; minimum name **lengths** are off because `w`, `fs`, `i`, `x` are idiomatic |

### House rules (all errors)

| Rule | What it flags | Why |
|---|---|---|
| HR003 | `_ = name;` | fakes a use to silence the compiler; name the parameter `_` or use it |
| HR004 | `std.debug.print` outside `harness/` and `tools/` | the library has no console; use `std.log` |
| HR005 | `else => unreachable` | hides cases instead of handling them |
| HR006 | `test` blocks with no `expect`/`testing.` | tests that can't fail |
| HR007 | functions > 120 lines, files > 900 lines | unstructured growth |
| HR008 | suppressions without a reason | every exception must say why |
| HR009 | hard-coded `C:\Users\...` paths | machine-specific code |
| HR010 | `test` blocks outside `tests/` | tests live apart from the code and use only its public API |
| HR011 | a `pub` declaration whose name no other file uses | private by default: `pub` is for what another file needs |
| HR012 | a `pub` declaration outside `tests/` that only tests use | tests go through the public API; nothing is `pub` just for them |
| HR013 | an import of an OS folder (`platform/windows/...`), or `platform.windows.`, outside `src/platform/` | the library stays OS-neutral: only OS-neutral files in `src/platform/` pick an OS's code |

String literals are blanked before code rules run, so patterns quoted in
strings (test inputs, messages) don't trigger them.

`harness/` and `tools/` count as tools (console programs, so HR004 lets them
print); `src/`, `text/` and `capi/` are the library; `tests/` holds the tests.
The reference-test and html5lib runners in `tests/` count as tests, so code
only the reftest needs lives in `tests/reftest.zig`.

HR011 and HR012 read every file at once. They collect every name used in the
checked folders (outside comments and strings), then look at each `pub fn`,
`pub const` or `pub var` outside `tests/`: when no other file names it, it is
HR012 if a test does and HR011 if nothing does. The fix for HR012 is to drop
the `pub` and test the behaviour through the `pub` code that calls it. The
rules match names, not references: a `pub` whose name is common elsewhere
(`init`, `run`, `parse`) counts as used, so they miss some, but they never flag
a declaration that another file really uses. `main`, `panic` and
`std_options` are exempt, since std reads them from a root file.

Limn is a library, so some of its `pub` API is there for applications outside
this repository (Bionic, programs using the C interface). Only the harness,
`capi/`, `text/` and `tests/` count as users here: a declaration that only an
outside application uses needs `// house-rules: allow HR011 <who uses it>`.

HR013 knows the OS folders listed in `os_folders` in
`tools/house_rules/rules.zig`. Limn has no `src/platform/` today (the
harness's Windows code is a tool, and `text/windows.zig` is font data, not an
OS binding), so the rule only guards against an OS folder appearing outside
it.

## Suppressing a finding

Only when the code is right and the rule is wrong for that line, and always
with a reason:

```zig
// zlinter-disable-next-line no_global_vars - <why this state must be global>
var state: State = .{};

const v = x; // house-rules: allow HR003 <why this is not a fake use>
```

zlinter reasons follow ` - ` (space, dash, space). house_rules rejects
suppressions without a reason (HR008).

## Running

```sh
zig build lint      # all gates
zig build unit      # unit tests, the house rules' own tests included
```

Run it in a console. With Zig 0.16 on Windows, output redirected to a file
or a pipe can come out incomplete: in a file the gates' output overwrites each
other, and through a pipe zlinter's report is cut short. The exit code is
right either way.

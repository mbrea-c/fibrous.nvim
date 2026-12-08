# fibrous.nvim

A declarative, component-based, React-like UI framework for Neovim plugins. It
brings a VDOM, hooks, and subtree reconciliation to Neovim UI development, and
renders component trees inline: text + extmarks in one unmodifiable buffer, with
a CSS-like box model, cursor-driven hover/activation, and real editable floats
only where a native buffer is needed (text inputs, raw buffers).

## Docs and live demo

As a showcase of what this library can do, the documentation site is created in
fibrous itself, and runs in your browser using a WASM-compiled version of
Neovim! Access it [here](https://mbrea-c.github.io/fibrous-docs/). There are
interactive, hot-reloadable examples to play around with.

![Demo showcasing this UI library](./demo_optimized.gif)

## Examples

Runnable sample UIs live in [`examples/`](examples/). They open in a clean,
isolated Neovim (no user config or other plugins):

```sh
make example              # opens Neovim; then :Examples / :Example <name>
make example EX=counter   # opens and runs one example directly
```

See [`examples/README.md`](examples/README.md) for the full list.

## Widget mode

Widget mode starts on in each Neovim session. Press `<leader>w` in Normal mode
in any focused Fibrous window, including a prompt or cell editor, to toggle it
for all open and future Fibrous views. Ordinary windows use their own bindings,
even when they display the same buffer as a Fibrous editor. An existing
buffer-local mapping for the chord takes precedence.

With Space as leader, press Space then `w`. Space alone activates the current
control after Neovim's mapping timeout. To choose a different shortcut, set
`vim.g.fibrous_widget_mode_key` to your preferred keys. Set it to `false` for
command-only use. `:FibrousToggleWidgetMode` is also available for dotfile mappings.

In widget mode, `j` and `k` follow the current layout column, and `h` and `l`
follow the current row. At the end of a group, the same key continues into
the next group in that direction if one exists. Use a sideways key to switch
between side-by-side columns. The cursor lands at the top left of
the widget's visible content. On a button it lands on the label, and on a
wrapped link it lands at the start of the first visible fragment. Moves across
a wide or tall widget remember the column or row you aimed at. Counts repeat
the move. Other Normal motions move first, then snap in the new viewport.
`<Space>` activates in place. `<CR>` activates and can focus a child. A focused
container navigates its own controls. Text inputs and raw buffers keep their
editing keys, and Normal-mode `<Esc>` returns from a child to its parent.

Set `props.widget_mode_target = true` on a rendered node to make it a stop,
for example a message or section heading. Set it to `false` to skip the node
while keeping its children and inline links reachable. Omit the prop for
automatic targeting of controls. Widget navigation is independent of hover,
activation and Flash. A custom component can forward the prop to its root.

A container normally exposes its visible children to widget navigation in the
parent. Set `props.widget_mode_opaque = true` on `ui.container` to make it
one stop. Return focuses the container, where its children become reachable.
Escape returns to the parent. Set `widget_mode_target = false` as well to skip
the entire container from the parent. Mouse clicks and Flash keep their usual behavior.

A green `WIDGET` label marks the view with active widget navigation. In a
bordered popup it sits at the top right of the frame, including while a nested
list has focus. When no enclosing border has room for a title, the label uses
the focused view's upper-right corner. A floating outline marks the selected
widget. It follows focus into child canvases and disappears when you leave
Fibrous. The outline can trace existing box-drawing lines and follows the
background colors beneath it. Its foreground and the label use the
`FibrousWidgetMode` highlight group. Statuslines can read
`vim.w[winid].fibrous_widget_mode`, which is `true` on the navigating window
and `nil` elsewhere. Returning to a Fibrous canvas in Normal mode resumes
navigation until you toggle it off.

## Jump to widgets with flash.nvim

`require("fibrous.targets").targets(opts?)` returns every interactive element
currently on screen across **all** live mounts and their windows/floats as pure
geometry, shaped like a [flash.nvim](https://github.com/folke/flash.nvim) match.

This is optional and you don't need `flash.nvim` to use this library. If an user
wants to take advantage of this for easier navigation, they can set a global
keybind in their own config:

```lua
vim.keymap.set({ "n", "v" }, "<C-f>", function()
  require("flash").jump({
    -- wrap=true labels matches before the cursor too (else forward-only in
    -- the current window); let flash's default labeler assign the labels.
    search = { multi_window = true, wrap = true, incremental = false, max_length = 0 },
    matcher = function(win)
      local Pos = require("flash.search.pos")
      local out = {}
      for _, t in ipairs(require("fibrous.targets").targets({ winid = win })) do
        out[#out + 1] = { win = win, pos = Pos(t.pos), end_pos = Pos(t.end_pos) }
      end
      return out
    end,
  })
end)
```

`flash` jumps the cursor to the chosen widget. `opts` allows optional filters by
`winid`, `kinds` (e.g. `{ "button", "checkbox" }`), and an arbitrary
`predicate`. See the [API reference](https://mbrea-c.github.io/fibrous-docs/)
for the full shape.

The registry spans every mount, so any fibrous UI (this one, third-party
plugins, anything) becomes flash-navigable for free, with no cooperation from
the app.

## Inline overflow

Set `overflow = "hidden"` on an inline `ui.col` or `ui.row` to clip its
descendants to the allocated content box, including hover, activation, Tab
navigation, and jump targets. No extra buffer or window is created.

In a fixed-height mount, put a `grow = 1, overflow = "hidden"` content column
above a fixed-height footer button to keep the footer accessible. Use a popup
to view the full content, or `ui.container` for independent scrolling.

## Optional rendering optimizations

Weave-style long histories can opt into viewport rendering with
`fibrous.inline.visibility`. The owner builds only the requested entry range;
offscreen entries reserve blank native buffer rows. Normal `/` search and
multi-page yanks cannot read unmounted text. This is separate from native
Markdown reflow.

The Rust Markdown renderer is experimental and **off by default**. It retains a
single scroll-mode Markdown document between width changes. Parsing, component
execution, highlighting and edits remain in Lua. It supports paragraphs, lists,
quotes, tables, math, links and source mapping. Missing/incompatible native
modules, fixed-height or content-fitted UIs, whole-entry comment anchors,
general UI trees and unsupported styling use the normal Lua renderer. It does not accelerate Markdown nested inside an
arbitrary UI or Weave's virtualized transcript.

With the module installed, enable it before mounting:

```lua
require("fibrous").setup({ native_markdown = true })
-- Any mount can opt out with opts.native_markdown = false.
```

The Nix variant below both installs the module and enables this default.
`setup({ native_markdown = false })` disables it again. A source install remains
portable pure Lua, including the browser/Wasm documentation site.

## Images in an attached terminal

Neovim 0.12 or later sends inline images to attached Kitty-compatible TUIs.
Reconnecting restores the retained images. Enable `termguicolors` on the server.
For exact sizing over an SSH-forwarded Neovim socket, run this on the client:

```sh
bin/fibrous-remote-ui /path/to/forwarded.sock
```

The helper needs Python 3 and Neovim. It reads the local terminal's pixel size
on attach and resize. Plain `nvim --server … --remote-ui` also receives images.
You can supply geometry separately with `FIBROUS_CELL_PX=10x20` on the server
or `require("fibrous.image").set_cell_px({ w = 10, h = 20 })`. Pass `nil` to
clear the override. `cell_px()` returns the effective size and its source.
Simultaneously attached terminals share one cell geometry and image stream.

## Nix

The flake packages the plugin and wraps the dev entry points (no local `nvim`
needed):

```sh
nix run .                                     # examples browser (same as .#example)
nix run .#example -- counter                  # open one example directly
nix run .#test                                # the full test suite
nix run .#test -- tests/inline/host_spec.lua  # one spec file
nix run .#bench                               # inline host benchmarks (BENCH_N=… env)
nix flake check                               # suite as a sandboxed check
```

Apps run against the flake's snapshot of the source (i.e. what's committed or
staged). Use the `make` targets against the working tree during development.

The plugin itself is also exposed as a flake output: `packages.<system>.default`
(built with `vimUtils.buildVimPlugin`). No Rust toolchain or module is built for
this default package.

Opt in through a package argument, or select its named equivalent:

```nix
fibrous.packages.${system}.default.override { withRustMarkdown = true; }
# Equivalent: fibrous.packages.${system}.fibrous-rust-markdown
```

The flake builds the LuaJIT module with a locked Cargo dependency set and places
it inside the plugin. No manual shared-library path or environment variable is
needed. Linux x86-64 is tested; other declared systems still need native runtime
verification.

```sh
nix run .#test-native
nix run .#bench-native-markdown -- --rounds 8 --out /tmp/fibrous-native
nix run .#bench-native-markdown-term -- --rounds 3 --out /tmp/fibrous-native
nix run .#bench-native-markdown-features -- --out /tmp/fibrous-native
```

The benchmarks compare against a benchmark-only optimized Lua wrapper, verify
rendering fingerprints, and include real PTY traffic. Native setup costs extra;
short documents and frequently edited text may not benefit. See
[the benchmark guide](bench/native_markdown/README.md).

<!-- markdownlint-disable MD013 -->

# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

search-replace.nvim is a Neovim plugin for enhanced search and replace with a floating dashboard. It provides quick keymaps to populate substitute commands, toggle flags (g/c/i), cycle through ranges/separators/magic modes, and shows a live dashboard during command-line editing.

## Commands

### Linting

```bash
luacheck lua/ --globals vim
stylua --check lua/
```

### Formatting

```bash
stylua lua/
```

### Testing

```bash
# Run all tests (requires busted test framework)
busted tests/

# Run a specific test file
busted tests/search-replace_spec.lua
```

## Architecture

The plugin follows a modular architecture with four main components:

### init.lua (Entry Point)

- Handles `setup()` configuration merging
- Sets up keymaps for normal/visual/command-line modes
- Re-exports public API from core module

### core.lua (Business Logic)

- Manages search-replace state (`sar_state`) tracking active session, current word, separator, magic mode
- Implements toggle functions that return keystroke sequences using `<C-\>e` expression pattern
- All toggle functions use `set_cmd_and_pos()` helper to update both command text and cursor position atomically
- Uses `should_sar()` to detect if current cmdline is a substitute command (either in active mode or auto-detected)

### dashboard.lua (UI)

- Parses substitute commands and displays current state in a floating window
- Uses `CmdlineChanged` autocmd to auto-detect and display dashboard for any substitute command
- Maintains a `hidden` state to respect user's manual toggle
- Applies syntax highlighting using extmarks in a namespace
- Includes inlined float helpers for buffer/window management

### utils.lua (Shared Utilities)

- Pattern constants for substitute command detection
- `parse_substitute_cmd()` - parses `:s` commands into range/separator/magic/search/replace/flags
- `split_by_separator()` - splits strings while respecting escaped separators

## Key Implementation Details

- Toggle functions return expression strings that Neovim evaluates (using `{ expr = true }` in keymap)
- The `<C-\>e` pattern allows replacing the entire command line via expression evaluation
- The plugin auto-detects any substitute command (not just those started via `<leader>r`) to show the dashboard

## Critical: Floating Window Redraw During Cmdline Mode

**DO NOT BREAK THIS** - The dashboard must update correctly while the user types in cmdline mode.
Full history of the problem and all failed approaches: `doc/stale-float-redraw-issue.md`. Read it
before touching the refresh logic — several "obvious" fixes are documented failures.

### The Problem

While 'inccommand' preview is active, the `cmdpreview` flag makes `:redraw`, `redraw!`, and
`nvim__redraw` skip `update_screen()` entirely. The only code path that repaints the screen
(floats included) during cmdline editing is `update_screen()` inside `cmdpreview_may_show()`,
reached via `command_line_changed()` — i.e. only while processing a key whose handler returns
`CMDLINE_CHANGED`. Updating the float buffer is never enough; nothing paints it.

### The Solution: scheduled refresh + `<C-r><C-r>_` repaint key

1. The `CmdlineChanged` autocmd never refreshes directly. It sets `refresh_pending` and
   `vim.schedule()`s one coalesced `refresh_dashboard()` per event-loop tick.
2. `refresh_dashboard()` updates the float buffer/window, then feeds `<C-r><C-r>_`
   (insert the black-hole register literally) with `nvim_feedkeys(..., 'nt', true)`.
   That key path returns `CMDLINE_CHANGED` → re-enters `command_line_changed()` →
   `update_screen()` → float painted with current content. The register is always empty,
   so the cmdline text/position don't change: no `CmdlineChanged` autocmd (no loop),
   no cursor jump, no flicker, and the inccommand preview re-runs with the same command
   (visually stable).
3. A float window created in the current tick misses that first paint; `refresh_dashboard()`
   re-feeds the key once ~50ms later (only on creation, guarded by `win_created`).

No other refresh triggers exist: the populate keymaps and the `<C-\>e` toggles rely on the
`CmdlineChanged` events they naturally produce.

### Debug Logging

There is no logging in the code (removed after the issue was solved). If you need to debug
cmdline-mode behavior again, remember `:messages` is unusable while the cmdline is occupied —
log to a file instead (e.g. `vim.log.new()` on 0.12+). See the "Debug logging" section of
`doc/stale-float-redraw-issue.md` for the ready-made recipe.

### Testing

Run the automated screen-level regression test after any change to refresh logic:

```bash
make test-screen
```

It drives a real nvim inside `:terminal` (`tests/screen/redraw_screen.lua`) and asserts on the
composed screen — the only way to catch "float is one keystroke behind" paint bugs, which unit
tests cannot see (the buffer content is always correct; only the paint lags). It verifies: float
appears immediately on `<leader>r`, tracks every keystroke live, updates on toggles, inccommand
preview stays alive, and the float closes on cmdline leave. CI runs it on stable and nightly.

Manual checklist (things the screen test can't fully capture):
- [ ] No visible flicker while typing
- [ ] Inccommand highlights persist while typing and after toggles
- [ ] No E565 errors when using toggles
- [ ] No input delays

## Code Style

- Uses 2-space indentation
- Single quotes preferred
- Max line length: 120 characters
- LuaDoc annotations for type hints (`---@class`, `---@param`, `---@return`)

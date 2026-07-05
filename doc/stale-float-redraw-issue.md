<!-- markdownlint-disable MD013 -->

# Known Issue: Floating Window Shows Stale Content During Cmdline Mode

**Status:** SOLVED by Attempt 4 (scheduled refresh + `<C-r><C-r>_` repaint key).
The old fake keystroke hack (space + backspace, `skip_count`) and its flicker are gone.
Current architecture: `CLAUDE.md` ("Critical: Floating Window Redraw During Cmdline Mode").
Regression test: `make test-screen` (`tests/screen/redraw_screen.lua`), runs in CI on
stable and nightly, and fails if the one-frame-behind bug ever returns (verified by
mutation: removing the repaint key feed makes it exit 1).

## Summary

While the user is typing in cmdline mode (`:`), the dashboard floating window does not
visually repaint when its buffer content changes. The buffer is updated correctly on
every `CmdlineChanged` event, but the screen keeps showing the float's **previous**
frame. The new content only becomes visible on the **next** input event — so the float
is always exactly one step behind the command line.

## Reproduction (without the fake keystroke hack)

Environment where this was last confirmed: `NVIM v0.13.0-dev-915+g3b8c19ea46`, macOS.

1. In `dashboard.lua`, make the `CmdlineChanged` autocmd call `M.refresh_dashboard(cmdline)`
   directly (remove the `skip_count` + `utils.trigger_cmdline_refresh()` fake keystroke path).
2. Open a substitute command on the word `description` (e.g. `<leader>r`):
   - cmdline: `.,$s/\Vdescription/description/gc`
   - float shows `description` / `description`
3. Delete one char (`n`) from the replace term:
   - cmdline: `.,$s/\Vdescription/descriptio/gc`
   - **float still shows `description`** (stale)
4. Delete one more char (`o`):
   - cmdline: `.,$s/\Vdescription/descripti/gc`
   - float now shows `descriptio` — the _previous_ state, one step behind
5. Type `r`:
   - cmdline: `.,$s/\Vdescription/descriptir/gc`
   - float shows `descripti` — still one behind

Every input event (insert char, delete char, even plain cursor movement) paints the frame
produced by the _previous_ event. The float never catches up until another event arrives.

## What is NOT the problem

- `vim.fn.getcmdline()` inside `CmdlineChanged` returns the **correct, current** cmdline.
- `nvim_buf_set_lines()` writes the **correct** lines into the float's buffer (verified by
  inspecting the buffer). Parsing/state are fine.
- Not a caching bug in the plugin — `parse_substitute_command()` receives the right string.

The problem is purely that **Neovim does not flush the float's new frame to the screen
while cmdline mode is pending input**. The compositor repaints only on the next input
event, at which point it draws the buffer state as of the previous event.

## Approaches that FAILED

All of these were tried from inside the `CmdlineChanged` callback after updating the buffer:

| Approach                                                                                                            | Result                                                                                                                                                                     |
| ------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `vim.cmd('redraw')`                                                                                                 | No repaint — suppressed during cmdline mode                                                                                                                                |
| `vim.cmd('redraw!')`                                                                                                | No repaint — same                                                                                                                                                          |
| `vim.api.nvim__redraw({ win = win_id, valid = false, flush = true })` (0.10+ private API, the noice.nvim technique) | **One-frame-stale behavior described above.** The flush happens, but the screen shows the previous buffer state; the current state appears only after the next input event |
| `nvim_win_set_config()` on the float to nudge it                                                                    | No repaint                                                                                                                                                                 |
| `vim.schedule()` / `vim.defer_fn()` + any of the above                                                              | Either no repaint, or same one-behind behavior                                                                                                                             |

## The only approach that WORKS: fake keystrokes

Feeding real (typed-style) keys back into the cmdline forces Neovim through its full
input/redraw cycle, which repaints the float with current content:

```lua
-- utils.trigger_cmdline_refresh(): <End> <Space> <BS> <Left>*n via
vim.api.nvim_feedkeys(keys, 'nt', true) -- 't' flag required for inccommand
```

Each fake sequence fires two extra `CmdlineChanged` events (space, backspace), handled by
the `skip_count` counter in `dashboard.lua` to avoid an infinite loop.

**Cost:** visible flicker — cursor jumps to end and back, a space blips in the cmdline,
and inccommand recomputes its preview twice. One flicker on opening the float
(`<leader>r`), double flicker on every subsequent keystroke.

## Constraints on any future fix

Any replacement for the fake keystroke hack must pass the full checklist in `CLAUDE.md`:

- Float updates **live** on every keystroke (not one event behind)
- inccommand highlights appear on initial `<leader>r` and persist while typing
- inccommand highlights update after toggles (`<M-d>`, `<M-g>`, ...)
- No E565 (cannot modify UI during `<C-\>e` expression evaluation — defer required)
- No infinite `CmdlineChanged` loops, no flicker, no input delays

## Attempt log

Numbered record of every fix attempt, so failed ones are never retried.

### Attempt 1 — direct refresh + win-scoped `nvim__redraw` inside `CmdlineChanged` — FAILED

- Change: `CmdlineChanged` autocmd called `refresh_dashboard(cmdline)` synchronously
  (fake keystrokes and `skip_count` removed); redraw via
  `vim.api.nvim__redraw({ win = win_id, valid = false, flush = true })`.
- Result: one-frame-stale float — the exact repro at the top of this document.
  Buffer content was correct; the screen showed the previous frame until the next
  input event. Reverted.

### Attempt 2 — coalesced `vim.schedule()` refresh + global `nvim__redraw({ flush = true })` — FAILED

- Hypothesis: Attempt 1's flush ran *inside* the key-processing cycle; the cmdline
  state machine's own repaint after the autocmd returned clobbered/preceded it.
  A `vim.schedule()` callback instead runs as `K_EVENT` while the cmdline is
  *waiting* for the next key — outside that cycle. This is the context
  noice.nvim renders from.
- Change: `CmdlineChanged` sets a `refresh_pending` flag and schedules a single
  refresh per event-loop tick (also coalesces the two events from a toggle's fake
  keystroke); `refresh_dashboard` re-reads `getcmdline()` at scheduled time and
  flushes with global `vim.api.nvim__redraw({ flush = true })`. Fake keystrokes
  kept for toggles (`core.set_cmd_and_pos`) and initial `<leader>r` populate —
  still needed there for inccommand.
- Result: still one frame behind. Debug log proved the plugin side is fully
  correct — for a delete-char event the scheduled callback read the *current*
  cmdline, wrote the *current* content to the buffer, and the flush call ran:
  ```
  CmdlineChanged: .,$s/\Vcommand/comman/gc
  refresh_dashboard: cmdline=.,$s/\Vcommand/comman/gc
  buffer updated: Search: command | Replace: comman
  nvim__redraw flush done
  ```
  Yet the screen kept the previous frame. So `nvim__redraw({ flush = true })`
  is effectively a no-op for floats while the cmdline waits for input (in both
  autocmd and scheduled contexts), and noice.nvim only gets away with it
  because `ext_cmdline` changes cmdline redraw semantics entirely.
- Refined root-cause model: the float is only ever painted during a
  *key-processing cycle*. At key N the cmdline loop repaints the float from the
  buffer, which still holds state N-1 (our scheduled update for N runs after
  the paint, sets `must_redraw`, but nothing processes it until key N+1).
  Hence exactly one frame behind — and why the fake `<Space><BS>` hack works:
  it forces extra key cycles.

### Attempt 3 — scheduled refresh + feed no-op `<Ignore>` key — FAILED

- Hypothesis: if the float is only painted during a key-processing cycle, force
  one *without* changing anything. `<Ignore>` is Neovim's designated no-op key:
  it triggers a full key cycle (and the pending `must_redraw` repaint) but does
  not modify the cmdline — so no `CmdlineChanged`, no cursor jump, no
  inccommand recompute, no flicker, no skip-counter needed.
- Change: same scheduled refresh as Attempt 2, but after updating the buffer,
  `refresh_dashboard` does `nvim_feedkeys(vim.keycode('<Ignore>'), 'n', false)`
  instead of `nvim__redraw`.
- Result: still one frame behind, and the float did not appear at all on the
  initial `<leader>r` (only from the first real keystroke). Why (from
  `ex_getln.c` source): keys that don't modify the cmdline take the
  `command_line_not_changed()` path, which never calls `update_screen()`. The
  only paint of the screen during cmdline mode happens inside
  `cmdpreview_may_show()` (the 'inccommand' machinery), which is reached via
  `command_line_changed()` — so a key must return `CMDLINE_CHANGED` from its
  handler to cause a repaint. `<Ignore>` doesn't.

### The real root cause (found by reading `ex_getln.c` / `api/vim.c` at 3b8c19ea46)

1. While 'inccommand' preview is active, the global `cmdpreview` flag is true.
   Both `:redraw` (`ex_redraw`) and `nvim__redraw` explicitly skip
   `update_screen()` when `cmdpreview` is set (`if (opts->flush && !cmdpreview)`).
   That is why every flush-based attempt was a silent no-op.
2. The only thing that repaints the screen (incl. floats) during cmdline
   editing is `update_screen()` inside `cmdpreview_may_show()`, called from
   `command_line_changed()` at the *start* of processing a text-changing key —
   i.e. it paints the float buffer as of the *previous* event. Our refresh
   (autocmd or scheduled) always ran after that paint → exactly one frame behind.
3. `command_line_changed()` runs `cmdpreview_may_show()` every time it is
   invoked, but the `CmdlineChanged` *autocmd* inside it only fires when the
   text or cursor position actually changed. So a key whose handler returns
   `CMDLINE_CHANGED` without modifying the text gives us a repaint with no
   autocmd (no loop) and no visible change (no flicker).

### Attempt 4 — scheduled refresh + feed `<C-r><C-r>_` (insert empty black-hole register) — WORKS (verified in test harness)

- Key insight: `<C-r><C-r>{reg}` (insert register literally) always returns
  `CMDLINE_CHANGED` from `command_line_insert_reg()` (because `literally=true`),
  even when the register is empty. The black-hole register `"_` is always
  empty. So feeding `<C-r><C-r>_` after updating the float buffer:
  - re-enters `command_line_changed()` → `cmdpreview_may_show()` →
    `update_screen()` → float painted with **current** content;
  - changes no text and no cursor position → no `CmdlineChanged` autocmd →
    no loop;
  - nothing visibly blips (the transient `"` placeholder from `putcmdline()`
    is removed by `redrawcmd()` before any flush);
  - re-runs the inccommand preview with the *same* command → visually stable.
- Change: `CmdlineChanged` schedules a coalesced refresh (as Attempt 2);
  `refresh_dashboard` updates buffer + window and then feeds
  `vim.keycode('<C-r><C-r>_')` with `nvim_feedkeys(..., 'nt', true)`.
  The per-keystroke `<Space><BS>` hack and `skip_count` are gone.
- Wrinkle: on the very first refresh of a session the float window is created
  fresh, and the first `<C-r><C-r>_` paint did not show it (window valid,
  `hide=false`, config sane — but not composed; likely interaction with the
  first-ever preview-split open/close cycle inside `cmdpreview_may_show()`).
  Feeding `<C-r><C-r>_` once more ~50ms later (only when the window was just
  created) fixes it. Tracked via `win_created` in `refresh_dashboard`.
- Also removed: the populate keymap's `trigger_cmdline_refresh()` call in
  `init.lua` — the scheduled refresh now handles the initial paint, which
  eliminates the opening flicker too. Toggles (`core.set_cmd_and_pos`) still
  use `trigger_cmdline_refresh()`; their fake keystroke events coalesce into
  one scheduled refresh (candidate for later cleanup).
- Verified in an automated `:terminal`-based harness (drives a real nvim,
  captures the composed screen): float appears immediately on `<leader>r`
  with correct content, tracks every `<BS>`/typed char live (not one behind),
  updates instantly on `<M-g>`/`<M-5>` toggles, inccommand `[Preview]` split
  stays alive, no stray `"` artifacts, exactly one re-feed per session.
- Follow-up cleanup (verified by the same harness + full busted suite):
  removed `utils.trigger_cmdline_refresh()` entirely, the fake keystroke in
  `core.set_cmd_and_pos()` (toggles refresh via their natural `CmdlineChanged`
  events), the dead `last_parsed`/`invalidate_cache` cache, and the
  `skip_count` machinery. The harness became the permanent regression test
  `tests/screen/redraw_screen.lua` (`make test-screen`, wired into the CI
  test workflow for stable and nightly).

## Debug logging (recipe — removed from the code after the fix)

`:messages` is unusable while cmdline mode is occupied, so log to a file. The
gated logger used during this investigation was removed once the issue was
solved; re-create it like this if needed:

```lua
local log = vim.log.new({ name = 'search-replace', current_level = vim.log.levels.DEBUG })
log.debug('CmdlineChanged: ' .. vim.fn.getcmdline())
```

- `vim.log.new()` needs Neovim 0.12+; on older versions append to a file with
  `io.open(path, 'a')` instead
- Log file: `stdpath('log') .. '/search-replace.log'`; watch live with
  `tail -f ~/.local/state/nvim/logs/search-replace.log`
  (note the `logs` subdirectory — `stdpath('log')` is `~/.local/state/nvim/logs`)
- What to log: every `CmdlineChanged` (with cmdline text), each refresh, and
  the float buffer content right after `nvim_buf_set_lines`. Comparing the
  logged cmdline vs logged buffer content vs what the float visually shows
  tells whether staleness is buffer-side (plugin bug) or paint-side (Neovim
  redraw).

## Possible future directions (untested / unresolved)

- Track why `nvim__redraw` flushes a stale frame during cmdline mode; possibly an upstream
  Neovim bug worth a minimal reproduction and issue report (float + buffer update +
  `nvim__redraw` inside `CmdlineChanged`).
- Rendering the dashboard through a UI layer that repaints during cmdline
  (e.g. `ext_cmdline`/`ext_messages`-style integration, like noice.nvim's architecture).

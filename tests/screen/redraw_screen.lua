-- Screen-level regression test for the stale-float-redraw issue.
-- See doc/stale-float-redraw-issue.md for the full history.
--
-- Drives a real nvim instance inside :terminal, sends keystrokes, and reads
-- the composed screen (what the user actually sees, floats included). This is
-- the only way to catch the "dashboard is one keystroke behind" class of bugs:
-- the float buffer content is always correct, only the paint lags, so plenary
-- unit tests can never detect it.
--
-- Run: nvim --headless --clean -l tests/screen/redraw_screen.lua
-- Exits 0 on success, 1 on failure (prints the failing screen to stderr).

local plugin_root = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':h:h:h'))
local work_dir = vim.fn.tempname()
vim.fn.mkdir(work_dir, 'p')

-- Test file the inner nvim edits
local test_file = work_dir .. '/sample.txt'
vim.fn.writefile({
  'one description here',
  'two description there',
  'three description everywhere',
}, test_file)

-- Minimal config for the inner nvim
local inner_init = work_dir .. '/init.lua'
vim.fn.writefile({
  ("vim.o.runtimepath = vim.o.runtimepath .. ',%s'"):format(plugin_root),
  "vim.g.mapleader = ' '",
  "vim.o.inccommand = 'split'",
  'vim.o.swapfile = false',
  "require('search-replace').setup({})",
}, inner_init)

local term_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(term_buf)
local chan = vim.fn.termopen(('nvim -u %s %s'):format(inner_init, test_file))

local failures = {}

local function screen_lines()
  return vim.api.nvim_buf_get_lines(term_buf, 0, -1, false)
end

---Poll the composed screen until a Lua pattern appears (or time out)
---@param pattern string Lua pattern to search for on any screen line
---@param timeout_ms? integer
---@return boolean found
local function wait_for_screen(pattern, timeout_ms)
  return vim.wait(timeout_ms or 5000, function()
    for _, line in ipairs(screen_lines()) do
      if line:find(pattern) then
        return true
      end
    end
    return false
  end, 50)
end

---Assert that a pattern appears on screen, recording a failure otherwise
---@param step string Human-readable step name
---@param pattern string Lua pattern expected on screen
local function expect(step, pattern)
  if not wait_for_screen(pattern) then
    table.insert(failures, ('step %q: pattern %q never appeared on screen'):format(step, pattern))
    io.stderr:write(('--- screen at failed step %q ---\n%s\n---\n'):format(step, table.concat(screen_lines(), '\n')))
  end
end

---Assert that a pattern disappears from screen
---@param step string Human-readable step name
---@param pattern string Lua pattern expected to vanish
local function expect_gone(step, pattern)
  local gone = vim.wait(5000, function()
    for _, line in ipairs(screen_lines()) do
      if line:find(pattern) then
        return false
      end
    end
    return true
  end, 50)
  if not gone then
    table.insert(failures, ('step %q: pattern %q still on screen'):format(step, pattern))
    io.stderr:write(('--- screen at failed step %q ---\n%s\n---\n'):format(step, table.concat(screen_lines(), '\n')))
  end
end

local function send(keys)
  vim.fn.chansend(chan, keys)
end

-- Wait for the inner nvim to be ready (statusline shows the file name)
if not wait_for_screen('sample%.txt') then
  io.stderr:write('inner nvim did not start\n' .. table.concat(screen_lines(), '\n') .. '\n')
  vim.cmd('cquit')
end

-- Step 1: <leader>r on "description" must show the float immediately,
-- with current (not stale) content, and the inccommand preview split.
send('gg0w')
send(' r')
expect('populate: cmdline', ':%.,%$s/\\Vdescription/description/gc')
expect('populate: float visible immediately', 'Search & Replace')
expect('populate: replace term current', 'Replace: description')
expect('populate: inccommand preview alive', '%[Preview%]')

-- Step 2+3: each <BS> must be reflected on the very next screen state
-- (the historical bug: float lagged exactly one keystroke behind).
send('\127')
expect('bs1: float tracks live', 'Replace: descriptio%s')
send('\127')
expect('bs2: float tracks live', 'Replace: descripti%s')

-- Step 4: typed character tracked live
send('x')
expect('type x: float tracks live', 'Replace: descriptix')

-- Step 5: <M-g> toggle updates flags instantly (ESC-prefixed g in a pty)
send('\27g')
expect('toggle g: flags updated', 'Flags: c%s')

-- Step 6: <M-5> cycles range instantly
send('\0275')
expect('toggle range: range updated', 'Range: 0,%.s')

-- Step 7: leaving cmdline closes the float
send('\27')
expect_gone('esc: float closed', 'Search & Replace')

send(':qa!\r')
vim.wait(1000, function()
  return not vim.api.nvim_buf_is_valid(term_buf) or vim.fn.jobwait({ chan }, 0)[1] ~= -1
end, 50)

if #failures > 0 then
  io.stderr:write('SCREEN TEST FAILED:\n  ' .. table.concat(failures, '\n  ') .. '\n')
  vim.cmd('cquit')
end
print('screen redraw test: all steps passed')
vim.cmd('quitall!')

-- Rex configuration that mirrors ~/.config/tmux/tmux.conf.
--
-- The tmux prefix (C-s) is a Rex key mode named "prefix". Pressing C-s enters
-- it, the next key runs one binding and leaves the mode, and Escape cancels.
-- The mode is exclusive, so a key the prefix table doesn't bind is swallowed,
-- as tmux does with an unbound prefix key.
--
-- tmux's repeatable bindings (`bind -r`) enter a second exclusive mode,
-- "repeat", after they run, so the same keys keep working without pressing
-- the prefix again. Rex modes have no repeat-time, so leave it with Escape
-- (or Enter, q, or C-s to go straight back to the prefix).
--
-- Reload with `rex config reload` (or prefix r).

local TERMINAL = "com.superlogical.terminal"
local SHELL = "com.superlogical.terminal.shell"

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function check(result, err)
  if err ~= nil then error(err, 0) end
  return result
end

local function url_decode(s)
  return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- tmux's #{pane_current_path}: the foreground process's directory, falling
-- back to the directory the shell reported with OSC 7.
--
-- Not redundant: the app's built-in actions (cmd+t, cmd+d, New Floating Pane)
-- inherit the focused pane's directory, but blocks created through the server
-- API (new_split, new_layer, new_window) start in $HOME unless given a cwd.
local function pane_cwd(block_id)
  if block_id == nil then return nil end
  local proc = rex.block.call(TERMINAL, "process", { block_id = block_id })
  if proc ~= nil then
    local fg = proc.foreground
    if type(fg) == "table" and fg[1] ~= nil then fg = fg[1] end
    if type(fg) == "table" and type(fg.cwd) == "string" then return fg.cwd end
  end
  local r = rex.block.call(TERMINAL, "pwd", { block_id = block_id })
  if r ~= nil and type(r.pwd) == "string" then
    local path = r.pwd:match("^file://[^/]*(/.*)$")
    return path and url_decode(path) or r.pwd
  end
  return nil
end

-- Find the window and layer that hold a block.
local function locate(block_id)
  local view = check(rex.session.view{})
  for wi, win in ipairs(view.windows or {}) do
    for _, layer in ipairs(win.layers or {}) do
      for bi, b in ipairs(layer.blocks or {}) do
        if b.block_id == block_id then
          return { view = view, window = win, window_index = wi, layer = layer, block_index = bi }
        end
      end
    end
  end
  return { view = view }
end

local function shell_block(cwd, command, label)
  local options = { cwd = cwd }
  if command ~= nil then options.command = command end
  return { block = { flavor = SHELL, options = options, label = label } }
end

-- Every prefix binding runs through this, so it leaves the prefix mode first
-- and, for tmux's `bind -r` keys, enters the repeat mode afterwards.
rex.action{
  name = "tmux_key",
  title = "tmux: Run Prefix Binding",
  category = "tmux",
  args = { action = "string", args = "object?", ["repeat"] = "boolean?" },
  run = function(ctx, args)
    rex.client.queue("client.mode.exit_all")
    if args.action:find(".", 1, true) then
      rex.client.queue(args.action, args.args or {})
    else
      check(rex.invoke(args.action, args.args or {}))
    end
    if args["repeat"] then
      rex.client.queue("client.mode.enter", { name = "repeat" })
    end
  end,
}

--------------------------------------------------------------------------------
-- Custom actions for tmux behaviors Rex has no single action for
--------------------------------------------------------------------------------

-- split-window [-f] [-l 33%] -c '#{pane_current_path}'
rex.action{
  name = "split_here",
  title = "tmux: Split Pane in Current Directory",
  category = "tmux",
  args = { direction = "string", full = "boolean?", size = "number?" },
  run = function(ctx, args)
    local anchor = ctx.block_id
    if args.full then
      -- -f: split the whole window rather than the focused pane.
      local loc = locate(ctx.block_id)
      local layout = loc.layer and loc.layer.layout
      if layout ~= nil then
        anchor = (layout.split and layout.split.split_id) or layout.block_id or anchor
      end
    end
    local horizontal = args.direction == "right" or args.direction == "left"
    local before = args.direction == "left" or args.direction == "up"
    local size = args.size or 0.5 -- the new pane's share
    check(rex.session.new_split{
      anchor_id = anchor,
      direction = horizontal and "horizontal" or "vertical",
      side = before and "before" or "after",
      ratio = before and size or (1 - size),
      layout = shell_block(pane_cwd(ctx.block_id)),
      focus = true,
    })
  end,
}

-- swap-pane (-D: with the next pane; -U: with the previous one).
rex.action{
  name = "pane_swap",
  title = "tmux: Swap Pane with Next",
  category = "tmux",
  args = { previous = "boolean?" },
  run = function(ctx, args)
    local loc = locate(ctx.block_id)
    if loc.layer == nil then return end
    local blocks = loc.layer.blocks
    if #blocks < 2 then return end
    local step = args.previous and -1 or 1
    local other = blocks[((loc.block_index - 1 + step) % #blocks) + 1]
    check(rex.session.swap_blocks{ block_id = ctx.block_id, other_block_id = other.block_id })
  end,
}

-- choose-window "swap-window -t %1": swap the current tab with tab N.
rex.action{
  name = "tab_swap",
  title = "tmux: Swap Tab With…",
  category = "tmux",
  args = { index = "integer" },
  run = function(ctx, args)
    pcall(rex.client.queue, "client.mode.exit_all") -- no client when run from the CLI
    local loc = locate(ctx.block_id)
    local wins = loc.view.windows or {}
    local i, j = loc.window_index, args.index
    if i == nil or wins[j] == nil or i == j then return end
    local a, b = wins[i], wins[j]
    local function move(w, before)
      check(rex.session.move_window{
        window_id = w.window_id,
        before_window_id = before and before.window_id or nil,
      })
    end
    if j == i + 1 then
      move(b, a)
    elseif i == j + 1 then
      move(a, b)
    else
      local a_next, b_next = wins[i + 1], wins[j + 1]
      move(a, b_next)
      move(b, a_next)
    end
  end,
}

-- display-popup: a floating pane that closes when its program exits. A second
-- press while the popup is open in the current tab focuses it instead of
-- opening another. Popups in other tabs are left alone.
rex.action{
  name = "popup",
  title = "tmux: Open Popup",
  category = "tmux",
  args = { label = "string", command = "array?", bounds = "array?" },
  run = function(ctx, args)
    local win = locate(ctx.block_id).window
    for _, layer in ipairs((win and win.layers) or {}) do
      if layer.kind == "floating" then
        for _, b in ipairs(layer.blocks or {}) do
          if b.label == args.label then
            rex.session.raise_layer{ layer_id = layer.layer_id }
            check(rex.session.focus_block{ block_id = b.block_id })
            return
          end
        end
      end
    end
    check(rex.session.new_layer{
      window_id = win and win.window_id or nil,
      bounds = args.bounds or { 0.1, 0.1, 0.8, 0.8 },
      layout = shell_block(pane_cwd(ctx.block_id), args.command, args.label),
      focus = true,
    })
  end,
}

-- bind V "splitw 'tmux capture-pane -t ! -p -S - -E - | nvim'"
rex.action{
  name = "scrollback_to_nvim",
  title = "tmux: Open Scrollback in Neovim",
  category = "tmux",
  run = function(ctx)
    local max = 983040
    local r = check(rex.block.call(TERMINAL, "format", {
      block_id = ctx.block_id, format = "text", trim = true, unwrap = true, max_bytes = max,
    }))
    local parts = { r.content or "" }
    local offset = #parts[1]
    local id = r.id
    while id ~= nil and not r.eof and (r.total == nil or offset < r.total) do
      r = check(rex.block.call(TERMINAL, "blob_read", {
        block_id = ctx.block_id, id = id, offset = offset, max_bytes = max,
      }))
      local data = r.data or ""
      if #data == 0 then break end
      parts[#parts + 1] = data
      offset = offset + #data
    end
    local path = os.tmpname()
    local f = check(io.open(path, "w"))
    f:write(table.concat(parts))
    f:close()
    check(rex.session.new_split{
      anchor_id = ctx.block_id,
      direction = "vertical",
      side = "after",
      ratio = 0.5,
      layout = shell_block(pane_cwd(ctx.block_id),
        { "sh", "-c", 'nvim "$1"; rm -f "$1"', "sh", path }, "scrollback"),
      focus = true,
    })
  end,
}

-- bind -n C-l send-keys -R C-l \; clear-history
rex.action{
  name = "clear_scrollback",
  title = "tmux: Clear Screen and Scrollback",
  category = "tmux",
  run = function(ctx)
    local m = rex.block.call(TERMINAL, "modes", { block_id = ctx.block_id })
    if m ~= nil and m.screen ~= "alternate" then
      rex.block.call(TERMINAL, "clear", { block_id = ctx.block_id })
    end
    rex.client.queue("pane.send_key", { key = "ctrl+l" })
  end,
}

--------------------------------------------------------------------------------
-- Prefix table (C-s)
--------------------------------------------------------------------------------

rex.mode("prefix", { exclusive = true })
rex.bind("ctrl+s", "client.mode.enter", { name = "prefix" })

local function prefix(key, action, args, opts)
  rex.bind("prefix/" .. key, "tmux_key", {
    action = action,
    args = args,
    ["repeat"] = opts and opts["repeat"] or nil,
  })
end

local R = { ["repeat"] = true }

-- Configuration
prefix("r", "client.config.reload")
prefix("shift+e", "popup", { -- E: edit & reload configuration
  label = "rex-config",
  bounds = { 0, 0, 1, 0.8 },
  command = { "sh", "-c", 'nvim "${XDG_CONFIG_HOME:-$HOME/.config}/rex/init.lua" && rex config reload' },
})
prefix("shift+/", "client.palette.toggle") -- ?: list keys
prefix("shift+;", "client.palette.toggle") -- : (default): command prompt

-- Sessions
prefix("ctrl+s", "session.switch")   -- C-s: session picker
prefix("ctrl+p", "session.switch")   -- C-p: switch session from picker
prefix("shift+c", "session.new")     -- C (tmux-sessionist): new session
-- s: cycle sessions without the picker (repeatable). Replaces tmux's
-- s = cycle panes; tmux-sessionist's S (last session) isn't mirrored, since
-- Rex can't tell which session was last.
prefix("s", "session.next", nil, R)
prefix("shift+q", "session.close")   -- Q: kill session
prefix("shift+4", "session.rename")  -- $ (default): rename session
prefix("shift+9", "session.previous") -- ( (default)
prefix("shift+0", "session.next")    -- ) (default)

-- Windows (Rex tabs)
prefix("n", "client.tab.new") -- same as cmd+t; the app creates and shows the tab
prefix("p", "client.tab.next", nil, R)
prefix("o", "client.tab.previous", nil, R)
prefix("shift+x", "client.tab.close")   -- X: kill window
prefix(",", "client.tab.rename")        -- , (default)
prefix("ctrl+w", "client.mode.enter", { name = "swap-tab" }) -- C-w: swap with…
for i = 1, 9 do
  prefix(tostring(i), "client.tab.goto", { index = i }) -- base-index 1
end
prefix("'", "pane.go_to")               -- ' (default): select window by index

-- Panes
prefix("h", "pane.focus", { direction = "left" })
prefix("j", "pane.focus", { direction = "down" })
prefix("k", "pane.focus", { direction = "up" })
prefix("l", "pane.focus", { direction = "right" })
prefix("z", "pane.zoom")                -- z (default)
prefix("x", "pane.close")               -- x (default)
prefix("shift+2", "pane.move_to_new_tab") -- @: break-pane
prefix("m", "pane.move_to_tab")         -- m: join as horizontal split with…
prefix("shift+m", "pane.move_to_tab")   -- M: join as vertical split with…
prefix("/", "pane_swap", {}, R)         -- /: swap-pane
prefix("shift+]", "pane_swap", {})      -- } (default)
prefix("shift+[", "pane_swap", { previous = true }) -- { (default)
prefix("shift+v", "scrollback_to_nvim") -- V
prefix("pageup", "client.scroll.page_up") -- PageUp (default): copy-mode -u
prefix("]", "pane.paste")               -- ] (default): paste-buffer (clipboard here)
prefix("space", "pane.balance")         -- Space: balance splits (tmux: next-layout)
prefix("w", "pane.go_to")               -- w (default): choose-tree
prefix("f", "pane.go_to")               -- f (default): find-window
prefix("shift+f", "pane.go_to")         -- F (tmux-fzf)

-- Splits. \ and - are the app's own split (as cmd+d does); | and _ span the
-- whole window, which the built-in split can't, so they use split_here.
prefix("\\", "pane.split", { direction = "right" })
prefix("-", "pane.split", { direction = "down" })
prefix("shift+\\", "split_here", { direction = "right", full = true, size = 0.33 }) -- |
prefix("shift+-", "split_here", { direction = "down", full = true, size = 0.33 })   -- _
prefix("shift+8", "pane.split.auto")    -- * (default): new-pane

-- Resize: H/J/K/L and C-arrows in small steps, C-h/j/k/l and M-arrows in
-- larger ones (percent of the split, since Rex has no cell-based resize).
local resize = {
  h = "left", j = "down", k = "up", l = "right",
}
local small, large = {}, {}
for key, dir in pairs(resize) do
  small["shift+" .. key] = dir
  large["ctrl+" .. key] = dir
end
for _, dir in pairs(resize) do
  small["ctrl+" .. dir] = dir -- C-arrows (default)
  large["alt+" .. dir] = dir  -- M-arrows (default)
end
for key, dir in pairs(small) do
  prefix(key, "pane.resize", { direction = dir, amount = 2 }, R)
end
for key, dir in pairs(large) do
  prefix(key, "pane.resize", { direction = dir, amount = 10 }, R)
end

-- Popups (Rex floating panes)
prefix("g", "popup", { label = "lazygit", command = { "lazygit" } })
prefix("shift+b", "popup", { label = "btop", command = { "btop" } })

-- Floats: Rex-native extras with no tmux counterpart.
prefix("shift+p", "pane.new_floating")            -- P: scratch shell float
prefix("ctrl+f", "pane.float")                    -- float / dock the pane
prefix("u", "pane.minimize_all_floating")         -- hide / show floats

--------------------------------------------------------------------------------
-- Repeat mode for tmux's `bind -r` keys (s, o, p, /, H/J/K/L, C-h/j/k/l,
-- C-arrows, M-arrows)
--------------------------------------------------------------------------------

rex.mode("repeat", { exclusive = true })
rex.bind("repeat/s", "session.next")
rex.bind("repeat/p", "client.tab.next")
rex.bind("repeat/o", "client.tab.previous")
rex.bind("repeat//", "pane_swap", {})
for key, dir in pairs(small) do
  rex.bind("repeat/" .. key, "pane.resize", { direction = dir, amount = 2 })
end
for key, dir in pairs(large) do
  rex.bind("repeat/" .. key, "pane.resize", { direction = dir, amount = 10 })
end
rex.bind("repeat/enter", "client.mode.exit")
rex.bind("repeat/q", "client.mode.exit")
rex.bind("repeat/ctrl+s", "tmux_key", { action = "client.mode.enter", args = { name = "prefix" } })

--------------------------------------------------------------------------------
-- Swap-tab mode (prefix C-w, then the tab number)
--------------------------------------------------------------------------------

rex.mode("swap-tab", { exclusive = true })
for i = 1, 9 do
  rex.bind("swap-tab/" .. i, "tab_swap", { index = i })
end

--------------------------------------------------------------------------------
-- Root table (no prefix)
--------------------------------------------------------------------------------

rex.bind("ctrl+l", "clear_scrollback") -- bind -n C-l

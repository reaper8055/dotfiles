-- ~/.config/rex/init.lua
-- Rex keymap mirroring ~/.config/tmux/tmux.conf.
--
-- Mapping: tmux window = Rex tab, tmux pane = Rex pane, tmux session = Rex session.
-- Rex has no prefix option; a prefix is a key sequence joined with ">".
-- Validate with `rex config check`, apply with `rex config reload` (or prefix R).
--
-- Not portable to this file (set in Rex Settings instead):
--   * theme (Catppuccin Mocha: Settings > Themes > Import Theme, Ghostty palette)
--   * status line / tab formats, pane border colours, mouse, scrollback

local P = "ctrl+space>"                      -- set -g prefix C-Space
local TERM = "com.superlogical.terminal"

local function prefix(key, action, args)
  rex.bind(P .. key, action, args)
end

-- confirm-before: tmux asks "kill-pane? (y/n)" before x and &.
-- Rex prompts can't take a single key, so type y then Return to confirm;
-- Return alone, n or Escape cancels (Enter picks "no", which is listed first).
-- The close goes straight to the server (block.close / session.close_window):
-- a client action queued after a prompt is dropped. undoable = true keeps
-- Rex's Undo Close working for about a minute.
local CLOSE = {
  pane = function(ctx)
    return rex.call("block.close", {
      session_id = ctx.session_id, block_id = ctx.block_id, undoable = true,
    })
  end,
  window = function(ctx)
    return rex.call("session.close_window", {
      session_id = ctx.session_id, undoable = true,
    })
  end,
}

rex.action{
  name = "confirm_close",
  title = "Confirm Before Closing",
  args = { target = "string" },
  run = function(ctx, args)
    local what = args.target == "window" and "kill-window" or "kill-pane"
    local answer = rex.ui.pick{
      title = what .. "? (y/n)",
      placeholder = "y to confirm",
      items = {
        { id = "n", title = "n  no" },
        { id = "y", title = "y  yes, " .. what },
      },
    }
    if answer ~= "y" then return end
    local ok, err = CLOSE[args.target](ctx)
    if ok == nil then rex.log("warn", what .. " failed: " .. tostring(err)) end
  end,
}

-- bind C-Space send-prefix
prefix("ctrl+space", "pane.send_key", { key = "ctrl+space" })

-- Splits / windows ------------------------------------------------------------
-- (Rex opens new panes and tabs in the current pane's directory.)
prefix("[Backslash]", "pane.split", { direction = "right" }) -- bind \\ split-window -h
prefix("-", "pane.split", { direction = "down" })            -- bind -  split-window -v
prefix("c", "client.tab.new")                                -- bind c  new-window

-- tmux defaults kept for muscle memory
prefix("n", "client.tab.next")
prefix("p", "client.tab.previous")
prefix("l", "client.navigate.back")                          -- last-window
for i = 1, 9 do                                              -- base-index 1
  prefix(tostring(i), "client.tab.goto", { index = i })
end
prefix(",", "client.tab.rename")
prefix("shift+7", "confirm_close", { target = "window" })   -- &
prefix("z", "pane.zoom")
prefix("x", "confirm_close", { target = "pane" })
prefix("o", "pane.focus_next")
prefix(";", "client.navigate.back")                          -- last-pane
prefix("left", "pane.focus.left")
prefix("down", "pane.focus.down")
prefix("up", "pane.focus.up")
prefix("right", "pane.focus.right")
prefix("[", "pane.copy_mode.enter")                          -- copy mode is vi-style
prefix("]", "pane.paste")                                    -- paste-buffer
prefix("w", "pane.go_to")                                    -- choose-tree (windows/panes)
prefix("shift+1", "pane.move_to_new_tab")                    -- !  break-pane
prefix("shift+[", "pane.move.left")                          -- {  swap-pane (closest Rex move)
prefix("shift+]", "pane.move.right")                         -- }  swap-pane (closest Rex move)
prefix("d", "client.window.close")                           -- detach: session keeps running
prefix("shift+;", "client.palette.toggle")                   -- :  command-prompt

-- Sessions (tmux defaults + tmux-sessionist)
prefix("s", "session.switch")
prefix("g", "session.switch")                                -- sessionist: goto
prefix("shift+c", "session.new")                             -- sessionist: new
prefix("shift+x", "session.close")                           -- sessionist: kill
prefix("shift+s", "client.navigate.back")                    -- sessionist: last
prefix("shift+4", "session.rename")                          -- $
prefix("shift+9", "session.previous")                        -- (
prefix("shift+0", "session.next")                            -- )

-- Swap windows: tmux prompts for src/dst; Rex moves the current tab instead.
prefix("shift+w", "client.tab.move.forward")

-- Reload config (bind R source-file ...)
prefix("shift+r", "client.config.reload")

-- Resize panes, no prefix (bind -n M-hjkl resize-pane 5) -----------------------
rex.bind("alt+h", "pane.resize", { direction = "left",  amount = 5 })
rex.bind("alt+j", "pane.resize", { direction = "down",  amount = 5 })
rex.bind("alt+k", "pane.resize", { direction = "up",    amount = 5 })
rex.bind("alt+l", "pane.resize", { direction = "right", amount = 5 })

-- vim / fzf aware navigation, ctrl-[h,j,k,l,\] (vim-tmux-navigator) -----------
local function foreground(ctx)
  local args = {}
  if ctx and ctx.block_id then args.block_id = ctx.block_id end
  local p = rex.block.call(TERM, "process", args)
  return (p and p.foreground and p.foreground.name) or ""
end

-- same set as tmux's is_vim regex: ^g?(view|n?vim?x?)(diff)?$
local function is_vim(name)
  name = name:lower():gsub("^g", "")
  name = name:gsub("diff$", "")
  return name == "view" or name:match("^n?vim?x?$") ~= nil
end

-- A named action (not a bare function binding) so ctx.block_id is the focused
-- pane and queued client actions run after the action returns.
local FOCUS = {
  left = "pane.focus.left", down = "pane.focus.down",
  up = "pane.focus.up", right = "pane.focus.right", last = "client.navigate.back",
}

rex.action{
  name = "navigate",
  title = "Navigate Pane (vim-aware)",
  run = function(ctx, args)
    local name = foreground(ctx)
    if is_vim(name) or (args.fzf and name == "fzf") then
      rex.client.queue("pane.send_key", { key = args.key })
    else
      rex.client.queue(FOCUS[args.direction])
    end
  end,
}

local function navigate(key, direction, fzf)
  rex.bind(key, "navigate", { key = key, direction = direction, fzf = fzf or false })
end

navigate("ctrl+h", "left")
navigate("ctrl+j", "down", true)
navigate("ctrl+k", "up", true)
navigate("ctrl+l", "right")
navigate("ctrl+[Backslash]", "last")

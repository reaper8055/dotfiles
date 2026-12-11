-- vim.hl.on_yank() is deprecated in 0.13; hl_op() also handles TextPutPost.
vim.api.nvim_create_autocmd({ "TextYankPost", "TextPutPost" }, {
    desc = "Highlight yanked and pasted text",
    group = vim.api.nvim_create_augroup("reaper-highlight-yank", { clear = true }),
    callback = function() vim.hl.hl_op() end,
})

vim.api.nvim_create_autocmd("FileType", {
    pattern = { "help", "man" },
    command = "wincmd L",
})

vim.api.nvim_create_autocmd("CmdwinEnter", {
    callback = function()
        -- Restore plain motions in the cmdwin, shadowing global overrides such
        -- as the j/k/gg/G wrappers in core/view-port.lua. Each key maps to
        -- itself, so this is a loop rather than 0.13's list-of-lhs form (that
        -- shares one rhs across every key). 0.13 made cmdwin a normal buffer;
        -- if q: behaves without this block, it can go.
        for _, key in ipairs({
            "w", "b", "e", "W", "B", "E", -- word motions
            "$", "0", "^", -- line navigation
            "j", "k", "gg", "G", -- vertical motions
            "f", "F", "t", "T", ";", ",", -- character find/till
            "{", "}", -- paragraph motions
        }) do
            vim.keymap.set("n", key, key, { buffer = true, noremap = true })
        end
    end,
})

-- :checkhealth's float (vim.g.health.style = "float") opens at a fixed 80
-- columns and stays visible while the checks run. Instead: as soon as it names
-- its buffer "health://" (before any check or redraw), size it like the Lazy
-- window and hide it; show it once the report is done (filetype is set last).
-- local function health_layout()
--     local width = math.floor(vim.o.columns * 0.8)
--     local height = math.floor(vim.o.lines * 0.8)
--     return {
--         relative = "editor",
--         anchor = "NW",
--         width = width,
--         height = height,
--         col = math.floor((vim.o.columns - width) / 2),
--         row = math.floor((vim.o.lines - height) / 2),
--     }
-- end
--
-- local function health_float(buf)
--     local win = vim.fn.bufwinid(buf)
--     if win ~= -1 and vim.api.nvim_win_get_config(win).relative ~= "" then return win end
-- end
--
-- local health_group = vim.api.nvim_create_augroup("reaper-health-float", { clear = true })
-- vim.api.nvim_create_autocmd("BufFilePost", {
--     group = health_group,
--     pattern = "health://",
--     callback = function(event)
--         local win = health_float(event.buf)
--         if win then vim.api.nvim_win_set_config(win, vim.tbl_extend("force", health_layout(), { hide = true })) end
--     end,
-- })
-- vim.api.nvim_create_autocmd("FileType", {
--     group = health_group,
--     pattern = "checkhealth",
--     callback = function(event)
--         local win = health_float(event.buf)
--         if win then vim.api.nvim_win_set_config(win, { hide = false }) end
--     end,
-- })
-- vim.api.nvim_create_autocmd("VimResized", {
--     group = health_group,
--     callback = function()
--         local win = health_float(vim.fn.bufnr("health://"))
--         if win then vim.api.nvim_win_set_config(win, health_layout()) end
--     end,
-- })

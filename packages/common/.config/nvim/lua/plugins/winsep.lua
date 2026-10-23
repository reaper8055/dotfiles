return {
    "nvim-zh/colorful-winsep.nvim",
    enabled = true,
    opts = {
        -- Mirror tmux: thin single lines, active pane in catppuccin mocha peach
        -- (same as @catppuccin_pane_active_border_style), no arrows, no animation.
        border = "single",
        highlight = "#fab387",
        animate = { enabled = false },
        indicator_for_2wins = { position = false },
    },
    event = {
        "WinLeave",
    },
}

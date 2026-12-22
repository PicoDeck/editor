-- Text Editor for PicoDeck: the first screen. Compiling the editor takes
-- about two seconds on the device, so this file is small: it draws the
-- recent files as the start screen will show them, then loads the rest
-- (app.lua) behind them. Keys pressed meanwhile are kept for it.

local pc    = picocalc
local disp  = pc.display
local input = pc.input
local fs    = pc.fs

disp.clear(disp.BLACK)
pc.ui.drawHeader("Text Editor")
disp.fillRect(0, 302, 320, 18, disp.rgb(20, 20, 60))
disp.fillRect(0, 302, 320, 1, disp.rgb(60, 60, 100))
disp.drawText(6, 307, "Loading...", disp.rgb(150, 150, 165), disp.rgb(20, 20, 60))
disp.flush()

-- The start screen's list (Editor:home), when that is what comes next and
-- all it has is recent files. True when it was drawn.
local function show_recent()
    if APP_FILE or APP_RETURNED then return false end
    local text = fs.readFile(fs.appPath("state.txt")) or ""
    local recent = {}
    for path in text:gmatch("%f[^\n\0]recent %d+ %d+ ([^\n]+)") do recent[#recent + 1] = path end
    if #recent == 0 then return false end
    for _, e in ipairs(fs.listDir("/data/" .. APP_ID)) do
        if e.name:match("^recover%-") then return false end
    end
    local Rows, Screen = require("rows"), require("screen")
    local width = Screen.COLS
    local rows = { Rows.filter_row(" Find: (type to filter)", false, width),
                   Rows.list_row("New file", "", false, false, width),
                   Rows.list_row("Open a file...", "browse the card", false, false, width) }
    for i, path in ipairs(recent) do
        rows[#rows + 1] = Rows.list_row(path:match("[^/]*$"), path, i == 1, false, width)
    end
    for i = #rows + 1, Screen.ROWS do rows[i] = "" end
    -- all of the screen again: the flush above went on to the other buffer
    disp.clear(disp.BLACK)
    pc.ui.drawHeader("Text Editor")
    Screen.font(tonumber(text:match("%f[^\n\0]set font (%d)")) or 0)
    Screen.list(rows, #recent + 2, 1, Screen.ROWS - 1)
    Screen.list_bar("Loading...  Esc: quit", "3/" .. #recent + 2)
    disp.flush()
    return true
end

local shown = show_recent()
--BOOTLIST

-- The firmware keeps only the last 16 events: take them after each module.
-- True when the first key was Esc, over the list: that quits.
local KEY_ESC = 0xB1
local events = {}
local function quits()
    input.update()
    for ev in input.pollEvent do events[#events + 1] = ev end
    for _, ev in ipairs(shown and events or {}) do
        if ev.type ~= "up" then return ev.type == "down" and ev.key == KEY_ESC end
    end
    return false
end

for _, module in ipairs({ "buffer", "syntax", "fileio", "runner", "editor", "view", "app" }) do
    require(module)
    if quits() then return end
end
require("app")(events)

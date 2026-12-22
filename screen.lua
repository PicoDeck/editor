-- The screen's layout, its terminal widget, and the drawing that the first
-- screen (main.lua) and the app (app.lua) share: the list the app draws has
-- to land exactly on the one shown while it was loading.

local disp = picocalc.display
local ui   = picocalc.ui

-- Header 0-20 (ui.drawHeader), 23 terminal rows of 12 px from 21, the footer
-- bar 302-319 (the same bar ui.drawFooter draws).
local COLS, ROWS = 53, 23
local TOP = 21
local FOOT_Y = 302
local TERM_END = TOP + ROWS * 12

local C_BAR    = disp.rgb(20, 20, 60)
local C_BORDER = disp.rgb(60, 60, 100)
local C_DIM    = disp.rgb(150, 150, 165)

local FONTS = { [0] = "scientifica", [1] = "scientifica_bold" }

local term = picocalc.terminal.new(COLS, ROWS, 1)
term:setRenderBounds(TOP, FOOT_Y)
term:setLineNumbers(false)
term:setScrollbar(false)
term:setScrollbarColors(disp.rgb(40, 40, 56), disp.rgb(130, 130, 150))
term:setWordWrap(false)
term:setCursorVisible(true)
term:setCursorBlink(true)
term:setColors(disp.rgb(214, 214, 214), disp.BLACK)

local Screen = { COLS = COLS, ROWS = ROWS, FOOT_Y = FOOT_Y, TY = FOOT_Y + 5, term = term,
                 C_BAR = C_BAR, C_BORDER = C_BORDER, C_DIM = C_DIM }

local cur_font = -1
function Screen.font(f)
    if f ~= cur_font then
        term:setFont(FONTS[f] or FONTS[0])
        cur_font = f
    end
end

-- Write rows to the terminal: all of them (after term:clear), or with
-- `changed` only those that differ from what it holds.
local ERASE = "\27[2K"
function Screen.put_rows(rows, changed)
    if not changed then term:clear() end
    for r = 1, #rows do
        if not changed then
            if rows[r] ~= "" then
                term:setCursor(0, r - 1)
                term:write(rows[r])
            end
        elseif changed[r] then
            term:setCursor(0, r - 1)
            term:write(ERASE .. rows[r])
        end
    end
end

-- Show the terminal. With a scrollbar its last column is the bar's, which is
-- thinner than the column: the renderer leaves the rest as it was.
local SB_X = 320 - 6
function Screen.render(sb)
    if sb then disp.fillRect(SB_X, TOP, 6, ROWS * 12, disp.BLACK) end
    term:render()
    disp.fillRect(0, TERM_END, 320, FOOT_Y - TERM_END, disp.BLACK)
end

-- Rows in the terminal area, with a scrollbar when there are more than fit:
-- top is the first shown of total, shown how many fit.
function Screen.list(rows, total, top, shown)
    local sb = total > shown
    term:setScrollbar(sb)
    if sb then term:setScrollInfo(total, top - 1) end
    Screen.put_rows(rows)
    term:setCursorVisible(false)
    Screen.render(sb)
end

function Screen.bar()
    disp.fillRect(0, FOOT_Y, 320, 18, C_BAR)
    disp.fillRect(0, FOOT_Y, 320, 1, C_BORDER)
end

-- The bar under a list: what the keys do, and where in the list it is.
function Screen.list_bar(text, pos)
    Screen.bar()
    disp.drawText(6, Screen.TY, text, C_DIM, C_BAR)
    disp.drawText(320 - 6 - disp.textWidth(pos), Screen.TY, pos, C_DIM, C_BAR)
end

return Screen

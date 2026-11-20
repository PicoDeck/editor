-- Drawing the document: one string per screen row, with ANSI colour codes
-- for the terminal widget (24-bit SGR), plus where the cursor goes. Pure
-- Lua: the host tests strip the codes and check the text.

local tu     = require("textutil")
local syntax = require("syntax")

local View = {}

local function rgb(r, g, b) return { r, g, b } end

View.theme = {
    fg        = rgb(214, 214, 214),
    bg        = rgb(0, 0, 0),
    line_bg   = rgb(24, 24, 38),
    sel_bg    = rgb(44, 78, 150),
    match_bg  = rgb(110, 88, 0),
    brace_bg  = rgb(80, 80, 96),
    gutter_fg = rgb(96, 96, 112),
    gutter_bg = rgb(14, 14, 22),
    gutter_cur= rgb(232, 200, 96),
    dim       = rgb(96, 96, 110),
    ws        = rgb(64, 64, 84),
    kw  = rgb(120, 168, 255),
    ty  = rgb(232, 120, 130),
    fn  = rgb(100, 208, 200),
    str = rgb(150, 200, 120),
    num = rgb(214, 156, 100),
    com = rgb(112, 122, 140),
    pre = rgb(196, 128, 224),
    op  = rgb(230, 196, 120),
    key = rgb(110, 180, 240),
    hd  = rgb(240, 200, 110),
    add = rgb(130, 210, 120),
    del = rgb(232, 110, 110),
}

local esc_cache = {}
local function fg_code(c)
    local k = c[1] * 65536 + c[2] * 256 + c[3]
    local s = esc_cache[k]
    if not s then
        s = string.format("\27[38;2;%d;%d;%dm", c[1], c[2], c[3])
        esc_cache[k] = s
    end
    return s
end
local bg_cache = {}
local function bg_code(c)
    local k = c[1] * 65536 + c[2] * 256 + c[3]
    local s = bg_cache[k]
    if not s then
        s = string.format("\27[48;2;%d;%d;%dm", c[1], c[2], c[3])
        bg_cache[k] = s
    end
    return s
end
View.fg_code, View.bg_code = fg_code, bg_code
View.RESET = "\27[0m"

-- Remove the colour codes (tests).
function View.strip(s)
    return (s:gsub("\27%[[%d;]*m", ""))
end

-- Run-length encode cells into a string: chars[i], fgs[i], bgs[i].
local function encode(chars, fgs, bgs, n)
    local out = {}
    local cur_fg, cur_bg
    local run = {}
    local function flush()
        if #run > 0 then out[#out + 1] = table.concat(run); run = {} end
    end
    for i = 1, n do
        local f, b = fgs[i], bgs[i]
        if f ~= cur_fg or b ~= cur_bg then
            flush()
            out[#out + 1] = fg_code(f) .. bg_code(b)
            cur_fg, cur_bg = f, b
        end
        run[#run + 1] = chars[i]
    end
    flush()
    out[#out + 1] = View.RESET
    return table.concat(out)
end
View.encode = encode

-- The screen rows from the document's top anchor: { {y, seg, c0, c1}, ... }
-- (cells c0 .. c1-1 of line y's display text). Rows past the end have y nil.
function View.layout(ed)
    local d = ed.doc
    local rows, _, w = ed:geometry()
    local out = {}
    local y, seg = d.top_y, d.top_seg
    local n = d.buf:count()
    local wrap = ed.settings.wrap
    for r = 1, rows do
        if y > n then
            out[r] = { y = nil }
        elseif wrap then
            local segs, info = ed:segs(y, w)
            if seg > #segs then seg = #segs end
            local c0 = segs[seg]
            local c1 = segs[seg + 1] or info.n
            out[r] = { y = y, seg = seg, c0 = c0, c1 = c1, last = seg == #segs }
            if seg < #segs then seg = seg + 1 else y = y + 1; seg = 1 end
        else
            local info = tu.cells(d.buf:line(y), ed.settings.tab_width)
            local c0 = d.left
            local c1 = math.min(info.n, c0 + w)
            if c1 < c0 then c1 = c0 end
            out[r] = { y = y, seg = 1, c0 = c0, c1 = c1, last = true }
            y = y + 1
        end
    end
    return out
end

-- Byte ranges of the search matches in a line.
local function matches_in(ed, line)
    local out = {}
    local s = ed.search
    if not s.active or not s.text or s.text == "" then return out end
    local i = 1
    for _ = 1, 64 do
        local ms, me = ed:find_in(line, s.text, i)
        if not ms then break end
        out[#out + 1] = { ms, me }
        i = me + 1
    end
    return out
end

-- render(ed) -> rows (strings), cursor column, cursor row (0-based; nil
-- when the cursor is off screen)
function View.render(ed)
    local d = ed.doc
    local theme = View.theme
    local st = ed.settings
    local tabw = st.tab_width
    local rows_n, gutter, w = ed:geometry()
    local layout = View.layout(ed)
    local sy1, sx1, sy2, sx2 = ed:selection()
    local use_syntax = st.syntax and not d.lang.plain
    -- matching bracket
    local by1, bx1, by2, bx2
    local bry, brx = ed:bracket_at_cursor()
    if bry then
        local my, mx = ed:match_bracket(bry, brx)
        if my then by1, bx1, by2, bx2 = bry, brx, my, mx end
    end

    local line_cache = {}
    local function line_info(y)
        local c = line_cache[y]
        if c then return c end
        local line = d.buf:line(y)
        local roles = nil
        if use_syntax then
            local spans = {}
            syntax.highlight(d.lang, line, ed:syn_state(y), spans)
            if #spans > 0 then
                roles = {}
                for _, sp in ipairs(spans) do
                    local col = theme[sp[3]]
                    for b = sp[1], sp[2] do roles[b] = col end
                end
            end
        end
        c = { line = line, info = tu.cells(line, tabw), roles = roles,
              matches = matches_in(ed, line) }
        -- trailing whitespace starts here (for the whitespace display)
        c.trail = #line - #line:match("[ \t]*$") + 1
        line_cache[y] = c
        return c
    end

    local out = {}
    local cur_row, cur_col
    local _, cseg, ccol = ed:cursor_cell(w)
    for r = 1, rows_n do
        local row = layout[r]
        local y = row.y
        local chars, fgs, bgs = {}, {}, {}
        local n = 0
        local on_cursor = y == d.cy
        local base_bg = (on_cursor and st.hl_line) and theme.line_bg or theme.bg
        -- gutter
        if gutter > 0 then
            local label = ""
            if y and row.seg == 1 then label = tostring(y) end
            label = string.rep(" ", gutter - 1 - #label) .. label .. " "
            local gfg = on_cursor and theme.gutter_cur or theme.gutter_fg
            for i = 1, #label do
                n = n + 1
                chars[n] = label:sub(i, i)
                fgs[n] = gfg
                bgs[n] = theme.gutter_bg
            end
        end
        if y then
            local li = line_info(y)
            local info, line, roles = li.info, li.line, li.roles
            local text, starts, dim, tabs = info.text, info.starts, info.dim, info.tabs
            for c = row.c0 + 1, row.c1 do
                local b = starts and starts[c] or c
                local ch = text:sub(c, c)
                local fg = roles and roles[b] or theme.fg
                local bg = base_bg
                if dim and dim[c] then fg = theme.dim end
                if st.whitespace then
                    local bb = line:byte(b)
                    if bb == 9 then
                        if tabs and tabs[c] then ch = ">" end
                        fg = theme.ws
                    elseif bb == 32 and b >= li.trail then
                        ch = "."
                        fg = theme.ws
                    end
                end
                for _, m in ipairs(li.matches) do
                    if b >= m[1] and b <= m[2] then bg = theme.match_bg; break end
                end
                if (y == by1 and b == bx1) or (y == by2 and b == bx2) then bg = theme.brace_bg end
                if sy1 then
                    local after_start = y > sy1 or (y == sy1 and b >= sx1)
                    local before_end = y < sy2 or (y == sy2 and b < sx2)
                    if after_start and before_end then bg = theme.sel_bg end
                end
                n = n + 1
                chars[n] = ch
                fgs[n] = fg
                bgs[n] = bg
            end
            -- the selected newline at the end of a line: one cell
            local used = n - gutter
            if sy1 and row.last and y >= sy1 and y < sy2 and used < w then
                n = n + 1
                chars[n] = " "
                fgs[n] = theme.fg
                bgs[n] = theme.sel_bg
            end
            if on_cursor and row.seg == cseg then
                cur_row = r - 1
                cur_col = gutter + (st.wrap and ccol or (ccol - d.left))
            end
        end
        -- fill the rest of a highlighted row
        if base_bg ~= theme.bg then
            while n < gutter + w do
                n = n + 1
                chars[n] = " "
                fgs[n] = theme.fg
                bgs[n] = base_bg
            end
        end
        if n == 0 then out[r] = "" else out[r] = encode(chars, fgs, bgs, n) end
    end
    return out, cur_col, cur_row
end

-- Plain text of the visible rows (tests).
function View.text(ed)
    local rows = View.render(ed)
    local out = {}
    for i, r in ipairs(rows) do out[i] = View.strip(r):gsub("%s+$", "") end
    return out
end

return View

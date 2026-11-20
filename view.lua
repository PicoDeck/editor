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
    mark      = rgb(255, 120, 200),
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

-- Byte ranges of the search matches in a line, cached per search (the
-- render checks the search has not changed before using the cache).
local match_cache, match_cache_n, match_key = {}, 0, nil
local NONE = {}
local function matches_in(ed, line)
    local hit = match_cache[line]
    if hit then return hit end
    local s = ed.search
    local out = NONE
    local i = 1
    for _ = 1, 64 do
        local ms, me = ed:find_in(line, s.text, i)
        if not ms then break end
        if out == NONE then out = {} end
        out[#out + 1] = { ms, me }
        i = me + 1
    end
    if match_cache_n > 600 then match_cache, match_cache_n = {}, 0 end
    match_cache[line] = out
    match_cache_n = match_cache_n + 1
    return out
end

-- Colour codes, kept on the colour tables themselves.
local function fgc(c)
    local s = c.f
    if not s then s = string.format("\27[38;2;%d;%d;%dm", c[1], c[2], c[3]); c.f = s end
    return s
end
local function bgc(c)
    local s = c.b
    if not s then s = string.format("\27[48;2;%d;%d;%dm", c[1], c[2], c[3]); c.b = s end
    return s
end

-- A row is a list of runs { first cell, end cell (exclusive), fg, bg }.
-- paint() recolours [s, e), splitting the runs it cuts.
local function paint(runs, s, e, fg, bg)
    if e <= s then return end
    local i = 1
    while i <= #runs do
        local r = runs[i]
        local rs, re = r[1], r[2]
        if re <= s then
            i = i + 1
        elseif rs >= e then
            break
        else
            if rs < s then
                table.insert(runs, i, { rs, s, r[3], r[4] })
                r[1] = s
                i = i + 1
            end
            if re > e then
                table.insert(runs, i + 1, { e, re, r[3], r[4] })
                r[2] = e
            end
            if fg then r[3] = fg end
            if bg then r[4] = bg end
            i = i + 1
        end
    end
end
View.paint = paint

-- Syntax spans as cell ranges, cached by language, tab width, the line's
-- start state and its text: most frames redraw the same lines.
local span_cache, span_cache_n, span_cache_key = {}, 0, nil

local function cell_spans(lang, line, state, tabw)
    local by_state = span_cache[state]
    if not by_state then by_state = {}; span_cache[state] = by_state end
    local hit = by_state[line]
    if hit then return hit end
    local spans = {}
    syntax.highlight(lang, line, state, spans)
    local info = tu.cells(line, tabw)
    local out = {}
    local theme = View.theme
    for i, sp in ipairs(spans) do
        local cs, ce
        if info.starts then
            cs = tu.col_of(line, sp[1], tabw)
            ce = tu.col_of(line, sp[2] + 1, tabw)
        else
            cs, ce = sp[1] - 1, sp[2]
        end
        out[i] = { cs, ce, theme[sp[3]] or theme.fg }
    end
    if span_cache_n > 600 then
        span_cache, span_cache_n = {}, 0
        by_state = {}
        span_cache[state] = by_state
    end
    by_state[line] = out
    span_cache_n = span_cache_n + 1
    return out
end

-- Finished rows, cached by line text and a short description of everything
-- else that shows in the row (its cells, overlays, gutter, the cursor-line
-- highlight). Typing changes one row; an idle redraw changes none.
local row_cache, row_cache_n, row_cache_style = {}, 0, nil

-- Build one row's string.
local function build_row(li, c0, c1, base_bg, w, st, gutter_str, ov)
    local theme = View.theme
    local info, line = li.info, li.line
    local tabw = st.tab_width
    local col_of = tu.col_of
    local seg = info.text:sub(c0 + 1, c1)
    -- runs straight from the syntax spans (in order, not overlapping)
    local runs = {}
    local spans = li.spans
    local pos = c0
    if spans then
        local fg = theme.fg
        for i = 1, #spans do
            local sp = spans[i]
            local cs, ce = sp[1], sp[2]
            if cs >= c1 then break end
            if ce > pos then
                if cs < pos then cs = pos end
                if ce > c1 then ce = c1 end
                if cs > pos then runs[#runs + 1] = { pos, cs, fg, base_bg } end
                runs[#runs + 1] = { cs, ce, sp[3], base_bg }
                pos = ce
            end
        end
    end
    if pos < c1 or #runs == 0 then runs[#runs + 1] = { pos, c1, theme.fg, base_bg } end
    if info.dim then
        for c in pairs(info.dim) do
            if c > c0 and c <= c1 then paint(runs, c - 1, c, theme.dim, nil) end
        end
    end
    if st.whitespace then
        local chars = nil
        if info.tabs then
            for c in pairs(info.tabs) do
                if c > c0 and c <= c1 then
                    chars = chars or {}
                    chars[c - c0] = ">"
                    local e = c
                    local b = info.starts[c]
                    while e < c1 and info.starts[e + 1] == b do e = e + 1 end
                    paint(runs, c - 1, e, theme.ws, nil)
                end
            end
        end
        local trail = #line - #line:match("[ \t]*$") + 1
        if trail <= #line then
            local tc = col_of(line, trail, tabw)
            if tc < c1 then
                local from = tc > c0 and tc or c0
                for c = from + 1, c1 do
                    local b = info.starts and info.starts[c] or c
                    if line:byte(b) == 32 then
                        chars = chars or {}
                        chars[c - c0] = "."
                    end
                end
                paint(runs, from, c1, theme.ws, nil)
            end
        end
        if chars then
            local t = {}
            for i = 1, #seg do t[i] = chars[i] or seg:sub(i, i) end
            seg = table.concat(t)
        end
    end
    if ov then
        for i = 1, #ov, 3 do
            paint(runs, ov[i], ov[i + 1], nil, ov[i + 2])
        end
    end
    -- no wrap: a line that goes on past either edge says so
    if li.more_left or li.more_right then
        local t = {}
        for i = 1, #seg do t[i] = seg:sub(i, i) end
        if li.more_left and #t > 0 then t[1] = "<"; paint(runs, c0, c0 + 1, theme.dim, nil) end
        if li.more_right and #t > 0 then t[#t] = ">"; paint(runs, c1 - 1, c1, theme.dim, nil) end
        seg = table.concat(t)
    end
    local parts = { gutter_str }
    local pf, pb
    for i = 1, #runs do
        local run = runs[i]
        if run[2] > run[1] then
            local f, b = run[3], run[4]
            local code = ""
            if f ~= pf then code = fgc(f); pf = f end
            if b ~= pb then code = code .. bgc(b); pb = b end
            parts[#parts + 1] = code .. seg:sub(run[1] - c0 + 1, run[2] - c0)
        end
    end
    local used = c1 - c0
    if li.sel_nl and used < w then
        parts[#parts + 1] = bgc(theme.sel_bg) .. " "
        used = used + 1
    end
    if base_bg ~= theme.bg and used < w then
        parts[#parts + 1] = fgc(theme.fg) .. bgc(base_bg) .. string.rep(" ", w - used)
    end
    parts[#parts + 1] = View.RESET
    return table.concat(parts)
end

-- What each screen row showed last frame, to find the rows that changed.
local prev = {}

-- render(ed) -> rows (strings), cursor column, cursor row (0-based; nil
-- when the cursor is off screen), changed (changed[r] false when row r is
-- the same string as last frame)
function View.render(ed, opts)
    local dry = opts and opts.dry
    local d = ed.doc
    local buf = d.buf
    local theme = View.theme
    local st = ed.settings
    local tabw = st.tab_width
    local wrap = st.wrap
    local rows_n, gutter, w = ed:geometry()
    local sy1, sx1, sy2, sx2 = ed:selection()
    local use_syntax = st.syntax and not d.lang.plain
    local col_of, cells = tu.col_of, tu.cells
    -- matching bracket
    local by1, bx1, by2, bx2
    local bry, brx = ed:bracket_at_cursor()
    if bry then
        local my, mx = ed:match_bracket(bry, brx, 400)
        if my then by1, bx1, by2, bx2 = bry, brx, my, mx end
    end
    local srch = ed.search
    local searching = srch.active and srch.text and srch.text ~= ""
    if searching then
        local key = srch.text .. (srch.case and "C" or "c") .. (srch.pattern and "P" or "p") ..
            (srch.word and "W" or "w")
        if key ~= match_key then match_cache, match_cache_n, match_key = {}, 0, key end
    end
    if use_syntax then
        local key = d.lang_key .. "/" .. tabw
        if key ~= span_cache_key then span_cache, span_cache_n, span_cache_key = {}, 0, key end
    end
    local style = (use_syntax and d.lang_key or "-") .. tabw .. (st.whitespace and "w" or "") ..
        (wrap and "W" or "") .. gutter .. ":" .. w
    if style ~= row_cache_style or row_cache_n > 500 then
        row_cache, row_cache_n, row_cache_style = {}, 0, style
    end

    local out, changed = {}, {}
    local cur_row, cur_col
    local _, cseg, ccol = ed:cursor_cell(w)
    local gfg, gcur, gbg = fgc(theme.gutter_fg), fgc(theme.gutter_cur), bgc(theme.gutter_bg)
    local blank_gutter = gutter > 0 and (gfg .. gbg .. string.rep(" ", gutter)) or ""
    local blank_row = gutter > 0 and (blank_gutter .. View.RESET) or ""
    local n = buf:count()
    local y, seg = d.top_y, d.top_seg
    if dry then
        y, seg = opts.top_y, opts.top_seg or 1
        rows_n = opts.count or rows_n
    end
    for r = 1, rows_n do
        local p = not dry and prev[r] or nil
        if y > n then
            if dry then return nil end
            out[r] = blank_row
            changed[r] = not (p and p.str == blank_row)
            prev[r] = { str = blank_row }
        else
            local line = buf:line(y)
            local info = cells(line, tabw)
            local c0, c1, last
            local nsegs = 1
            if wrap then
                if info.sw ~= w then
                    info.segs = tu.wrap_segments(info.text, w)
                    info.sw = w
                end
                local segs = info.segs
                nsegs = #segs
                if seg > nsegs then seg = nsegs end
                c0 = segs[seg]
                c1 = segs[seg + 1] or info.n
                last = seg == nsegs
            else
                c0 = d.left
                c1 = info.n
                if c1 > c0 + w then c1 = c0 + w end
                if c1 < c0 then c1 = c0 end
                last = true
            end
            local on_cursor = y == d.cy
            local hl = on_cursor and st.hl_line or false
            local state = use_syntax and ed:syn_state(y) or ""
            local glab = 0
            local marked = buf.marks and #buf.marks > 0 and buf:is_marked(y)
            if gutter > 0 and seg == 1 then
                glab = on_cursor and -y or y
                if marked then glab = glab + 0.5 end
            end
            -- overlays on this row: { first, end, bg, ... } and their key
            local ov, okey = nil, ""
            local starts = info.starts
            local matches = searching and matches_in(ed, line) or nil
            local function add(cs, ce, bg, tag)
                if ce > c0 and cs < c1 then
                    if cs < c0 then cs = c0 end
                    if ce > c1 then ce = c1 end
                    ov = ov or {}
                    ov[#ov + 1] = cs; ov[#ov + 1] = ce; ov[#ov + 1] = bg
                    okey = okey .. tag .. cs .. "," .. ce
                end
            end
            if matches and matches ~= NONE then
                for i = 1, #matches do
                    local ms, me = matches[i][1], matches[i][2]
                    if starts then add(col_of(line, ms, tabw), col_of(line, me + 1, tabw), theme.match_bg, "m")
                    else add(ms - 1, me, theme.match_bg, "m") end
                end
            end
            if y == by1 or y == by2 then
                local function brace(x)
                    local c = starts and col_of(line, x, tabw) or x - 1
                    add(c, c + 1, theme.brace_bg, "b")
                end
                if y == by1 then brace(bx1) end
                if y == by2 then brace(bx2) end
            end
            local sel_nl = false
            if sy1 and y >= sy1 and y <= sy2 then
                local bs = (y == sy1) and sx1 or 1
                local be = (y == sy2) and sx2 or #line + 1
                local cs = starts and col_of(line, bs, tabw) or bs - 1
                local ce = starts and col_of(line, be, tabw) or be - 1
                add(cs, ce, theme.sel_bg, "s")
                if y < sy2 and last then sel_nl = true; okey = okey .. "n" end
            end
            local str
            if p and p.line == line and p.c0 == c0 and p.c1 == c1 and p.hl == hl and
               p.glab == glab and p.state == state and p.okey == okey and p.style == style then
                str = p.str
                changed[r] = false
            else
                local meta = c0 .. "," .. c1 .. (hl and "H" or "") .. glab .. "|" .. state .. okey
                local by_line = row_cache[line]
                str = by_line and by_line[meta]
                if not str then
                    local gutter_str = ""
                    if gutter > 0 then
                        if seg == 1 and gutter == 1 then
                            gutter_str = marked and (fgc(theme.mark) .. gbg .. "*") or blank_gutter
                        elseif seg == 1 then
                            local label = tostring(y)
                            local gf = on_cursor and gcur or gfg
                            if marked then gf = fgc(theme.mark) end
                            gutter_str = gf .. gbg ..
                                string.rep(" ", gutter - 1 - #label) .. label .. (marked and "*" or " ")
                        else
                            gutter_str = blank_gutter
                        end
                    end
                    local li = { line = line, info = info, sel_nl = sel_nl,
                                 more_left = not wrap and c0 > 0 and c1 > c0,
                                 more_right = not wrap and info.n > c1 }
                    if use_syntax then li.spans = cell_spans(d.lang, line, state, tabw) end
                    str = build_row(li, c0, c1, hl and theme.line_bg or theme.bg, w, st, gutter_str, ov)
                    if not by_line then by_line = {}; row_cache[line] = by_line end
                    by_line[meta] = str
                    row_cache_n = row_cache_n + 1
                end
                changed[r] = not (p and p.str == str)
                if not dry then
                    prev[r] = { line = line, c0 = c0, c1 = c1, hl = hl, glab = glab, state = state,
                                okey = okey, style = style, str = str }
                end
            end
            out[r] = str
            if on_cursor and seg == cseg then
                cur_row = r - 1
                cur_col = gutter + (wrap and ccol or (ccol - d.left))
            end
            if wrap and seg < nsegs then seg = seg + 1 else y = y + 1; seg = 1 end
        end
    end
    if dry then return y, seg end
    return out, cur_col, cur_row, changed
end

-- Render rows into the caches without showing them, so paging there is
-- quick: count rows from (top_y, top_seg). Returns the anchor after them,
-- or nil at the end of the file.
function View.warm(ed, top_y, top_seg, count)
    return View.render(ed, { dry = true, top_y = top_y, top_seg = top_seg, count = count })
end

-- Forget the previous frame (the terminal was overwritten).
function View.invalidate()
    prev = {}
end

-- Plain text of the visible rows (tests).
function View.text(ed)
    local rows = View.render(ed)
    local out = {}
    for i, r in ipairs(rows) do out[i] = View.strip(r):gsub("%s+$", "") end
    return out
end

return View

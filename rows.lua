-- Rows of coloured text for the terminal widget (24-bit SGR), and the rows a
-- list is made of. Apart from view.lua because the first screen (main.lua)
-- needs only these. Pure Lua.

local tu = require("textutil")

local Rows = {}

local function rgb(r, g, b) return { r, g, b } end

Rows.theme = {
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
Rows.fg_code, Rows.bg_code = fg_code, bg_code
Rows.RESET = "\27[0m"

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
    out[#out + 1] = Rows.RESET
    return table.concat(out)
end
Rows.encode = encode

-- ── Lists ────────────────────────────────────────────────────────────────────

local theme = Rows.theme
local C_RIGHT_SEL = { 190, 200, 230 }
function Rows.list_row(left, right, selected, dim, width, header, dir, mark)
    local chars, fgs, bgs = {}, {}, {}
    local bg = selected and theme.sel_bg or theme.bg
    local lfg = dim and theme.dim or theme.fg
    if header then lfg = theme.op; bg = theme.line_bg elseif dir then lfg = theme.key end
    -- one cell a character (the font is ASCII), so the columns line up
    left = tu.cells(left, 4).text
    right = tu.cells(right or "", 4).text
    local maxr = math.max(0, width - #left - 3)
    if #right > maxr then right = maxr > 3 and (".." .. right:sub(-(maxr - 2))) or "" end
    left = left:sub(1, width - 1)
    local n = 0
    local function put(s, fg)
        for i = 1, #s do n = n + 1; chars[n] = s:sub(i, i); fgs[n] = fg; bgs[n] = bg end
    end
    put(" " .. left, lfg)
    -- a part of it in a colour of its own: { first, last, role }
    for i = mark and mark[1] + 1 or 1, mark and math.min(mark[2] + 1, n) or 0 do fgs[i] = theme[mark[3]] end
    local pad = width - n - #right
    if pad > 0 then put(string.rep(" ", pad), lfg) end
    put(right, selected and C_RIGHT_SEL or theme.gutter_fg)
    return encode(chars, fgs, bgs, n)
end

-- The line above a list: its filter, or what it says without one.
function Rows.filter_row(text, typed, width)
    local chars, fgs, bgs = {}, {}, {}
    local s = tu.cells(text, 4).text
    if #s > width then s = ".." .. s:sub(-(width - 2)) end
    for i = 1, width do
        chars[i] = i <= #s and s:sub(i, i) or " "
        fgs[i] = (typed and i > 7) and theme.fg or theme.op
        bgs[i] = theme.line_bg
    end
    return encode(chars, fgs, bgs, width)
end

return Rows

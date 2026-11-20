-- Text helpers: UTF-8 stepping, display cells (tabs, non-ASCII), word
-- boundaries and word wrap. Pure Lua: no picocalc calls, so the host tests
-- run it as is.
--
-- A line is kept as its raw bytes (whatever the file held). On screen every
-- character takes one cell, except a tab, which takes up to the next tab
-- stop. The font is ASCII only, so a character outside it is shown as a
-- close ASCII letter where there is one (é as e, a curly quote as ') and
-- as a dimmed '?' otherwise.

local M = {}

local byte, sub, char = string.byte, string.sub, string.char

-- ── UTF-8 ────────────────────────────────────────────────────────────────────

-- Byte length of the character starting at byte i: 1 for ASCII and for any
-- byte that does not start a valid sequence (so a stray byte is one char).
function M.seq_len(s, i)
    local b = byte(s, i)
    if not b then return 0 end
    if b < 0x80 then return 1 end
    local n
    if b >= 0xF8 then return 1
    elseif b >= 0xF0 then n = 4
    elseif b >= 0xE0 then n = 3
    elseif b >= 0xC2 then n = 2
    else return 1 end
    for k = 1, n - 1 do
        local c = byte(s, i + k)
        if not c or c < 0x80 or c >= 0xC0 then return 1 end
    end
    return n
end

-- Byte index of the next character after the one at i (#s + 1 at the end).
function M.next_pos(s, i)
    if i > #s then return #s + 1 end
    return i + M.seq_len(s, i)
end

-- Byte index of the character before byte i (1 at the start).
function M.prev_pos(s, i)
    if i <= 1 then return 1 end
    local j = i - 1
    while j > 1 and i - j < 4 do
        local b = byte(s, j)
        if b < 0x80 or b >= 0xC0 then break end
        j = j - 1
    end
    if j + M.seq_len(s, j) == i then return j end
    return i - 1
end

-- Decode the character at byte i: codepoint (nil for an invalid byte), length.
local function decode(s, i)
    local n = M.seq_len(s, i)
    local b = byte(s, i)
    if n == 1 then
        if b < 0x80 then return b, 1 end
        return nil, 1
    end
    local cp
    if n == 2 then cp = b - 0xC0
    elseif n == 3 then cp = b - 0xE0
    else cp = b - 0xF0 end
    for k = 1, n - 1 do cp = cp * 64 + (byte(s, i + k) - 0x80) end
    return cp, n
end
M.decode = decode

-- ASCII stand-ins for common non-ASCII characters.
local LATIN1 = {}  -- U+00C0..U+00FF -> letter
do
    local s = "AAAAAAACEEEEIIIIDNOOOOOxOUUUUYPsaaaaaaaceeeeiiiidnooooo/ouuuuypy"
    for k = 1, #s do LATIN1[0xBF + k] = sub(s, k, k) end
end
local SPECIAL = {
    [0x00A0] = " ", [0x00A9] = "c", [0x00AB] = "<", [0x00AE] = "r",
    [0x00B0] = "o", [0x00B7] = ".", [0x00BB] = ">", [0x00D7] = "x",
    [0x00F7] = "/", [0x2010] = "-", [0x2011] = "-", [0x2012] = "-",
    [0x2013] = "-", [0x2014] = "-", [0x2015] = "-", [0x2018] = "'",
    [0x2019] = "'", [0x201A] = ",", [0x201C] = '"', [0x201D] = '"',
    [0x201E] = '"', [0x2022] = "*", [0x2026] = ".", [0x2028] = " ",
    [0x2029] = " ", [0x2032] = "'", [0x2033] = '"', [0x2039] = "<",
    [0x203A] = ">", [0x20AC] = "E", [0x2190] = "<", [0x2192] = ">",
    [0x2191] = "^", [0x2193] = "v", [0x2212] = "-", [0x2260] = "#",
    [0x2264] = "<", [0x2265] = ">", [0x2500] = "-", [0x2502] = "|",
    [0x250C] = "+", [0x2510] = "+", [0x2514] = "+", [0x2518] = "+",
    [0x251C] = "+", [0x2524] = "+", [0x252C] = "+", [0x2534] = "+",
    [0x253C] = "+", [0x2588] = "#", [0x25CF] = "o", [0x2713] = "v",
    [0x2714] = "v", [0x2717] = "x", [0xFEFF] = "",
}

-- Glyph for codepoint cp: a one-char ASCII string, and true when it is only
-- a placeholder (shown dimmed).
local function glyph(cp)
    if cp == nil then return "?", true end
    if cp < 0x20 or cp == 0x7F then return "?", true end
    if cp < 0x7F then return char(cp), false end
    local g = LATIN1[cp] or SPECIAL[cp]
    if g then
        if g == "" then return "?", true end  -- a BOM: show that it is there
        return g, false
    end
    return "?", true
end

-- ── Display cells ────────────────────────────────────────────────────────────

-- cells(line, tabw) -> info
--   info.text   the line as shown: one ASCII char per cell, tabs expanded
--   info.n      number of cells
--   info.starts nil when cell c shows byte c (plain ASCII, no tab); else
--               starts[c] = byte index of the char shown in cell c
--   info.dim    nil, or a set of cells that hold placeholder glyphs
--   info.tabs   nil, or a set of cells that are the first cell of a tab
local cache, cache_n, cache_tabw = {}, 0, 0

local function build_cells(line, tabw)
    if not line:find("[%z\1-\31\127-\255]") then
        return { text = line, n = #line }
    end
    local out, starts, dim, tabs = {}, {}, nil, nil
    local n = 0
    local i, len = 1, #line
    while i <= len do
        local b = byte(line, i)
        if b == 9 then
            local w = tabw - (n % tabw)
            tabs = tabs or {}
            tabs[n + 1] = true
            for _ = 1, w do
                n = n + 1
                out[n] = " "
                starts[n] = i
            end
            i = i + 1
        elseif b >= 0x20 and b < 0x7F then
            n = n + 1
            out[n] = char(b)
            starts[n] = i
            i = i + 1
        else
            local cp, l = decode(line, i)
            local g, d = glyph(cp)
            n = n + 1
            out[n] = g
            starts[n] = i
            if d then
                dim = dim or {}
                dim[n] = true
            end
            i = i + l
        end
    end
    return { text = table.concat(out), n = n, starts = starts, dim = dim, tabs = tabs }
end

function M.cells(line, tabw)
    if tabw ~= cache_tabw then
        cache, cache_n, cache_tabw = {}, 0, tabw
    end
    local info = cache[line]
    if info then return info end
    info = build_cells(line, tabw)
    if cache_n >= 400 then cache, cache_n = {}, 0 end
    cache[line] = info
    cache_n = cache_n + 1
    return info
end

-- Cells before byte x (the cursor's display column, 0-based).
function M.col_of(line, x, tabw)
    local info = M.cells(line, tabw)
    local starts = info.starts
    if not starts then
        if x > info.n then return info.n end
        return x - 1
    end
    -- first cell whose char starts at or after x
    local lo, hi = 1, info.n + 1
    while lo < hi do
        local mid = (lo + hi) // 2
        if starts[mid] >= x then hi = mid else lo = mid + 1 end
    end
    return lo - 1
end

-- Byte index of the char shown in display column col (0-based); #line + 1
-- past the end. A column inside a tab gives the tab.
function M.x_of_col(line, col, tabw)
    local info = M.cells(line, tabw)
    if col < 0 then return 1 end
    if col >= info.n then return #line + 1 end
    if not info.starts then return col + 1 end
    return info.starts[col + 1]
end

-- Byte index of the first byte of cell c (1-based), #line + 1 past the end.
function M.byte_of_cell(line, c, tabw)
    local info = M.cells(line, tabw)
    if c > info.n then return #line + 1 end
    if not info.starts then return c end
    return info.starts[c]
end

-- Display width of a whole line.
function M.width(line, tabw)
    return M.cells(line, tabw).n
end

-- ── Words ────────────────────────────────────────────────────────────────────

-- 0 space, 1 word (letters, digits, _ and any non-ASCII), 2 punctuation
local function class(b)
    if not b then return -1 end
    if b == 32 or b == 9 then return 0 end
    if b >= 0x80 or (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or
       (b >= 97 and b <= 122) or b == 95 then
        return 1
    end
    return 2
end
M.char_class = class

function M.is_word_byte(b) return class(b) == 1 end

-- Start of the next word after x (or the line end).
function M.next_word(line, x)
    local len = #line
    if x > len then return len + 1 end
    local c = class(byte(line, x))
    if c ~= 0 then
        while x <= len and class(byte(line, x)) == c do x = x + 1 end
    end
    while x <= len and class(byte(line, x)) == 0 do x = x + 1 end
    return x
end

-- Start of the word before x (or the line start).
function M.prev_word(line, x)
    if x <= 1 then return 1 end
    x = x - 1
    while x > 1 and class(byte(line, x)) == 0 do x = x - 1 end
    local c = class(byte(line, x))
    while x > 1 and class(byte(line, x - 1)) == c do x = x - 1 end
    return x
end

-- Byte range [s, e] of the word around x, or nil.
function M.word_at(line, x)
    local b = byte(line, x)
    if class(b) ~= 1 then
        b = byte(line, x - 1)
        if class(b) ~= 1 then return nil end
        x = x - 1
    end
    local s, e = x, x
    while s > 1 and class(byte(line, s - 1)) == 1 do s = s - 1 end
    while e < #line and class(byte(line, e + 1)) == 1 do e = e + 1 end
    return s, e
end

-- Leading whitespace of a line.
function M.indent_of(line)
    return line:match("^[ \t]*")
end

-- ── Word wrap ────────────────────────────────────────────────────────────────

local WRAP_BREAK = { [32]=true, [9]=true, [45]=true, [44]=true, [46]=true,
                     [59]=true, [58]=true, [33]=true, [63]=true, [41]=true,
                     [93]=true, [125]=true, [47]=true }

-- 0-based cell offsets where each screen row of a line of display text
-- starts, for rows max_cols wide. Breaks after a space or punctuation in the
-- last 20 columns when it can, else mid-word.
function M.wrap_segments(text, max_cols)
    local len = #text
    if len <= max_cols then return { 0 } end
    local segs = {}
    local pos = 0
    local back = math.min(20, max_cols - 1)
    while pos < len do
        segs[#segs + 1] = pos
        if len - pos <= max_cols then break end
        local brk = max_cols
        for i = max_cols, max_cols - back, -1 do
            if WRAP_BREAK[byte(text, pos + i)] then brk = i; break end
        end
        pos = pos + brk
    end
    return segs
end

-- Which wrap segment (1-based) holds display column col, and the column
-- within it. A cursor just past a full segment stays on its last cell.
function M.segment_of(segs, col, n, max_cols)
    for s = #segs, 1, -1 do
        if col >= segs[s] then
            local c = col - segs[s]
            if c >= max_cols then c = max_cols - 1 end
            return s, c
        end
    end
    return 1, 0
end

return M

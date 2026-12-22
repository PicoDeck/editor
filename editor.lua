-- The editor: open documents, the cursor and selection, every command and
-- the keymap. It talks to the device only through `host` (prompts, dialogs,
-- the file browser, time, the state file), so the host tests drive it with
-- a fake host and synthetic keys. Pure Lua.
--
-- Keys arrive as names: "char" (with the typed character), "C-s" (Ctrl+S),
-- "C-S-s" (Ctrl+Shift+S), "A-x" (Alt+X), "up", "C-left", "home", "pgdn",
-- "f1", "enter", "bksp", "del", "tab", "esc", "insert".

local tu     = require("textutil")
local Buffer = require("buffer")
local syntax = require("syntax")
local fileio = require("fileio")
local runner = require("runner")

-- Compiled when first used: together they are a quarter of the editor, and
-- everything loaded at the start is waited for at every start.
local function later(name)
    return setmetatable({}, { __index = function(_, k) return require(name)[k] end })
end
local Browser = later("browser")
local outline = later("outline")
local definition = later("definition")
local replacer = later("replacer")
local evaluate = later("evaluate")

local Editor = {}
Editor.__index = Editor

Editor.EDIT_LIMIT = 1024 * 1024  -- larger files open read-only in the pager
Editor.VERSION = "2.0.0"

local DEFAULTS = {
    wrap = false, line_numbers = false, tab_width = 4, expand_tabs = false,
    auto_indent = true, syntax = true, whitespace = false, hl_line = true,
    font = 0, fill_col = 72, backup = false, scroll_margin = 0,
    hard_wrap = false, auto_pair = false, hidden_files = false,
}
Editor.DEFAULTS = DEFAULTS
local BOOL_SETTINGS = { wrap = true, line_numbers = true, expand_tabs = true,
    auto_indent = true, syntax = true, whitespace = true, hl_line = true,
    backup = true, hard_wrap = true, auto_pair = true, hidden_files = true }

local HUGE = math.maxinteger

-- ── Construction ─────────────────────────────────────────────────────────────

function Editor.new(host)
    local self = setmetatable({}, Editor)
    self.host = host
    self.settings = {}
    for k, v in pairs(DEFAULTS) do self.settings[k] = v end
    self.docs = {}
    self.doc = nil
    self.clip = { text = "", linewise = false }
    self.search = { text = nil, repl = nil, case = false, pattern = false,
                    word = false, active = false }
    self.hist = { find = {}, replace = {}, ["goto"] = {}, path = {} }
    self.recent = {}          -- { {path=, y=, x=}, ... } most recent first
    self.last_dir = nil
    self.rows, self.cols = 23, 53
    self.msg, self.msg_time, self.msg_err = nil, 0, false
    self.overwrite = false
    self.quit = false
    self.last_cmd = nil
    self.state_dirty = false
    return self
end

local function now(self)
    return self.host and self.host.now and self.host.now() or 0
end

function Editor:message(text, is_err)
    self.msg = text
    self.msg_time = now(self)
    self.msg_err = is_err or false
end

function Editor:error(text) self:message(text, true) end

-- ── Documents ────────────────────────────────────────────────────────────────

local function new_doc(buf, path)
    local d = {
        buf = buf, path = path,
        cy = 1, cx = 1, want = nil,
        my = nil, mx = nil, sticky = false,
        top_y = 1, top_seg = 1, left = 0,
        crlf = false, trailing_nl = nil,   -- nil: a final newline once there is text
        lang_key = "text", lang = syntax.get("text"),
        syn = { "" }, syn_valid = 1,
        readonly = false,
    }
    if buf.watch then buf.watch[#buf.watch + 1] = d end
    return d
end

local function set_lang(doc)
    doc.lang_key = syntax.detect(doc.path, doc.buf:line(1))
    doc.lang = syntax.get(doc.lang_key)
    doc.syn = { "" }
    doc.syn_valid = 1
end
Editor.set_lang = set_lang

function Editor:doc_name(d)
    d = d or self.doc
    if not d.path then return d.was and fileio.basename(d.was) .. " (deleted)" or "Untitled" end
    return fileio.basename(d.path)
end

-- The name for the header: from the app folder on ("rogue/main.lua"), or
-- with the folder when another open file has the same name.
function Editor:title(d)
    if not d.path then return self:doc_name(d) end
    if d.title and d.title_path == d.path and d.title_docs == #self.docs then return d.title end
    local name = fileio.basename(d.path)
    local app = runner.project_of(d.path)
    if app then
        name = fileio.basename(app) .. d.path:sub(#app + 1)
    else
        for _, x in ipairs(self.docs) do
            if x ~= d and x.path and fileio.basename(x.path) == name then
                name = fileio.basename(fileio.dir_of(d.path)) .. "/" .. name
                break
            end
        end
    end
    d.title, d.title_path, d.title_docs = name, d.path, #self.docs
    return name
end

-- Files came or went: work the titles out again.
function Editor:forget_titles()
    for _, d in ipairs(self.docs) do d.title = nil end
end

local function pristine(d)
    return d and not d.path and not d.buf:modified() and d.buf:count() == 1 and
           d.buf:line(1) == "" and not d.readonly
end

function Editor:add_doc(d)
    if pristine(self.doc) then
        for i, x in ipairs(self.docs) do
            if x == self.doc then self.docs[i] = d; self.doc = d; return d end
        end
    end
    self.docs[#self.docs + 1] = d
    self.doc = d
    return d
end

function Editor:new_file()
    local d = new_doc(Buffer.new({ "" }), nil)
    self:add_doc(d)
    self:message("New file")
    return d
end

function Editor:doc_index(d)
    for i, x in ipairs(self.docs) do if x == d then return i end end
end

function Editor:switch_to(d)
    self.doc = d
    self:scroll_to_cursor()
end

-- ── Recent files and the state file ──────────────────────────────────────────

function Editor:remember(d)
    if not d.path then return end
    for i = #self.recent, 1, -1 do
        if fileio.same(self.recent[i].path, d.path) then table.remove(self.recent, i) end
    end
    table.insert(self.recent, 1, { path = d.path, y = d.cy, x = d.cx })
    while #self.recent > 20 do table.remove(self.recent) end
    self.state_dirty = true
end

local function push_hist(list, text)
    if not text or text == "" then return end
    for i = #list, 1, -1 do if list[i] == text then table.remove(list, i) end end
    table.insert(list, 1, text)
    while #list > 15 do table.remove(list) end
end

-- The state file: one record per line.
function Editor:state_text()
    local out = { "v 1" }
    local keys = {}
    for k in pairs(self.settings) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        local v = self.settings[k]
        if type(v) == "boolean" then v = v and 1 or 0 end
        out[#out + 1] = "set " .. k .. " " .. tostring(v)
    end
    for _, r in ipairs(self.recent) do
        out[#out + 1] = string.format("recent %d %d %s", r.y, r.x, r.path)
    end
    for kind, list in pairs(self.hist) do
        for i = #list, 1, -1 do out[#out + 1] = "hist " .. kind .. " " .. list[i] end
    end
    if self.last_dir then out[#out + 1] = "dir " .. self.last_dir end
    out[#out + 1] = string.format("search %d %d %d", self.search.case and 1 or 0,
        self.search.pattern and 1 or 0, self.search.word and 1 or 0)
    return table.concat(out, "\n") .. "\n"
end

function Editor:load_state(text)
    if not text then return end
    self.recent = {}
    for line in text:gmatch("[^\n]+") do
        local k, v = line:match("^set (%S+) (.*)$")
        if k and DEFAULTS[k] ~= nil then
            if BOOL_SETTINGS[k] then self.settings[k] = v == "1"
            else self.settings[k] = tonumber(v) or DEFAULTS[k] end
        end
        local y, x, p = line:match("^recent (%d+) (%d+) (.+)$")
        if y then self.recent[#self.recent + 1] = { path = p, y = tonumber(y), x = tonumber(x) } end
        local kind, h = line:match("^hist (%S+) (.+)$")
        if kind and self.hist[kind] then push_hist(self.hist[kind], h) end
        local d = line:match("^dir (.+)$")
        if d then self.last_dir = d end
        local c, pt, w = line:match("^search (%d) (%d) (%d)$")
        if c then
            self.search.case, self.search.pattern, self.search.word = c == "1", pt == "1", w == "1"
        end
    end
    local tw = self.settings.tab_width
    if tw ~= 2 and tw ~= 4 and tw ~= 8 then self.settings.tab_width = 4 end
    if self.settings.font ~= 0 and self.settings.font ~= 1 then self.settings.font = 0 end
end

-- ── Paths ────────────────────────────────────────────────────────────────────

function Editor:base_dir()
    local d = self.doc
    if d and d.path then return fileio.dir_of(d.path) end
    return self.last_dir or (self.host.default_dir and self.host.default_dir()) or ""
end

local function normalize(path)
    local parts = {}
    for p in path:gmatch("[^/]+") do
        if p == ".." then
            if #parts > 0 then table.remove(parts) end
        elseif p ~= "." then
            parts[#parts + 1] = p
        end
    end
    return "/" .. table.concat(parts, "/")
end
Editor.normalize = normalize

function Editor:resolve(path)
    path = path:match("^%s*(.-)%s*$")
    if path == "" then return nil end
    -- "//" starts again from the root: typing "/x" after a default dir
    local restart = path:match(".*/(/.*)$")
    if restart then path = restart end
    if path:sub(1, 1) ~= "/" then path = self:base_dir() .. "/" .. path end
    return normalize(path)
end

-- ── Geometry ─────────────────────────────────────────────────────────────────

-- rows, gutter width, content width, scrollbar width
function Editor:geometry()
    local d = self.doc
    local n = d.buf:count()
    local gutter = 0
    if self.settings.line_numbers then
        gutter = #tostring(n) + 1
        if gutter < 3 then gutter = 3 end
    elseif d.buf.marks and #d.buf.marks > 0 then
        gutter = 1
    end
    local sb = n > self.rows and 1 or 0
    return self.rows, gutter, self.cols - gutter - sb, sb
end

function Editor:tabw() return self.settings.tab_width end

-- Wrap segments of line y for width w (cached on the line's cells).
function Editor:segs(y, w)
    local info = tu.cells(self.doc.buf:line(y), self.settings.tab_width)
    if info.sw ~= w then
        info.segs = tu.wrap_segments(info.text, w)
        info.sw = w
    end
    return info.segs, info
end

-- Number of screen rows line y takes.
function Editor:line_rows(y, w)
    if not self.settings.wrap then return 1 end
    return #self:segs(y, w)
end

-- Cursor's display column, and (wrapping) its segment and column in it.
function Editor:cursor_cell(w)
    local d = self.doc
    local line = d.buf:line(d.cy)
    local col = tu.col_of(line, d.cx, self.settings.tab_width)
    if not self.settings.wrap then return col, 1, col end
    local segs, info = self:segs(d.cy, w)
    local s, c = tu.segment_of(segs, col, info.n, w)
    return col, s, c
end

-- Move the (y, seg) row anchor by n screen rows. Returns the new anchor.
function Editor:step_rows(y, seg, n, w)
    local count = self.doc.buf:count()
    local wrap = self.settings.wrap
    if not wrap then
        y = y + n
        if y < 1 then y = 1 end
        if y > count then y = count end
        return y, 1
    end
    while n > 0 do
        if seg < self:line_rows(y, w) then seg = seg + 1
        elseif y < count then y = y + 1; seg = 1
        else break end
        n = n - 1
    end
    while n < 0 do
        if seg > 1 then seg = seg - 1
        elseif y > 1 then y = y - 1; seg = self:line_rows(y, w)
        else break end
        n = n + 1
    end
    return y, seg
end

-- Screen row (0-based) of the cursor from the current top, or nil when it
-- is above the top.
function Editor:cursor_row()
    local d = self.doc
    local rows, _, w = self:geometry()
    local _, cseg = self:cursor_cell(w)
    if d.cy < d.top_y or (d.cy == d.top_y and cseg < d.top_seg) then return nil end
    if not self.settings.wrap then return d.cy - d.top_y end
    local r = 0
    for y = d.top_y, d.cy do
        local from = (y == d.top_y) and d.top_seg or 1
        local to = (y == d.cy) and cseg or self:line_rows(y, w)
        r = r + (to - from + 1)
        if r > rows * 4 then return r end
    end
    return r - 1
end

-- The start of the character holding byte x (x itself when it starts one).
local function char_start(line, x)
    local b = line:byte(x)
    if not b or b < 0x80 or b >= 0xC0 then return x end
    local s = x
    while s > 1 and s > x - 3 do
        s = s - 1
        local c = line:byte(s)
        if c < 0x80 or c >= 0xC0 then break end
    end
    if s + tu.seq_len(line, s) > x then return s end
    return x
end

function Editor:clamp_cursor()
    local d = self.doc
    local n = d.buf:count()
    if d.cy < 1 then d.cy = 1 end
    if d.cy > n then d.cy = n end
    local line = d.buf:line(d.cy)
    if d.cx < 1 then d.cx = 1 end
    if d.cx > #line + 1 then d.cx = #line + 1 end
    d.cx = char_start(line, d.cx)
    if d.my then
        if d.my < 1 then d.my = 1 end
        if d.my > n then d.my = n end
        local ml = d.buf:line(d.my)
        if d.mx < 1 then d.mx = 1 end
        if d.mx > #ml + 1 then d.mx = #ml + 1 end
        d.mx = char_start(ml, d.mx)
    end
end

-- Keep the cursor on screen, scrolling as little as possible.
function Editor:scroll_to_cursor()
    local d = self.doc
    self:clamp_cursor()
    local rows, _, w = self:geometry()
    local count = d.buf:count()
    if d.top_y > count then d.top_y = count end
    if d.top_y < 1 then d.top_y = 1 end
    if not self.settings.wrap then
        d.top_seg = 1
        if d.cy < d.top_y then d.top_y = d.cy end
        if d.cy > d.top_y + rows - 1 then d.top_y = d.cy - rows + 1 end
        local col = tu.col_of(d.buf:line(d.cy), d.cx, self.settings.tab_width)
        local margin = math.min(8, w // 4)
        if col < d.left then d.left = math.max(0, col - margin) end
        if col >= d.left + w then d.left = col - w + 1 + margin end
        return
    end
    d.left = 0
    local _, cseg = self:cursor_cell(w)
    local tsegs = self:line_rows(d.top_y, w)
    if d.top_seg > tsegs then d.top_seg = tsegs end
    if d.top_seg < 1 then d.top_seg = 1 end
    if d.cy < d.top_y or (d.cy == d.top_y and cseg < d.top_seg) then
        d.top_y, d.top_seg = d.cy, cseg
        return
    end
    if d.cy - d.top_y >= rows then
        d.top_y, d.top_seg = d.cy - rows + 1, 1
    end
    local r = self:cursor_row()
    if r and r >= rows then
        d.top_y, d.top_seg = self:step_rows(d.top_y, d.top_seg, r - rows + 1, w)
    end
end

-- Put the cursor's line at screen row r (0-based) when the file allows.
function Editor:place_cursor_row(r)
    local d = self.doc
    local _, _, w = self:geometry()
    local _, cseg = self:cursor_cell(w)
    d.top_y, d.top_seg = self:step_rows(d.cy, cseg, -r, w)
end

-- ── Selection ────────────────────────────────────────────────────────────────

local function before(y1, x1, y2, x2)
    return y1 < y2 or (y1 == y2 and x1 < x2)
end

-- Ordered selection (y1, x1, y2, x2), or nil when nothing is selected.
function Editor:selection()
    local d = self.doc
    if not d.my then return nil end
    if d.my == d.cy and d.mx == d.cx then return nil end
    if before(d.my, d.mx, d.cy, d.cx) then return d.my, d.mx, d.cy, d.cx end
    return d.cy, d.cx, d.my, d.mx
end

function Editor:selected_text()
    local y1, x1, y2, x2 = self:selection()
    if not y1 then return nil end
    return self.doc.buf:text(y1, x1, y2, x2)
end

function Editor:set_mark(sticky)
    local d = self.doc
    d.my, d.mx, d.sticky = d.cy, d.cx, sticky
end

function Editor:clear_mark()
    local d = self.doc
    d.my, d.mx, d.sticky = nil, nil, false
end

-- Lines a line command works on: the selection's (a selection ending at
-- column 1 leaves that line out), else the cursor's.
function Editor:sel_lines()
    local y1, x1, y2, x2 = self:selection()
    if not y1 then return self.doc.cy, self.doc.cy end
    if y2 > y1 and x2 == 1 then y2 = y2 - 1 end
    return y1, y2
end

-- ── Editing helpers ──────────────────────────────────────────────────────────

function Editor:can_edit()
    local d = self.doc
    if d.readonly or d.buf.readonly then
        self:error("Read-only: this file is too big to edit")
        return false
    end
    if d.view_only then
        self:error("View only: turn it off in F1 to edit")
        return false
    end
    return true
end

-- Run fn as one undo group of the given kind.
function Editor:change(kind, fn)
    local d = self.doc
    d.buf:begin(kind, d.cy, d.cx)
    local ok, err = pcall(fn)
    d.buf:finish(d.cy, d.cx)
    if not ok then error(err, 0) end
end

-- Delete the selection (inside a change). Returns true when there was one.
function Editor:delete_selection()
    local y1, x1, y2, x2 = self:selection()
    if not y1 then return false end
    local d = self.doc
    d.buf:delete(y1, x1, y2, x2)
    d.cy, d.cx = y1, x1
    self:clear_mark()
    return true
end

function Editor:insert_at_cursor(text)
    local d = self.doc
    d.cy, d.cx = d.buf:insert(d.cy, d.cx, text)
end

-- Indent with spaces?, and how many. A file whose lines are indented one
-- way keeps that way (detect_indent); otherwise the settings decide.
function Editor:indent_style()
    local d = self.doc
    if d.indent_spaces ~= nil then return d.indent_spaces, d.indent_width or self.settings.tab_width end
    return self.settings.expand_tabs, self.settings.tab_width
end

function Editor:indent_unit()
    local spaces, w = self:indent_style()
    if spaces then return string.rep(" ", w) end
    return "\t"
end

-- Look at how a file's lines are indented: tabs, or spaces and how many.
-- Returns nil when it has too few indented lines to tell.
function Editor.detect_indent(buf)
    local tabs, spaces, n = 0, 0, math.min(buf:count(), 2000)
    local widths = {}
    for y = 1, n do
        local line = buf:line(y)
        local c = line:byte(1)
        if c == 9 then
            tabs = tabs + 1
        elseif c == 32 then
            local lead = #line:match("^ *")
            if lead >= 2 and line:byte(lead + 1) and line:byte(lead + 1) ~= 9 and
               line:sub(lead + 1, lead + 1) ~= "*" then   -- not a C comment's " *"
                spaces = spaces + 1
                widths[#widths + 1] = lead
            end
        end
    end
    if tabs + spaces < 3 then return nil end
    if tabs >= spaces then return false end
    -- the width: the largest of 8, 4, 2 that nine in ten indents divide by
    for _, w in ipairs({ 8, 4, 3, 2 }) do
        local fit, has = 0, false
        for _, l in ipairs(widths) do
            if l % w == 0 then fit = fit + 1 end
            if l == w then has = true end
        end
        if has and fit * 10 >= #widths * 9 then return true, w end
    end
    return true, 4
end

-- ── Commands ─────────────────────────────────────────────────────────────────

local CMDS, ORDER, KEYMAP = {}, {}, {}
Editor.CMDS, Editor.ORDER, Editor.KEYMAP = CMDS, ORDER, KEYMAP

-- opts.vert: keeps the sticky column; opts.nav: moves the cursor (a
-- transient selection goes, a sticky mark extends); opts.ro: allowed in a
-- read-only document.
local function cmd(id, name, fn, opts)
    opts = opts or {}
    CMDS[id] = { id = id, name = name, fn = fn, keys = {}, vert = opts.vert,
                 nav = opts.nav, edit = opts.edit, label = opts.label,
                 hidden = opts.hidden }
    ORDER[#ORDER + 1] = id
end

local function bind(id, ...)
    for _, k in ipairs({ ... }) do
        KEYMAP[k] = id
        local c = CMDS[id]
        c.keys[#c.keys + 1] = k
    end
end

local KEY_LABEL = {
    home = "Home", ["end"] = "End", pgup = "PgUp", pgdn = "PgDn",
    insert = "Ins", up = "Up", down = "Down", left = "Left", right = "Right",
    enter = "Enter", bksp = "Bksp", del = "Del", tab = "Tab", esc = "Esc",
    space = "Space",
    -- the keyboard has F1-F5; F6-F9 are Shift+F1-F4
    f6 = "Shift+F1", f7 = "Shift+F2", f8 = "Shift+F3", f9 = "Shift+F4",
}
-- Whole labels where the parts would mislead (Alt+I sends Insert).
local KEY_LABEL_FULL = { ["A-insert"] = "Alt+I" }
function Editor.key_label(k)
    if KEY_LABEL_FULL[k] then return KEY_LABEL_FULL[k] end
    local prefix = ""
    while true do
        local m, rest = k:match("^([CAS])%-(.+)$")
        if not m then break end
        prefix = prefix .. (m == "C" and "Ctrl+" or m == "A" and "Alt+" or "Shift+")
        k = rest
    end
    local name = KEY_LABEL[k]
    if not name then
        if k:match("^f%d$") then name = k:upper()
        else name = k:upper() end
    end
    return prefix .. name
end

function Editor.cmd_keys(id)
    local c = CMDS[id]
    local out = {}
    for i, k in ipairs(c.keys) do
        if i > 2 then break end
        out[#out + 1] = Editor.key_label(k)
    end
    return table.concat(out, " ")
end

-- ── Movement ──

local function move_left(ed)
    local d = ed.doc
    local y1, x1 = ed:selection()
    if y1 and not d.sticky then d.cy, d.cx = y1, x1; return end
    if d.cx > 1 then d.cx = tu.prev_pos(d.buf:line(d.cy), d.cx)
    elseif d.cy > 1 then d.cy = d.cy - 1; d.cx = #d.buf:line(d.cy) + 1 end
end

local function move_right(ed)
    local d = ed.doc
    local y1, _, y2, x2 = ed:selection()
    if y1 and not d.sticky then d.cy, d.cx = y2, x2; return end
    local line = d.buf:line(d.cy)
    if d.cx <= #line then d.cx = tu.next_pos(line, d.cx)
    elseif d.cy < d.buf:count() then d.cy = d.cy + 1; d.cx = 1 end
end

-- Up/down by n screen rows, keeping the display column.
function Editor:move_vert(n)
    local d = self.doc
    local _, _, w = self:geometry()
    local tabw = self.settings.tab_width
    local count = d.buf:count()
    if not self.settings.wrap then
        local col = tu.col_of(d.buf:line(d.cy), d.cx, tabw)
        if d.want == nil then d.want = col end
        local ny = d.cy + n
        if ny < 1 then
            if d.cy == 1 then d.cx = 1; d.want = nil; return end
            ny = 1
        elseif ny > count then
            if d.cy == count then d.cx = #d.buf:line(d.cy) + 1; d.want = nil; return end
            ny = count
        end
        d.cy = ny
        d.cx = tu.x_of_col(d.buf:line(ny), d.want, tabw)
        return
    end
    local _, s, c = self:cursor_cell(w)
    if d.want == nil then d.want = c end
    local y, sg = self:step_rows(d.cy, s, n, w)
    if y == d.cy and sg == s then
        if n < 0 then d.cx = 1 else d.cx = #d.buf:line(d.cy) + 1 end
        d.want = nil
        return
    end
    local segs, info = self:segs(y, w)
    local start = segs[sg]
    local seg_end = segs[sg + 1] or info.n
    local target = start + d.want
    if sg < #segs and target >= seg_end then target = seg_end - 1 end
    if target > info.n then target = info.n end
    local line = d.buf:line(y)
    local x = tu.x_of_col(line, target, tabw)
    -- a tab can start on the row above and run onto this one: its byte
    -- belongs to that row, so take the character after it
    if tu.col_of(line, x, tabw) < start then x = tu.next_pos(line, x) end
    d.cy = y
    d.cx = x
end

function Editor:page(dir)
    local d = self.doc
    local rows, _, w = self:geometry()
    local r = self:cursor_row() or 0
    if r >= rows then r = rows - 1 end
    local step = math.max(1, rows - 2)
    self:move_vert(dir * step)
    -- page the view too: the cursor keeps its screen row
    d.top_y, d.top_seg = self:step_rows(d.top_y, d.top_seg, dir * step, w)
    local nr = self:cursor_row()
    if not nr or nr >= rows then self:place_cursor_row(r) end
end

local function smart_home(ed)
    local d = ed.doc
    local line = d.buf:line(d.cy)
    local ind = #tu.indent_of(line) + 1
    if d.cx == ind then d.cx = 1 else d.cx = ind end
end

cmd("left", "Cursor left", move_left, { nav = true, hidden = true })
cmd("right", "Cursor right", move_right, { nav = true, hidden = true })
cmd("up", "Cursor up", function(ed) ed:move_vert(-1) end, { nav = true, vert = true, hidden = true })
cmd("down", "Cursor down", function(ed) ed:move_vert(1) end, { nav = true, vert = true, hidden = true })
cmd("word_left", "Word left", function(ed)
    local d = ed.doc
    if d.cx == 1 and d.cy > 1 then d.cy = d.cy - 1; d.cx = #d.buf:line(d.cy) + 1
    else d.cx = tu.prev_word(d.buf:line(d.cy), d.cx) end
end, { nav = true })
cmd("word_right", "Word right", function(ed)
    local d = ed.doc
    local line = d.buf:line(d.cy)
    if d.cx > #line and d.cy < d.buf:count() then d.cy = d.cy + 1; d.cx = 1
    else d.cx = tu.next_word(line, d.cx) end
end, { nav = true })
cmd("home", "Start of line", smart_home, { nav = true })
cmd("end", "End of line", function(ed) ed.doc.cx = #ed.doc.buf:line(ed.doc.cy) + 1 end, { nav = true })
cmd("page_up", "Page up", function(ed) ed:page(-1) end, { nav = true, vert = true })
cmd("page_down", "Page down", function(ed) ed:page(1) end, { nav = true, vert = true })
cmd("top", "Start of file", function(ed) ed.doc.cy, ed.doc.cx = 1, 1 end, { nav = true })
cmd("bottom", "End of file", function(ed)
    local d = ed.doc
    d.cy = d.buf:count(); d.cx = #d.buf:line(d.cy) + 1
end, { nav = true })

bind("left", "left")
bind("right", "right")
bind("up", "up")
bind("down", "down")
bind("word_left", "C-left")
bind("word_right", "C-right")
bind("home", "home")
bind("end", "end")
bind("page_up", "pgup", "C-up")
bind("page_down", "pgdn", "C-down")
bind("top", "C-home", "A-\\")
bind("bottom", "C-end", "A-/")

-- ── Selection ──

cmd("mark", "Set mark (select by moving)", function(ed)
    local d = ed.doc
    if d.my and d.sticky then
        ed:clear_mark()
        ed:message("Mark unset")
    else
        ed:set_mark(true)
        ed:message("Mark set: move to select, Esc to cancel")
    end
end, { ro = true })
bind("mark", "C-space", "C-6", "C-b", "A-a")

cmd("select_all", "Select all", function(ed)
    local d = ed.doc
    d.my, d.mx, d.sticky = 1, 1, false
    d.cy = d.buf:count(); d.cx = #d.buf:line(d.cy) + 1
end)
bind("select_all", "C-a")

cmd("select_line", "Select line", function(ed)
    local d = ed.doc
    local y1, y2 = ed:sel_lines()
    d.my, d.mx, d.sticky = y1, 1, true
    if y2 < d.buf:count() then d.cy, d.cx = y2 + 1, 1
    else d.cy, d.cx = y2, #d.buf:line(y2) + 1 end
end)

-- ── Typing ──

local PAIRS = { ["("] = ")", ["["] = "]", ["{"] = "}", ['"'] = '"', ["'"] = "'", ["`"] = "`" }
local CLOSERS = { [")"] = true, ["]"] = true, ["}"] = true, ['"'] = true, ["'"] = true, ["`"] = true }
local QUOTES = { ['"'] = true, ["'"] = true, ["`"] = true }

function Editor:type_char(ch)
    if not self:can_edit() then return end
    local d = self.doc
    local buf = d.buf
    local sel = self:selection()
    local line = buf:line(d.cy)
    local prev = d.cx > 1 and line:sub(d.cx - 1, d.cx - 1) or ""
    if sel or self.last_cmd ~= "type" or ((ch == " " or ch == "\t") and prev ~= " " and prev ~= "\t") then
        buf:seal()
    end
    buf:begin(sel and "edit" or "type", d.cy, d.cx)
    if sel then self:delete_selection(); line = buf:line(d.cy) end
    if self.overwrite and d.cx <= #line then
        buf:delete(d.cy, d.cx, d.cy, tu.next_pos(line, d.cx))
    end
    -- a closing bracket typed on a line of only indentation dedents it
    if (ch == "}" or ch == "]") and self.settings.auto_indent and not d.lang.plain and
       not d.lang.markdown then
        local before = line:sub(1, d.cx - 1)
        if before ~= "" and before:match("^[ \t]+$") and d.cx == #line + 1 then
            local new
            local _, iw = self:indent_style()
            if before:sub(-1) == "\t" then new = before:sub(1, -2)
            else new = before:sub(1, math.max(0, #before - iw)) end
            buf:delete(d.cy, 1, d.cy, d.cx)
            buf:insert(d.cy, 1, new)
            d.cx = #new + 1
        end
    end
    local pairs_on = self.settings.auto_pair and not sel and not self.overwrite
    local after = buf:line(d.cy):sub(d.cx, d.cx)
    if pairs_on and CLOSERS[ch] and after == ch then
        -- typing the closer that is already there steps over it
        d.cx = d.cx + 1
    elseif pairs_on and PAIRS[ch] and (after == "" or after:match("[%s%)%]},;]")) and
           not (QUOTES[ch] and tu.is_word_byte(buf:line(d.cy):byte(d.cx - 1))) then
        self:insert_at_cursor(ch .. PAIRS[ch])
        d.cx = d.cx - 1
    else
        self:insert_at_cursor(ch)
    end
    if self.settings.hard_wrap and ch ~= " " then self:hard_wrap() end
    buf:finish(d.cy, d.cx)
end

-- Break the cursor's line at the last space before the justify width once
-- the cursor is past it (typing with hard wrap on). Inside a change.
function Editor:hard_wrap()
    local d = self.doc
    local buf = d.buf
    local tabw = self.settings.tab_width
    local fill = self.settings.fill_col
    local line = buf:line(d.cy)
    if tu.col_of(line, d.cx, tabw) <= fill then return end
    local ind = tu.indent_of(line)
    local lim = math.min(tu.x_of_col(line, fill, tabw), d.cx - 1)
    local b
    for i = lim, #ind + 2, -1 do
        if line:byte(i) == 32 then b = i; break end
    end
    if not b then return end
    local s, e = b, b
    while s > #ind + 1 and line:byte(s - 1) == 32 do s = s - 1 end
    while line:byte(e + 1) == 32 do e = e + 1 end
    local keep = d.cx - (e + 1)       -- bytes from the break to the cursor
    buf:delete(d.cy, s, d.cy, e + 1)
    buf:insert(d.cy, s, "\n" .. ind)
    d.cy = d.cy + 1
    d.cx = #ind + 1 + keep
end

-- Insert text typed or pasted as one change.
function Editor:insert_text(text)
    if not self:can_edit() then return end
    self:change("edit", function()
        self:delete_selection()
        self:insert_at_cursor(text)
    end)
end

cmd("newline", "New line", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    ed:change("edit", function()
        ed:delete_selection()
        local buf = d.buf
        local line = buf:line(d.cy)
        if not ed.settings.auto_indent then
            ed:insert_at_cursor("\n")
            return
        end
        local before = line:sub(1, d.cx - 1)
        local after = line:sub(d.cx)
        local indent = tu.indent_of(before)
        local extra = ""
        for _, pat in ipairs(d.lang.indent_after or {}) do
            if before:find(pat) then extra = ed:indent_unit(); break end
        end
        -- drop the spaces around the split: the new line gets the indent
        local lead = #after:match("^[ \t]*")
        if lead > 0 then buf:delete(d.cy, d.cx, d.cy, d.cx + lead) end
        -- a line of only indentation is left empty
        if before:match("^[ \t]+$") then
            buf:delete(d.cy, 1, d.cy, d.cx)
            d.cx = 1
            indent = before
        end
        local closer = after:match("^%s*([%)%]}])")
        if extra ~= "" and closer then
            -- {|} -> the closer goes on a line of its own
            ed:insert_at_cursor("\n" .. indent .. extra)
            local cy, cx = d.cy, d.cx
            ed:insert_at_cursor("\n" .. indent)
            d.cy, d.cx = cy, cx
        else
            ed:insert_at_cursor("\n" .. indent .. extra)
        end
    end)
end, { hidden = true })
bind("newline", "enter")

cmd("tab", "Indent / insert tab", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local y1, _, y2 = ed:selection()
    if y1 and y2 > y1 then return ed:run("indent") end
    ed:change("edit", function()
        ed:delete_selection()
        local spaces, tw = ed:indent_style()
        if spaces then
            local col = tu.col_of(d.buf:line(d.cy), d.cx, ed.settings.tab_width)
            ed:insert_at_cursor(string.rep(" ", tw - col % tw))
        else
            ed:insert_at_cursor("\t")
        end
    end)
end, { hidden = true })
bind("tab", "tab")

local function indent_lines(ed, dir)
    if not ed:can_edit() then return end
    local d = ed.doc
    local y1, y2 = ed:sel_lines()
    local unit = ed:indent_unit()
    local _, tw = ed:indent_style()
    ed:change("edit", function()
        for y = y1, y2 do
            local line = d.buf:line(y)
            if dir > 0 then
                if line ~= "" then
                    d.buf:insert(y, 1, unit)
                    if y == d.cy and d.cx > 1 then d.cx = d.cx + #unit end
                    if y == d.my and d.mx > 1 then d.mx = d.mx + #unit end
                end
            else
                local n = 0
                if line:sub(1, 1) == "\t" then n = 1
                else
                    while n < tw and line:sub(n + 1, n + 1) == " " do n = n + 1 end
                end
                if n > 0 then
                    d.buf:delete(y, 1, y, n + 1)
                    if y == d.cy then d.cx = math.max(1, d.cx - n) end
                    if y == d.my then d.mx = math.max(1, d.mx - n) end
                end
            end
        end
    end)
end
cmd("indent", "Indent lines", function(ed) indent_lines(ed, 1) end)
bind("indent", "A-}")
cmd("unindent", "Unindent lines", function(ed) indent_lines(ed, -1) end)
bind("unindent", "C-tab", "A-tab", "A-{")

cmd("backspace", "Delete back", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local buf = d.buf
    if ed:selection() then
        ed:change("edit", function() ed:delete_selection() end)
        return
    end
    if ed.last_cmd ~= "backspace" then buf:seal() end
    buf:begin("bksp", d.cy, d.cx)
    local line = buf:line(d.cy)
    if d.cx > 1 then
        local before = line:sub(1, d.cx - 1)
        local px
        local spaces, tw = ed:indent_style()
        if spaces and before:match("^ +$") then
            local n = #before % tw
            if n == 0 then n = tw end
            px = d.cx - n
        else
            px = tu.prev_pos(line, d.cx)
        end
        local nx = d.cx
        local pc = line:sub(px, d.cx - 1)
        if ed.settings.auto_pair and PAIRS[pc] and line:sub(d.cx, d.cx) == PAIRS[pc] then
            nx = d.cx + 1   -- an empty pair goes together
        end
        buf:delete(d.cy, px, d.cy, nx)
        d.cx = px
    elseif d.cy > 1 then
        local plen = #buf:line(d.cy - 1)
        buf:delete(d.cy - 1, plen + 1, d.cy, 1)
        d.cy, d.cx = d.cy - 1, plen + 1
    end
    buf:finish(d.cy, d.cx)
end, { hidden = true })
bind("backspace", "bksp")

cmd("delete", "Delete forward", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local buf = d.buf
    if ed:selection() then
        ed:change("edit", function() ed:delete_selection() end)
        return
    end
    if ed.last_cmd ~= "delete" then buf:seal() end
    buf:begin("del", d.cy, d.cx)
    local line = buf:line(d.cy)
    if d.cx <= #line then
        buf:delete(d.cy, d.cx, d.cy, tu.next_pos(line, d.cx))
    elseif d.cy < buf:count() then
        buf:delete(d.cy, d.cx, d.cy + 1, 1)
    end
    buf:finish(d.cy, d.cx)
end, { hidden = true })
bind("delete", "del")

cmd("delete_word_left", "Delete word back", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    if ed:selection() then return ed:run("backspace") end
    ed:change("edit", function()
        if d.cx == 1 then
            if d.cy > 1 then
                local plen = #d.buf:line(d.cy - 1)
                d.buf:delete(d.cy - 1, plen + 1, d.cy, 1)
                d.cy, d.cx = d.cy - 1, plen + 1
            end
            return
        end
        local px = tu.prev_word(d.buf:line(d.cy), d.cx)
        d.buf:delete(d.cy, px, d.cy, d.cx)
        d.cx = px
    end)
end)
bind("delete_word_left", "C-bksp", "A-bksp")

cmd("delete_word_right", "Delete word forward", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    if ed:selection() then return ed:run("delete") end
    ed:change("edit", function()
        local line = d.buf:line(d.cy)
        if d.cx > #line then
            if d.cy < d.buf:count() then d.buf:delete(d.cy, d.cx, d.cy + 1, 1) end
            return
        end
        d.buf:delete(d.cy, d.cx, d.cy, tu.next_word(line, d.cx))
    end)
end)
bind("delete_word_right", "C-del", "A-del")

cmd("delete_to_end", "Cut to end of line", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local text = ""
    ed:change("edit", function()
        local len = #d.buf:line(d.cy)
        if d.cx <= len then text = d.buf:delete(d.cy, d.cx, d.cy, len + 1)
        elseif d.cy < d.buf:count() then text = d.buf:delete(d.cy, d.cx, d.cy + 1, 1) end
    end)
    if text ~= "" then ed:set_clip(text, false) end
end)
bind("delete_to_end", "A-k")

cmd("cut_to_eof", "Cut to end of file", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local n = d.buf:count()
    local text = ""
    ed:change("edit", function()
        text = d.buf:delete(d.cy, d.cx, n, #d.buf:line(n) + 1)
    end)
    if text ~= "" then ed:set_clip(text, false); ed:message("Cut to the end: " .. #text .. " bytes") end
end)
bind("cut_to_eof", "A-t")

-- A character by its Unicode code point (hex), as UTF-8.
cmd("insert_code", "Insert character by code...", function(ed)
    if not ed:can_edit() then return end
    local t = ed.host.prompt("Character code (hex, e.g. e9 or U+00B0):", "", {})
    if not t or t == "" then return end
    local hex = t:match("^%s*[Uu]%+(%x+)%s*$") or t:match("^%s*0[xX](%x+)%s*$") or t:match("^%s*(%x+)%s*$")
    if hex and #hex > 6 then hex = nil end      -- tonumber would wrap on 32 bits
    local cp = hex and tonumber(hex, 16)
    if not cp or cp < 1 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
        ed:error("Not a character code: " .. t)
        return
    end
    ed:insert_text(utf8.char(cp))
end)
bind("insert_code", "A-v")

cmd("overwrite", "Insert / overwrite mode", function(ed)
    ed.overwrite = not ed.overwrite
    ed:message(ed.overwrite and "Overwrite mode" or "Insert mode")
end, { ro = true })
bind("overwrite", "insert")

-- ── Clipboard ──

function Editor:set_clip(text, linewise, append, prepend)
    if append and self.clip.linewise and linewise then
        if prepend then self.clip.text = text .. self.clip.text
        else self.clip.text = self.clip.text .. text end
    else
        self.clip = { text = text, linewise = linewise }
    end
    self.clip_dirty = true
end

local function count_lines(text)
    local n = 1
    for _ in text:gmatch("\n") do n = n + 1 end
    return n
end

cmd("cut", "Cut (line when nothing selected)", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local buf = d.buf
    local sel = ed:selected_text()
    if sel then
        ed:change("edit", function() ed:delete_selection() end)
        ed:set_clip(sel, false)
        ed:message("Cut " .. #sel .. " bytes")
        return
    end
    local append = ed.last_cmd == "cut" and ed.cut_version == buf.version and ed.cut_y == d.cy
    local text
    local at_end = false
    ed:change("edit", function()
        local n = buf:count()
        local line = buf:line(d.cy)
        text = line .. "\n"
        if d.cy < n then
            buf:delete(d.cy, 1, d.cy + 1, 1)
            d.cx = 1
        elseif d.cy > 1 then
            -- the last line: the cursor stays at the end of the text, so
            -- a paste puts the line back where it was, and cutting on up
            -- collects the lines in their order
            buf:delete(d.cy - 1, #buf:line(d.cy - 1) + 1, d.cy, #line + 1)
            d.cy = d.cy - 1
            d.cx = #buf:line(d.cy) + 1
            at_end = true
        else
            buf:delete(1, 1, 1, #line + 1)
            d.cx = 1
        end
    end)
    -- cutting upward from the end puts each line before the ones cut
    ed:set_clip(text, true, append, at_end and ed.cut_was_end)
    ed.cut_was_end = at_end
    ed.cut_version, ed.cut_y = buf.version, d.cy
    local n = count_lines(ed.clip.text) - 1
    ed:message(n == 1 and "Cut 1 line" or ("Cut " .. n .. " lines"))
end)
bind("cut", "C-x", "C-k")

cmd("copy", "Copy (line when nothing selected)", function(ed)
    local d = ed.doc
    local sel = ed:selected_text()
    if sel then
        ed:set_clip(sel, false)
        ed:clear_mark()
        ed:message("Copied " .. #sel .. " bytes")
        return
    end
    ed:set_clip(d.buf:line(d.cy) .. "\n", true)
    ed:message("Copied line")
end, { ro = true })
bind("copy", "C-c", "A-6")

cmd("paste", "Paste", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local clip = ed.clip
    if clip.text == "" then ed:message("Clipboard is empty"); return end
    ed:change("edit", function()
        local had = ed:delete_selection()
        local line = d.buf:line(d.cy)
        if clip.linewise and not had and d.cy == d.buf:count() and d.cx == #line + 1 and line ~= "" then
            -- at the very end of the text: the lines go below
            ed:insert_at_cursor("\n" .. clip.text:gsub("\n$", ""))
        elseif clip.linewise and not had then
            local col = d.cx
            d.buf:insert(d.cy, 1, clip.text)
            d.cy = d.cy + count_lines(clip.text) - 1
            d.cx = math.min(col, #d.buf:line(d.cy) + 1)
        else
            ed:insert_at_cursor(clip.text)
        end
    end)
end)
bind("paste", "C-v", "C-u")

cmd("duplicate", "Duplicate line / selection", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local sel = ed:selected_text()
    ed:change("edit", function()
        if sel then
            local _, _, y2, x2 = ed:selection()
            d.buf:insert(y2, x2, sel)
            d.my, d.mx = y2, x2
            d.cy, d.cx = Buffer.end_of(y2, x2, sel)
            d.sticky = false
        else
            d.buf:insert(d.cy, #d.buf:line(d.cy) + 1, "\n" .. d.buf:line(d.cy))
            d.cy = d.cy + 1
        end
    end)
end)
bind("duplicate", "C-d")

local function move_lines(ed, dir)
    if not ed:can_edit() then return end
    local d = ed.doc
    local y1, y2 = ed:sel_lines()
    local n = d.buf:count()
    if (dir < 0 and y1 == 1) or (dir > 0 and y2 == n) then return end
    ed:change("edit", function()
        if dir < 0 then
            local above = d.buf:line(y1 - 1)
            d.buf:delete(y1 - 1, 1, y1, 1)
            d.buf:insert(y2 - 1, #d.buf:line(y2 - 1) + 1, "\n" .. above)
        else
            local below = d.buf:line(y2 + 1)
            d.buf:delete(y2, #d.buf:line(y2) + 1, y2 + 1, #below + 1)
            d.buf:insert(y1, 1, below .. "\n")
        end
        d.cy = d.cy + dir
        if d.my then d.my = d.my + dir end
    end)
end
cmd("move_up", "Move line up", function(ed) move_lines(ed, -1) end)
cmd("move_down", "Move line down", function(ed) move_lines(ed, 1) end)
bind("move_up", "A-up")
bind("move_down", "A-down")

-- ── Undo ──

cmd("undo", "Undo", function(ed)
    local d = ed.doc
    if d.view_only then ed:can_edit(); return end
    if not d.buf:can_undo() then ed:message("Nothing to undo"); return end
    local y, x = d.buf:undo()
    if not y then ed:message("Nothing to undo"); return end
    ed:clear_mark()
    d.cy, d.cx = y, x
    ed:message("Undone")
end)
bind("undo", "C-z", "A-u")

cmd("redo", "Redo", function(ed)
    local d = ed.doc
    if d.view_only then ed:can_edit(); return end
    if not d.buf:can_redo() then ed:message("Nothing to redo"); return end
    local y, x = d.buf:redo()
    if not y then ed:message("Nothing to redo"); return end
    ed:clear_mark()
    d.cy, d.cx = y, x
    ed:message("Redone")
end)
bind("redo", "C-y", "C-S-z", "A-e")

-- ── Search ──

-- Find needle in line from byte init. Returns s, e (inclusive) or nil, and
-- an error for a bad pattern.
local find, is_word_byte = string.find, tu.is_word_byte

local function ok_word(word, line, s, e)
    if not word then return true end
    return not is_word_byte(line:byte(s - 1)) and not is_word_byte(line:byte(e + 1))
end

function Editor:find_in(line, needle, init, back)
    local opts = self.search
    local hay, pat = line, needle
    local plain = not opts.pattern
    local word = opts.word
    if plain and not opts.case then
        -- a line with no letter of the needle in either case cannot match
        hay = line:lower()
        if self.lower_src ~= needle then self.lower_src, self.lower_pat = needle, needle:lower() end
        pat = self.lower_pat
    end
    if plain then
        if not back then
            local i = init
            while true do
                local s, e = find(hay, pat, i, true)
                if not s then return nil end
                if e >= s and ok_word(word, line, s, e) then return s, e end
                i = s + 1
            end
        end
        local best_s, best_e
        local i = 1
        while i < init do
            local s, e = find(hay, pat, i, true)
            if not s or s >= init then break end
            if ok_word(word, line, s, e) then best_s, best_e = s, e end
            i = s + 1
        end
        return best_s, best_e
    end
    -- a Lua pattern: may be invalid, may match empty. string.find anchors
    -- "^" at its start position, so an anchored pattern is tried at 1 only.
    local anchored = pat:sub(1, 1) == "^"
    if not back then
        local i = init
        if anchored and i > 1 then return nil end
        while i <= #hay + 1 do
            local okp, s, e = pcall(find, hay, pat, i)
            if not okp then return nil, nil, "bad pattern" end
            if not s then return nil end
            if e >= s and ok_word(word, line, s, e) then return s, e end
            if anchored then return nil end
            i = s + 1
        end
        return nil
    end
    local best_s, best_e
    local i = 1
    while i < init and not (anchored and i > 1) do
        local okp, s, e = pcall(find, hay, pat, i)
        if not okp then return nil, nil, "bad pattern" end
        if not s or s >= init then break end
        if e >= s and ok_word(word, line, s, e) then best_s, best_e = s, e end
        i = s + 1
    end
    return best_s, best_e
end

-- Next match from (y, x); wraps once. Returns y, s, e, wrapped.
function Editor:find_next(needle, y, x, back)
    local buf = self.doc.buf
    local n = buf:count()
    if not back then
        for k = 0, n do
            local yy = y + k
            local wrapped = false
            if yy > n then yy = yy - n; wrapped = true end
            local init = (k == 0) and x or 1
            if k == n then
                -- back on the first line: only before x
                local s, e, err = self:find_in(buf:line(yy), needle, 1)
                if err then return nil, err end
                if s and s < x then return yy, s, e, true end
                return nil
            end
            local s, e, err = self:find_in(buf:line(yy), needle, init)
            if err then return nil, err end
            if s then return yy, s, e, wrapped end
        end
        return nil
    end
    for k = 0, n do
        local yy = y - k
        local wrapped = false
        if yy < 1 then yy = yy + n; wrapped = true end
        local line = buf:line(yy)
        local init = (k == 0) and x or #line + 2
        if k == n then
            local s, e, err = self:find_in(line, needle, #line + 2, true)
            if err then return nil, err end
            if s and s >= x then return yy, s, e, true end
            return nil
        end
        local s, e, err = self:find_in(line, needle, init, true)
        if err then return nil, err end
        if s then return yy, s, e, wrapped end
    end
    return nil
end

function Editor:select_match(y, s, e)
    local d = self.doc
    d.my, d.mx, d.sticky = y, s, false
    d.cy, d.cx = y, e + 1
    self.search.active = true
end

function Editor:do_find(back)
    local needle = self.search.text
    if not needle or needle == "" then return self:run("find") end
    local d = self.doc
    local y, x = d.cy, d.cx
    local y1, x1 = self:selection()
    if back then
        if y1 then y, x = y1, x1 end
    end
    local fy, s, e, wrapped = self:find_next(needle, y, x, back)
    if not fy then
        if s then self:error("Bad pattern: " .. needle) else self:error("Not found: " .. needle) end
        return false
    end
    self:select_match(fy, s, e)
    local i, n = self:match_index(needle, fy, s)
    local count = n and string.format("%d of %d", i, n) or nil
    if wrapped then
        self:message("Search wrapped" .. (count and ("  (" .. count .. ")") or ""))
    elseif count then
        self:message(count)
    else
        self.msg = nil
    end
    return true
end

-- Which match (y, s) is, and how many there are: i, n. nil for a big file
-- or a pattern with too many matches. Cached per search and text version.
function Editor:match_index(needle, y, s)
    local d = self.doc
    local buf = d.buf
    if d.readonly or buf:count() > 5000 then return nil end
    local srch = self.search
    local key = needle .. (srch.case and "C" or "c") .. (srch.pattern and "P" or "p") ..
        (srch.word and "W" or "w")
    local ml = self.match_list
    if not ml or ml.key ~= key or ml.buf ~= buf or ml.version ~= buf.version then
        ml = { key = key, buf = buf, version = buf.version, ys = {}, ss = {} }
        local ys, ss = ml.ys, ml.ss
        for yy = 1, buf:count() do
            local line = buf:line(yy)
            local i = 1
            while true do
                local ms, me = self:find_in(line, needle, i)
                if not ms then break end
                ys[#ys + 1], ss[#ss + 1] = yy, ms
                if #ys > 9999 then self.match_list = nil; return nil end
                i = me + 1
            end
        end
        self.match_list = ml
    end
    for k = 1, #ml.ys do
        if ml.ys[k] == y and ml.ss[k] == s then return k, #ml.ys end
    end
    return nil
end

function Editor:search_toggles()
    local s = self.search
    return {
        { keys = { "C-e", "A-c" }, label = "Aa", get = function() return s.case end,
          set = function(v) s.case = v end },
        { keys = { "C-r", "A-r" }, label = ".*", get = function() return s.pattern end,
          set = function(v) s.pattern = v end },
        { keys = { "C-t", "A-w" }, label = "W", get = function() return s.word end,
          set = function(v) s.word = v end },
    }
end

cmd("find", "Find", function(ed)
    local d = ed.doc
    local sel = ed:selected_text()
    local default = (sel and not sel:find("\n")) and sel or ed.search.text or ""
    -- search as you type, from where the cursor was; Esc goes back there
    local origin = { d.cy, d.cx, d.my, d.mx, d.sticky, d.top_y, d.top_seg, d.left,
                     ed.search.text, ed.search.active }
    local y1, _, y2, x2 = ed:selection()
    local from_y, from_x = d.cy, d.cx
    if y1 then from_y, from_x = y2, x2 end
    local found_for = nil
    local function restore()
        d.cy, d.cx, d.my, d.mx, d.sticky, d.top_y, d.top_seg, d.left =
            origin[1], origin[2], origin[3], origin[4], origin[5], origin[6], origin[7], origin[8]
        ed.search.text, ed.search.active = origin[9], origin[10]
    end
    local on_change = nil
    if not d.readonly then
        on_change = function(text)
            restore()
            found_for = nil
            if text == "" then return end
            local fy, s, e = ed:find_next(text, from_y, from_x, false)
            ed.search.text = text
            if fy then
                ed:select_match(fy, s, e)
                found_for = text
                local i, n = ed:match_index(text, fy, s)
                if n then ed:message(i .. " of " .. n) end
            else
                ed.search.active = false
                ed:message("Not found")
            end
            ed:scroll_to_cursor()
        end
    end
    local text = ed.host.prompt("Find:", default, {
        history = ed.hist.find, toggles = ed:search_toggles(), select = true,
        on_change = on_change })
    if not text then restore(); return end
    if text == "" then text = origin[9] end
    if not text or text == "" then restore(); return end
    push_hist(ed.hist.find, text)
    ed.state_dirty = true
    if found_for == text then
        ed.search.text = text
        return
    end
    restore()
    ed.search.text = text
    -- from the end of the selection: a selected match is the one before
    d.cy, d.cx = from_y, from_x
    ed:clear_mark()
    ed:do_find(false)
end, { ro = true })
bind("find", "C-f", "C-w")

cmd("find_next", "Find next", function(ed) ed:do_find(false) end, { ro = true })
cmd("find_prev", "Find previous", function(ed) ed:do_find(true) end, { ro = true })
bind("find_next", "C-g", "f6", "A-n")
bind("find_prev", "C-S-g", "f7", "A-p")

-- Expand %0-%9 in a pattern replacement.
local function expand(repl, caps, whole)
    return (repl:gsub("%%(.)", function(c)
        if c == "0" then return whole end
        local n = tonumber(c)
        if n then return caps[n] or "" end
        return c
    end))
end
Editor.expand = expand

cmd("replace", "Replace", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local sel = ed:selected_text()
    local default = (sel and not sel:find("\n")) and sel or ed.search.text or ""
    local needle = ed.host.prompt("Replace:", default, {
        history = ed.hist.find, toggles = ed:search_toggles(), select = true })
    if not needle or needle == "" then return end
    local repl = ed.host.prompt("With:", ed.search.repl or "", { history = ed.hist.replace })
    if not repl then return end
    ed.search.text, ed.search.repl = needle, repl
    push_hist(ed.hist.find, needle)
    push_hist(ed.hist.replace, repl)
    ed.state_dirty = true
    local y1, x1 = ed:selection()
    if y1 then d.cy, d.cx = y1, x1 end
    ed:clear_mark()
    local buf = d.buf
    local count = 0
    local all = false
    local start_y, start_x = d.cy, d.cx
    local y, x = start_y, start_x
    local wrapped_once = false
    local bad = false
    buf:begin("replace", d.cy, d.cx)
    while true do
        local fy, s, e, wrapped = ed:find_next(needle, y, x, false)
        if not fy then
            if s then ed:error("Bad pattern: " .. needle); bad = true end
            break
        end
        if wrapped then
            if wrapped_once then break end   -- all the way round
            wrapped_once = true
        end
        -- back past where we began: done
        if wrapped_once and (fy > start_y or (fy == start_y and s >= start_x)) then break end
        local answer = "y"
        if not all then
            ed:select_match(fy, s, e)
            ed:scroll_to_cursor()
            answer = ed.host.ask("Replace this match?", {
                { "y", "Yes" }, { "n", "No" }, { "a", "All" }, { "q", "Stop" } })
            ed:clear_mark()
        end
        if answer == "a" then all = true; answer = "y" end
        if answer == "y" then
            local line = buf:line(fy)
            local text = repl
            if ed.search.pattern then
                local caps = { select(3, line:find(needle, s)) }
                text = expand(repl, caps, line:sub(s, e))
            end
            buf:delete(fy, s, fy, e + 1)
            buf:insert(fy, s, text)
            count = count + 1
            -- matches before the start, on its line, move it
            if wrapped_once and fy == start_y then start_x = start_x + #text - (e - s + 1) end
            y, x = fy, s + #text
            d.cy, d.cx = y, x
        elseif answer == "n" then
            y, x = fy, e + 1
            d.cy, d.cx = y, x
        else
            break
        end
    end
    buf:finish(d.cy, d.cx)
    if not bad then
        ed:message(count == 1 and "Replaced 1 match" or ("Replaced " .. count .. " matches"))
    end
end)
bind("replace", "C-r", "C-h", "A-r")

cmd("clear_search", "Clear search highlight", function(ed)
    ed.search.active = false
end, { ro = true })

-- ── Go to ──

cmd("goto", "Go to line", function(ed)
    local d = ed.doc
    local text = ed.host.prompt("Go to line[:col] or %:", "", { history = ed.hist["goto"] })
    if not text or text == "" then return end
    push_hist(ed.hist["goto"], text)
    local n = d.buf:count()
    local ls, cs = text:match("^%s*([%-%+]?%d+)%s*[:, ]?%s*(%d*)%s*$")
    if text:match("^%s*%$%s*$") or text:match("^%s*end%s*$") then ls, cs = tostring(n), "" end
    local pct = text:match("^%s*(%d+)%s*%%%s*$")
    if pct then ls, cs = tostring(math.max(1, (n * tonumber(pct)) // 100)), "" end
    if not ls then ed:error("Not a line number: " .. text); return end
    local line = tonumber(ls)
    if ls:sub(1, 1) == "+" then line = d.cy + line
    elseif line < 0 then line = n + 1 + line end
    if line < 1 then line = 1 end
    if line > n then line = n end
    d.cy = line
    d.cx = 1
    local col = tonumber(cs)
    if col and col > 0 then d.cx = tu.x_of_col(d.buf:line(line), col - 1, ed.settings.tab_width) end
    ed:clear_mark()
    -- show the line a third of the way down, not on the bottom row
    ed:scroll_to_cursor()
    ed:place_cursor_row(ed.rows // 3)
end, { ro = true })
bind("goto", "C-l", "C-_", "A-g")

local OPEN, CLOSE = { ["("] = ")", ["["] = "]", ["{"] = "}" }, { [")"] = "(", ["]"] = "[", ["}"] = "{" }

-- Position of the bracket matching the one at (y, x), or nil. Looks at
-- most `limit` lines away (default 5000).
local BRACKET_CLASS = { ["("] = "[%(%)]", [")"] = "[%(%)]", ["["] = "[%[%]]",
    ["]"] = "[%[%]]", ["{"] = "[{}]", ["}"] = "[{}]" }
function Editor:match_bracket(y, x, limit)
    local buf = self.doc.buf
    local line = buf:line(y)
    local c = line:sub(x, x)
    local dir
    if OPEN[c] then dir = 1
    elseif CLOSE[c] then dir = -1
    else return nil end
    local cb = c:byte()
    local cls = BRACKET_CLASS[c]
    local depth = 0
    limit = limit or 5000
    local n = buf:count()
    local y0 = y
    while y >= 1 and y <= n and math.abs(y - y0) <= limit do
        line = buf:line(y)
        if dir > 0 then
            local i = x
            while true do
                i = line:find(cls, i)
                if not i then break end
                if line:byte(i) == cb then depth = depth + 1
                else
                    depth = depth - 1
                    if depth == 0 then return y, i end
                end
                i = i + 1
            end
        elseif line:find(cls) then
            for i = x, 1, -1 do
                local b = line:byte(i)
                if b == cb then depth = depth + 1
                elseif b and line:sub(i, i):find(cls) then
                    depth = depth - 1
                    if depth == 0 then return y, i end
                end
            end
        end
        y = y + dir
        if dir > 0 then x = 1 else x = #buf:line(y) end
    end
    return nil
end

-- The bracket at the cursor or just before it.
function Editor:bracket_at_cursor()
    local d = self.doc
    local line = d.buf:line(d.cy)
    local c = line:sub(d.cx, d.cx)
    if OPEN[c] or CLOSE[c] then return d.cy, d.cx end
    c = line:sub(d.cx - 1, d.cx - 1)
    if d.cx > 1 and (OPEN[c] or CLOSE[c]) then return d.cy, d.cx - 1 end
end

cmd("match_bracket", "Go to matching bracket", function(ed)
    local by, bx = ed:bracket_at_cursor()
    if not by then ed:message("No bracket here"); return end
    local y, x = ed:match_bracket(by, bx)
    if not y then ed:error("No matching bracket"); return end
    ed.doc.cy, ed.doc.cx = y, x
end, { nav = true })
bind("match_bracket", "A-]", "A-[")

-- ── Text transforms ──

cmd("comment", "Comment / uncomment lines", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local lc = d.lang.line_comment
    local open, close
    if not lc then
        if d.lang.block then open, close = d.lang.block[1] .. " ", " " .. d.lang.block[2]
        else ed:error("No comments in " .. d.lang.name); return end
    end
    local y1, y2 = ed:sel_lines()
    local buf = d.buf
    -- uncomment when every non-blank line is commented
    local all = true
    local min_ind = HUGE
    for y = y1, y2 do
        local line = buf:line(y)
        if line:match("%S") then
            local ind = #tu.indent_of(line)
            if ind < min_ind then min_ind = ind end
            local rest = line:sub(ind + 1)
            if lc then
                if rest:sub(1, #lc) ~= lc then all = false end
            elseif rest:sub(1, #open - 1) ~= open:sub(1, -2) then
                all = false
            end
        end
    end
    if min_ind == HUGE then return end
    ed:change("edit", function()
        for y = y1, y2 do
            local line = buf:line(y)
            if line:match("%S") then
                local new
                if all then
                    local ind = tu.indent_of(line)
                    local rest = line:sub(#ind + 1)
                    if lc then
                        rest = rest:sub(#lc + 1)
                        if rest:sub(1, 1) == " " then rest = rest:sub(2) end
                    else
                        rest = rest:sub(#open):gsub("^ ", "")
                        local cs = close:sub(2)
                        if rest:sub(-#cs) == cs then rest = rest:sub(1, -#cs - 1):gsub(" $", "") end
                    end
                    new = ind .. rest
                else
                    local ind = line:sub(1, min_ind)
                    if lc then new = ind .. lc .. " " .. line:sub(min_ind + 1)
                    else new = ind .. open .. line:sub(min_ind + 1) .. close end
                end
                buf:set_line(y, new)
            end
        end
        ed:clamp_cursor()
    end)
    ed:message(all and "Uncommented" or "Commented")
end)
bind("comment", "C-/", "A-3", "C-7")

-- Reflow paragraphs to the fill column: the one around the cursor, or each
-- one in the selection (blank lines stay). A comment marker that starts
-- every line of a paragraph ("--", "#", "//", ">", ";", " *") is kept on
-- each new line; a list item ("- ", "* ", "1. ") hangs its later lines
-- under its text. Anything else at a line start is text, kept as is.
local MARKERS = { "%-%-+", "#+", "//+", ">+", ";+", "%*" }

-- The comment marker a line starts with (indent included) and the spaces
-- after it, or nil. "*" is one only in a /* */ language (a " * " comment
-- line); elsewhere it is a bullet. "--[[" and "#!" are not markers.
local function marker_of(line, c_like)
    local ind = line:match("^[ \t]*")
    local rest = line:sub(#ind + 1)
    for _, m in ipairs(MARKERS) do
        local mk = rest:match("^(" .. m .. ")")
        if mk then
            local after = rest:sub(#mk + 1)
            if m == "%*" and not c_like then return nil end
            if m == "%-%-+" and after:match("^%[=*%[") then return nil end
            if m == "#+" and after:sub(1, 1) == "!" then return nil end
            return ind .. mk, after:match("^[ \t]*")
        end
    end
    return nil
end

local function bullet_of(line, c_like)
    return line:match("^[ \t]*[%-%+] ") or line:match("^[ \t]*%d+[%.%)] ") or
           (not c_like and line:match("^[ \t]*%* ")) or nil
end

local function justify_lines(lines, width, c_like)
    local first = lines[1]
    local ind = first:match("^[ \t]*")
    local prefix, cont, strip
    local mk, sp = marker_of(first, c_like)
    if mk then
        -- the marker counts only if every line has it
        for i = 2, #lines do
            if marker_of(lines[i], c_like) ~= mk then mk = nil; break end
        end
    end
    local bullet = not mk and bullet_of(first, c_like)
    if mk then
        prefix = mk .. sp
        cont = prefix
        strip = function(l) local m, s2 = marker_of(l, c_like); return l:sub(#m + #s2 + 1) end
    elseif bullet then
        prefix = bullet
        cont = string.rep(" ", #bullet)
        strip = function(l, i) if i == 1 then return l:sub(#bullet + 1) end return l:match("^[ \t]*(.*)$") end
    else
        prefix = ind
        cont = ind
        strip = function(l) return l:match("^[ \t]*(.*)$") end
    end
    local words = {}
    for i, l in ipairs(lines) do
        for w in strip(l, i):gmatch("%S+") do words[#words + 1] = w end
    end
    local out = {}
    local cur, has = prefix, false
    for _, w in ipairs(words) do
        if has and #cur + 1 + #w > width then
            out[#out + 1] = cur
            cur = cont .. w
        elseif has then
            cur = cur .. " " .. w
        else
            cur = cur .. w
            has = true
        end
    end
    out[#out + 1] = cur
    return out
end
Editor.bullet_of = bullet_of
Editor.justify_lines = justify_lines

cmd("justify", "Justify paragraph", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local buf = d.buf
    local width = ed.settings.fill_col
    local y1, y2
    if ed:selection() then
        y1, y2 = ed:sel_lines()
    else
        if not buf:line(d.cy):match("%S") then ed:message("Not in a paragraph"); return end
        local cl = d.lang.block and d.lang.block[1] == "/*"
        y1, y2 = d.cy, d.cy
        while y1 > 1 and buf:line(y1 - 1):match("%S") and not bullet_of(buf:line(y1), cl) do y1 = y1 - 1 end
        while y2 < buf:count() and buf:line(y2 + 1):match("%S") and not bullet_of(buf:line(y2 + 1), cl) do
            y2 = y2 + 1
        end
    end
    -- each paragraph on its own (a list item starts one); blank lines stay
    local c_like = d.lang.block and d.lang.block[1] == "/*"
    local out = {}
    local para = {}
    local function flush()
        if #para > 0 then
            for _, l in ipairs(justify_lines(para, width, c_like)) do out[#out + 1] = l end
            para = {}
        end
    end
    for y = y1, y2 do
        local l = buf:line(y)
        if not l:match("%S") then
            flush()
            out[#out + 1] = l
        else
            if #para > 0 and bullet_of(l, c_like) then flush() end
            para[#para + 1] = l
        end
    end
    flush()
    local text = table.concat(out, "\n")
    ed:change("edit", function()
        buf:delete(y1, 1, y2, #buf:line(y2) + 1)
        buf:insert(y1, 1, text)
        d.cy = y1 + #out - 1
        d.cx = #out[#out] + 1
        ed:clear_mark()
    end)
    ed:message("Justified " .. (y2 - y1 + 1) .. " lines to " .. width .. " columns")
end)
bind("justify", "C-j", "A-j")

local function map_lines(ed, name, fn)
    if not ed:can_edit() then return end
    local d = ed.doc
    local y1, y2
    if ed:selection() then y1, y2 = ed:sel_lines() else y1, y2 = 1, d.buf:count() end
    local changed = 0
    ed:change("edit", function()
        for y = y1, y2 do
            local old = d.buf:line(y)
            local new = fn(old)
            if new ~= old then d.buf:set_line(y, new); changed = changed + 1 end
        end
        ed:clamp_cursor()
    end)
    ed:message(name .. ": " .. changed .. (changed == 1 and " line" or " lines"))
end

cmd("trim", "Trim trailing whitespace", function(ed)
    map_lines(ed, "Trimmed", function(l) return (l:gsub("[ \t]+$", "")) end)
end)
cmd("tabs_to_spaces", "Leading tabs to spaces", function(ed)
    local tw = ed.settings.tab_width
    map_lines(ed, "Converted", function(l)
        local ind = tu.indent_of(l)
        local w = tu.width(ind, tw)
        return string.rep(" ", w) .. l:sub(#ind + 1)
    end)
end)
cmd("spaces_to_tabs", "Leading spaces to tabs", function(ed)
    local tw = ed.settings.tab_width
    map_lines(ed, "Converted", function(l)
        local ind = tu.indent_of(l)
        local w = tu.width(ind, tw)
        return string.rep("\t", w // tw) .. string.rep(" ", w % tw) .. l:sub(#ind + 1)
    end)
end)

local function transform_sel(ed, name, fn)
    if not ed:can_edit() then return end
    local d = ed.doc
    local y1, x1, y2, x2 = ed:selection()
    if not y1 then
        local s, e = tu.word_at(d.buf:line(d.cy), d.cx)
        if not s then ed:message("Select some text first"); return end
        y1, x1, y2, x2 = d.cy, s, d.cy, e + 1
    end
    local text = d.buf:text(y1, x1, y2, x2)
    ed:change("edit", function()
        d.buf:delete(y1, x1, y2, x2)
        d.buf:insert(y1, x1, fn(text))
    end)
    ed:message(name)
end
cmd("upper", "Uppercase", function(ed) transform_sel(ed, "Uppercase", string.upper) end)
cmd("lower", "Lowercase", function(ed) transform_sel(ed, "Lowercase", string.lower) end)
bind("upper", "A-S-u")
bind("lower", "A-S-l")

cmd("sort", "Sort lines", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local y1, y2 = ed:sel_lines()
    if y1 == y2 then y1, y2 = 1, d.buf:count() end
    local lines = {}
    for y = y1, y2 do lines[#lines + 1] = d.buf:line(y) end
    table.sort(lines)
    ed:change("edit", function()
        d.buf:delete(y1, 1, y2, #d.buf:line(y2) + 1)
        d.buf:insert(y1, 1, table.concat(lines, "\n"))
        ed:clamp_cursor()
    end)
    ed:message("Sorted " .. #lines .. " lines")
end)

cmd("join", "Join lines", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local y1, y2 = ed:sel_lines()
    if y1 == y2 then y2 = y1 + 1 end
    if y2 > d.buf:count() then return end
    ed:change("edit", function()
        for _ = y1, y2 - 1 do
            local line = d.buf:line(y1)
            local nxt = d.buf:line(y1 + 1)
            local lead = #nxt:match("^[ \t]*")
            local trail = #line:match("[ \t]*$")
            d.buf:delete(y1, #line - trail + 1, y1 + 1, lead + 1)
            local sep = (line:match("%S") and nxt:match("%S")) and " " or ""
            d.buf:insert(y1, #line - trail + 1, sep)
            d.cy, d.cx = y1, #line - trail + 1
        end
        ed:clear_mark()
    end)
end)
bind("join", "A-S-j")

cmd("insert_date", "Insert date and time", function(ed)
    local t = ed.host.clock and ed.host.clock()
    if not t or not t.synced then ed:error("The clock is not set (needs WiFi)"); return end
    local text = t.text or string.format("%02d:%02d", t.hour, t.min)
    ed:insert_text(text)
end)

-- ── Completion ──

-- Complete the word before the cursor from the words in the file, nearest
-- first; again cycles through the other candidates.
cmd("complete", "Complete word", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    local buf = d.buf
    local st = ed.complete_state
    if ed.last_cmd == "complete" and st and st.doc == d and st.y == d.cy and
       st.x == d.cx and st.version == buf.version then
        st.i = st.i % #st.cands + 1
        local cand = st.cands[st.i]
        ed:change("complete", function()
            buf:delete(d.cy, st.x0, d.cy, d.cx)
            d.cx = st.x0
            ed:insert_at_cursor(cand:sub(#st.prefix + 1))
        end)
        st.x, st.version = d.cx, buf.version
        ed:message(cand .. "  (" .. st.i .. "/" .. #st.cands .. ")")
        return
    end
    local line = buf:line(d.cy)
    local s = d.cx
    while s > 1 and tu.is_word_byte(line:byte(s - 1)) do s = s - 1 end
    local prefix = line:sub(s, d.cx - 1)
    -- after "table.": what that table has, when it is known
    local chain = d.lang_key == "lua" and line:sub(1, s - 1):match("([%a_][%w_%.]*)[%.:]$")
    if chain and not line:sub(1, s - 1):find("%.%.$") then
        local members = definition.members(ed, d.cy, s, chain, ed.host.globals or _G)
        local items = {}
        for _, m in ipairs(members or {}) do
            if m.name:sub(1, #prefix):lower() == prefix:lower() and m.name ~= prefix then
                items[#items + 1] = { label = m.name, right = m.what }
            end
        end
        local i = #items == 1 and 1 or #items > 1 and ed.host.pick(chain .. ".", items, { filter = true, starts = true })
        if #items > 0 then
            if i then
                buf:seal()
                ed:change("insert", function()
                    buf:delete(d.cy, s, d.cy, d.cx)
                    d.cx = s
                    ed:insert_at_cursor(items[i].label)
                end)
            end
            return
        end
    end
    if prefix == "" then ed:message("No word to complete"); return end
    local cands, seen = {}, { [prefix] = true }
    local n = buf:count()
    local function scan(y)
        for w in buf:line(y):gmatch("[%w_\128-\255]+") do
            if #w > #prefix and not seen[w] and w:sub(1, #prefix) == prefix then
                seen[w] = true
                cands[#cands + 1] = w
            end
        end
    end
    scan(d.cy)
    for dist = 1, 3000 do
        if #cands >= 20 then break end
        local up, down = d.cy - dist, d.cy + dist
        if up < 1 and down > n then break end
        if up >= 1 then scan(up) end
        if down <= n then scan(down) end
    end
    if #cands == 0 then ed:message("No completion for " .. prefix); return end
    buf:seal()
    ed:change("complete", function() ed:insert_at_cursor(cands[1]:sub(#prefix + 1)) end)
    ed.complete_state = { doc = d, cands = cands, i = 1, prefix = prefix,
                          x0 = s + #prefix, y = d.cy, x = d.cx, version = buf.version }
    if #cands > 1 then ed:message(cands[1] .. "  (1/" .. #cands .. ", again for more)") end
end)
bind("complete", "C-]", "C-}")

-- ── Bookmarks ──

cmd("bookmark", "Bookmark line", function(ed)
    local d = ed.doc
    d.buf.marks = d.buf.marks or {}
    local on = Buffer.toggle_mark(d.buf, d.cy)
    ed:message(on and ("Bookmarked line " .. d.cy) or "Bookmark removed")
end)
local function jump_mark(ed, dir)
    local d = ed.doc
    local marks = d.buf.marks or {}
    if #marks == 0 then ed:message("No bookmarks (Alt+I sets one)"); return end
    local target
    if dir > 0 then
        for _, m in ipairs(marks) do if m > d.cy then target = m; break end end
        target = target or marks[1]
    else
        for i = #marks, 1, -1 do if marks[i] < d.cy then target = marks[i]; break end end
        target = target or marks[#marks]
    end
    d.cy, d.cx = target, 1
end
cmd("next_bookmark", "Next bookmark", function(ed) jump_mark(ed, 1) end, { nav = true })
cmd("prev_bookmark", "Previous bookmark", function(ed) jump_mark(ed, -1) end, { nav = true })
bind("bookmark", "A-insert", "C-f2")
bind("next_bookmark", "A-pgdn", "C-f3")
bind("prev_bookmark", "A-pgup", "C-f8")

-- ── Macros ──

cmd("macro_record", "Record macro (start / stop)", function(ed)
    if ed.recording then
        ed.recording = false
        ed.macro = ed.macro_rec
        ed.macro_rec = nil
        ed:message("Recorded " .. #ed.macro .. " keys: F9 plays them")
    else
        ed.recording = true
        ed.macro_rec = {}
        ed:message("Recording keys: F8 to stop")
    end
end, { ro = true })
-- After a playback: the undo steps its keys added become one.
function Editor:macro_end(st)
    self.playing = false
    local buf, stack, base_n = st.buf, st.stack, st.base_n
    if buf.undo_stack == stack and stack[base_n] == st.base and #stack > base_n + 1 then
        local merged = { kind = "macro", ops = {}, id = buf.next_id, open = false }
        buf.next_id = buf.next_id + 1
        for k = base_n + 1, #stack do
            local g = stack[k]
            if k == base_n + 1 then merged.by, merged.bx = g.by, g.bx end
            merged.ay, merged.ax = g.ay, g.ax
            for _, op in ipairs(g.ops) do merged.ops[#merged.ops + 1] = op end
        end
        for k = #stack, base_n + 1, -1 do stack[k] = nil end
        stack[base_n + 1] = merged
    end
end

cmd("macro_play", "Play macro", function(ed)
    if ed.recording then ed:error("Stop recording first (F8)"); return end
    if not ed.macro or #ed.macro == 0 then ed:message("No macro: F8 records one"); return end
    local d = ed.doc
    local buf = d.buf
    -- the keys run as they did when recorded (an undo in them undoes one
    -- step; keys typed into a prompt go to the prompt); then the steps
    -- they added become one, so one undo takes the whole playback back
    local stack = buf.undo_stack or {}
    local st = { buf = buf, stack = stack, base_n = #stack, base = stack[#stack] }
    buf:seal()
    ed.playing = true
    if ed.host.feed_keys then
        -- through the host's key queue, so prompts and lists get theirs
        local list = {}
        for _, k in ipairs(ed.macro) do list[#list + 1] = { k[1], k[2], fed = true } end
        list[#list + 1] = { "__macro_end", st, fed = true }
        ed.host.feed_keys(list)
        return
    end
    local ok, err = pcall(function()
        for _, k in ipairs(ed.macro) do
            ed:key(k[1], k[2])
            if ed.quit or ed.doc ~= d then break end
        end
    end)
    ed:macro_end(st)
    if not ok then error(err, 0) end
end)
bind("macro_record", "f8", "A-:")
bind("macro_play", "f9", "A-;")

-- ── Find in files ──
-- Search every text file under a folder (not hidden ones, not binary ones,
-- none over 256 KB) and list the matching lines; Enter opens one there. An
-- open file is searched as it is in the editor, unsaved changes too.

local BINARY_EXT = { png = true, jpg = true, jpeg = true, bmp = true, gif = true,
    bin = true, elf = true, uf2 = true, zip = true, wav = true, mp3 = true,
    qoa = true, mod = true, avi = true, pfn = true, o = true, a = true, so = true,
    tic = true, sig = true, dat = true }
local GREP_FILE_LIMIT = 256 * 1024
local GREP_MAX_FILES = 2000

-- Call fn(path, lines, doc) for each of those files; doc is the open one's.
-- true from fn stops. Returns how many files were read, and "cancelled" or
-- "partial" when that was not all, and how many were too big (those of a
-- language only: any other big file is likely not text).
function Editor:each_file(dir, progress, fn)
    local files, scanned, big = {}, 0, 0
    local found, all = fileio.walk(dir, { max = GREP_MAX_FILES })
    for _, path in ipairs(found) do
        local name = fileio.basename(path)
        local ext = name:match("%.([%w]+)$")
        if not (ext and BINARY_EXT[ext:lower()]) and not name:match("~new$") and
           not name:match("~$") and not name:match("^recover%-%x+%.txt$") and name ~= "replace-undo.txt" then
            files[#files + 1] = path
        end
    end
    for i, path in ipairs(files) do
        if progress and progress(i, #files) then return scanned, "cancelled" end
        local open = self:find_doc(path)
        if (fileio.fs.size(path) or 0) > GREP_FILE_LIMIT then
            if syntax.detect(path) ~= "text" or path:find("%.txt$") then big = big + 1 end
        else
            local r = open and open.buf.lines and { lines = open.buf.lines } or fileio.load(path)
            -- a NUL in its first 2 KB: a binary file
            local seen = 0
            for _, l in ipairs(r and r.lines or {}) do
                if l:find("%z") then r = nil; break end
                seen = seen + #l
                if seen > 2048 then break end
            end
            if r then
                scanned = scanned + 1
                if fn(path, r.lines, open) then return scanned end
            end
        end
    end
    return scanned, not all and "partial" or nil, big
end

function Editor:grep(needle, dir, progress)
    local results, more, bad = {}, false, false
    local scanned, why = self:each_file(dir, progress, function(path, lines)
        for y, line in ipairs(lines) do
            local ms, me, err = self:find_in(line, needle, 1)
            if err then bad = true; return true end
            if ms then
                results[#results + 1] = { path = path, y = y, s = ms, e = me, text = line }
                if #results >= 300 then more = true; return true end
            end
        end
    end)
    return results, scanned, more, bad and "bad pattern" or why
end

function Editor:show_grep()
    local g = self.grep_results
    if not g or #g.list == 0 then self:message("No results to show"); return end
    local items = {}
    for i, r in ipairs(g.list) do
        local text = r.text:gsub("^%s+", ""):gsub("\t", " ")
        items[i] = { label = fileio.basename(r.path) .. ":" .. r.y .. "  " .. text,
                     right = "", r = r }
    end
    local title = string.format("%d match%s for %s", #g.list, #g.list == 1 and "" or "es", g.needle)
    if g.more then title = title .. " (first 300)"
    elseif g.partial then title = title .. " (not all files)" end
    local i = self.host.pick(title, items, { selected = g.last or 1, filter = true })
    if not i then return end
    g.last = i
    local r = items[i].r
    local d = self:open_path(r.path)
    if not d then return end
    d.cy = math.min(r.y, d.buf:count())
    local line = d.buf:line(d.cy)
    if line == r.text then
        self:select_match(d.cy, r.s, r.e)
    else
        d.cx = 1
        self:clear_mark()
    end
    self:scroll_to_cursor()
    self:place_cursor_row(self.rows // 3)
end

-- The folder to go through: the app's is offered, else the file's.
local function ask_folder(ed)
    local dir = ed.host.prompt("In folder:", replacer.default_dir(ed), {
        history = ed.hist.path, complete = "path" })
    if not dir then return nil end
    dir = ed:resolve(dir) or "/"
    if dir ~= "/" and dir:sub(-1) == "/" then dir = dir:sub(1, -2) end
    if not fileio.fs.isDir(dir) then ed:error("No folder " .. dir); return nil end
    return dir
end

cmd("grep", "Find in files...", function(ed)
    local sel = ed:selected_text()
    local default = (sel and not sel:find("\n")) and sel or ed.search.text or ""
    local needle = ed.host.prompt("Find in files:", default, {
        history = ed.hist.find, toggles = ed:search_toggles(), select = true })
    if not needle or needle == "" then return end
    local dir = ask_folder(ed)
    if not dir then return end
    push_hist(ed.hist.find, needle)
    ed.search.text = needle
    ed.state_dirty = true
    local progress = ed.host.progress and function(i, n)
        return ed.host.progress("Searching " .. n .. " files (Esc stops)", i, n)
    end
    local list, scanned, more, why = ed:grep(needle, dir, progress)
    if why == "bad pattern" then ed:error("Bad pattern: " .. needle); return end
    ed.grep_results = { list = list, needle = needle, more = more, partial = why == "partial" }
    if why == "cancelled" and #list == 0 then ed:message("Search cancelled"); return end
    if #list == 0 then 
        ed:message("No match in " .. scanned .. " files under " .. dir ..
            (why == "partial" and " (not all of them)" or ""))
        return
    end
    ed:show_grep()
end, { ro = true })
cmd("grep_results", "Find in files: results again", function(ed) ed:show_grep() end, { ro = true })
bind("grep", "C-S-f")
bind("grep_results", "C-S-e")

cmd("replace_files", "Replace in files...", function(ed)
    local sel = ed:selected_text()
    local default = (sel and not sel:find("\n")) and sel or ed.search.text or ""
    local needle = ed.host.prompt("Replace in files:", default, {
        history = ed.hist.find, toggles = ed:search_toggles(), select = true })
    if not needle or needle == "" then return end
    local repl = ed.host.prompt("With:", ed.search.repl or "", { history = ed.hist.replace })
    if not repl then return end
    local dir = ask_folder(ed)
    if not dir then return end
    push_hist(ed.hist.find, needle)
    push_hist(ed.hist.replace, repl)
    ed.search.text, ed.search.repl = needle, repl
    ed.state_dirty = true
    replacer.run(ed, needle, repl, dir)
end, { ro = true })
bind("replace_files", "C-S-r")
cmd("replace_undo", "Undo the last replace in files", function(ed) replacer.undo(ed) end, { ro = true })

-- ── Back and forward ──
-- Commands that jump (go to line, find, the bracket, the ends, bookmarks,
-- other files) leave the place they left on a back list; Alt+Left goes
-- back there and Alt+Right forward again.

local function here(ed) return { doc = ed.doc, y = ed.doc.cy, x = ed.doc.cx } end

local function go(ed, pos)
    if pos.doc ~= ed.doc then ed:switch_to(pos.doc) end
    local d = ed.doc
    d.cy, d.cx = pos.y, pos.x
    ed:clear_mark()
    ed:clamp_cursor()
end

local function live(ed, pos) return ed:doc_index(pos.doc) ~= nil end

-- Drop a closed document from the back and forward lists (and its memory).
function Editor:forget_jumps(d)
    for _, list in ipairs({ self.back or {}, self.fwd or {} }) do
        for i = #list, 1, -1 do
            if list[i].doc == d then table.remove(list, i) end
        end
    end
end

function Editor:push_jump(pos)
    self.back = self.back or {}
    local top = self.back[#self.back]
    if top and top.doc == pos.doc and top.y == pos.y then return end
    self.back[#self.back + 1] = pos
    if #self.back > 50 then table.remove(self.back, 1) end
    self.fwd = {}
end

cmd("back", "Go back", function(ed)
    ed.back = ed.back or {}
    while #ed.back > 0 do
        local pos = table.remove(ed.back)
        if live(ed, pos) then
            ed.fwd = ed.fwd or {}
            ed.fwd[#ed.fwd + 1] = here(ed)
            go(ed, pos)
            return
        end
    end
    ed:message("Nowhere to go back to")
end)
cmd("forward", "Go forward", function(ed)
    ed.fwd = ed.fwd or {}
    while #ed.fwd > 0 do
        local pos = table.remove(ed.fwd)
        if live(ed, pos) then
            ed.back = ed.back or {}
            ed.back[#ed.back + 1] = here(ed)
            go(ed, pos)
            return
        end
    end
    ed:message("Nowhere to go forward to")
end)
bind("back", "A-left")
bind("forward", "A-right")

-- ── The function list ──

-- The document's functions (headings, sections...), kept until it changes;
-- nil when its language has none (outline.lua).
function Editor:outline()
    local d = self.doc
    if d.readonly then return nil end
    local o = d.outline
    if not o or o.version ~= d.buf.version or o.lang ~= d.lang_key then
        o = { version = d.buf.version, lang = d.lang_key }
        self:syn_state(d.buf:count())      -- fills d.syn to the end
        o.list = outline.list(d.lang_key, d.buf.lines, d.syn)
        d.outline = o
    end
    return o.list
end

cmd("functions", "Functions (headings, sections)...", function(ed)
    local d = ed.doc
    if d.readonly then ed:message("This file is too big to list"); return end
    local list = ed:outline()
    if not list then ed:message("Nothing to list in " .. d.lang.name); return end
    local noun = outline.NOUNS[d.lang_key]
    if #list == 0 then ed:message("No " .. noun .. "s in this file"); return end
    local items = {}
    for i, it in ipairs(list) do
        local label = string.rep("  ", math.min(it.level, 8)) .. it.label
        if #label > 44 then label = label:sub(1, 42) .. ".." end      -- leave room for the line
        items[i] = { label = label, key = it.name, right = tostring(it.y) }
    end
    local title = string.format("%d %s%s in %s", #list, noun, #list == 1 and "" or "s", ed:doc_name(d))
    local i = ed.host.pick(title, items, { selected = outline.at(list, d.cy) or 1, filter = true })
    if not i then return end
    d.cy, d.cx = list[i].y, list[i].x
    ed:clear_mark()
    ed:scroll_to_cursor()
    ed:place_cursor_row(ed.rows // 3)
end, { ro = true })
bind("functions", "C-S-l", "A-f")

cmd("definition", "Go to definition", function(ed) definition.go(ed) end, { ro = true })
bind("definition", "C-S-d", "A-o")

-- ── Syntax check ──
-- Lua is compiled (load() does not run it); JSON goes through the host's
-- decoder. Returns true, false + line + message, or nil (no checker). The
-- answer is kept until the text changes: a run checks what a save just did.

function Editor:check(d)
    d = d or self.doc
    local c = d.checked
    if not c or c.version ~= d.buf.version or c.lang ~= d.lang_key then
        c = { version = d.buf.version, lang = d.lang_key }
        c.ok, c.line, c.msg = self:check_text(d)
        d.checked = c
    end
    return c.ok, c.line, c.msg
end

function Editor:check_text(d)
    if d.readonly or not d.buf.lines then return nil end
    if d.lang_key == "lua" then
        local text = d.buf:concat("\n")
        -- as lua does for a file: a BOM and a #! first line are not code
        text = text:gsub("^\239\187\191", "")
        if text:sub(1, 1) == "#" then text = "--" .. text end
        local f, err = load(text, "=" .. self:doc_name(d), "t")
        if f then return true end
        err = tostring(err)
        local line, msg = err:match(":(%d+): (.*)$")
        return false, tonumber(line) or 1, msg or err
    elseif d.lang_key == "json" and self.host.json_error then
        local text = d.buf:concat("\n")
        local err = self.host.json_error(text)
        if not err then return true end
        local pos = tonumber(err:match("at byte (%d+)")) or 1
        local line = 1
        for _ in text:sub(1, pos):gmatch("\n") do line = line + 1 end
        local msg = err:gsub("^json%.decode: ", ""):gsub(" at byte %d+", "")
        return false, line, msg
    end
    return nil
end

-- The syntax error that changing lines ({ { y, old } }) brought to a file with
-- these lines now, as "name:line: message"; nil when there is none, or was
-- one before. Like a save's check, not for the longest files.
function Editor:check_change(path, lines, edits)
    local key = syntax.detect(path, lines[1])
    if key ~= "lua" and key ~= "json" or #lines > 3000 then return nil end
    local d = { path = path, lang_key = key, buf = Buffer.new(lines) }
    local okc, line, msg = self:check_text(d)
    if okc ~= false then return nil end
    local before = { table.unpack(lines) }
    for _, c in ipairs(edits) do before[c.y] = c.old end
    d.buf = Buffer.new(before)
    if self:check_text(d) == false then return nil end
    return fileio.basename(path) .. ":" .. line .. ": " .. msg
end

cmd("check", "Check syntax (Lua, JSON)", function(ed)
    local d = ed.doc
    local okc, line, msg = ed:check(d)
    if okc == nil then ed:message("No syntax check for " .. d.lang.name); return end
    if okc then ed:message(d.lang.name .. " syntax OK"); return end
    d.cy, d.cx = line, 1
    ed:clear_mark()
    ed:clamp_cursor()
    ed:error("Line " .. line .. ": " .. msg)
end, { ro = true })
bind("check", "C-t")

-- ── Run ──

cmd("run", "Run (the app folder, or this file)", function(ed) runner.run(ed) end, { ro = true })
cmd("run_file", "Run this file only", function(ed) runner.run(ed, true) end, { ro = true })
cmd("run_error", "Go to the last run's error", function(ed) runner.show_error(ed) end, { ro = true })
cmd("run_here", "Run here as plain Lua, show the output", function(ed) evaluate.run(ed) end, { ro = true })
bind("run", "f5")
bind("run_here", "C-S-p")
bind("run_file", "C-f5")

-- ── Files ──

function Editor:find_doc(path)
    for _, d in ipairs(self.docs) do if fileio.same(d.path, path) then return d end end
end

function Editor:restore_pos(d)
    for _, r in ipairs(self.recent) do
        if fileio.same(r.path, d.path) then
            d.cy, d.cx = r.y, r.x
            local n = d.buf:count()
            if d.cy > n then d.cy = n end
            local len = #d.buf:line(d.cy)
            if d.cx > len + 1 then d.cx = len + 1 end
            return
        end
    end
end

-- Open path in a new document (or switch to it when it is open). A path
-- that does not exist yet opens as a new file of that name.
function Editor:open_path(path)
    path = normalize(path)
    local open = self:find_doc(path)
    if open then self:switch_to(open); self:message("Switched to " .. self:doc_name(open)); return open end
    local fs = fileio.fs
    if fs.isDir and fs.isDir(path) then self:error("That is a directory: " .. path); return nil end
    -- unsaved changes to this file from last time: offer them before the
    -- next copy would replace them
    if not self.opening_recovery then
        for _, item in ipairs(self:recoveries()) do
            if fileio.same(item.path, path) then
                local a = self.host.ask("Unsaved changes to " .. fileio.basename(path) ..
                    " from last time. Recover them?", { { "y", "Yes" }, { "n", "No, drop them" } })
                if a == "y" then return self:open_recovery(item) end
                if a == "n" then fs.delete(item.file) end
                if a == nil then return nil end
                break
            end
        end
    end
    self.last_dir = fileio.dir_of(path)
    if not fs.exists(path) then
        local d = new_doc(Buffer.new({ "" }), path)
        set_lang(d)
        self:add_doc(d)
        self:message("New file: " .. path)
        return d
    end
    local size = fs.size(path) or 0
    local free = self.host.mem_free and self.host.mem_free()
    local big = size > Editor.EDIT_LIMIT or (free and size * 3 > free)
    local progress = self.host.progress and function(done, total)
        self.host.progress((big and "Indexing " or "Loading ") .. fileio.basename(path), done, total)
    end
    local d
    if big then
        local p, err = fileio.open_pager(path, progress)
        if not p then self:error("Cannot open " .. path .. ": " .. tostring(err)); return nil end
        d = new_doc(p, path)
        d.readonly = true
        d.crlf = p.crlf
        set_lang(d)
        self:add_doc(d)
        self:message(string.format("Read-only (%d KB): %d lines", size // 1024, p:count()))
    else
        local r, err = fileio.load(path, progress)
        if not r then self:error("Cannot open " .. path .. ": " .. tostring(err)); return nil end
        d = new_doc(Buffer.new(r.lines), path)
        d.crlf, d.trailing_nl = r.crlf, r.trailing_nl
        d.indent_spaces, d.indent_width = Editor.detect_indent(d.buf)
        set_lang(d)
        self:add_doc(d)
        self:message(string.format("%s: %d lines%s", fileio.basename(path), d.buf:count(),
            d.crlf and " (CRLF)" or ""))
    end
    self:restore_pos(d)
    self:remember(d)
    self:scroll_to_cursor()
    self:place_cursor_row(math.min(self:cursor_row() or 0, self.rows // 3))
    return d
end

-- Write a document. With no path (or ask), prompts for one.
function Editor:save_doc(d, ask)
    d = d or self.doc
    if d.readonly then self:error("Read-only: this file is too big to edit"); return false end
    local path = d.path
    if ask or not path then
        local default = path or d.was or (self:base_dir() .. "/")
        local answer = self.host.prompt("Save as:", default, {
            history = self.hist.path, complete = "path", select = (path or d.was) ~= nil })
        if not answer then self:message("Not saved"); return false end
        local p = self:resolve(answer)
        if not p or p:sub(-1) == "/" or fileio.basename(p) == "" then
            self:error("No file name given"); return false
        end
        local fs = fileio.fs
        local open = self:find_doc(p)
        if open and open ~= d then
            self:error(self:doc_name(open) .. " is open too: close it first"); return false
        end
        if p ~= d.path and fs.exists(p) then
            if fs.isDir and fs.isDir(p) then self:error("That is a directory: " .. p); return false end
            local a = self.host.ask(fileio.basename(p) .. " exists. Replace it?",
                { { "y", "Yes" }, { "n", "No" } })
            if a ~= "y" then self:message("Not saved"); return false end
        end
        push_hist(self.hist.path, p)
        path = p
    end
    local dir = fileio.dir_of(path)
    if dir ~= "" and fileio.fs.isDir and not fileio.fs.isDir(dir) then
        local a = self.host.ask("No folder " .. dir .. ". Create it?",
            { { "y", "Yes" }, { "n", "No" } })
        if a ~= "y" then self:message("Not saved"); return false end
        if not fileio.mkdirs(dir) then self:error("Cannot create " .. dir); return false end
    end
    local ok, info = fileio.save(path, d.buf.lines, {
        crlf = d.crlf, trailing_nl = d.trailing_nl, backup = self.settings.backup })
    if not ok then self:error("Save failed: " .. tostring(info)); return false end
    local renamed = d.path ~= path
    d.path, d.was = path, nil
    self.last_dir = fileio.dir_of(path)
    d.buf:mark_saved()
    self:drop_recovery(d)
    if renamed then set_lang(d) end
    self:forget_titles()
    self:remember(d)
    local n = d.buf:count()
    self:message(string.format("Saved %s: %d line%s, %d bytes", fileio.basename(path), n,
        n == 1 and "" or "s", info))
    -- a quick check of what was saved: a syntax error shows, the save stands
    if n <= 3000 then
        local okc, line, msg = self:check(d)
        if okc == false then
            self:error(string.format("Saved, but line %d: %s (Ctrl+T)", line, msg))
        end
    end
    return true
end

-- Close a document, asking about unsaved changes. Returns true when closed.
function Editor:close_doc(d)
    d = d or self.doc
    if d.buf:modified() then
        local a = self.host.ask("Save changes to " .. self:doc_name(d) .. "?",
            { { "y", "Yes" }, { "n", "No" }, { "c", "Cancel" } })
        if a == "y" then
            if self.doc ~= d then self:switch_to(d) end
            if not self:save_doc(d) then return false end
        elseif a ~= "n" then
            return false
        end
    end
    self:remember(d)
    self:drop_recovery(d)
    if self.forget_jumps then self:forget_jumps(d) end
    local i = self:doc_index(d)
    table.remove(self.docs, i)
    if #self.docs == 0 then
        self.quit = true
        self.doc = d   -- keep something to draw until the app exits
        return true
    end
    if self.doc == d then self.doc = self.docs[math.min(i, #self.docs)] end
    self:message("Closed " .. self:doc_name(d))
    return true
end

-- Close every document (asking for each); true when all closed.
function Editor:quit_all()
    local current = self.doc
    while #self.docs > 0 do
        local d = self.docs[#self.docs]
        if d.buf:modified() then self:switch_to(d) end
        if not self:close_doc(d) then self.quit = false; return false end
    end
    self:remember(current)       -- the first one offered next time
    self.quit = true
    return true
end

-- ── Recovery copies ──
-- A modified document is copied to <data>/recover-<id>.txt when the keys
-- stop for a while (app.lua calls autosave), and the copy is removed once
-- the document is saved or closed. One still there at the next start (the
-- battery ran out, the app was closed from the system menu) is offered on
-- the start screen.

local RECOVER_HEADER = "#editor-recovery v2 "
Editor.RECOVER_LIMIT = 512 * 1024
local uid = 0

-- FNV-1a. Hex literals: the device's Lua has 32-bit integers, where a
-- decimal 2166136261 would be a float and ~ would raise.
local function fnv(s)
    local h = 0x811C9DC5
    for i = 1, #s do
        h = ((h ~ s:byte(i)) * 16777619) & 0xFFFFFFFF
    end
    return h
end

function Editor:recovery_file(d)
    local dir = self.host.data_dir and self.host.data_dir()
    if not dir then return nil end
    if not d.uid then uid = uid + 1; d.uid = uid end
    local key = d.path or ("untitled-" .. d.uid .. "-" .. now(self))
    if not d.recover_key or (d.path and d.recover_key ~= d.path) then d.recover_key = key end
    return string.format("%s/recover-%08x.txt", dir, fnv(d.recover_key))
end

function Editor:drop_recovery(d)
    local f = d.recover_file
    for _, x in ipairs(self.docs) do if x ~= d and x.recover_file == f then f = nil end end
    if f and fileio.fs.exists(f) then fileio.fs.delete(f) end
    d.recover_file, d.recovered_version = nil, nil
end

-- Copy every modified document whose copy is out of date. Returns how many.
function Editor:autosave()
    local n = 0
    for _, d in ipairs(self.docs) do
        local buf = d.buf
        if not d.readonly and buf.lines then
            if not buf:modified() then
                if d.recover_file then self:drop_recovery(d) end
            elseif d.recovered_version ~= buf.version and d.recover_skip ~= buf.version then
                local bytes = 0
                for i = 1, #buf.lines do bytes = bytes + #buf.lines[i] + 1 end
                if bytes > Editor.RECOVER_LIMIT then
                    d.recover_skip = buf.version
                else
                    local file = self:recovery_file(d)
                    -- the file was renamed by Save as: its old copy goes
                    if d.recover_file and d.recover_file ~= file then self:drop_recovery(d) end
                    local head = RECOVER_HEADER .. (d.crlf and "C" or "L") ..
                        (d.trailing_nl == nil and "a" or d.trailing_nl and "t" or "n") .. " " .. (d.path or "-")
                    if file and fileio.write_lines(file, head, buf.lines) then
                        d.recover_file, d.recovered_version = file, buf.version
                        n = n + 1
                    end
                end
            end
        end
    end
    return n
end

-- Recovery copies on the card: { {file=, path=, name=}, ... }
function Editor:recoveries()
    local dir = self.host.data_dir and self.host.data_dir()
    local fs = fileio.fs
    if not dir or not fs.listDir then return {} end
    local ok, entries = pcall(fs.listDir, dir)
    if not ok or type(entries) ~= "table" then return {} end
    local out = {}
    for _, e in ipairs(entries) do
        if not e.is_dir and e.name:match("^recover%-%x+%.txt$") then
            local file = dir .. "/" .. e.name
            local f = fs.open(file, "r")
            local head = f and fs.read(f, 300) or ""
            if f then fs.close(f) end
            local eol, nl, path = head:match("^" .. RECOVER_HEADER:gsub("%-", "%%-") .. "([CL])([atn]) ([^\n]*)\n")
            if path then
                if path == "-" then path = nil end
                local trailing = nil
                if nl == "t" then trailing = true elseif nl == "n" then trailing = false end
                out[#out + 1] = { file = file, path = path, crlf = eol == "C",
                                  trailing_nl = trailing,
                                  name = path and fileio.basename(path) or "Untitled" }
            end
        end
    end
    return out
end

-- Open a recovery copy as a modified document (its own path, if it had one).
function Editor:open_recovery(item)
    local r, err = fileio.load(item.file)
    if not r then self:error("Cannot read " .. item.file .. ": " .. tostring(err)); return nil end
    table.remove(r.lines, 1)
    if #r.lines == 0 then r.lines[1] = "" end
    local d = new_doc(Buffer.new(r.lines), item.path)
    d.crlf, d.trailing_nl = item.crlf or false, item.trailing_nl
    d.buf:mark_unsaved()
    d.recover_file = item.file
    d.recover_key = item.path
    if item.path then
        local ex = self:find_doc(item.path)
        if ex then
            -- open already: the copy replaces nothing; it opens beside it,
            -- and its next copy is not written over the other's
            d.path, d.recover_key = nil, nil
        end
    end
    d.indent_spaces, d.indent_width = Editor.detect_indent(d.buf)
    set_lang(d)
    self:add_doc(d)
    self:restore_pos(d)
    self:message("Recovered " .. self:doc_name(d) .. ": check it, then save")
    return d
end

cmd("write_selection", "Write selection to a file...", function(ed)
    local text = ed:selected_text()
    if not text then ed:message("Select some text first (Ctrl+Space, then move)"); return end
    local answer = ed.host.prompt("Write selection to:", ed:base_dir() .. "/", {
        history = ed.hist.path, complete = "path" })
    if not answer then return end
    local p = ed:resolve(answer)
    if not p or fileio.basename(p) == "" then ed:error("No file name given"); return end
    if ed:find_doc(p) then ed:error(fileio.basename(p) .. " is open: close it first"); return end
    local fs = fileio.fs
    if fs.exists(p) then
        local a = ed.host.ask(fileio.basename(p) .. " exists. Replace it?", { { "y", "Yes" }, { "n", "No" } })
        if a ~= "y" then return end
    end
    local lines = Buffer.split_lines(text)
    local okw, err = fileio.save(p, lines, { trailing_nl = text:sub(-1) ~= "\n" })
    if okw then ed:message("Wrote " .. #text .. " bytes to " .. fileio.basename(p))
    else ed:error("Write failed: " .. tostring(err)) end
end, { ro = true })

cmd("save", "Save", function(ed) ed:save_doc(ed.doc, false) end, { ro = true })
cmd("save_as", "Save as...", function(ed) ed:save_doc(ed.doc, true) end, { ro = true })
-- The browser on the whole screen. Returns the path chosen, or nil.
function Editor:browse(title)
    local view = Browser.new(self, title)
    self.host.list(view)
    return view.result
end

-- The start screen: the open files, the recent ones, a new one or the browser,
-- and unsaved work from last time. Esc in a file comes here, with the files
-- left open; Esc here quits. start: the editor has just been started.
function Editor:home(start)
    local host = self.host
    self.msg_err = false
    if start and #self.recent == 0 and #self:recoveries() == 0 then
        local p = self:browse("Text Editor")
        if p and self:open_path(p) then return end
    end
    if not self.doc then self:new_file() end      -- a header to draw
    local browsed = false
    while not (host.pending and host.pending()) and not self.msg_err do
        local items, sel, own = {}, nil, {}
        for _, d in ipairs(self.docs) do if d.recover_file then own[d.recover_file] = true end end
        for _, r in ipairs(self:recoveries()) do
            if not own[r.file] then
                items[#items + 1] = { label = "Recover " .. r.name, right = "unsaved changes", rec = r }
                sel = 1
            end
        end
        local new = #items + 1
        items[new] = { label = "New file", right = "" }
        items[new + 1] = { label = "Open a file...", right = "browse the card", browse = true }
        for _, d in ipairs(self.docs) do
            if not pristine(d) then
                items[#items + 1] = { label = self:doc_name(d) .. (d.buf:modified() and " [+]" or ""),
                                      right = d.path or "open", doc = d }
                if d == self.doc then sel = #items end
            end
        end
        for _, r in ipairs(self.recent) do
            if not self:find_doc(r.path) then
                items[#items + 1] = { label = fileio.basename(r.path), right = r.path, path = r.path }
            end
        end
        sel = browsed and new + 1 or sel or items[new + 2] and new + 2 or new
        local i = host.pick("Text Editor", items, { selected = sel, filter = true, home = true })
        local it = items[i]
        browsed = false
        if not it then
            if not (host.pending and host.pending()) then self:quit_all() end
            return
        elseif it.rec then
            if self:open_recovery(it.rec) then return end
        elseif it.doc then
            self:switch_to(it.doc)
            return
        elseif it.browse then
            local p = self:browse("Open")
            if p and self:open_path(p) then return end
            browsed = true
        elseif it.path then
            if self:open_path(it.path) then return end
        else
            for _, d in ipairs(self.docs) do
                if pristine(d) then self:switch_to(d); return end
            end
            self:new_file()
            return
        end
    end
end

cmd("open", "Browse and open files...", function(ed)
    local path = ed:browse("Open")
    if path then ed:open_path(path) end
end, { ro = true })
cmd("open_path", "Open by path...", function(ed)
    local answer = ed.host.prompt("Open:", ed:base_dir() .. "/", {
        history = ed.hist.path, complete = "path" })
    if not answer then return end
    local p = ed:resolve(answer)
    if p then push_hist(ed.hist.path, p); ed:open_path(p) end
end, { ro = true })
cmd("new", "New file", function(ed) ed:new_file() end, { ro = true })
cmd("close", "Close file", function(ed) ed:close_doc(ed.doc) end, { ro = true })
cmd("quit", "Quit", function(ed) ed:quit_all() end, { ro = true })
cmd("revert", "Reload from disk", function(ed)
    local d = ed.doc
    if not d.path or not fileio.fs.exists(d.path) then ed:error("Not saved on the card yet"); return end
    if d.buf:modified() then
        local a = ed.host.ask("Drop your changes and reload?", { { "y", "Yes" }, { "n", "No" } })
        if a ~= "y" then return end
    end
    local cy, cx = d.cy, d.cx
    ed:drop_recovery(d)       -- the changes are dropped: so is their copy
    ed:forget_jumps(d)
    local i = ed:doc_index(d)
    table.remove(ed.docs, i)
    ed.doc = ed.docs[1]
    local nd = ed:open_path(d.path)
    if nd then
        nd.cy, nd.cx = cy, cx
        -- keep its place in the list
        table.remove(ed.docs, ed:doc_index(nd))
        table.insert(ed.docs, i, nd)
        ed:message("Reloaded " .. ed:doc_name(nd))
    else
        table.insert(ed.docs, i, d)
        ed.doc = d
    end
end, { ro = true })
cmd("insert_file", "Insert file...", function(ed)
    if not ed:can_edit() then return end
    local path = ed:browse("Insert file")
    if not path then return end
    local r, err = fileio.load(path)
    if not r then ed:error("Cannot read " .. path .. ": " .. tostring(err)); return end
    local text = table.concat(r.lines, "\n")
    if r.trailing_nl then text = text .. "\n" end
    ed:insert_text(text)
    ed:message("Inserted " .. fileio.basename(path))
end)

bind("save", "C-s")
bind("save_as", "C-S-s", "A-s")
bind("open", "C-o")
bind("open_path", "C-S-o")
bind("new", "C-n")
bind("close", "C-q")
bind("quit", "A-q", "A-x")

cmd("switch", "Switch file (open and recent)", function(ed)
    local items = {}
    for i, d in ipairs(ed.docs) do
        local mark = d.buf:modified() and " [+]" or ""
        items[#items + 1] = { label = ed:doc_name(d) .. mark, right = d.path or "",
                              doc = d, current = d == ed.doc }
    end
    for _, r in ipairs(ed.recent) do
        if not ed:find_doc(r.path) then
            items[#items + 1] = { label = fileio.basename(r.path), right = r.path, path = r.path,
                                  dim = true }
        end
    end
    local sel
    for i, it in ipairs(items) do if it.current then sel = i end end
    if #ed.docs > 1 then
        -- start on the previous file, so Enter flips between two
        sel = (sel or 1) % #ed.docs + 1
        for i, d in ipairs(ed.docs) do if d == ed.doc then sel = i == 1 and 2 or i - 1 end end
    end
    local i = ed.host.pick("Files", items, { selected = sel })
    if not i then return end
    local it = items[i]
    if it.doc then ed:switch_to(it.doc) else ed:open_path(it.path) end
end, { ro = true })
bind("switch", "C-e")

local function cycle(ed, dir)
    local n = #ed.docs
    if n < 2 then ed:message("Only one file open"); return end
    local i = ed:doc_index(ed.doc)
    ed:switch_to(ed.docs[(i - 1 + dir) % n + 1])
    ed:message(ed:doc_name() .. " (" .. ed:doc_index(ed.doc) .. "/" .. n .. ")")
end
cmd("next_file", "Next open file", function(ed) cycle(ed, 1) end, { ro = true })
cmd("prev_file", "Previous open file", function(ed) cycle(ed, -1) end, { ro = true })
bind("next_file", "A-.", "C-pgdn")
bind("prev_file", "A-,", "C-pgup")

-- ── Settings ──

local function toggle(id, name, key, after)
    cmd(id, name, function(ed)
        ed.settings[key] = not ed.settings[key]
        ed.state_dirty = true
        if after then after(ed) end
        ed:message(name .. (ed.settings[key] and ": on" or ": off"))
    end, { ro = true, setting = key })
    CMDS[id].setting = key
end
toggle("toggle_wrap", "Word wrap", "wrap", function(ed)
    ed.doc.left = 0
    ed.doc.top_seg = 1
end)
toggle("toggle_numbers", "Line numbers", "line_numbers")
toggle("toggle_spaces", "Indent with spaces", "expand_tabs", function(ed)
    ed.doc.indent_spaces = ed.settings.expand_tabs
    ed.doc.indent_width = nil
end)
toggle("toggle_autoindent", "Auto-indent", "auto_indent")
toggle("toggle_syntax", "Syntax colours", "syntax")
toggle("toggle_whitespace", "Show whitespace", "whitespace")
toggle("toggle_hl_line", "Highlight current line", "hl_line")
toggle("toggle_backup", "Keep backup (file~) on save", "backup")
toggle("toggle_hard_wrap", "Hard wrap while typing (at justify width)", "hard_wrap")
toggle("toggle_auto_pair", "Auto-close brackets and quotes", "auto_pair")
cmd("view_only", "View only (no edits) for this file", function(ed)
    local d = ed.doc
    d.view_only = not d.view_only
    ed:message(d.view_only and "View only: edits are off" or "Edits are on")
end, { ro = true })
bind("toggle_hard_wrap", "A-l")
bind("toggle_wrap", "f2")
bind("toggle_numbers", "f3")
bind("toggle_whitespace", "A-S-w")

cmd("font", "Next font", function(ed)
    ed.settings.font = (ed.settings.font + 1) % 2
    ed.state_dirty = true
    ed:message(ed.settings.font == 0 and "Font: regular" or "Font: bold")
end, { ro = true })
bind("font", "f4")

cmd("tab_width", "Tab width (2, 4, 8)", function(ed)
    local tw = ed.settings.tab_width
    ed.settings.tab_width = tw == 2 and 4 or tw == 4 and 8 or 2
    ed.state_dirty = true
    ed:message("Tab width: " .. ed.settings.tab_width)
end, { ro = true })

cmd("fill_col", "Set justify width...", function(ed)
    local t = ed.host.prompt("Justify width (columns):", tostring(ed.settings.fill_col), {})
    local n = tonumber(t or "")
    if n and n >= 10 and n <= 200 then
        ed.settings.fill_col = math.floor(n)
        ed.state_dirty = true
        ed:message("Justify width: " .. ed.settings.fill_col)
    elseif t then
        ed:error("Width must be 10-200")
    end
end, { ro = true })

cmd("line_endings", "Line endings LF / CRLF", function(ed)
    if not ed:can_edit() then return end
    local d = ed.doc
    d.crlf = not d.crlf
    -- a real change: it is saved as one
    d.buf:mark_unsaved()
    ed:message(d.crlf and "Line endings: CRLF (Windows)" or "Line endings: LF (Unix)")
end)

cmd("language", "Syntax language...", function(ed)
    local keys = {}
    for k in pairs(syntax.langs) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return syntax.langs[a].name < syntax.langs[b].name end)
    local items, sel = {}, nil
    for i, k in ipairs(keys) do
        items[i] = { label = syntax.langs[k].name, key = k }
        if k == ed.doc.lang_key then sel = i end
    end
    local i = ed.host.pick("Syntax", items, { selected = sel })
    if not i then return end
    local d = ed.doc
    d.lang_key = items[i].key
    d.lang = syntax.get(d.lang_key)
    d.syn, d.syn_valid = { "" }, 1
end, { ro = true })

-- ── Info ──

cmd("info", "File info / word count", function(ed)
    local d = ed.doc
    local buf = d.buf
    local n = buf:count()
    local words, bytes = 0, 0
    local y1, x1, y2, x2 = ed:selection()
    local what = "File"
    if y1 and not d.readonly then
        local t = buf:text(y1, x1, y2, x2)
        for _ in t:gmatch("%S+") do words = words + 1 end
        bytes = #t
        n = y2 - y1 + 1
        what = "Selection"
    elseif not d.readonly then
        for y = 1, n do
            local l = buf:line(y)
            bytes = bytes + #l + 1
            for _ in l:gmatch("%S+") do words = words + 1 end
        end
    else
        bytes = buf.size or 0
    end
    ed:message(string.format("%s: %d lines, %d words, %d bytes, %s %s, line %d/%d",
        what, n, words, bytes, d.lang.name, d.crlf and "CRLF" or "LF", d.cy, buf:count()))
end, { ro = true })
bind("info", "A-d", "C-S-c")

cmd("help", "Help: all commands and keys", function(ed) ed:palette("Help: commands & keys") end, { ro = true, hidden = true })
cmd("palette", "Command menu", function(ed) ed:palette("Commands") end, { ro = true, hidden = true })
bind("help", "f1")
bind("palette", "C-p", "A-m")

cmd("escape", "Cancel selection / start screen", function(ed)
    local d = ed.doc
    if d.my then ed:clear_mark(); ed.search.active = false; return end
    if ed.search.active then ed.search.active = false; return end
    -- the device may be left lying there: keep everything first
    ed:remember(d)
    ed:autosave()
    if ed.host.save_state then ed.host.save_state() end
    ed:home()
end, { ro = true, hidden = true })
bind("escape", "esc")

local SECTIONS = {
    { "File", { "save", "save_as", "write_selection", "open", "open_path", "switch", "new",
        "next_file", "prev_file", "close", "revert", "insert_file", "info", "quit" } },
    { "Run", { "run", "run_file", "run_here", "run_error", "check" } },
    { "Edit", { "undo", "redo", "cut", "copy", "paste", "mark", "select_all",
        "select_line", "duplicate", "move_up", "move_down", "comment",
        "indent", "unindent", "delete_word_left", "delete_word_right",
        "delete_to_end", "cut_to_eof", "join", "justify", "upper", "lower", "sort", "trim",
        "tabs_to_spaces", "spaces_to_tabs", "complete", "insert_date", "insert_code", "overwrite",
        "macro_record", "macro_play" } },
    { "Search", { "find", "find_next", "find_prev", "replace", "grep", "grep_results", "replace_files", "replace_undo", "clear_search",
        "functions", "definition", "goto", "back", "forward", "match_bracket", "bookmark", "next_bookmark",
        "prev_bookmark" } },
    { "View and settings", { "toggle_wrap", "toggle_numbers", "font",
        "toggle_syntax", "language", "toggle_whitespace", "toggle_hl_line",
        "tab_width", "toggle_spaces", "toggle_autoindent", "toggle_auto_pair",
        "fill_col", "toggle_hard_wrap", "line_endings", "toggle_backup", "view_only" } },
    { "Move", { "word_left", "word_right", "home", "end", "page_up",
        "page_down", "top", "bottom" } },
}
Editor.SECTIONS = SECTIONS

local TIPS = {
    "Select: Ctrl+Space sets a mark, then move",
    "Shift+Tab = Home, Shift+Del = End",
    "Shift+Up/Down = Page up/down",
    "Shift+Enter = Insert (overwrite mode)",
    "Find: Ctrl+E case, Ctrl+R pattern, Ctrl+T word",
    "Find again: Ctrl+G; previous: Ctrl+Shift+G",
    "Paths: Tab completes, // starts again at /",
    "Ctrl+O: type part of a name to find a file",
    "Ctrl+O: Ctrl+N new, Ctrl+R rename, Del delete",
    "Ctrl+O: Left goes up a folder, Ctrl+H hidden files",
    "Esc: drops the selection, then the start screen",
    "Esc there quits; Ctrl+Q closes just this file",
    "Cut with nothing selected cuts the line",
    "Ctrl+] completes a word; again for the next",
    "Ctrl+] after picocalc.fs. or util. lists what it has",
    "Alt+I bookmarks a line; Alt+Shift+Up/Down jump",
    "F8 records keys, F9 plays them back",
    "Alt+Left / Alt+Right: back and forward after jumps",
    "Ctrl+Shift+L lists the functions; type to find one",
    "Ctrl+Shift+D goes where the name at the cursor is",
    "defined; on a require, to that file. Alt+Left: back",
    "Ctrl+Shift+R replaces in files, after showing every",
    "match; its undo is in this list",
    "Ctrl+T checks Lua or JSON; saving checks too",
    "Ctrl+Shift+P runs the file or selection here and",
    "shows what it prints: plain Lua, no picocalc",
    "F5 saves and runs; the files come back after it",
}

function Editor:palette_items()
    local items = {}
    local listed = {}
    local function add(id)
        local c = CMDS[id]
        if not c or c.hidden or listed[id] then return end
        listed[id] = true
        local label = c.name
        if c.setting then label = label .. (self.settings[c.setting] and "  [on]" or "  [off]") end
        if id == "tab_width" then label = "Tab width: " .. self.settings.tab_width end
        if id == "fill_col" then label = "Justify width: " .. self.settings.fill_col .. "..." end
        if id == "line_endings" then label = "Line endings: " .. (self.doc.crlf and "CRLF" or "LF") end
        if id == "language" then label = "Syntax: " .. self.doc.lang.name .. "..." end
        if id == "font" then label = "Font: " .. (self.settings.font == 0 and "regular" or "bold") end
        items[#items + 1] = { label = label, right = Editor.cmd_keys(id), id = id }
    end
    for _, sec in ipairs(SECTIONS) do
        items[#items + 1] = { label = sec[1], header = true }
        for _, id in ipairs(sec[2]) do add(id) end
    end
    local other = {}
    for _, id in ipairs(ORDER) do
        if not listed[id] and not CMDS[id].hidden then other[#other + 1] = id end
    end
    if #other > 0 then
        items[#items + 1] = { label = "Other", header = true }
        for _, id in ipairs(other) do add(id) end
    end
    items[#items + 1] = { label = "Tips", header = true }
    for _, t in ipairs(TIPS) do items[#items + 1] = { label = t, info = true } end
    return items
end

function Editor:palette(title)
    local items = self:palette_items()
    local i = self.host.pick(title, items, { filter = true })
    if not i or not items[i].id then return end
    self:run(items[i].id)
end

-- ── Dispatch ─────────────────────────────────────────────────────────────────

local JUMPS = { ["goto"] = true, find = true, find_next = true, find_prev = true,
    match_bracket = true, top = true, bottom = true, next_bookmark = true,
    prev_bookmark = true, switch = true, next_file = true, prev_file = true,
    open = true, open_path = true, grep = true, grep_results = true, check = true,
    run_error = true, run_here = true, functions = true, definition = true }

function Editor:run(id)
    local c = CMDS[id]
    if not c then return end
    local d = self.doc
    local from = JUMPS[id] and here(self)
    if c.nav then
        -- moving: a transient selection goes, a sticky mark extends
        local had = d.my and not d.sticky
        if had and id ~= "left" and id ~= "right" then self:clear_mark() end
        c.fn(self)
        if had and (id == "left" or id == "right") then self:clear_mark() end
    else
        c.fn(self)
    end
    if c.vert then self.keep_want = true end
    -- a jump that went somewhere: remember where it left
    if from and (self.doc ~= from.doc or self.doc.cy ~= from.y) and self:doc_index(from.doc) then
        self:push_jump(from)
    end
end

-- Handle one key. ch is the typed character for "char".
local NOT_RECORDED = { macro_record = true, macro_play = true }

function Editor:key(name, ch)
    if name == "__macro_end" then self:macro_end(ch); return end
    if self.recording and not self.playing and not self.host.records_keys then
        local id = name ~= "char" and KEYMAP[name]
        if not (id and NOT_RECORDED[id]) then
            self.macro_rec[#self.macro_rec + 1] = { name, ch }
        end
    end
    self.keep_want = false
    local d = self.doc
    local id
    if name == "char" then
        if self.doc.readonly then
            self:error("Read-only: this file is too big to edit")
        else
            self:type_char(ch)
        end
        id = "type"
    else
        id = KEYMAP[name]
        if id then self:run(id) end
    end
    if self.quit then return end
    d = self.doc
    if not self.keep_want then d.want = nil end
    if id ~= "type" and id ~= "backspace" and id ~= "delete" and id ~= "complete" then
        d.buf:seal()
    end
    self.last_cmd = id
    self:scroll_to_cursor()
end

-- Type a whole string (tests, pastes from the host).
function Editor:type(text)
    for ch in text:gmatch(".") do
        if ch == "\n" then self:key("enter") else self:key("char", ch) end
    end
end

-- User key bindings: lines "bind <key> <command>" (or "unbind <key>"),
-- e.g. "bind C-x quit". Returns the lines it could not use.
function Editor.load_keys(text)
    local bad = {}
    for line in (text or ""):gmatch("[^\n]+") do
        local l = line:gsub("#.*$", ""):match("^%s*(.-)%s*$")
        if l ~= "" then
            local key, id = l:match("^bind%s+(%S+)%s+(%S+)$")
            local un = l:match("^unbind%s+(%S+)$")
            local function drop(k)
                local was = KEYMAP[k]
                if was and CMDS[was] then
                    local keys = CMDS[was].keys
                    for i = #keys, 1, -1 do if keys[i] == k then table.remove(keys, i) end end
                end
                KEYMAP[k] = nil
            end
            if key and CMDS[id] then
                drop(key)
                KEYMAP[key] = id
                table.insert(CMDS[id].keys, 1, key)
            elseif un then
                drop(un)
            else
                bad[#bad + 1] = line
            end
        end
    end
    return bad
end

-- ── Syntax state cache ───────────────────────────────────────────────────────

-- Highlight state at the start of line y of the current document.
function Editor:syn_state(y)
    local d = self.doc
    if d.readonly then return "" end
    local buf = d.buf
    if buf.dirty_from <= #d.syn then
        if buf.dirty_from < d.syn_valid + 1 then d.syn_valid = math.max(1, buf.dirty_from) end
        buf.dirty_from = HUGE
    elseif buf.dirty_from ~= HUGE then
        buf.dirty_from = HUGE
    end
    local syn = d.syn
    local v = d.syn_valid
    if y <= v then return syn[y] end
    local lang, key = d.lang, d.lang_key
    local st = syn[v]
    for yy = v, y - 1 do
        st = syntax.next_state(key, lang, buf:line(yy), st)
        syn[yy + 1] = st
    end
    d.syn_valid = y
    return st
end

return Editor

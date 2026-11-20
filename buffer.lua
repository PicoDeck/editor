-- The text of one document: an array of lines (raw bytes, no newline) and
-- its undo history. Positions are (y, x): line y (1-based) and byte x
-- (1 .. #line + 1). Every change goes through insert() and delete(), which
-- record what they did, so undo and redo cover everything. Pure Lua.

local Buffer = {}
Buffer.__index = Buffer

local UNDO_LIMIT = 1000   -- groups kept

local function split_lines(text)
    local out = {}
    local start = 1
    while true do
        local nl = text:find("\n", start, true)
        if not nl then
            out[#out + 1] = text:sub(start)
            return out
        end
        out[#out + 1] = text:sub(start, nl - 1)
        start = nl + 1
    end
end
Buffer.split_lines = split_lines

function Buffer.new(lines)
    local self = setmetatable({}, Buffer)
    self.lines = lines or { "" }
    if #self.lines == 0 then self.lines[1] = "" end
    self.undo_stack = {}
    self.redo_stack = {}
    self.group = nil        -- the open group, if any
    self.next_id = 1
    self.save_id = 0        -- id of the group on top when last saved
    self.dirty_from = 1     -- lowest line changed since the view last looked
    self.version = 0        -- bumped by every change
    self.readonly = false
    self.depth = 0
    self.marks = {}         -- bookmarked lines; they move with the text
    self.watch = {}         -- tables whose .my/.mx (a selection's mark) move too
    return self
end

-- Keep the watched marks on the same text: insert at (y, x) ending at
-- (ey, ex), or delete [(y1, x1), (y2, x2)).
local function watch_insert(self, y, x, ey, ex)
    for _, w in ipairs(self.watch) do
        local my, mx = w.my, w.mx
        if my and (my > y or (my == y and mx > x)) then
            if my == y then w.my, w.mx = ey, mx - x + ex
            else w.my = my + (ey - y) end
        end
    end
end

local function watch_delete(self, y1, x1, y2, x2)
    for _, w in ipairs(self.watch) do
        local my, mx = w.my, w.mx
        if my and (my > y1 or (my == y1 and mx > x1)) then
            if my < y2 or (my == y2 and mx <= x2) then
                w.my, w.mx = y1, x1
            elseif my == y2 then
                w.my, w.mx = y1, x1 + (mx - x2)
            else
                w.my = my - (y2 - y1)
            end
        end
    end
end

-- Bookmarks follow line inserts and deletes: n lines inserted after line
-- y, or the lines y+1 .. y+n joined into line y.
local function shift_marks(self, y, n)
    local marks = self.marks
    if #marks == 0 or n == 0 then return end
    local out, seen = {}, {}
    for _, m in ipairs(marks) do
        if m > y then
            m = m + n
            if m <= y then m = y end
        end
        if not seen[m] then seen[m] = true; out[#out + 1] = m end
    end
    table.sort(out)
    self.marks = out
end

function Buffer:toggle_mark(y)
    self.marks_v = (self.marks_v or 0) + 1
    for i, m in ipairs(self.marks) do
        if m == y then table.remove(self.marks, i); return false end
    end
    self.marks[#self.marks + 1] = y
    table.sort(self.marks)
    return true
end

function Buffer:is_marked(y)
    for _, m in ipairs(self.marks) do if m == y then return true end end
    return false
end

function Buffer:count() return #self.lines end
function Buffer:line(y) return self.lines[y] or "" end

local function touched(self, y)
    if y < self.dirty_from then self.dirty_from = y end
    self.version = self.version + 1
end

-- ── Primitive edits (recorded) ───────────────────────────────────────────────

local function raw_insert(self, y, x, text)
    local lines = self.lines
    local line = lines[y]
    local before, after = line:sub(1, x - 1), line:sub(x)
    if not text:find("\n", 1, true) then
        lines[y] = before .. text .. after
        touched(self, y)
        watch_insert(self, y, x, y, x + #text)
        return y, x + #text
    end
    local parts = split_lines(text)
    local n = #parts
    lines[y] = before .. parts[1]
    local last = parts[n]
    -- move the tail down once, then fill
    table.move(lines, y + 1, #lines, y + n)
    for k = 2, n - 1 do lines[y + k - 1] = parts[k] end
    lines[y + n - 1] = last .. after
    touched(self, y)
    shift_marks(self, y, n - 1)
    watch_insert(self, y, x, y + n - 1, #last + 1)
    return y + n - 1, #last + 1
end

local function raw_text(self, y1, x1, y2, x2)
    local lines = self.lines
    if y1 == y2 then return lines[y1]:sub(x1, x2 - 1) end
    local out = { lines[y1]:sub(x1) }
    for y = y1 + 1, y2 - 1 do out[#out + 1] = lines[y] end
    out[#out + 1] = lines[y2]:sub(1, x2 - 1)
    return table.concat(out, "\n")
end

local function raw_delete(self, y1, x1, y2, x2)
    local lines = self.lines
    local text = raw_text(self, y1, x1, y2, x2)
    if y1 == y2 then
        local line = lines[y1]
        lines[y1] = line:sub(1, x1 - 1) .. line:sub(x2)
    else
        lines[y1] = lines[y1]:sub(1, x1 - 1) .. lines[y2]:sub(x2)
        local gone = y2 - y1
        local count = #lines
        table.move(lines, y2 + 1, count, y1 + 1)
        for k = count - gone + 1, count do lines[k] = nil end
        shift_marks(self, y1, -gone)
    end
    watch_delete(self, y1, x1, y2, x2)
    touched(self, y1)
    return text
end

-- End position of text inserted at (y, x).
local function end_of(y, x, text)
    local n, last = 0, nil
    local start = 1
    while true do
        local nl = text:find("\n", start, true)
        if not nl then break end
        n = n + 1
        start = nl + 1
    end
    if n == 0 then return y, x + #text end
    return y + n, #text - start + 2
end
Buffer.end_of = end_of

local function record(self, op)
    local g = self.group
    if not g then
        -- a change outside begin()/finish(): its own group
        self:begin("edit")
        g = self.group
        g.auto = true
    end
    local ops = g.ops
    local prev = ops[#ops]
    -- coalesce typing: an insert right after the previous insert
    if prev and prev.k == "i" and op.k == "i" and not op.text:find("\n", 1, true) and
       not prev.text:find("\n", 1, true) and prev.y == op.y and
       prev.x + #prev.text == op.x then
        prev.text = prev.text .. op.text
        return
    end
    -- coalesce backspacing: a delete just before the previous delete
    if prev and prev.k == "d" and op.k == "d" and prev.y == op.y and
       not op.text:find("\n", 1, true) and not prev.text:find("\n", 1, true) then
        if op.x + #op.text == prev.x then
            prev.x = op.x
            prev.text = op.text .. prev.text
            return
        elseif op.x == prev.x then  -- forward delete
            prev.text = prev.text .. op.text
            return
        end
    end
    ops[#ops + 1] = op
end

-- Insert text (may hold newlines) at (y, x). Returns the end position.
function Buffer:insert(y, x, text)
    if text == "" then return y, x end
    record(self, { k = "i", y = y, x = x, text = text })
    local ey, ex = raw_insert(self, y, x, text)
    if self.group and self.group.auto then self:finish(ey, ex) end
    return ey, ex
end

-- Delete [(y1, x1), (y2, x2)). Returns the deleted text.
function Buffer:delete(y1, x1, y2, x2)
    if y1 > y2 or (y1 == y2 and x1 >= x2) then return "" end
    local text = raw_text(self, y1, x1, y2, x2)
    record(self, { k = "d", y = y1, x = x1, text = text })
    raw_delete(self, y1, x1, y2, x2)
    if self.group and self.group.auto then self:finish(y1, x1) end
    return text
end

function Buffer:text(y1, x1, y2, x2)
    return raw_text(self, y1, x1, y2, x2)
end

-- Replace line y's whole text (recorded as delete + insert).
function Buffer:set_line(y, text)
    local old = self.lines[y]
    if old == text then return end
    -- keep the common prefix and suffix out of the record
    local p = 0
    local lo, ln = #old, #text
    while p < lo and p < ln and old:byte(p + 1) == text:byte(p + 1) do p = p + 1 end
    local s = 0
    while s < lo - p and s < ln - p and old:byte(lo - s) == text:byte(ln - s) do s = s + 1 end
    local own = not self.group
    if own then self:begin("edit", y, 1) end
    if lo - p - s > 0 then self:delete(y, p + 1, y, lo - s + 1) end
    if ln - p - s > 0 then self:insert(y, p + 1, text:sub(p + 1, ln - s)) end
    if own then self:finish(y, 1) end
end

-- ── Undo groups ──────────────────────────────────────────────────────────────
-- begin(kind, cy, cx) opens a group that every change until finish() joins.
-- A group of a "merge" kind (typing) carries on the previous group of the
-- same kind when the cursor is where that one left it.

local MERGE = { type = true, bksp = true, del = true, complete = true }

function Buffer:begin(kind, cy, cx)
    if self.group then self.depth = self.depth + 1; return end  -- nested: join
    self.depth = 1
    local top = self.undo_stack[#self.undo_stack]
    if MERGE[kind] and top and top.kind == kind and top.open and
       top.ay == cy and top.ax == cx and top.id ~= self.save_id then
        self.group = top
        return
    end
    if top then top.open = false end
    local g = { kind = kind, ops = {}, by = cy or 1, bx = cx or 1,
                id = self.next_id, open = true }
    self.next_id = self.next_id + 1
    self.group = g
end

-- Close the open group; (cy, cx) is the cursor after it.
function Buffer:finish(cy, cx)
    local g = self.group
    if not g then return end
    self.depth = self.depth - 1
    if self.depth > 0 then return end
    self.group = nil
    g.auto = nil
    g.ay, g.ax = cy or g.by, cx or g.bx
    local stack = self.undo_stack
    if stack[#stack] == g then return end  -- a merged group, already there
    if #g.ops == 0 then return end
    stack[#stack + 1] = g
    if #stack > UNDO_LIMIT then table.remove(stack, 1) end
    self.redo_stack = {}
end

-- Stop the next group from merging into the last one (a cursor move, a
-- word break).
function Buffer:seal()
    local top = self.undo_stack[#self.undo_stack]
    if top then top.open = false end
end

function Buffer:can_undo() return #self.undo_stack > 0 end
function Buffer:can_redo() return #self.redo_stack > 0 end

-- Undo the last group. Returns the cursor position before it, or nil.
function Buffer:undo()
    if self.group then self.depth = 1; self:finish() end
    local g = table.remove(self.undo_stack)
    if not g then return nil end
    g.open = false
    for k = #g.ops, 1, -1 do
        local op = g.ops[k]
        if op.k == "i" then
            local ey, ex = end_of(op.y, op.x, op.text)
            raw_delete(self, op.y, op.x, ey, ex)
        else
            raw_insert(self, op.y, op.x, op.text)
        end
    end
    self.redo_stack[#self.redo_stack + 1] = g
    return g.by, g.bx
end

-- Redo the last undone group. Returns the cursor position after it, or nil.
function Buffer:redo()
    local g = table.remove(self.redo_stack)
    if g and self.group then
        -- an open group (a change in progress) would empty the redo stack
        -- when it closes: closing it is a new change, so nothing is left
        -- to redo
        self.depth = 1
        self:finish()
        return nil
    end
    if not g then return nil end
    for k = 1, #g.ops do
        local op = g.ops[k]
        if op.k == "i" then
            raw_insert(self, op.y, op.x, op.text)
        else
            local ey, ex = end_of(op.y, op.x, op.text)
            raw_delete(self, op.y, op.x, ey, ex)
        end
    end
    self.undo_stack[#self.undo_stack + 1] = g
    return g.ay, g.ax
end

-- ── Saved state ──────────────────────────────────────────────────────────────

function Buffer:top_id()
    local top = self.undo_stack[#self.undo_stack]
    return top and top.id or 0
end

function Buffer:mark_saved()
    self:seal()
    self.save_id = self:top_id()
end

function Buffer:modified()
    return self:top_id() ~= self.save_id
end

-- Forget the saved state (a reload failed, a save went elsewhere).
function Buffer:mark_unsaved()
    self.save_id = -1
end

-- Whole text, lines joined with sep.
function Buffer:concat(sep)
    return table.concat(self.lines, sep or "\n")
end

return Buffer

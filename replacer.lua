-- Replace in files: every match under a folder is shown first, ticked, and
-- nothing is written until the list is confirmed. What was replaced is noted
-- in a file beforehand, so it can be undone later, also after a run or a
-- restart. An open file changes in the editor (and is saved, unless it had
-- unsaved changes already); the others on the card, only the lines that had
-- a match. Pure Lua: the host draws the list (host.list).

local fileio = require("fileio")
local runner = require("runner")
local tu = require("textutil")

local M = {}

M.MAX = 1000        -- more matches than this are not a list to go through

local HEADER = "picodeck-editor replace 1"

local function plural(n, word) return n .. " " .. word .. (n == 1 and "" or "s") end

-- ── Finding ──────────────────────────────────────────────────────────────────

-- The matches under dir as { { path, matches = { { y, s, e, text, new, on } } } },
-- how many, why not all ("bad pattern", "cancelled", "many", "partial"), and
-- how many files were left out: too big, or open to view only.
function M.scan(ed, needle, repl, dir, progress)
    local groups, total, why, left = {}, 0, nil, 0
    local own = ed.host.data_dir and ed.host.data_dir()
    local function under(path, top) return top and path:sub(1, #top + 1) == top .. "/" end
    local _, ended, big = ed:each_file(dir, progress, function(path, lines, open)
        if open and open.view_only then
            for _, line in ipairs(lines) do
                if ed:find_in(line, needle, 1) then left = left + 1; break end
            end
            return
        end
        -- the system's files and the editor's own only when asked for
        local on = not (under(path, "/system") and not under(dir .. "/", "/system")) and not under(path, own)
        local g
        for y, line in ipairs(lines) do
            local x = 1
            while true do
                local s, e, err = ed:find_in(line, needle, x)
                if err then why = "bad pattern"; return true end
                if not s then break end
                local new = repl
                if ed.search.pattern then
                    new = ed.expand(repl, { select(3, line:find(needle, s)) }, line:sub(s, e))
                end
                if new ~= line:sub(s, e) then
                    if total >= M.MAX then why = "many"; return true end
                    if not g then
                        g = { path = path, matches = {} }
                        groups[#groups + 1] = g
                    end
                    g.matches[#g.matches + 1] = { y = y, s = s, e = e, text = line, new = new, on = on }
                    total = total + 1
                end
                x = e + 1
            end
        end
    end)
    return groups, total, why or ended, left + (big or 0)
end

-- The lines the ticked matches of a file change: { { y, old, new } }.
local function edits_of(g)
    local out = {}
    for _, m in ipairs(g.matches) do
        if m.on then
            local last = out[#out]
            if not last or last.y ~= m.y then
                last = { y = m.y, old = m.text, new = "", from = 1 }
                out[#out + 1] = last
            end
            last.new = last.new .. m.text:sub(last.from, m.s - 1) .. m.new
            last.from = m.e + 1
        end
    end
    for _, c in ipairs(out) do c.new = c.new .. c.old:sub(c.from) end
    return out
end

-- ── Writing ──────────────────────────────────────────────────────────────────

-- Change lines of a file: { { y, old, new } }, each only where the line is
-- still old. Returns how many were changed, how many were something else, an
-- error, the open document when it is left unsaved, and the file's lines.
local function rewrite(ed, path, edits)
    local done, missed = 0, 0
    local open = ed:find_doc(path)
    if open then
        if open.readonly or open.view_only then return 0, #edits end
        local buf = open.buf
        local unsaved = buf:modified()
        buf:begin("replace", open.cy, open.cx)
        for _, c in ipairs(edits) do
            if buf.lines[c.y] == c.old then buf:set_line(c.y, c.new); done = done + 1
            elseif buf.lines[c.y] ~= c.new then missed = missed + 1 end
        end
        local was = ed.doc
        ed.doc = open
        ed:clamp_cursor()
        ed.doc = was
        buf:finish(open.cy, open.cx)
        if done == 0 then return 0, missed end
        if unsaved then return done, missed, nil, open, buf.lines end
        local okw, err = fileio.save(path, buf.lines, {
            crlf = open.crlf, trailing_nl = open.trailing_nl, backup = ed.settings.backup })
        if not okw then return done, missed, err, open end
        buf:mark_saved()
        ed:drop_recovery(open)
        return done, missed, nil, nil, buf.lines
    end
    -- split only at the newlines: every other byte goes back as it was
    local text = fileio.fs.exists(path) and fileio.fs.readFile(path)
    if not text then return 0, #edits end
    local lines = {}
    for l in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = l end
    for _, c in ipairs(edits) do
        local l = lines[c.y]
        if l == c.old then lines[c.y] = c.new; done = done + 1
        elseif l == c.old .. "\r" then lines[c.y] = c.new .. "\r"; done = done + 1
        elseif l ~= c.new and l ~= c.new .. "\r" then missed = missed + 1 end
    end
    if done == 0 then return 0, missed end
    local okw, err = fileio.save(path, lines, { trailing_nl = false, backup = ed.settings.backup })
    if not okw then return 0, missed, err end
    return done, missed, nil, nil, lines
end

-- ── Undoing it later ─────────────────────────────────────────────────────────

local function note_file(ed)
    local dir = ed.host.data_dir and ed.host.data_dir()
    return dir and dir .. "/replace-undo.txt"
end

local function write_note(ed, changes)
    local file = note_file(ed)
    if not file then return false end
    local lines = {}
    for _, f in ipairs(changes) do
        lines[#lines + 1] = "F" .. f.path
        for _, c in ipairs(f.edits) do
            lines[#lines + 1] = "@" .. c.y
            lines[#lines + 1] = "-" .. c.old
            lines[#lines + 1] = "+" .. c.new
        end
    end
    fileio.mkdirs(fileio.dir_of(file))
    return (fileio.write_lines(file, HEADER, lines))
end

local function read_note(ed)
    local file = note_file(ed)
    if not file or not fileio.fs.exists(file) then return nil end
    local text = fileio.fs.readFile(file)
    if not text or text:sub(1, #HEADER + 1) ~= HEADER .. "\n" then return nil end
    local changes, f, c = {}, nil, nil
    for l in text:sub(#HEADER + 2):gmatch("([^\n]*)\n") do
        local kind, rest = l:sub(1, 1), l:sub(2)
        if kind == "F" then
            f = { path = rest, edits = {} }
            changes[#changes + 1] = f
        elseif kind == "@" and f then
            c = { y = tonumber(rest) }
            f.edits[#f.edits + 1] = c
        elseif kind == "-" and c then c.new = rest      -- back to the old
        elseif kind == "+" and c then c.old = rest end
    end
    return #changes > 0 and changes or nil
end

function M.undo(ed)
    local changes = read_note(ed)
    if not changes then ed:message("No replace in files to undo"); return end
    if ed.host.ask("Undo the replace in " .. plural(#changes, "file") .. "?",
        { { "n", "No" }, { "y", "Yes" } }) ~= "y" then return end
    local files, missed = 0, 0
    for i, f in ipairs(changes) do
        if ed.host.progress then ed.host.progress("Undoing", i, #changes) end
        local done, miss, err = rewrite(ed, f.path, f.edits)
        if err then ed:error("Stopped at " .. fileio.basename(f.path) .. ": " .. err); return end
        if done > 0 then files = files + 1 end
        missed = missed + miss
    end
    if missed > 0 then
        ed:error("Undone in " .. plural(files, "file") .. "; " .. plural(missed, "line") .. " changed since")
    else
        fileio.fs.delete(note_file(ed))
        ed:message("Undone in " .. plural(files, "file"))
    end
end

-- ── Doing it ─────────────────────────────────────────────────────────────────

-- Replace the ticked matches. Returns true when it was done, to the end.
local function apply(ed, groups)
    local changes, count = {}, 0
    for _, g in ipairs(groups) do
        local edits = edits_of(g)
        if #edits > 0 then changes[#changes + 1] = { path = g.path, edits = edits } end
        for _, m in ipairs(g.matches) do if m.on then count = count + 1 end end
    end
    if not write_note(ed, changes) then
        ed:error("Nothing replaced: no room for the undo note")
        return false
    end
    local unsaved, missed, bad = 0, 0, nil
    for i, f in ipairs(changes) do
        if ed.host.progress then ed.host.progress("Replacing", i, #changes) end
        local _, miss, err, left, lines = rewrite(ed, f.path, f.edits)
        if err then
            ed:error("Stopped at " .. fileio.basename(f.path) .. ": " .. err)
            return false
        end
        missed = missed + miss
        if left then unsaved = unsaved + 1 end
        bad = bad or lines and ed:check_change(f.path, lines, f.edits) or nil
    end
    local text = "Replaced " .. count .. " in " .. plural(#changes, "file")
    if missed > 0 then ed:error(text .. "; " .. plural(missed, "line") .. " had changed")
    elseif bad then ed:error(text .. ", but " .. bad)
    elseif unsaved > 0 then ed:message(text .. "; " .. unsaved .. " not saved yet")
    else ed:message(text .. " (undo: Ctrl+P)") end
    return true
end

-- ── The list ─────────────────────────────────────────────────────────────────

local View = {}
View.__index = View

function M.view(ed, groups, needle, repl, dir)
    local self = setmetatable({ ed = ed, groups = groups, rows = {}, sel = 1, top = 1, on = 0, total = 0 }, View)
    self.what = needle .. " -> " .. (repl == "" and "(nothing)" or repl)
    for _, g in ipairs(groups) do
        g.name = dir == "/" and g.path or g.path:sub(#dir + 2)
        self.rows[#self.rows + 1] = { group = g }
        for _, m in ipairs(g.matches) do self.rows[#self.rows + 1] = { group = g, match = m } end
    end
    self:count()
    return self
end

function View:count()
    self.on, self.total = 0, 0
    for _, g in ipairs(self.groups) do
        g.on = 0
        for _, m in ipairs(g.matches) do if m.on then g.on = g.on + 1 end end
        self.on, self.total = self.on + g.on, self.total + #g.matches
    end
    self.title = string.format("Replace %d of %d", self.on, self.total)
end

function View:heading() return self.what, false end

-- A match's line, from left of the match when it is far to the right, as
-- { text, first and last column of the match (or of what replaces it) }.
local function excerpt(m, after, room)
    local function cells(s) return tu.cells(s:gsub("\t", " "), 4).text end
    local before = cells(m.text:sub(1, m.s - 1):gsub("^%s+", ""))
    local mid = cells(after and m.new or m.text:sub(m.s, m.e))
    if #before + #mid > room then
        local keep = math.max(8, room - #mid - 6)
        if #before > keep then before = ".." .. before:sub(-(keep - 2)) end
    end
    return before .. mid .. cells(m.text:sub(m.e + 1)), #before + 1, #before + #mid
end

function View:visible(n)
    self.page = n
    if self.sel < self.top then self.top = self.sel end
    if self.sel > self.top + n - 1 then self.top = self.sel - n + 1 end
    self.top = math.max(1, math.min(self.top, #self.rows - n + 1))
    local out = {}
    for i = self.top, math.min(#self.rows, self.top + n - 1) do
        local r = self.rows[i]
        local g, m = r.group, r.match
        local row = { selected = i == self.sel }
        if m then
            local lead = string.format("  [%s] %d ", m.on and "x" or " ", m.y)
            local text, from, to = excerpt(m, self.after, 50 - #lead)
            row.left, row.right = lead .. text, ""
            row.mark = { from + #lead, to + #lead, self.after and "add" or "op" }
            row.dim = not m.on
        else
            row.left = string.format("[%s] %s", g.on == #g.matches and "x" or g.on == 0 and " " or "-", g.name)
            local d = self.ed:find_doc(g.path)
            row.right = (g.on == #g.matches and "" or g.on .. "/") .. #g.matches ..
                (d and d.buf:modified() and " [+]" or "")
            row.dir = true
        end
        out[#out + 1] = row
    end
    return out
end

function View:footer()
    if self.note then return self.note, true end
    return "Space on/off  A all  Tab " .. (self.after and "before" or "after") .. "  Enter: go"
end

function View:key(name, ch)
    self.note = nil
    local n = #self.rows
    local r = self.rows[self.sel]
    local page = self.page or 20
    if name == "esc" then self.done = true
    elseif name == "up" then self.sel = self.sel > 1 and self.sel - 1 or n
    elseif name == "down" then self.sel = self.sel < n and self.sel + 1 or 1
    elseif name == "pgup" or name == "C-up" then self.sel = math.max(1, self.sel - page)
    elseif name == "pgdn" or name == "C-down" then self.sel = math.min(n, self.sel + page)
    elseif name == "home" then self.sel = 1
    elseif name == "end" then self.sel = n
    elseif name == "left" or name == "right" then      -- to a file's row
        local dir = name == "left" and -1 or 1
        local i = self.sel + dir
        while self.rows[i] and self.rows[i].match do i = i + dir end
        if self.rows[i] then self.sel = i end
    elseif name == "tab" then self.after = not self.after
    elseif name == "char" and ch == " " then
        if r.match then
            r.match.on = not r.match.on
            if self.sel < n then self.sel = self.sel + 1 end
        else
            local on = r.group.on < #r.group.matches
            for _, m in ipairs(r.group.matches) do m.on = on end
        end
        self:count()
    elseif name == "char" and (ch == "a" or ch == "A") then
        local on = self.on < self.total
        for _, g in ipairs(self.groups) do for _, m in ipairs(g.matches) do m.on = on end end
        self:count()
    elseif name == "enter" then
        if self.on == 0 then self.note = "Nothing is ticked"; return end
        local files = 0
        for _, g in ipairs(self.groups) do if g.on > 0 then files = files + 1 end end
        if self.ed.host.ask("Replace " .. self.on .. " in " .. plural(files, "file") .. "?",
            { { "n", "No" }, { "y", "Yes" } }) == "y" then
            self.result, self.done = true, true
        end
    end
end

-- ── The command ──────────────────────────────────────────────────────────────

-- The folder a search through files starts with: the app's, else the file's.
function M.default_dir(ed)
    return ed.doc.path and runner.project_of(ed.doc.path) or ed:base_dir()
end

function M.run(ed, needle, repl, dir)
    local progress = ed.host.progress and function(i, n)
        return ed.host.progress("Searching " .. n .. " files (Esc stops)", i, n)
    end
    local groups, total, why, left = M.scan(ed, needle, repl, dir, progress)
    if why == "bad pattern" then ed:error("Bad pattern: " .. needle); return end
    if why == "cancelled" then ed:message("Search cancelled; nothing replaced"); return end
    if why == "many" then ed:error("Over " .. M.MAX .. " matches: narrow it down"); return end
    if total == 0 then
        ed:message("Nothing to replace under " .. dir .. (why == "partial" and " (not all read)" or ""))
        return
    end
    local view = M.view(ed, groups, needle, repl, dir)
    if why == "partial" then view.note = "Too many files: not all were read"
    elseif left > 0 then view.note = plural(left, "file") .. " left out: too big or view only" end
    ed.host.list(view)
    if view.result then apply(ed, groups) else ed:message("Nothing replaced") end
end

return M

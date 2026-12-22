-- Reading and writing files: whole files into a line array, saves that never
-- leave a half-written file behind, and a read-only pager for files too big
-- to hold in memory. The filesystem table is picocalc.fs on the device; the
-- host tests set M.fs to an in-memory one with the same functions.

local M = {}

M.fs = picocalc and picocalc.fs
M.yield = function() end   -- called between chunks of long reads

local CHUNK = 4096

-- Split a whole text into lines the way load() does (for tests and pastes).
-- Returns lines, trailing_newline.
local function split(text)
    local lines = {}
    local start = 1
    local len = #text
    while start <= len do
        local nl = text:find("\n", start, true)
        if not nl then break end
        lines[#lines + 1] = text:sub(start, nl - 1)
        start = nl + 1
    end
    local trailing = true
    if start <= len then
        lines[#lines + 1] = text:sub(start)
        trailing = false
    elseif #lines == 0 then
        trailing = false
    end
    return lines, trailing
end

-- CRLF when the first line ending is CRLF: then the \r of every line ending
-- is dropped (and written back on save). A last line with no newline after
-- it keeps its \r: that one ends no line.
local function strip_cr(lines, trailing)
    local n = #lines
    local ended = trailing and n or n - 1   -- lines followed by a newline
    local first = lines[1]
    if ended < 1 or not first or first:byte(-1) ~= 13 then return false end
    for i = 1, ended do
        local l = lines[i]
        if l:byte(-1) == 13 then lines[i] = l:sub(1, -2) end
    end
    return true
end

-- load(path [, progress]) -> doc fields {lines, crlf, trailing_nl} or nil, err
-- progress(done_bytes, total_bytes) is called between chunks.
function M.load(path, progress)
    local fs = M.fs
    local f, err = fs.open(path, "r")
    if not f then return nil, err or "cannot open" end
    local total = fs.size(path) or 0
    local lines = {}
    local n = 0
    local pending = ""
    local done = 0
    while true do
        local chunk = fs.read(f, CHUNK)
        if not chunk or #chunk == 0 then break end
        done = done + #chunk
        local start = 1
        local nl = chunk:find("\n", 1, true)
        if nl then
            n = n + 1
            lines[n] = pending .. chunk:sub(1, nl - 1)
            pending = ""
            start = nl + 1
            while true do
                nl = chunk:find("\n", start, true)
                if not nl then break end
                n = n + 1
                lines[n] = chunk:sub(start, nl - 1)
                start = nl + 1
            end
        end
        pending = pending .. chunk:sub(start)
        if progress then progress(done, total) end
        M.yield()
    end
    fs.close(f)
    local trailing
    if pending ~= "" then
        n = n + 1
        lines[n] = pending
        trailing = false
    elseif n == 0 then
        trailing = nil    -- an empty file: a newline once it has text
    else
        trailing = true
    end
    if n == 0 then lines[1] = "" end
    local crlf = strip_cr(lines, trailing)
    return { lines = lines, crlf = crlf, trailing_nl = trailing }
end

M.split = split

local function dir_of(path)
    return path:match("^(.*)/[^/]*$") or ""
end
M.dir_of = dir_of

function M.basename(path)
    return path:match("[^/]*$")
end

-- The card ignores case: Util.lua and util.lua are one file.
function M.same(a, b)
    return a == b or a ~= nil and b ~= nil and a:lower() == b:lower()
end

-- Is path dir itself, or something under it?
function M.within(path, dir)
    if dir == "/" then return true end
    path, dir = path:lower(), dir:lower()
    return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

-- Make a folder and those above it. True when it is there.
function M.mkdirs(dir)
    local fs = M.fs
    local sofar = ""
    for part in dir:gmatch("[^/]+") do
        sofar = sofar .. "/" .. part
        if not fs.isDir(sofar) then fs.mkdir(sofar) end
    end
    return sofar == "" or fs.isDir(sofar)
end

-- walk(root, opts) -> the paths of the files under root, sorted, and whether
-- that is all of them. opts.max (files), opts.hidden (names starting with "."
-- too), opts.progress(folders read, folders known): true from it stops.
function M.walk(root, opts)
    local fs = M.fs
    local max = opts.max or 2000
    local dirs, files, all = { root }, {}, true
    local i = 1
    while dirs[i] and all do
        local dir = dirs[i]
        if opts.progress and opts.progress(i, #dirs) then all = false; break end
        local okl, entries = pcall(fs.listDir, dir)
        for _, e in ipairs(okl and type(entries) == "table" and entries or {}) do
            if opts.hidden or e.name:sub(1, 1) ~= "." then
                local path = (dir == "/" and "" or dir) .. "/" .. e.name
                if e.is_dir then dirs[#dirs + 1] = path
                elseif #files >= max then all = false; break
                else files[#files + 1] = path end
            end
        end
        i = i + 1
    end
    table.sort(files)
    return files, all
end

-- save(path, lines, opts) -> true, bytes | false, err
-- opts.crlf, opts.trailing_nl, opts.backup (keep the old file as path~).
-- Writes path~new first; the old file is replaced only once that is whole.
function M.save(path, lines, opts)
    local fs = M.fs
    opts = opts or {}
    local tmp = path .. "~new"
    local f, err = fs.open(tmp, "w")
    if not f then return false, err or "cannot write" end
    local sep = opts.crlf and "\r\n" or "\n"
    local n = #lines
    local empty = n == 1 and lines[1] == ""
    -- trailing_nl nil: a final newline unless there is no text at all
    local trailing = opts.trailing_nl
    if trailing == nil then trailing = not empty end
    local total = 0
    local ok = true
    local i = 1
    while i <= n do
        local j = math.min(n, i + 63)
        local data = table.concat(lines, sep, i, j)
        if j < n or trailing then data = data .. sep end
        local wrote = fs.write(f, data)
        if wrote ~= #data then ok = false; break end
        total = total + #data
        i = j + 1
    end
    fs.close(f)
    if not ok then
        fs.delete(tmp)
        return false, "write failed (disk full?)"
    end
    if fs.exists(path) then
        if opts.backup then
            local bak = path .. "~"
            if fs.exists(bak) then fs.delete(bak) end
            if not fs.rename(path, bak) then
                fs.delete(tmp)
                return false, "cannot make the backup"
            end
        else
            local okd = fs.delete(path)
            if not okd then
                fs.delete(tmp)
                return false, "cannot replace the file"
            end
        end
    end
    if not fs.rename(tmp, path) then
        return false, "saved as " .. tmp .. " (rename failed)"
    end
    return true, total
end

-- Write a header line then lines (a recovery copy). true or false, err.
function M.write_lines(path, header, lines)
    local fs = M.fs
    local f, err = fs.open(path, "w")
    if not f then return false, err or "cannot write" end
    local ok = fs.write(f, header .. "\n") == #header + 1
    local n = #lines
    local i = 1
    while ok and i <= n do
        local j = math.min(n, i + 63)
        local data = table.concat(lines, "\n", i, j) .. "\n"
        ok = fs.write(f, data) == #data
        i = j + 1
    end
    fs.close(f)
    if not ok then fs.delete(path); return false, "write failed" end
    return true
end

-- ── Pager: read-only view of a big file ──────────────────────────────────────
-- The line index keeps the byte offset of every STRIDE-th line; a window of
-- lines around the one asked for is read on demand.

local STRIDE = 64
local WINDOW = 192

local Pager = {}
Pager.__index = Pager

function M.open_pager(path, progress)
    local fs = M.fs
    local f, err = fs.open(path, "r")
    if not f then return nil, err or "cannot open" end
    local total = fs.size(path) or 0
    local index = { 0 }
    local count = 0
    local offset = 0
    local crlf = nil
    local last_byte = nil
    while true do
        local chunk = fs.read(f, CHUNK)
        if not chunk or #chunk == 0 then break end
        local start = 1
        while true do
            local nl = chunk:find("\n", start, true)
            if not nl then break end
            if crlf == nil then crlf = nl > 1 and chunk:byte(nl - 1) == 13 end
            count = count + 1
            if count % STRIDE == 0 then index[#index + 1] = offset + nl end
            start = nl + 1
        end
        offset = offset + #chunk
        last_byte = chunk:byte(-1)
        if progress then progress(offset, total) end
        M.yield()
    end
    fs.close(f)
    local p = setmetatable({}, Pager)
    p.path = path
    p.index = index
    p.size = offset
    -- a last line without a newline counts; a trailing newline does not add one
    p.n = (last_byte == nil or last_byte ~= 10) and count + 1 or count
    if p.n < 1 then p.n = 1 end
    p.crlf = crlf or false
    p.win_first = 0
    p.win = {}
    p.readonly = true
    p.marks = {}
    p.version = 0
    p.dirty_from = 1
    return p
end

function Pager:count() return self.n end
function Pager:is_marked(y)
    for _, m in ipairs(self.marks) do if m == y then return true end end
    return false
end

function Pager:load_window(y)
    local fs = M.fs
    local k = (y - 1) // STRIDE + 1
    -- start a stride early so moving up a little stays in the window
    if k > 1 and (y - 1) % STRIDE < STRIDE // 4 then k = k - 1 end
    if k > #self.index then k = #self.index end
    local first = (k - 1) * STRIDE + 1
    local f = fs.open(self.path, "r")
    local win = {}
    self.win_end = false
    if f then
        fs.seek(f, self.index[k])
        local pending = ""
        while #win < WINDOW do
            local chunk = fs.read(f, CHUNK)
            if not chunk or #chunk == 0 then
                if pending ~= "" then win[#win + 1] = pending end
                self.win_end = true   -- the window reaches the end of the file
                break
            end
            local start = 1
            while #win < WINDOW do
                local nl = chunk:find("\n", start, true)
                if not nl then break end
                win[#win + 1] = pending .. chunk:sub(start, nl - 1)
                pending = ""
                start = nl + 1
            end
            pending = pending .. chunk:sub(start)
        end
        fs.close(f)
    end
    if self.crlf then
        for i = 1, #win do
            local l = win[i]
            if l:byte(-1) == 13 then win[i] = l:sub(1, -2) end
        end
    end
    self.win_first = first
    self.win = win
end

function Pager:line(y)
    if y < 1 or y > self.n then return "" end
    local i = y - self.win_first + 1
    if self.win_first == 0 or i < 1 or (i > #self.win and not self.win_end) then
        self:load_window(y)
        i = y - self.win_first + 1
    end
    return self.win[i] or ""
end

-- The buffer interface the editor reads; a pager never changes.
function Pager:modified() return false end
function Pager:can_undo() return false end
function Pager:can_redo() return false end
function Pager:seal() end
function Pager:begin() end
function Pager:finish() end
function Pager:mark_saved() end
function Pager:mark_unsaved() end

function Pager:text(y1, x1, y2, x2)
    if y1 == y2 then return self:line(y1):sub(x1, x2 - 1) end
    local out = { self:line(y1):sub(x1) }
    for y = y1 + 1, y2 - 1 do out[#out + 1] = self:line(y) end
    out[#out + 1] = self:line(y2):sub(1, x2 - 1)
    return table.concat(out, "\n")
end

return M

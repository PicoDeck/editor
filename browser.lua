-- The project browser: a folder tree on the whole screen, any folder of the
-- card as its root. Typing searches the names of every file under the root
-- (quick open); Ctrl+N, Ctrl+R and Del make, rename or move, and delete. Pure
-- Lua: the host draws it (host.list) and hands it the keys.

local fileio = require("fileio")
local runner = require("runner")

local Browser = {}
Browser.__index = Browser

Browser.MAX_FILES = 2000    -- a search reads no more names than this
Browser.MAX_FOUND = 200     -- and lists no more than this

local function join(dir, name) return (dir == "/" and "" or dir) .. "/" .. name end
local function parent(path)
    local d = fileio.dir_of(path)
    return d == "" and "/" or d
end
local within, same = fileio.within, fileio.same
local function short(name, n)
    if #name <= n then return name end
    return name:sub(1, n - 2) .. ".."
end

-- ── Opening it ───────────────────────────────────────────────────────────────

-- The folder to start in: the file's app folder, or the tree as it was left
-- when the file is in it, or the file's own folder.
local function start_root(ed)
    local fs = fileio.fs
    local path = ed.doc and ed.doc.path
    local old = ed.tree and ed.tree.root
    local root
    if path then
        local app = runner.project_of(path)
        if old and within(path, old) and not (app and within(app, old)) then root = old
        else root = app or parent(path) end
    else
        root = old
        if not root and ed.last_dir and ed.last_dir ~= "" then
            root = runner.project_of(join(ed.last_dir, "x")) or ed.last_dir
        end
    end
    root = root or "/"
    while root ~= "/" and not fs.isDir(root) do root = parent(root) end
    return root
end

function Browser.new(ed, title)
    ed.tree = ed.tree or { open = {} }
    local self = setmetatable({
        ed = ed, title = title or "Open", tree = ed.tree,
        cache = {}, filter = "", rows = {}, sel = 1, top = 1,
    }, Browser)
    self.tree.root = start_root(ed)
    local path = ed.doc and ed.doc.path
    self:build()
    if path and within(path, self.tree.root) then self:reveal(path) end
    return self
end

-- ── The rows ─────────────────────────────────────────────────────────────────

-- A folder's entries: folders first, then by name.
function Browser:entries(dir)
    local list = self.cache[dir]
    if list then return list end
    list = {}
    local hidden = self.ed.settings.hidden_files
    local okl, found = pcall(fileio.fs.listDir, dir)
    for _, e in ipairs(okl and type(found) == "table" and found or {}) do
        if hidden or e.name:sub(1, 1) ~= "." then
            list[#list + 1] = { name = e.name, is_dir = e.is_dir, size = e.size, key = e.name:lower() }
        end
    end
    table.sort(list, function(a, b)
        if a.is_dir ~= b.is_dir then return a.is_dir end
        if a.key ~= b.key then return a.key < b.key end
        return a.name < b.name
    end)
    self.cache[dir] = list
    return list
end

function Browser:build()
    local rows = {}
    if self.filter ~= "" then
        self:search(rows)
    else
        local root = self.tree.root
        if root ~= "/" then rows[1] = { up = true, path = parent(root), depth = 0 } end
        local function add(dir, depth)
            for _, e in ipairs(self:entries(dir)) do
                local path = join(dir, e.name)
                rows[#rows + 1] = { path = path, name = e.name, is_dir = e.is_dir,
                                    size = e.size, depth = depth }
                if e.is_dir and self.tree.open[path:lower()] then add(path, depth + 1) end
            end
        end
        add(root, 0)
    end
    self.rows = rows
    self.sel = math.max(1, math.min(self.sel, #rows))
end

function Browser:select(path)
    for i, r in ipairs(self.rows) do
        if same(r.path, path) and not r.up then self.sel = i; return true end
    end
    return false
end

-- Open the folders above path, and select it.
function Browser:reveal(path)
    local dir = parent(path)
    while not same(dir, self.tree.root) and dir ~= "/" do
        self.tree.open[dir:lower()] = true
        dir = parent(dir)
    end
    self:build()
    return self:select(path)
end

-- Show the folder above the root, the old root open in it.
function Browser:go_up()
    local was = self.tree.root
    if was == "/" then return end
    self.tree.root = parent(was)
    self.tree.open[was:lower()] = true
    self.files = nil
    self:build()
    self:select(was)
end

-- After a change on the card.
function Browser:refresh(path)
    self.cache, self.files = {}, nil
    self.ed:forget_titles()
    if path then
        self.filter = ""
        self:reveal(path)
    else
        self:build()
    end
end

-- ── Quick open ───────────────────────────────────────────────────────────────

local function load_files(self)
    local ed, root = self.ed, self.tree.root
    local progress = ed.host.progress and function(done, total)
        return ed.host.progress("Reading folders (Esc stops)", done, total)
    end
    local list, all = fileio.walk(root, { max = Browser.MAX_FILES,
        hidden = ed.settings.hidden_files, progress = progress })
    local skip = root == "/" and 1 or #root + 1
    self.files, self.partial = {}, not all
    for i, path in ipairs(list) do
        local rel = path:sub(skip + 1)
        self.files[i] = { path = path, name = fileio.basename(path), rel = rel, key = rel:lower(),
                          base = fileio.basename(path):lower() }
    end
end

-- The files whose names fit the filter, the best first: the name starts with
-- it, holds it, the path holds it, then its letters in order.
function Browser:search(rows)
    if not self.files then load_files(self) end
    local want = self.filter:lower():gsub("%s+", "")
    if want == "" then return end
    local letters = {}
    for c in want:gmatch(".") do letters[#letters + 1] = c end
    -- a letter at a time: as a pattern (a.-b.-c) a long path takes for ever
    local function loose(s)
        local at = 0
        for i = 1, #letters do
            at = s:find(letters[i], at + 1, true)
            if not at then return false end
        end
        return true
    end
    local found = {}
    for _, f in ipairs(self.files) do
        local at = f.base:find(want, 1, true)
        local rank = at == 1 and 1 or at and 2 or f.key:find(want, 1, true) and 3 or
            loose(f.base) and 4 or loose(f.key) and 5
        if rank then
            f.rank = rank
            found[#found + 1] = f
        end
    end
    table.sort(found, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        if #a.rel ~= #b.rel then return #a.rel < #b.rel end
        return a.rel < b.rel
    end)
    for i = 1, math.min(#found, Browser.MAX_FOUND) do
        local f = found[i]
        rows[i] = { path = f.path, name = f.name, where = f.rel:match("^(.*/)[^/]*$") or "", depth = 0 }
    end
end

-- ── What the host draws ──────────────────────────────────────────────────────

local function size_text(n)
    if not n then return "" end
    if n < 1024 then return n .. " B" end
    return (n + 1023) // 1024 .. " KB"
end

-- The top line's text, and whether it is a filter being typed.
function Browser:heading()
    if self.filter ~= "" then return self.filter, true end
    return self.tree.root, false
end

-- Up to n rows from the scroll position: { left, right, selected, dir }.
function Browser:visible(n)
    self.page = n
    if self.sel < self.top then self.top = self.sel end
    if self.sel > self.top + n - 1 then self.top = self.sel - n + 1 end
    self.top = math.max(1, math.min(self.top, #self.rows - n + 1))
    local out = {}
    for i = self.top, math.min(#self.rows, self.top + n - 1) do
        local r = self.rows[i]
        local left, right
        if r.up then
            left, right = "../", "up"
        else
            local mark = r.is_dir and (self.tree.open[r.path:lower()] and "- " or "+ ") or "  "
            if r.where then mark = "" end
            left = string.rep("  ", r.depth) .. mark .. r.name .. (r.is_dir and "/" or "")
            local d = not r.is_dir and self.ed:find_doc(r.path)
            right = r.where or (r.is_dir and "" or size_text(r.size))
            if d then right = right .. (d.buf:modified() and " [+]" or " [open]") end
        end
        out[#out + 1] = { left = left, right = right, selected = i == self.sel, dir = r.is_dir or r.up }
    end
    return out
end

function Browser:footer()
    if self.note then return self.note, self.note_err end
    if self.filter ~= "" then
        if #self.rows == 0 then return self.partial and "No match (not all files read)" or "No match" end
        return self.partial and "Enter: open  (not all files read)" or "Enter: open  Esc: back to the tree"
    end
    return "Type to find  ^N new  ^R rename  Del"
end

function Browser:say(text, is_err) self.note, self.note_err = text, is_err or false end

-- ── Changing the card ────────────────────────────────────────────────────────

-- What must stay: the card's own folders, the system's files, and the folders
-- this editor runs from and keeps its state in.
function Browser:protected(path)
    local p = path:lower()
    if within(p, "/system") then return true end
    if parent(p) == "/" and fileio.fs.isDir(path) then return true end
    for _, dir in ipairs(self.ed.host.own_dirs or {}) do
        if within(dir:lower(), p) then return true end
    end
    return false
end

-- A name typed for something in dir: its path, or nil and why not. A name
-- with a / in it goes to another folder; one starting with / is a whole path.
-- folder: the name of a folder alone, as ../ is, will do.
local function named(ed, dir, text, folder)
    text = (text or ""):match("^%s*(.-)%s*$")
    if text:gsub("[/.]", "") == "" and not (folder and (text:find("^[./]*/$") or text == "..")) then return nil, "No name given" end
    if text:find('[%c"*:<>?|\\]') then return nil, "A name cannot have \" * : < > ? | \\" end
    return ed.normalize(text:sub(1, 1) == "/" and text or join(dir, text))
end

function Browser:create()
    local r = self.rows[self.sel]
    local dir = self.tree.root
    if r and not r.up then dir = r.is_dir and r.path or parent(r.path) end
    local where = dir == "/" and "/" or short(fileio.basename(dir), 12) .. "/"
    local text = self.ed.host.prompt("New in " .. where .. " (x/ = folder):", "", {})
    if not text then return end
    local path, why = named(self.ed, dir, text)
    if not path then self:say(why, true); return end
    local fs = fileio.fs
    local open = self.ed:find_doc(path)
    if open and not fs.exists(path) then
        self:say(fileio.basename(path) .. " is open, not saved yet", true)
        return
    end
    if fs.exists(path) then
        self:refresh(within(path, self.tree.root) and path or nil)
        self:say(fileio.basename(path) .. " is there already", true)
        return
    end
    local folder = text:match("/%s*$") ~= nil
    if not fileio.mkdirs(folder and path or parent(path)) then
        self:say("Cannot make the folder", true)
        return
    end
    if folder then
        self.tree.open[path:lower()] = true
    else
        local okw, err = fileio.save(path, { "" }, {})
        if not okw then self:say("Cannot make it: " .. tostring(err), true); return end
    end
    self:refresh(within(path, self.tree.root) and path or nil)
    if folder then self:say("Made " .. fileio.basename(path) .. "/")
    else self.result, self.done = path, true end
end

-- A file or folder went from old to new: the open files, recent files and
-- results under it follow.
local function moved(ed, old, new)
    local function follow(path)
        if path and within(path, old) then return new .. path:sub(#old + 1) end
    end
    local copies = false
    for _, d in ipairs(ed.docs) do
        local p = follow(d.path)
        if p then
            d.path = p
            if d.buf.path then d.buf.path = p end      -- the pager reads it by path
            ed.set_lang(d)
            if d.recover_file then ed:drop_recovery(d); copies = true end
        end
    end
    if copies then ed:autosave() end       -- a copy names its file
    for _, r in ipairs(ed.recent) do r.path = follow(r.path) or r.path end
    for _, r in ipairs(ed.grep_results and ed.grep_results.list or {}) do r.path = follow(r.path) or r.path end
    ed.last_dir = follow(ed.last_dir) or ed.last_dir
    local open = {}
    for p in pairs(ed.tree.open) do open[(follow(p) or p):lower()] = true end
    ed.tree.open = open
    ed.state_dirty = true
end

function Browser:rename()
    local r = self.rows[self.sel]
    if not r or r.up then return end
    local name = fileio.basename(r.path)
    if self:protected(r.path) then self:say(name .. " cannot be renamed", true); return end
    local text = self.ed.host.prompt("Rename or move to:", name, {})
    if not text then return end
    local path, why = named(self.ed, parent(r.path), text, true)
    if not path then self:say(why, true); return end
    if path == r.path then return end
    local fs = fileio.fs
    if fs.isDir(path) and path:lower() ~= r.path:lower() then path = join(path, name)
    elseif not r.is_dir and text:find("/%s*$") then
        self:say("No folder " .. path, true)
        return
    end
    if path == r.path then return end
    if r.is_dir and path:lower() ~= r.path:lower() and within(path:lower(), r.path:lower()) then
        self:say("A folder cannot go inside itself", true)
        return
    end
    local from = r.path
    if path:lower() == r.path:lower() then
        -- the card takes both for the same name: by way of another
        from = r.path .. "~ren"
        if fs.exists(from) or not fs.rename(r.path, from) then self:say("Rename failed", true); return end
    elseif fs.exists(path) then
        self:say(fileio.basename(path) .. " is there already", true)
        return
    elseif not fs.isDir(parent(path)) then
        self:say("No folder " .. parent(path), true)
        return
    end
    -- a file not on the card yet can be open under that name: the next save
    -- of it would go over this one
    for _, d in ipairs(self.ed.docs) do
        if d.path and within(d.path, path) and not within(d.path, r.path) then
            self:say(short(self.ed:doc_name(d), 20) .. " is open: close it first", true)
            return
        end
    end
    if not fs.rename(from, path) then
        if from ~= r.path then fs.rename(from, r.path) end
        self:say("Rename failed", true)
        return
    end
    moved(self.ed, r.path, path)
    self:refresh(within(path, self.tree.root) and path or nil)
    self:say("Now " .. (parent(path) == parent(r.path) and fileio.basename(path) or path))
end

function Browser:delete()
    local r = self.rows[self.sel]
    if not r or r.up then return end
    local ed, fs = self.ed, fileio.fs
    local name = short(fileio.basename(r.path), 20)
    if self:protected(r.path) then self:say(name .. " cannot be deleted", true); return end
    for _, d in ipairs(ed.docs) do
        if d.readonly and d.path and within(d.path, r.path) then
            self:say("Close " .. short(ed:doc_name(d), 20) .. " first", true)
            return
        end
    end
    local what = name
    if r.is_dir then
        local list, all = fileio.walk(r.path, { hidden = true, max = 999 })
        what = name .. "/"
        if #list > 0 then
            what = string.format("%s/ and %d%s file%s", name, #list, all and "" or "+", #list == 1 and "" or "s")
        end
    end
    if ed.host.ask("Delete " .. what .. "?", { { "n", "No" }, { "y", "Yes" } }) ~= "y" then return end
    local okd
    if r.is_dir then okd = fs.deleteRecursive(r.path) else okd = fs.delete(r.path) end
    -- Files still open have no copy on the card now. They are unsaved, and
    -- let go of the name: a run must not bring them back, nor a save go over
    -- another file given that name since. Saving one asks where, there first.
    local kept = 0
    for _, d in ipairs(ed.docs) do
        if d.path and within(d.path, r.path) and not fs.exists(d.path) then
            d.buf:mark_unsaved()
            ed:drop_recovery(d)
            d.path, d.was, d.recover_key = nil, d.path, nil
            kept = kept + 1
        end
    end
    if kept > 0 then ed:autosave() end
    for i = #ed.recent, 1, -1 do
        if within(ed.recent[i].path, r.path) and not fs.exists(ed.recent[i].path) then table.remove(ed.recent, i) end
    end
    ed.state_dirty = true
    self:refresh()
    if not okd then self:say("Could not delete all of " .. name, true)
    elseif kept > 0 then self:say(string.format("Deleted; %d still open, now unsaved", kept))
    else self:say("Deleted " .. name) end
end

-- ── Keys ─────────────────────────────────────────────────────────────────────

function Browser:set_filter(text)
    local was = self.rows[self.sel]
    self.filter = text
    self.sel, self.top = 1, 1
    self:build()
    if text == "" and was and within(was.path, self.tree.root) then self:reveal(was.path) end
end

function Browser:toggle(open)
    local r = self.rows[self.sel]
    self.tree.open[r.path:lower()] = open or nil
    self:build()
end

function Browser:key(name, ch)
    self.note = nil
    local n = #self.rows
    local r = self.rows[self.sel]
    local tree = self.filter == ""
    local page = self.page or 20
    if name == "esc" then
        if tree then self.done = true else self:set_filter("") end
    elseif name == "enter" then
        if not r then return end
        if r.up then self:go_up()
        elseif r.is_dir then self:toggle(not self.tree.open[r.path:lower()])
        else self.result, self.done = r.path, true end
    elseif name == "up" then self.sel = self.sel > 1 and self.sel - 1 or math.max(1, n)
    elseif name == "down" then self.sel = self.sel < n and self.sel + 1 or 1
    elseif name == "pgup" or name == "C-up" then self.sel = math.max(1, self.sel - page)
    elseif name == "pgdn" or name == "C-down" then self.sel = math.max(1, math.min(n, self.sel + page))
    elseif name == "home" then self.sel = 1
    elseif name == "end" then self.sel = math.max(1, n)
    elseif name == "right" and tree then
        if r and r.is_dir then
            if not self.tree.open[r.path:lower()] then self:toggle(true)
            elseif self.rows[self.sel + 1] and self.rows[self.sel + 1].depth > r.depth then self.sel = self.sel + 1 end
        end
    elseif name == "left" and tree then
        if r and r.is_dir and self.tree.open[r.path:lower()] then self:toggle(false)
        elseif r and not r.up and not same(parent(r.path), self.tree.root) then self:select(parent(r.path))
        else self:go_up() end
    elseif name == "bksp" then
        if tree then self:go_up() else self:set_filter(self.filter:sub(1, -2)) end
    elseif name == "C-n" then self:create()
    elseif name == "C-r" then self:rename()
    elseif name == "del" then self:delete()
    elseif name == "C-h" then
        local st = self.ed.settings
        st.hidden_files = not st.hidden_files
        self.ed.state_dirty = true
        self:refresh()
        if r then self:select(r.path) end
        self:say(st.hidden_files and "Names starting with . are shown" or "Names starting with . are hidden")
    elseif name == "char" then
        if ch ~= " " or not tree then self:set_filter(self.filter .. ch) end
    end
end

return Browser

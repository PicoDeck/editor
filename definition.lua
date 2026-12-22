-- Go to definition: from the name under the cursor to where it is made. The
-- places looked in, in order: the names in scope (Lua), the module its table
-- was required from, this file, the project's other files. Found with
-- patterns, like the function list (outline.lua): with several left, a list
-- asks. Pure Lua.

local fileio = require("fileio")
local outline = require("outline")
local runner = require("runner")
local syntax = require("syntax")
local tu = require("textutil")

local M = {}

local MAX_FILES = 2000
local FILE_LIMIT = 256 * 1024
local SYSTEM_LIB = "/system/lib"       -- where require looks after the app's folder

local LIBS = { string = true, table = true, math = true, utf8 = true, coroutine = true, picocalc = true }

-- Called with ":" on nearly anything, these are the string's.
local STRING = {}
for w in ("byte find format gmatch gsub len lower match rep reverse sub upper"):gmatch("%a+") do STRING[w] = true end

local function join(dir, name) return (dir == "/" and "" or dir) .. "/" .. name end

-- ── What is under the cursor ─────────────────────────────────────────────────

-- The file a line names around column x: { file = name, lang }, or nil.
local function file_at(key, line, x)
    local function covers(s, e) return x >= s and x <= e end
    if key == "lua" then
        local i = 1
        while true do
            local s, e, _, name = line:find("%f[%w_]require%s*%(?%s*([\"'])([%w_%.%-]+)%1", i)
            if not s then return nil end
            if covers(s, e + 1) then return name end
            i = e + 1
        end
    elseif key == "c" then
        return line:match("^%s*#%s*include%s*[<\"]([^>\"]+)[>\"]")
    elseif key == "js" then
        if not (line:find("import", 1, true) or line:find("from", 1, true) or line:find("require", 1, true)) then return nil end
        local s, e, _, name = line:find("([\"'])(%.%.?/[^\"']+)%1")
        return s and covers(s, e + 1) and name or nil
    elseif key == "python" then
        local s, name, e = line:match("^%s*from%s+()%.*([%w_%.]+)()%s+import")
        if not s then s, name, e = line:match("^%s*import%s+()([%w_%.]+)()") end
        return s and covers(s, e) and name or nil
    end
end

-- Where such a file is, or nil.
local function find_file(ed, key, name, root)
    local fs = fileio.fs
    local own = fileio.dir_of(ed.doc.path)
    local dirs, ends = { own, root }, { "" }
    if key == "lua" then
        name = name:gsub("%.", "/")
        dirs, ends = { root, own, SYSTEM_LIB }, { ".lua" }
    elseif key == "python" then
        name = name:gsub("%.", "/")
        ends = { ".py", "/__init__.py" }
    elseif key == "js" then
        dirs, ends = { own }, { "", ".js", ".ts", "/index.js" }
    elseif key == "c" then
        dirs = { own, root, join(root, "include"), join(root, "src") }
    end
    for _, dir in ipairs(dirs) do
        for _, ext in ipairs(ends) do
            local path = ed.normalize(join(dir, name .. ext))
            if fs.exists(path) and not fs.isDir(path) then return path end
        end
    end
end

-- The name at column x: its text, start, the chain before it ("a.b" of
-- a.b.name, "" when it hangs on something else, as f().name) and whether it
-- is called.
local function name_at(line, x)
    local s, e = tu.word_at(line, x)
    if not s then return nil end
    local word = line:sub(s, e)
    if not word:find("^[%a_]") then return nil end
    local before = line:sub(1, s - 1)
    local chain
    if before:find("[%.:]$") and not before:find("%.%.$") or before:find("%->$") then
        chain = before:gsub("%->$", "."):match("([%a_][%w_%.:]*)[%.:]$") or ""
    end
    return { word = word, s = s, chain = chain, colon = before:sub(-1) == ":", call = line:find("^%s*[%({\"']", e + 1) ~= nil }
end

-- ── Names in scope (Lua) ─────────────────────────────────────────────────────

-- Where word stands on its own in text from column i to j, and as which of
-- the names there (1, 2...).
local function in_names(text, i, j, word)
    local n = 0
    for s, w in text:sub(i, j):gmatch("()([%a_][%w_]*)") do
        n = n + 1
        if w == word then return i + s - 1, n end
    end
end

-- Does this line make word a local? Returns its column, whether only for the
-- block the line opens (a parameter, a loop's variable), and which of the
-- line's names it is.
local function declares(text, word)
    local x, name = text:match("^%s*local%s+function%s+()([%w_]+)")
    if name == word then return x, false end
    if not x then
        local s, e = text:match("^%s*local%s+()[%w_%s,<>]+()")
        if s then
            local names = text:gsub("<%s*%a+%s*>", function(a) return (" "):rep(#a) end)
            local at, n = in_names(names, s, e - 1, word)
            if at then return at, false, n end
        end
    end
    local i = 1
    while true do
        local s, e = text:match("%f[%w_]function[%w_%s%.:]*()%b()()", i)
        if not s then s = text:match("%f[%w_]function[%w_%s%.:]*()%(", i); e = #text + 1 end
        if not s then break end
        local at = in_names(text, s, e - 1, word)
        if at then return at, true end
        i = e
    end
    local s, e = text:match("%f[%w_]for%s+()[%w_%s,]-()%s*=")
    if not s then s, e = text:match("%f[%w_]for%s+()[%w_%s,]-()%s+in%f[%W]") end
    local at = s and in_names(text, s, e - 1, word)
    if at then return at, true end
end

-- The declaration of word that line y, column x sees: { y, x, n }. Which
-- blocks are still open is told from the indentation.
local function in_scope(lines, y, x, word)
    local least
    for yy = y, 1, -1 do
        local text = lines[yy]
        local first = text:find("%S")
        if first and (yy == y or text:sub(first, first + 1) ~= "--") then
            local w = #text:sub(1, first - 1):gsub("\t", "    ")
            if text:find(word, 1, true) then
                local at, block, n = declares(text, word)
                local seen
                if yy == y then
                    -- "local x = x": the second one is an older x
                    seen = at and at <= x and (block or at == x or not n)
                else
                    seen = at and (block and w < least or not block and w <= least)
                end
                if seen then return { y = yy, x = at, n = n } end
            end
            least = math.min(least or w, w)
        end
    end
end

-- What a variable holds, from its declaration: { module = name } when it (or
-- what it was made with) came from a require, { lib = "picocalc.fs" } for the
-- system's own, or nil.
local function origin(lines, y, x, name, depth)
    local decl = in_scope(lines, y, x, name)
    if not decl then return LIBS[name] and { lib = name } or nil end
    if not decl.n or depth > 4 then return nil end
    local value = lines[decl.y]:match("^[^=]*=%s*(.*)$")
    if not value then return nil end
    -- its own among "a, b": the commas in calls and tables do not count
    local flat = value:gsub("%b()", function(p) return "(" .. ("\1"):rep(#p - 2) .. ")" end)
        :gsub("%b{}", function(p) return ("\1"):rep(#p) end)
    local from, n = 1, 1
    while n < decl.n do
        local c = flat:find(",", from, true)
        if not c then return nil end
        from, n = c + 1, n + 1
    end
    value = value:sub(from):match("^%s*(.*)$")
    local _, module = value:match("^require%s*%(?%s*([\"'])([%w_%.%-]+)%1")
    if module then return { module = module } end
    local chain = value:match("^[%a_][%w_%.:]*")
    if not chain then return nil end
    local got = origin(lines, decl.y, decl.x, chain:match("^[%w_]+"), depth + 1)
    if got and got.lib then
        -- what a system function returned can be anything
        if value:find("^%s*[%({\"']", #chain + 1) then return nil end
        return { lib = got.lib .. chain:gsub("^[%w_]+", "") }
    end
    return got
end

-- ── Names in the function (other languages) ──────────────────────────────────

-- How a function's header and its lines make a name.
local TYPED = "^%s+([%a_][%w_%s]*)[%s%*]+()WORD%s*[=;,%[]"
local HEADER = {
    c = { "[%w_%*&]%s*[%s%*&]()WORD%s*[,%)%[]" },
    js = { "[%(,]%s*%.*()WORD%s*[,%)=:]", "()WORD%s*=>" },
    python = { "[%(,]%s*%**()WORD%s*[,%)=:]", "^%s*%**()WORD%s*[,%)=:]" },
}
local BODY = {
    c = { TYPED, "%(%s*[%a_][%w_%s]*[%s%*]+()WORD%s*=" },
    js = { "%f[%w]const%s+()WORD%f[^%w_]", "%f[%w]let%s+()WORD%f[^%w_]", "%f[%w]var%s+()WORD%f[^%w_]" },
    python = { "^%s*()WORD%s*=[^=]", "^%s*for%s[^:]-%f[%w_]()WORD%f[^%w_].*%sin%s", "%sas%s+()WORD%f[^%w_]" },
}
local NO_TYPE = { ["return"] = true, ["goto"] = true, case = true, ["else"] = true, delete = true, throw = true }

local function pattern(p, word) return (p:gsub("WORD", (word:gsub("%W", "%%%%%0")))) end

local function in_function(ed, key, lines, y, word)
    if not BODY[key] then return nil end
    local list = ed:outline() or {}
    local function first(patterns, text)
        if not text:find(word, 1, true) then return nil end
        for _, p in ipairs(patterns) do
            local a, b = text:match(pattern(p, word))
            if p == TYPED and a then
                if NO_TYPE[a:match("^[%w_]+")] then b = nil end
                a = b
            end
            if a then return a end
        end
    end
    for i = #list, 1, -1 do      -- the innermost function first
        local it = list[i]
        if it.y <= y and y <= it.last then
            -- from the cursor up; Python has no declarations: the first use
            local from, to, step = y, it.y + 1, -1
            if key == "python" then from, to, step = to, from, 1 end
            for yy = from, to, step do
                local x = first(BODY[key], lines[yy])
                if x then return { y = yy, x = x } end
            end
            for yy = it.y, math.min(it.last, it.y + 12) do
                local x = first(HEADER[key], lines[yy])
                if x then return { y = yy, x = x } end
                if lines[yy]:find(key == "python" and ":%s*$" or "{") then break end
            end
        end
    end
end

-- ── In a file ────────────────────────────────────────────────────────────────

-- Lines that make a variable; WORD stands for the name, () marks it. The
-- first pattern that is found counts, at its first place.
local VARS = {
    lua = { "^%s*()WORD%s*=[^=]" },
    lua_field = { "^%s*[%w_%.]+%.()WORD%s*=[^=]", "{%s*()WORD%s*=[^=]", "{.*,%s*()WORD%s*=[^=]",
                  "^%s*()WORD%s*=[^=].*,%s*$", "^%s*()WORD%s*=%s*{%s*$" },
    c = { "^%s*#%s*define%s+()WORD%f[^%w_]", "^typedef[^%(]*%f[%w_]()WORD%s*;", "^}[^;=]-%f[%w_]()WORD%f[^%w_]",
          "^[%a_][^%(=;]*%f[%w_]()WORD%s*[=;%[]", "^%s+()WORD%s*[=,]", "^%s+()WORD%s*$" },
    python = { "^%s*()WORD%s*=[^=]", "^%s*()WORD%s*:[^=]*=[^=]", "^%s*self%.()WORD%s*=[^=]" },
    js = { "%f[%w]const%s+()WORD%f[^%w_]", "%f[%w]let%s+()WORD%f[^%w_]", "%f[%w]var%s+()WORD%f[^%w_]",
           "^%s*this%.()WORD%s*=[^=]", "^%s*()WORD%s*[=:][^=]" },
    sh = { "^%s*()WORD=", "^%s*%a+%s+()WORD=" },
    make = { "^()WORD%s*[:?+]?=" },
}

local function variable(key, lines, word, bare)
    local global = key == "lua" and bare
    for _, p in ipairs(VARS[key == "lua" and not bare and "lua_field" or key] or {}) do
        p = pattern(p, word)
        for y, text in ipairs(lines) do
            if text:find(word, 1, true) then
                local x = text:match(p)
                -- setting a local is not where a global is made
                if x and not (global and in_scope(lines, y, x, word)) and
                   outline.is_code(key, lines, y, x) then
                    return { y = y, x = x, name = word, var = true,
                             label = text:match("^%s*(.-)%s*$"):gsub("%s+", " ") }
                end
            end
        end
    end
end

-- What defines word in a file: its functions, and { the variable }. For a
-- bare word in another file only what that file does not keep to itself.
local function in_file(key, lines, path, word, bare, other)
    local funcs, vars = outline.find(key, lines, word), {}
    if key == "lua" and bare and other then
        for i = #funcs, 1, -1 do
            local text = lines[funcs[i].y]
            if funcs[i].name ~= word or not text:find("^%s*function") and in_scope(lines, funcs[i].y, funcs[i].x, word) or
               text:find("^%s*local%f[%W]") then
                table.remove(funcs, i)
            end
        end
    end
    vars[1] = variable(key, lines, word, bare)
    for _, list in ipairs({ funcs, vars }) do
        for _, h in ipairs(list) do h.path = path end
    end
    return funcs, vars
end

-- Keep the ones whose name fits how it was written: owner.word by the table's
-- name (buf for Buffer too), a bare word by a bare name. When none does, all.
local function fitting(hits, owner, bare)
    local fit = {}
    owner = owner and owner:lower()
    for _, h in ipairs(hits) do
        local before = h.name:match("([%w_]+)[%.:]+[%w_$]+$")
        before = before and before:lower()
        if bare and not before or owner and before and
           (before == owner or #owner > 2 and before:sub(1, #owner) == owner) then
            fit[#fit + 1] = h
        end
    end
    return #fit > 0 and fit or hits
end

-- s:find() is the string's unless there is a method of that name.
local function methods(hits, word)
    local out = {}
    for _, h in ipairs(hits) do
        if h.name:find(":" .. word, 1, true) then out[#out + 1] = h end
    end
    return out
end

-- The lines of a file that has word in it; an open one as it is in the editor.
local function lines_with(ed, path, word)
    local open = ed:find_doc(path)
    if open then return open.buf.lines end
    if (fileio.fs.size(path) or 0) > FILE_LIMIT then return nil end
    local text = fileio.fs.readFile(path)
    if not text or not text:find(word, 1, true) then return nil end
    local r = fileio.load(path)
    return r and r.lines
end

-- ── What a table has ─────────────────────────────────────────────────────────

-- The names after "chain." before line y, column x, for completion:
-- { { name, what } } sorted, or nil when the table is not known. The
-- system's are looked up in the tables themselves (globals), so they are what
-- this firmware has; a module's or a class's are read from its file.
function M.members(ed, y, x, chain, globals)
    local d = ed.doc
    local lines = d.buf.lines
    local first = chain:match("^[%w_]+")
    local from = origin(lines, y, x, first, 1)
    local out, seen = {}, {}
    local function add(name, what)
        if not seen[name] then
            seen[name] = true
            out[#out + 1] = { name = name, what = what }
        end
    end
    if from and from.lib then
        local t = globals
        for part in (from.lib .. chain:sub(#first + 1)):gmatch("[%w_]+") do
            t = type(t) == "table" and rawget(t, part) or nil
        end
        if type(t) ~= "table" then return nil end
        for k, v in next, t do
            if type(k) == "string" and k:find("^[%a_][%w_]*$") then
                local kind = type(v)
                add(k, kind == "function" and "()" or kind == "table" and "table" or tostring(v))
            end
        end
    else
        local path, owner = d.path, chain:match("([%w_]+)$")
        local there = lines
        if from then
            if not d.path then return nil end
            local root = runner.project_of(d.path) or fileio.dir_of(d.path)
            path = find_file(ed, "lua", from.module, root)
            there = path and lines_with(ed, path, "")
            owner = nil
            if not there then return nil end
        elseif chain == "self" then
            for yy = y, 1, -1 do
                local class = lines[yy]:match("^%s*function%s+[%w_%.]-([%w_]+):[%w_]+")
                if class then owner = class; break end
            end
        elseif first ~= chain then
            return nil
        end
        -- a module's own table is the one it returns
        if not owner then
            for yy = #there, math.max(1, #there - 20), -1 do
                owner = there[yy]:match("^return%s+([%a_][%w_]*)%s*$")
                if owner then break end
            end
            if not owner then return nil end
        end
        local field = "^%s*" .. owner .. "%.([%a_][%w_]*)%s*=[^=]"
        for yy, text in ipairs(there) do
            if text:find(owner, 1, true) then
                local name, args = text:match("^%s*function%s+" .. owner .. "[%.:]([%a_][%w_]*)%s*(%b())")
                if not name then name = text:match(field) end
                if name and outline.is_code("lua", there, yy, 1) then add(name, args or "") end
            end
        end
        if #out == 0 then return nil end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
end

-- ── Going there ──────────────────────────────────────────────────────────────

local function go(ed, hit)
    local d = ed.doc
    if not fileio.same(hit.path, d.path) then
        d = ed:open_path(hit.path)
        if not d then return end
    end
    d.cy, d.cx = math.min(hit.y, d.buf:count()), hit.x
    ed:clear_mark()
    ed:clamp_cursor()
    ed:scroll_to_cursor()
    ed:place_cursor_row(ed.rows // 3)
end

local function choose(ed, hits, word)
    if #hits == 1 then go(ed, hits[1]); return end
    local items = {}
    for i, h in ipairs(hits) do
        local right = (h.path and fileio.basename(h.path) or ed:doc_name(ed.doc)) .. ":" .. h.y
        local label = h.label
        if #label > 48 - #right then label = label:sub(1, math.max(8, 46 - #right)) .. ".." end
        items[i] = { label = label, right = right }
    end
    local i = ed.host.pick(#hits .. " definitions of " .. word, items, { filter = true })
    if i then go(ed, hits[i]) end
end

function M.go(ed)
    local d = ed.doc
    local key = d.lang_key
    if d.readonly then ed:message("This file is too big to search"); return end
    local lines, line = d.buf.lines, d.buf:line(d.cy)
    local root = d.path and (runner.project_of(d.path) or fileio.dir_of(d.path))
    if root == "" then root = "/" end

    local file = file_at(key, line, d.cx)
    if file then
        local path = d.path and find_file(ed, key, file, root)
        if path then ed:open_path(path) else ed:message("No file for " .. file) end
        return
    end
    if not (VARS[key] or outline.NOUNS[key]) or key == "markdown" then
        ed:message("No definitions in " .. d.lang.name)
        return
    end
    local at = name_at(line, d.cx)
    if not at then ed:message("No name at the cursor"); return end
    local word, chain = at.word, at.chain
    if syntax.get(key).keywords and syntax.get(key).keywords[word] then
        ed:message(word .. " is part of " .. d.lang.name)
        return
    end
    local owner = chain and chain:match("([%w_]+)$")

    if not chain then
        local decl
        if key == "lua" then decl = in_scope(lines, d.cy, at.s, word)
        else decl = in_function(ed, key, lines, d.cy, word) end
        if decl then
            if decl.y == d.cy and decl.x == at.s then ed:message(word .. " is defined here")
            else go(ed, { path = d.path, y = decl.y, x = decl.x }) end
            return
        end
    elseif key == "lua" then
        if chain:find("^self%f[^%w_]") then
            -- self is the table of the method around it
            for y = d.cy, 1, -1 do
                local class = lines[y]:match("^%s*function%s+[%w_%.]-([%w_]+):[%w_]+")
                if class then
                    if chain == "self" then owner = class end
                    break
                end
            end
        elseif chain ~= "" then
            local from = origin(lines, d.cy, at.s, chain:match("^[%w_]+"), 1)
            if from and from.lib then
                ed:message(from.lib .. chain:gsub("^[%w_]+", "") .. "." .. word .. " is built in")
                return
            end
            local path = from and d.path and find_file(ed, key, from.module, root)
            local there = path and lines_with(ed, path, word)
            if there then
                local funcs, vars = in_file(key, there, path, word, false, true)
                local hits = #funcs > 0 and funcs or vars
                if #hits > 0 then choose(ed, hits, word); return end
            end
        end
    end

    -- this file, then the project's; a function before a variable when called
    local bare = not chain
    local on_string = key == "lua" and at.colon and STRING[word]
    local funcs, vars = in_file(key, lines, d.path, word, bare)
    for _, list in ipairs({ funcs, vars }) do
        for _, h in ipairs(list) do
            if h.y == d.cy and h.x == at.s then ed:message(word .. " is defined here"); return end
        end
    end
    if on_string then funcs, vars = methods(funcs, word), {} end
    if #funcs > 0 then choose(ed, fitting(funcs, owner, bare), word); return end
    if #vars > 0 and not at.call then choose(ed, vars, word); return end

    local builtins = syntax.get(key).builtins
    if bare and (LIBS[word] and key == "lua" or builtins and builtins[word]) then
        ed:message(word .. " is built in")
        return
    end

    local all = true
    if root then
        local paths, others = nil, {}
        paths, all = fileio.walk(root, { max = MAX_FILES })
        for _, p in ipairs(paths) do
            if not fileio.same(p, d.path) and syntax.detect(p) == key then others[#others + 1] = p end
        end
        for i, p in ipairs(others) do
            if ed.host.progress and ed.host.progress("Looking in " .. #others .. " files (Esc stops)", i, #others) then
                ed:message("Stopped")
                return
            end
            local there = lines_with(ed, p, word)
            if there then
                local f, v = in_file(key, there, p, word, bare, true)
                for _, h in ipairs(f) do funcs[#funcs + 1] = h end
                for _, h in ipairs(v) do vars[#vars + 1] = h end
            end
        end
    end
    if on_string then funcs, vars = methods(funcs, word), {} end
    if #funcs > 0 then choose(ed, fitting(funcs, owner, bare), word)
    elseif on_string then ed:message("string." .. word .. " is built in")
    elseif #vars > 0 then choose(ed, vars, word)
    else ed:message("No definition of " .. word .. " found" .. (all and "" or " (not all files read)")) end
end

return M

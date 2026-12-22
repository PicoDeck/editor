-- Run here: the file being edited (or the selected lines) as plain Lua,
-- inside the editor, with what it prints shown afterwards. For trying things
-- out: it is given the language's own functions and a clock, not the card,
-- the screen or the rest of picocalc, which need a real run (F5). Pure Lua.

local fileio = require("fileio")
local runner = require("runner")
local tu = require("textutil")

local M = {}

M.MAX_LINES = 2000      -- a program that prints more is stopped

local BASE = { "assert", "error", "getmetatable", "ipairs", "next", "pairs", "pcall",
    "rawequal", "rawget", "rawlen", "rawset", "select", "setmetatable", "tonumber", "tostring", "type",
    "xpcall", "_VERSION" }
local LIBS = { "string", "table", "math", "utf8", "coroutine" }

local COLLECTOR = { stop = 0, restart = 0, setpause = 200, setstepmul = 100,
    generational = "generational", incremental = "generational" }

local concat, tostring, gmatch = table.concat, tostring, string.gmatch

-- The libraries are the editor's own: what a program does to them ("function
-- string.trim") lasts only while it runs.
local function keep_libs()
    local kept = {}
    local function keep(t)
        local copy = {}
        for k, v in next, t do copy[k] = v end
        kept[#kept + 1] = { t = t, copy = copy, mt = getmetatable(t) }
    end
    for _, name in ipairs(LIBS) do keep(_G[name]) end
    keep(getmetatable(""))
    local next, setmetatable, rawset = next, setmetatable, rawset
    return function()
        for i = 1, #kept do
            local k = kept[i]
            setmetatable(k.t, k.mt)
            for key in next, k.t do if k.copy[key] == nil then rawset(k.t, key, nil) end end
            for key, v in next, k.copy do rawset(k.t, key, v) end
        end
    end
end

-- picocalc as a program here sees it: the constants are the real ones and
-- given is what works; any other function says so once it is called, so that
-- "local fs = picocalc.fs" does no harm.
local function stand_in(api, given)
    local out = {}
    for module, t in next, api do
        if type(t) == "table" then
            local m = {}
            for k, v in next, t do
                if type(v) == "function" then
                    local name = "picocalc." .. tostring(module) .. "." .. tostring(k)
                    m[k] = function() error(name .. " needs a real run: F5", 2) end
                elseif type(v) ~= "table" and type(v) ~= "userdata" then
                    m[k] = v
                end
            end
            out[module] = m
        end
    end
    for module, t in next, given do
        out[module] = out[module] or {}
        for k, v in next, t do out[module][k] = v end
    end
    return out
end

-- Run text; name is what errors call it, out(line) gets each printed line.
-- opts: stop() true ends it, modules(name) -> text, chunk name for require,
-- now() the time in ms, api the real picocalc. Returns ok, and the values returned or the error.
function M.eval(text, name, out, opts)
    local env = {}
    for _, k in ipairs(BASE) do env[k] = _G[k] end
    for _, k in ipairs(LIBS) do env[k] = _G[k] end
    env._G = env
    -- the collector is the editor's too: a program may use it, not set it
    function env.collectgarbage(opt, ...)
        if COLLECTOR[opt] then return COLLECTOR[opt] end
        return collectgarbage(opt or "collect", ...)
    end
    local count, ended = 0, nil
    local function check()
        if not ended and opts.stop and opts.stop() then ended = "Stopped" end
        if ended then error(ended, 0) end
    end
    local function print(...)
        check()
        local parts = {}
        for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
        for line in gmatch(concat(parts, "\t") .. "\n", "([^\n]*)\n") do
            if count >= M.MAX_LINES then
                ended = "Stopped after " .. M.MAX_LINES .. " lines"
                error(ended, 0)
            end
            count = count + 1
            out(line)
        end
    end
    env.print = print
    function env.load(chunk, chunkname, _, ...)
        local e = env
        if select("#", ...) > 0 then e = (...) end
        return load(chunk, chunkname or (type(chunk) == "string" and chunk) or "=(load)", "t", e)
    end
    local loaded = {}
    function env.require(module)
        if loaded[module] ~= nil then return loaded[module] end
        local source, chunkname
        if opts.modules then source, chunkname = opts.modules(module) end
        if not source then error("module '" .. tostring(module) .. "' not found", 2) end
        local f, err = load(source, chunkname, "t", env)
        if not f then error(err, 0) end
        loaded[module] = true
        local got = f(module, chunkname)
        if got ~= nil then loaded[module] = got end
        return loaded[module]
    end
    local now = opts.now or function() return 0 end
    env.picocalc = stand_in(opts.api or {}, {
        sys = { getTimeMs = now, getTimeUs = function() return now() * 1000 end, log = print },
        repl = { print = print, clear = function() end },
    })

    local f, err = load(text, name, "t", env)
    if not f then return false, err end
    local restore = keep_libs()
    local got = table.pack(pcall(f))
    restore()
    if ended then return false, ended end
    if not got[1] then
        local e = got[2]
        return false, type(e) == "string" and e or "error: " .. tostring(e)
    end
    return true, got
end

-- ── The output ───────────────────────────────────────────────────────────────

local View = {}
View.__index = View

local WIDTH = 51

function M.view(title, what)
    return setmetatable({ title = title, what = what, rows = {}, sel = 1, top = 1 }, View)
end

-- A line of output, over as many rows as it needs.
function View:add(line, role)
    local s = tu.cells(line, 8).text
    repeat
        self.rows[#self.rows + 1] = { text = s:sub(1, WIDTH), role = role }
        s = s:sub(WIDTH + 1)
    until s == ""
    self.lines = self.lines or {}
    self.lines[#self.lines + 1] = line
end

function View:heading() return self.what, false end

function View:visible(n)
    self.page = n
    self.top = math.max(1, math.min(self.top, #self.rows - n + 1))
    self.sel = math.min(#self.rows, self.top + n - 1)      -- the footer's count
    local out = {}
    for i = self.top, self.sel do
        local r = self.rows[i]
        out[#out + 1] = { left = r.text, right = "", mark = r.role and { 1, #r.text, r.role } }
    end
    return out
end

function View:footer()
    if self.note then return self.note end
    return self.error_at and "Enter: go to the error  C: copy  Esc" or "Esc: back  C: copy"
end

function View:key(name, ch)
    self.note = nil
    local page = self.page or 20
    if name == "esc" then self.done = true
    elseif name == "enter" then self.done, self.result = true, self.error_at
    elseif name == "up" then self.top = self.top - 1
    elseif name == "down" then self.top = self.top + 1
    elseif name == "pgup" or name == "C-up" then self.top = self.top - page
    elseif name == "pgdn" or name == "C-down" then self.top = self.top + page
    elseif name == "home" then self.top = 1
    elseif name == "end" then self.top = #self.rows
    elseif name == "C-c" or name == "char" and (ch == "c" or ch == "C") then
        self.copy(table.concat(self.lines, "\n"))
        self.note = "Copied"
    end
end

-- ── The command ──────────────────────────────────────────────────────────────

function M.run(ed)
    local d = ed.doc
    if d.readonly or d.lang_key ~= "lua" then ed:message("Only Lua runs here"); return end
    local y1, _, y2, x2 = ed:selection()
    local text, what
    if y1 then
        text, what = ed:selected_text(), "selection"
        -- a piece of a line may be an expression: show its value
        if y1 == y2 and load("return " .. text, "=x", "t") then text = "return " .. text end
        text = ("\n"):rep(y1 - 1) .. text        -- so errors have the file's lines
        if x2 == 1 then y2 = y2 - 1 end
        what = y1 == y2 and "line " .. y1 or "lines " .. y1 .. "-" .. y2
    else
        text = d.buf:concat("\n"):gsub("^\239\187\191", "")
        if text:sub(1, 1) == "#" then text = "--" .. text end
        what = "the file"
    end
    if not runner.keep_unsaved(ed) then return end      -- should it never end

    -- errors name files by these, short enough for Lua to leave whole
    local files = {}
    local function chunk(path, name)
        name = name:sub(-50)
        files[name] = path or d
        return "=" .. name
    end
    local root = d.path and (runner.project_of(d.path) or fileio.dir_of(d.path))
    local function modules(name)
        if type(name) ~= "string" or not name:find("^[%w_%-][%w_%-%.]*$") then return nil end
        local rel = name:gsub("%.", "/") .. ".lua"
        for _, dir in ipairs({ root or "/system/lib", "/system/lib" }) do
            local path = dir .. "/" .. rel
            local open = ed:find_doc(path)
            if open and open.buf.lines then return open.buf:concat("\n"), chunk(path, rel) end
            if fileio.fs.exists(path) then return fileio.fs.readFile(path) or "", chunk(path, rel) end
        end
    end

    local view = M.view("Output", ed:doc_name(d) .. ", " .. what)
    view.copy = function(s) ed:set_clip(s, false) end
    local host = ed.host
    local start = host.now()
    local n = 0
    if host.progress then host.progress("Running", 0, 1) end
    local ok, got = M.eval(text, chunk(d.path, ed:doc_name(d)), function(line) view:add(line) end, {
        modules = modules, now = host.now, api = (host.globals or _G).picocalc,
        stop = host.progress and function()
            n = n + 1
            return n % 16 == 0 and host.progress("Running (Esc stops)", 0, 1)
        end })
    if ok then
        for i = 2, got.n do view:add("= " .. tostring(got[i]), "add") end
        if #view.rows == 0 then view:add("(it printed nothing)", "dim") end
        view.what = view.what .. string.format(", %d ms", host.now() - start)
    else
        view:add(got, "del")
        local name, line = got:match("^([^:\n]+):(%d+): ")
        if name and files[name] then view.error_at = { file = files[name], y = tonumber(line), msg = got } end
        view.top = #view.rows
    end
    host.list(view)
    local at = view.result
    if at then
        local doc = at.file == d and d or at.file == d.path and d or ed:open_path(at.file)
        if not doc then return end
        doc.cy, doc.cx = math.min(at.y, doc.buf:count()), 1
        ed:clear_mark()
        ed:scroll_to_cursor()
        ed:error(at.msg)
    end
end

return M

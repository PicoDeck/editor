-- Test helpers: a tiny runner, an in-memory filesystem shaped like
-- picocalc.fs, and a fake host whose prompts answer from a script.

local H = {}

local tests = {}
function H.test(name, fn) tests[#tests + 1] = { name = name, fn = fn } end

function H.eq(a, b, what)
    if a ~= b then
        error(string.format("%sexpected %q, got %q", what and (what .. ": ") or "",
            tostring(b), tostring(a)), 2)
    end
end

function H.ok(v, what)
    if not v then error((what or "expected true") , 2) end
end

-- Compare two arrays of strings.
function H.lines(got, want, what)
    local g = table.concat(got, "\\n")
    local w = table.concat(want, "\\n")
    if g ~= w then
        error(string.format("%slines differ:\n  got:  %s\n  want: %s", what and (what .. ": ") or "", g, w), 2)
    end
end

function H.run(filter)
    local pass, fail = 0, 0
    for _, t in ipairs(tests) do
        if not filter or t.name:find(filter, 1, true) then
            local ok, err = xpcall(t.fn, debug.traceback)
            if ok then
                pass = pass + 1
            else
                fail = fail + 1
                io.write("FAIL ", t.name, "\n  ", tostring(err):gsub("\n", "\n  "), "\n")
            end
        end
    end
    io.write(string.format("%d passed, %d failed\n", pass, fail))
    return fail == 0
end

-- ── In-memory filesystem ─────────────────────────────────────────────────────

function H.memfs(files)
    local fs = { files = files or {}, dirs = { ["/"] = true } }
    local function add_dirs(path)
        local d = path:match("^(.*)/[^/]*$")
        while d and d ~= "" do
            fs.dirs[d] = true
            d = d:match("^(.*)/[^/]*$")
        end
    end
    for p in pairs(fs.files) do add_dirs(p) end
    function fs.mkdir(p) fs.dirs[p] = true; add_dirs(p); return true end
    function fs.exists(p) return fs.files[p] ~= nil or fs.dirs[p] ~= nil end
    function fs.isDir(p) return fs.dirs[p] ~= nil end
    function fs.size(p) return fs.files[p] and #fs.files[p] or -1 end
    function fs.open(p, mode)
        mode = mode or "r"
        if mode:find("w") then
            if fs.fail_write and p:find(fs.fail_write, 1, true) then return nil, "cannot open file" end
            local dir = p:match("^(.*)/[^/]*$")
            if dir and dir ~= "" and not fs.dirs[dir] then return nil, "cannot open file" end
            return { path = p, mode = "w", parts = {}, pos = 0 }
        end
        if not fs.files[p] then return nil, "cannot open file" end
        return { path = p, mode = "r", data = fs.files[p], pos = 0 }
    end
    function fs.read(h, n)
        if h.pos >= #h.data then return nil end
        local s = h.data:sub(h.pos + 1, h.pos + n)
        h.pos = h.pos + #s
        return s
    end
    function fs.seek(h, off) h.pos = off; return true end
    function fs.write(h, data)
        if fs.short_write then return 0 end
        h.parts[#h.parts + 1] = data
        return #data
    end
    function fs.close(h)
        if h.mode == "w" and not h.closed then
            fs.files[h.path] = table.concat(h.parts)
            add_dirs(h.path)
        end
        h.closed = true
    end
    function fs.delete(p)
        if not fs.files[p] then return false, "delete failed" end
        fs.files[p] = nil
        return true
    end
    function fs.rename(a, b)
        if fs.exists(b) or not fs.exists(a) then return false, "rename failed" end
        if fs.dirs[a] then      -- a folder moves with what is in it
            for _, t in ipairs({ fs.files, fs.dirs }) do
                local move = {}
                for f in pairs(t) do if f == a or f:sub(1, #a + 1) == a .. "/" then move[#move + 1] = f end end
                for _, f in ipairs(move) do t[b .. f:sub(#a + 1)] = t[f]; t[f] = nil end
            end
            return true
        end
        fs.files[b] = fs.files[a]
        fs.files[a] = nil
        return true
    end
    function fs.readFile(p) return fs.files[p] end
    function fs.deleteRecursive(p)
        for _, t in ipairs({ fs.files, fs.dirs }) do
            for f in pairs(t) do if f == p or f:sub(1, #p + 1) == p .. "/" then t[f] = nil end end
        end
        return true
    end
    function fs.listDir(p)
        local out = {}
        local prefix = p == "/" and "/" or (p .. "/")
        local seen = {}
        for f in pairs(fs.files) do
            if f:sub(1, #prefix) == prefix then
                local rest = f:sub(#prefix + 1)
                local name = rest:match("^[^/]+")
                if name and not seen[name] then
                    seen[name] = true
                    out[#out + 1] = { name = name, is_dir = rest:find("/") ~= nil, size = 0 }
                end
            end
        end
        for dpath in pairs(fs.dirs) do
            if dpath:sub(1, #prefix) == prefix then
                local name = dpath:sub(#prefix + 1)
                if name ~= "" and not name:find("/") and not seen[name] then
                    seen[name] = true
                    out[#out + 1] = { name = name, is_dir = true, size = 0 }
                end
            end
        end
        table.sort(out, function(x, y) return x.name < y.name end)
        return out
    end
    -- FAT ignores case and keeps it: each call finds the spelling there is
    local function spelled(p)
        if type(p) ~= "string" or p == "/" or p == "" or fs.files[p] or fs.dirs[p] then return p end
        local low = p:lower()
        for _, t in ipairs({ fs.files, fs.dirs }) do
            for f in pairs(t) do if f:lower() == low then return f end end
        end
        local dir, name = p:match("^(.*)/([^/]*)$")
        return dir and spelled(dir) .. "/" .. name or p
    end
    for _, name in ipairs({ "mkdir", "exists", "isDir", "size", "open", "delete", "rename", "readFile",
                            "deleteRecursive", "listDir" }) do
        local f = fs[name]
        fs[name] = function(p, q, ...)
            if name == "rename" then q = spelled(q) end
            return f(spelled(p), q, ...)
        end
    end
    return fs
end

-- ── Fake host ────────────────────────────────────────────────────────────────
-- script: { prompt = {answers...}, ask = {...}, pick = {...}, browse = {...} }
-- An answer may be a function(label, default, opts) returning the answer.

function H.host(script)
    script = script or {}
    local host = { log = {}, t = 0 }
    local function take(kind, ...)
        local q = script[kind]
        if not q or #q == 0 then error("unexpected " .. kind .. ": " .. tostring((...)), 3) end
        local a = table.remove(q, 1)
        host.log[#host.log + 1] = { kind, ... }
        if type(a) == "function" then return a(...) end
        if a == false then return nil end
        return a
    end
    function host.now() host.t = host.t + 1; return host.t end
    function host.prompt(label, default, opts) return take("prompt", label, default, opts) end
    function host.ask(q, choices) return take("ask", q, choices) end
    function host.pick(title, items, opts) return take("pick", title, items, opts) end
    function host.browse(dir) return take("browse", dir) end
    -- the browser: the path a test chose ("browse"), or keys for it ("keys")
    function host.list(view)
        if script.browse then view.result = take("browse", view); return end
        host.view = view
        view:visible(22)
        for _, k in ipairs(take("keys", view)) do
            if view.done then break end
            if #k == 1 or k:match("^=") then
                for c in k:gsub("^=", ""):gmatch(".") do view:key("char", c) end
            else view:key(k) end
            view:visible(22)
        end
        if not view.done then view:key("esc"); view:key("esc") end
    end
    function host.default_dir() return "/data/editor" end
    function host.data_dir() return "/data/editor" end
    function host.clock() return { synced = true, hour = 9, min = 5, text = "2026-11-21 09:05" } end
    host.script = script
    return host
end

return H

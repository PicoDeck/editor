-- Random edit sequences (from the review of 2026-11-21):
--   edits: after every key the cursor and mark are in range and no undo
--          group is left open; undoing everything gives the original text
--          back and redoing it all the final text
--   view:  the cached render matches a render with fresh caches
-- lua tests/unit/fuzz.lua [first seed] [seeds]
local here = arg[0]:match("^(.*)/[^/]*$") or "."
package.path = here .. "/../../?.lua;" .. here .. "/?.lua;" .. package.path

local H = require("harness")
local fileio = require("fileio")
local Editor = require("editor")
local View = require("view")
local syntax = require("syntax")

local function make(text)
    local fs = H.memfs({ ["/t/a.lua"] = text })
    fileio.fs = fs
    local function answer(label)
        if math.random(4) == 1 then return false end      -- cancelled
        if label:find("Character code") then return "e9" end
        if label:find("folder") then return "/t" end
        if label:find("With") then return ({ "", "yx", "\195\169" })[math.random(3)] end
        return "x"
    end
    local always = function(v) return setmetatable({}, { __index = function() return v end,
                                                        __len = function() return 1 end }) end
    local function yes(q) return q:find("^Replace %d") and math.random(3) > 1 and "y" or "n" end
    -- the replace list: a few ticks changed, then go
    local function keys()
        local out = {}
        for i = 1, math.random(0, 5) do out[i] = ({ " ", "down", "tab", "a", "right" })[math.random(5)] end
        out[#out + 1] = "enter"
        return out
    end
    local host = H.host({ ask = always(yes), keys = always(keys), prompt = always(answer), pick = always(function() return 1 end) })
    local ed = Editor.new(host)
    ed:open_path("/t/a.lua")
    ed.doc.lang, ed.doc.lang_key = syntax.get("lua"), "lua"
    return ed
end

local EDIT_KEYS = { {"char","a"}, {"char","b"}, {"char"," "}, {"char","{"}, {"char","}"}, {"char","\t"},
  {"enter"}, {"bksp"}, {"del"}, {"tab"}, {"C-k"}, {"C-u"}, {"C-d"}, {"A-up"}, {"A-down"},
  {"C-/"}, {"A-S-j"}, {"C-]"}, {"C-space"}, {"left"}, {"right"}, {"up"}, {"down"}, {"home"}, {"end"},
  {"C-z"}, {"C-y"}, {"insert"}, {"A-S-u"}, {"C-bksp"}, {"C-del"}, {"C-left"}, {"C-right"},
  {"C-c"}, {"C-tab"}, {"C-home"}, {"C-end"}, {"esc"}, {"C-a"}, {"pgdn"}, {"pgup"}, {"C-j"}, {"A-insert"},
  {"A-k"}, {"A-t"}, {"A-left"}, {"A-right"}, {"f8"}, {"f9"}, {"char","("}, {"char",")"},
  {"char","\""}, {"char","'"}, {"A-v"}, {"C-S-f"}, {"char","\195\169"}, {"char","\195\169"},
  {"C-l"}, {"C-f"}, {"C-g"}, {"A-]"}, {"C-S-l"}, {"C-S-d"}, {"C-S-r"}, {"C-S-p"} }

local VIEW_KEYS = { {"char","a"}, {"char","("}, {"char",")"}, {"char"," "}, {"char","\t"}, {"char","\""},
  {"enter"}, {"bksp"}, {"del"}, {"C-k"}, {"C-u"}, {"left"}, {"right"}, {"up"}, {"down"}, {"home"}, {"end"},
  {"C-z"}, {"C-y"}, {"C-space"}, {"A-insert"}, {"f2"}, {"f3"}, {"A-S-w"}, {"pgdn"}, {"pgup"},
  {"C-end"}, {"C-home"}, {"esc"} }

local function pick(t) return t[math.random(#t)] end

local function fuzz_edits(seed)
    math.randomseed(seed)
    for run = 1, 150 do
        local init = {}
        for i = 1, math.random(1, 6) do
            local l = {}
            for _ = 1, math.random(0, 8) do
                l[#l + 1] = pick({ "x", "y", " ", "\t", "{", "}", "\195\169", "-- " })
            end
            init[i] = table.concat(l)
        end
        local ed = make(table.concat(init, "\n") .. "\n")
        ed.settings.wrap = math.random(2) == 1
        ed.settings.auto_pair = math.random(2) == 1
        ed.settings.hard_wrap = math.random(3) == 1
        ed.settings.fill_col = math.random(8, 20)
        ed.settings.expand_tabs = math.random(2) == 1
        local orig = table.concat(ed.doc.buf.lines, "\n")
        local log = {}
        for _ = 1, 60 do
            local k = pick(EDIT_KEYS)
            if k[1] == "esc" and not ed.doc.my then k = { "left" } end
            log[#log + 1] = k[1] .. (k[2] and ("'" .. k[2] .. "'") or "")
            local ok, err = pcall(ed.key, ed, k[1], k[2])
            if not ok then return ("error %s (seed %d run %d): %s"):format(err, seed, run, table.concat(log, " ")) end
            if ed.quit then break end
            local d = ed.doc
            local n = d.buf:count()
            local bad
            if d.cy < 1 or d.cy > n or d.cx < 1 or d.cx > #d.buf:line(d.cy) + 1 then bad = "cursor" end
            if d.my and (d.my < 1 or d.my > n or d.mx < 1 or d.mx > #d.buf:line(d.my) + 1) then bad = "mark" end
            if d.buf.group then bad = "undo group left open" end
            for _, l in ipairs(d.buf.lines) do
                if not utf8.len(l) then bad = "invalid UTF-8 in a line"; break end
            end
            if bad then return ("%s out of range (seed %d run %d): %s"):format(bad, seed, run, table.concat(log, " ")) end
        end
        if not ed.quit then
            local buf = ed.doc.buf
            local final = table.concat(buf.lines, "\n")
            local nu = #buf.undo_stack
            for _ = 1, nu do buf:undo() end
            if table.concat(buf.lines, "\n") ~= orig then
                return ("undo all differs (seed %d run %d): %s"):format(seed, run, table.concat(log, " "))
            end
            for _ = 1, nu do buf:redo() end
            if table.concat(buf.lines, "\n") ~= final then
                return ("redo all differs (seed %d run %d): %s"):format(seed, run, table.concat(log, " "))
            end
        end
    end
end

local function fresh_view()
    package.loaded.view = nil
    local V = require("view")
    package.loaded.view = View
    return V
end

local function fuzz_view(seed)
    math.randomseed(seed)
    for run = 1, 60 do
        local init = {}
        for i = 1, math.random(1, 40) do
            local l = {}
            for _ = 1, math.random(0, 30) do
                l[#l + 1] = pick({ "x", "y ", " ", "\t", "(", ")", "\195\169", "--[[", "]]", "\"s\"", "word " })
            end
            init[i] = table.concat(l)
        end
        local ed = make(table.concat(init, "\n") .. "\n")
        local log = {}
        for _ = 1, 40 do
            local k = pick(VIEW_KEYS)
            if k[1] == "esc" and not ed.doc.my then k = { "left" } end
            if math.random(10) == 1 then
                ed.search.text = pick({ "x", "y", "(", "\195\169", "word" })
                ed.search.active = true
                k = { "left" }
            end
            log[#log + 1] = k[1] .. (k[2] and ("'" .. k[2] .. "'") or "")
            local ok, err = pcall(ed.key, ed, k[1], k[2])
            if not ok then return ("error %s (seed %d run %d)"):format(err, seed, run) end
            if ed.quit then break end
            local rows, cc, cr = View.render(ed)
            local rows2, cc2, cr2 = fresh_view().render(ed)
            local same = cc == cc2 and cr == cr2
            for r = 1, #rows2 do if rows[r] ~= rows2[r] then same = false; break end end
            if not same then
                return ("stale cached row (seed %d run %d): %s"):format(seed, run, table.concat(log, " "))
            end
        end
    end
end

local first = tonumber(arg[1]) or 1
local count = tonumber(arg[2]) or 3
local failed = false
for seed = first, first + count - 1 do
    for _, f in ipairs({ fuzz_edits, fuzz_view }) do
        local err = f(seed)
        if err then print("FAIL " .. err); failed = true end
    end
end
print(failed and "fuzz: failures" or ("fuzz: seeds " .. first .. "-" .. (first + count - 1) .. " clean"))
os.exit(failed and 1 or 0)

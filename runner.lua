-- Running what is being edited. The firmware runs a script or an app folder
-- (picocalc.sys.open) by ending the editor and starting it again afterwards,
-- so a run is: save what the run uses, note the open files (the session),
-- hand over; and on the way back, reopen them and go to the error, if the
-- error log got one. Pure Lua: the device's part is host.run (main.lua).

local fileio = require("fileio")

local M = {}

-- The app folder a file belongs to: the nearest one above it holding
-- app.json and something to run. nil when there is none.
function M.project_of(path)
    local fs = fileio.fs
    local dir = fileio.dir_of(path)
    while dir ~= "" do
        if fs.exists(dir .. "/app.json") and
           (fs.exists(dir .. "/main.lua") or fs.exists(dir .. "/main.elf")) then
            return dir
        end
        dir = fileio.dir_of(dir)
    end
    return nil
end

-- Does the run read this document? An app may use any file under its folder;
-- a script only its folder's own files (require finds no others).
local function used_by(d, target, is_app)
    if not d.path then return false end
    if is_app then return fileio.within(d.path, target) end
    return fileio.same(fileio.dir_of(d.path), fileio.dir_of(target))
end

-- Copy all unsaved work to the card. False (with a message) when some of it
-- cannot be: too big, or the card is full.
function M.keep_unsaved(ed)
    ed:autosave()
    for _, d in ipairs(ed.docs) do
        if d.buf:modified() and d.recovered_version ~= d.buf.version then
            ed:error("Save " .. ed:doc_name(d) .. " first: it cannot be kept")
            return false
        end
    end
    return true
end

-- Save the files the run uses, and copy the other unsaved ones, which come
-- back unsaved. False (with a message) when something would be lost, or when
-- a file to run does not compile: the cursor is then on the error.
local function prepare(ed, target, is_app)
    local current = ed.doc
    local check = {}
    for _, d in ipairs(ed.docs) do
        if used_by(d, target, is_app) then
            if d.buf:modified() then
                if not ed:save_doc(d) then return false end
                check[#check + 1] = d
            elseif d == current then
                check[#check + 1] = d
            end
        end
    end
    for _, d in ipairs(check) do
        local okc, line, msg = ed:check(d)
        if okc == false then
            ed:switch_to(d)
            d.cy, d.cx = line, 1
            ed:clear_mark()
            ed:scroll_to_cursor()
            ed:error("Not run: line " .. line .. ": " .. msg)
            return false
        end
    end
    return M.keep_unsaved(ed)
end

-- Run the app folder the current file is in, else the file itself;
-- script_only runs the file whatever folder it is in. On the device this
-- returns only when nothing ran.
function M.run(ed, script_only)
    if not ed.host.run then ed:error("Nothing here can run Lua"); return end
    local d = ed.doc
    if not d.path and not ed:save_doc(d, true) then return end
    local target = not script_only and M.project_of(d.path) or nil
    local is_app = target ~= nil
    if not target then
        if not d.path:lower():match("%.lua$") then
            ed:error("Not a .lua file, and not in an app folder")
            return
        end
        target = d.path
    end
    if not prepare(ed, target, is_app) then return end
    for _, x in ipairs(ed.docs) do if x ~= d then ed:remember(x) end end
    ed:remember(d)
    local _, why = ed.host.run(target, M.session_text(ed, target))
    if why == "cancelled" then ed:message("Not run")
    else ed:error("Cannot run: " .. tostring(why)) end
end

-- ── Session ──────────────────────────────────────────────────────────────────
-- One line per open file, "file" for one that is saved and "copy" for a
-- recovery copy of unsaved work, with its cursor and scroll position; a
-- "marks" line after it has its bookmarks.

function M.session_text(ed, target)
    local out = { "session 1", "target " .. target }
    for _, d in ipairs(ed.docs) do
        local unsaved = d.buf:modified()
        local file = d.path
        if unsaved then file = d.recover_file end
        if file then
            out[#out + 1] = string.format("%s %d %d %d %d %d %d %d %s", unsaved and "copy" or "file",
                d == ed.doc and 1 or 0, d.view_only and 1 or 0,
                d.cy, d.cx, d.top_y, d.top_seg, d.left, file)
            if d.buf.marks and #d.buf.marks > 0 then
                out[#out + 1] = "marks " .. table.concat(d.buf.marks, " ")
            end
        end
    end
    return table.concat(out, "\n") .. "\n"
end

-- Reopen a session's files. Returns what had been run, or nil when the text
-- is no session.
function M.restore(ed, text)
    if not text or not text:match("^session 1\n") then return nil end
    local current, d
    for line in text:gmatch("[^\n]+") do
        local kind, cur, ro, cy, cx, ty, ts, left, file =
            line:match("^(%l+) (%d) (%d) (%d+) (%d+) (%d+) (%d+) (%d+) (.+)$")
        if kind == "file" or kind == "copy" then
            d = nil
            if kind == "file" then
                d = ed:open_path(file)
            else
                for _, item in ipairs(ed:recoveries()) do
                    if item.file == file then d = ed:open_recovery(item) end
                end
            end
            if d then
                d.view_only = ro == "1" or nil
                d.cy, d.cx = tonumber(cy), tonumber(cx)
                d.top_y, d.top_seg, d.left = tonumber(ty), tonumber(ts), tonumber(left)
                ed:scroll_to_cursor()
                if cur == "1" then current = d end
            end
        elseif d and line:match("^marks ") then
            local marks = {}
            for m in line:gmatch("%d+") do
                m = tonumber(m)
                if m <= d.buf:count() then marks[#marks + 1] = m end
            end
            d.buf.marks = marks
            d.buf.marks_v = (d.buf.marks_v or 0) + 1
        end
    end
    if current then ed:switch_to(current) end
    return text:match("\ntarget ([^\n]+)")
end

-- ── Errors ───────────────────────────────────────────────────────────────────

-- The last entry of a piece of /system/error.log: { text, msg, file, line },
-- the last two when it names a place. nil when there is no entry.
function M.parse_error(log)
    local body
    for b in (log or ""):gmatch("%-%-%- [%u ]+ %[[^\n]*%] %-%-%-\n[^\n]*\n(.-)\nHeap:") do body = b end
    if not body then return nil end
    local e = { text = body:gsub("\n", " "), msg = nil }
    local file, line, msg = body:match("^([/.][^\n:]*):(%d+): (.*)$")
    if not file then file, line, msg = body:match("(/[^\n:]+%.lua):(%d+): (.*)$") end
    if file then e.file, e.line, e.msg = file, tonumber(line), msg:gsub("\n", " ") end
    return e
end

-- Lua names a file whose path is over 59 characters by its end, after "...".
-- Fit that end onto dir, the folder that was run. nil when it is not there.
function M.full_path(file, dir)
    local fs = fileio.fs
    if file:sub(1, 3) ~= "..." then return fs.exists(file) and file or nil end
    local tail = file:sub(4)
    for k = math.min(#dir, #tail - 1), 0, -1 do
        if tail:sub(k + 1, k + 1) == "/" and dir:sub(#dir - k + 1) == tail:sub(1, k) then
            local path = dir .. tail:sub(k + 1)
            if fs.exists(path) then return path end
        end
    end
    return nil
end

-- Go to where the last run failed.
function M.show_error(ed)
    local e = ed.run_error
    if not e then ed:message("The last run had no error"); return end
    local d = e.path and ed:open_path(e.path)
    if not d then ed:error(e.text); return end
    d.cy, d.cx = e.line, 1
    ed:clear_mark()
    ed:scroll_to_cursor()
    ed:place_cursor_row(math.min(ed:cursor_row() or 0, ed.rows // 3))
    ed:error(e.msg)
end

-- Back from a run: the session's files, then the error if there was one
-- (log: what the run added to the error log). False when text is no session.
function M.finish(ed, text, log)
    local target = M.restore(ed, text)
    if not target then return false end
    local e = M.parse_error(log)
    ed.run_error = e
    if e then
        if e.file then
            local dir = fileio.fs.isDir(target) and target or fileio.dir_of(target)
            e.path = M.full_path(e.file, dir)
        end
        M.show_error(ed)
    else
        ed:message("Back from " .. fileio.basename(target))
    end
    return true
end

return M
